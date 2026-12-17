#!/usr/bin/env bash
# switch-decrypt.sh - decrypt the NCAs inside Nintendo Switch NSP/XCI files
# with your own keys, one output file per input. The reverse of
# switch-encrypt.sh.
#
# Usage: switch-decrypt.sh [-o <output_dir>] [-k prod.keys] [--compat] [-V] [-n] [-w]
#                       [--pure-bash] [<file-or-dir> ...]
#
# A decrypted NCA has the same size and name as the original: its header and
# every encrypted section (AES-CTR, and BKTR update sections with their
# per-subsection counters) are stored in the clear; nothing else changes,
# so switch-encrypt.sh gives back the original NCA byte for byte (checked
# against its SHA-256, which is its file name). The NSP/XCI around the NCAs
# is unchanged, apart from an XCI's HFS0 hashes, which cover part of each
# NCA header. NCAs whose ticket is missing are left encrypted.
#
# --compat also marks the decrypted sections as unencrypted (crypto type
# none, fs header hashes updated) so other tools - hactool, emulators -
# read them directly. Without it other tools may misread the plaintext
# sections, since the header still says they are encrypted. Each changed
# section's original crypto type is recorded in reserved bytes of its fs
# header ("CURC" + type at 0x1F8, only where those bytes are zero), which
# other tools ignore, so switch-encrypt.sh restores the original exactly -
# it spots the record by itself, no flag needed.
#
# -V re-encrypts every decrypted NCA from the output and checks that it
# matches the original.
#
# Two implementations, like the other Switch tools: by default
# bin/smtool (nca-decrypt, src/smtool/ncz.c); with --pure-bash (alias
# --pure) lib/ncz.sh's ncz_nca_crypt (bash + dd + xxd + openssl). Both
# write identical files. The engine is shared with switch-encrypt.sh
# (lib/crypt_ops.sh).
#
# Compressed files (.nsz/.xcz) aren't accepted: decompress them first
# with switch-decompress.sh. With no inputs, scans the directory this
# script lives in. Directories are scanned one level deep.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/ncz.sh"
source "$SCRIPT_DIR/lib/crypt_ops.sh"

SMTOOL="$SCRIPT_DIR/bin/smtool"
KEYS="$HOME/.switch/prod.keys"
OUT_DIR=""
ENCRYPT=0
COMPAT=0
VERIFY=0
OVERWRITE=0
DRY=0
PURE=0
INPUTS=()

usage() {
    cat >&2 <<USAGE
Usage: $0 [-o <output_dir>] [-k prod.keys] [--compat] [-V] [-n] [-w] [--pure-bash]
          [<file-or-dir> ...]

  -o <dir>         output directory (default: decrypted/ next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -V, --verify     re-encrypt every NCA from the output and check it gives
                   back the original (reads the output once more)
  --compat         also mark sections unencrypted so other tools read them
                   (switch-encrypt.sh still restores the original exactly)
  -n               dry run: show what each file would become, write nothing
  -w, --overwrite  replace existing output files (default: skip them)
  --pure-bash      use the bash implementation instead of bin/smtool (slow,
                   no compiled helper needed). --pure is an alias.
USAGE
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        --compat) COMPAT=1; shift ;;
        -V|--verify) VERIFY=1; shift ;;
        -w|--overwrite) OVERWRITE=1; shift ;;
        -n|--dry-run) DRY=1; shift ;;
        --pure-bash|--pure) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
[ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/decrypted"

crypt_check_tools
crypt_collect_inputs
crypt_run_batch
