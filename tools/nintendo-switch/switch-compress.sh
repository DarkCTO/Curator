#!/usr/bin/env bash
# switch-compress.sh - compress Nintendo Switch NSP/XCI files to NSZ/XCZ,
# or decompress NSZ/XCZ back to NSP/XCI, one output file per input.
#
# Usage: switch-compress.sh [-D] [-o <output_dir>] [-k prod.keys] [-l <level>]
#                           [-B] [-s <exp>] [-L] [--drop] [-V] [-n] [-w] [-t <threads>]
#                           [--pure-bash] [<file-or-dir> ...]
#
# Inspired by nsz (https://github.com/nicoboss/nsz), the same way
# switch-merge.sh is inspired by NSC_Builder: the NSZ/NCZ format and nsz's
# behaviour (which NCAs get compressed, delta fragments dropped with --drop,
# solid vs block layout, the XCZ container layout) are reimplemented here
# from scratch - nsz itself is never used. Output NSZs/XCZs are standard
# and open in nsz and every other NSZ-aware tool; any standard NSZ or XCZ
# (solid or block) decompresses here.
#
# Two implementations, selected exactly like switch-merge.sh's --pure:
#   default      bin/smtool (this project's C helper, src/smtool/ncz.c,
#                libcrypto + libzstd), fast and multithreaded. Build once
#                with `make -C src/smtool`.
#   --pure-bash  lib/ncz.sh: bash + dd + xxd + openssl + the zstd CLI, no
#   (--pure)     compiled helper. Much slower, same output byte for byte.
# Every heavy step goes through an op_* wrapper (lib/nsz_ops.sh) that
# dispatches to one or the other, so both paths share all of the
# container logic. switch-decompress.sh is the reverse tool and shares the
# same engine; -D here does the same thing.
#
# XCI (gamecard image) -> XCZ compresses the NCAs of the secure partition
# (the game) and, like nsz, empties the other partitions with --drop. By default
# everything is kept (-K), so -D gives back the original file byte for byte. The
# card header and certificate area are kept. XCZ -> XCI rebuilds the
# gamecard layout with every HFS0 hash filled in.
#
# With no inputs, scans the directory this script lives in (like
# switch-merge.sh). Directories are scanned one level deep.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/ncz.sh"
source "$SCRIPT_DIR/lib/nsz_ops.sh"

SMTOOL="$SCRIPT_DIR/bin/smtool"
KEYS="$HOME/.switch/prod.keys"
OUT_DIR=""
LEVEL=18          # nsz's default level
BLOCK=0
BLOCK_EXP=20      # nsz's default block size, 2^20 = 1 MiB
LONG=0
DECOMPRESS=0
KEEP=1           # keep everything, so -D gives back the exact input
VERIFY=0
OVERWRITE=0
DRY=0
THREADS=""
PURE=0
INPUTS=()

usage() {
    cat >&2 <<EOF
Usage: $0 [-D] [-o <output_dir>] [-k prod.keys] [-l <level>] [-B] [-s <exp>]
          [-L] [--drop] [-V] [-n] [-w] [-t <threads>] [--pure-bash] [<file-or-dir> ...]

  (default)        compress .nsp -> .nsz and .xci -> .xcz
  -D, --decompress decompress .nsz -> .nsp and .xcz -> .xci (solid or block);
                   same as switch-decompress.sh
  -o <dir>         output directory (default: compressed/ or decompressed/
                   next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -l <level>       zstd level 1-22 (default 18)
  -B, --block      block compression (independent 2^exp-byte blocks, allows
                   random access) instead of the default solid stream
  -s <exp>         block size exponent 14-32 for -B (default 20 = 1 MiB)
  -L, --long       zstd long-distance matching (slower, sometimes smaller)
  -K, --keep       keep everything (the default): delta-fragment NCAs and,
                   for XCIs, the non-game partitions, so decompressing gives
                   back the original file byte for byte
  --drop           drop delta fragments and the XCI non-game partitions, as
                   nsz does by default (smaller, not byte-identical)
  -V, --verify     after compressing, decompress and check every NCA's hash
  -n               dry run: show what each file would become, write nothing
  -w, --overwrite  replace existing output files (default: skip them)
  -t <n>           compression threads (default: all cores)
  --pure-bash      use the bash implementation instead of bin/smtool (slow,
                   no compiled helper needed). --pure is an alias.
EOF
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -l|--level) LEVEL="$2"; shift 2 ;;
        -B|--block) BLOCK=1; shift ;;
        -s|--bs) BLOCK_EXP="$2"; shift 2 ;;
        -L|--long) LONG=1; shift ;;
        -D|--decompress) DECOMPRESS=1; shift ;;
        -K|--keep) KEEP=1; shift ;;
        --drop|--no-keep) KEEP=0; shift ;;
        -V|--verify) VERIFY=1; shift ;;
        -w|--overwrite) OVERWRITE=1; shift ;;
        -n|--dry-run) DRY=1; shift ;;
        -t|--threads) THREADS="$2"; shift 2 ;;
        --pure-bash|--pure) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[[ "$LEVEL" =~ ^[0-9]+$ ]] && [ "$LEVEL" -ge 1 ] && [ "$LEVEL" -le 22 ] || { echo "Level must be 1-22, got: $LEVEL" >&2; exit 1; }
[[ "$BLOCK_EXP" =~ ^[0-9]+$ ]] && [ "$BLOCK_EXP" -ge 14 ] && [ "$BLOCK_EXP" -le 32 ] || { echo "Block size exponent must be 14-32, got: $BLOCK_EXP" >&2; exit 1; }
[ -z "$THREADS" ] || { [[ "$THREADS" =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ]; } || { echo "Threads must be a positive number, got: $THREADS" >&2; exit 1; }
[ -n "$THREADS" ] || THREADS="$(nproc 2>/dev/null || echo 1)"
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
[ "$BLOCK" -eq 1 ] || BLOCK_EXP=0

nsz_check_tools
nsz_collect_inputs
nsz_run_batch
