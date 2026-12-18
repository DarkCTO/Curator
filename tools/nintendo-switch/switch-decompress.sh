#!/usr/bin/env bash
# switch-decompress.sh - decompress Nintendo Switch NSZ/XCZ files back to
# NSP/XCI, one output file per input. The reverse of switch-compress.sh.
#
# Usage: switch-decompress.sh [-o <output_dir>] [-k prod.keys] [-n] [-w]
#                             [-t <threads>] [--pure-bash] [<file-or-dir> ...]
#
# Reads any standard NSZ or XCZ (solid or block NCZs), including ones made
# by nsz or other tools - nsz itself is never used. Every NCA is checked
# against its SHA-256 (an NCA is named after its own hash) as it is
# written, and a mismatch fails that file. An NSZ that kept everything
# (switch-compress.sh by default, or nsz -K) comes back byte-identical to the
# original NSP; an XCZ is rebuilt into a gamecard layout with every HFS0
# hash filled in, and the result is checked against the card header (see
# lib/nsz_ops.sh decompress_xcz).
#
# Same two implementations as switch-compress.sh, sharing its engine
# (lib/nsz_ops.sh):
#   default      bin/smtool (build once with `make -C src/smtool`)
#   --pure-bash  lib/ncz.sh: bash + dd + xxd + openssl + the zstd CLI,
#   (--pure)     no compiled helper. Slower, same output byte for byte.
#
# With no inputs, scans the directory this script lives in. Directories
# are scanned one level deep.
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
DECOMPRESS=1
OVERWRITE=0
DRY=0
THREADS=""
PURE=0
INPUTS=()
# Compression settings the shared engine reads; unused when decompressing.
LEVEL=18; BLOCK=0; BLOCK_EXP=0; LONG=0; KEEP=0; VERIFY=0

usage() {
    cat >&2 <<EOF
Usage: $0 [-o <output_dir>] [-k prod.keys] [-n] [-w] [-t <threads>] [--pure-bash]
          [<file-or-dir> ...]

  decompress .nsz -> .nsp and .xcz -> .xci (solid or block), checking
  every NCA's hash on the way

  -o <dir>         output directory (default: decompressed/ next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -n               dry run: show what each file would become, write nothing
  -w, --overwrite  replace existing output files (default: skip them)
  -t <n>           threads (default: all cores)
  --pure-bash      use the bash implementation instead of bin/smtool (slow,
                   no compiled helper needed). --pure is an alias.
EOF
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -w|--overwrite) OVERWRITE=1; shift ;;
        -n|--dry-run) DRY=1; shift ;;
        -t|--threads) THREADS="$2"; shift 2 ;;
        --pure-bash|--pure) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[ -z "$THREADS" ] || { [[ "$THREADS" =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ]; } || { echo "Threads must be a positive number, got: $THREADS" >&2; exit 1; }
[ -n "$THREADS" ] || THREADS="$(nproc 2>/dev/null || echo 1)"
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }

nsz_check_tools
nsz_collect_inputs
nsz_run_batch
