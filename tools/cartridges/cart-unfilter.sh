#!/usr/bin/env bash
# cart-unfilter.sh - puts filtered games back where they were.
#
# Usage: cart-unfilter.sh [--system <system>] [-n] [--tag <why>]... <games folder> [<file>...]
#        cart-unfilter.sh [--system <system>] --list <games folder>
#
# Moves the files cart-filter.sh put in <games folder>/filtered/ back to
# their place: all of them, those filtered for one of the given reasons (a
# tag such as Pirate, "older revision", "by hand"), or the given files.
# --list: why the files there were filtered, and how many. Nothing is
# overwritten; filtered/ goes once it's empty.
#
#   -n           dry run: say what would be moved
#   --tag <why>  only files filtered for this reason; give it again for more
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
romset_unfilter "$@"
