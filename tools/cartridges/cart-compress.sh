#!/usr/bin/env bash
# cart-compress.sh - zips cartridge ROMs the way No-Intro sets have them.
#
# Usage: cart-compress.sh [--system <system>] [-n] [--level <1-9>] <file-or-folder>...
#        cart-compress.sh [--system <system>] --check <file-or-folder>...
#
# Each ROM gets the zip a clean No-Intro set has: a TorrentZip holding just
# the ROM, named as No-Intro names it (verified dumps; others keep their
# name). TorrentZip makes the same zip of the same ROM for everyone, so the
# zip itself matches. A loose ROM is zipped; a zip that isn't like that
# (not a TorrentZip, other files in it such as a site's note, the ROM
# inside named differently) is made again, listing what it leaves out.
# Each new zip is read back before the old file is removed: for a No-Intro
# dump, the ROM in it must have the list's size, CRC32, MD5, SHA-1 and name,
# else the new zip is thrown away. (No-Intro lists the ROM's checksums, not
# the zip's: a TorrentZip of a matching ROM is the zip everyone has.)
# Nothing is overwritten. cart-decompress.sh undoes it.
#
#   -n           dry run: say what would be done
#   --check      a report instead, changing nothing: each zip and loose ROM
#                ok (TorrentZip, just the ROM, matching the list), to fix,
#                not matching the list, or not in it
#   --level <n>  a plain zip at that deflate level instead (it won't match
#                No-Intro sets)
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
cart_dat_auto
romset_compress "$@"
