#!/usr/bin/env bash
# cart-decompress.sh - unzips cartridge ROMs: each zip holding one ROM becomes
# that loose ROM.
#
# Usage: cart-decompress.sh [--system <system>] [-n] <file-or-folder>...
#
# The ROM is checked against its CRC32 before the zip is removed. Other
# files in the zip (a site's note, say) are left out and listed. Skipped:
# zips holding several ROMs, .7z archives, and ROMs whose name is taken.
# cart-compress.sh zips them again.
#
#   -n   dry run: say what would be done
#
#   --system <s> the system (systems.tsv: gb, gba, megadrive...); without
#                it, the one the folder is named after (ROMS/gba)
set -uo pipefail
export LC_ALL=C
CART_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$CART_DIR/lib/cart.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
cart_args_system "$@" || exit 1
set -- "${CART_ARGS[@]+"${CART_ARGS[@]}"}"
source "$CART_DIR/lib/romset.sh"
romset_decompress "$@"
