#!/usr/bin/env bash
# snes-decompress.sh - unzips SNES ROMs: each zip holding one ROM becomes
# that loose ROM.
#
# Usage: snes-decompress.sh [-n] <file-or-folder>...
#
# The ROM is checked against its CRC32 before the zip is removed. Other
# files in the zip (a site's note, say) are left out and listed. Skipped:
# zips holding several ROMs, .7z archives, and ROMs whose name is taken.
# snes-compress.sh zips them again.
#
#   -n   dry run: say what would be done
set -uo pipefail
export LC_ALL=C
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"
source "$SNES_DIR/lib/romset.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
romset_decompress "$@"
