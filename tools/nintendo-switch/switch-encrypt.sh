#!/usr/bin/env bash
# switch-encrypt.sh - encrypt the NCAs inside Nintendo Switch NSP/XCI files
# decrypted by switch-decrypt.sh back to their original form, one output
# file per input. The reverse of switch-decrypt.sh.
#
# Usage: switch-encrypt.sh [-o <output_dir>] [-k prod.keys] [--compat] [-n] [-w]
#                       [--pure-bash] [<file-or-dir> ...]
#
# Every NCA is re-encrypted with the keys and counters its own header
# records (titlekey NCAs need their ticket, which decrypting keeps in the
# file), and its SHA-256 is checked against its file name as it is
# written: a match means it is the original NCA, byte for byte. A mismatch
# fails the file rather than writing an NCA that no longer matches its
# content meta. NCAs that are already encrypted are copied as is.
#
# Files from switch-decrypt.sh --compat carry a record of each section's
# original crypto type, used automatically. --compat is for files that
# another tool decrypted and marked unencrypted with no such record: it
# guesses - AES-CTR, or BKTR when the section has a BKTR subsection table.
# The guess is wrong for sections that were never encrypted (a Program
# NCA's logo section), and the hash check then fails the file.
#
# Two implementations, like the other Switch tools: by default
# bin/smtool (nca-encrypt, src/smtool/ncz.c); with --pure-bash (alias
# --pure) lib/ncz.sh's ncz_nca_crypt (bash + dd + xxd + openssl). Both
# write identical files. The engine is shared with switch-decrypt.sh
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
ENCRYPT=1
COMPAT=0
VERIFY=0
OVERWRITE=0
DRY=0
PURE=0
INPUTS=()

usage() {
    cat >&2 <<USAGE
Usage: $0 [-o <output_dir>] [-k prod.keys] [--compat] [-n] [-w] [--pure-bash]
          [<file-or-dir> ...]

  -o <dir>         output directory (default: encrypted/ next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  --compat         guess the crypto of sections another tool marked
                   unencrypted (not needed for switch-decrypt.sh --compat files)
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
        -w|--overwrite) OVERWRITE=1; shift ;;
        -n|--dry-run) DRY=1; shift ;;
        --pure-bash|--pure) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
[ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/encrypted"

crypt_check_tools
crypt_collect_inputs
crypt_run_batch
