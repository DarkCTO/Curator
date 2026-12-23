#!/usr/bin/env bash
# cart-ungroup.sh - undoes cart-group.sh.
#
# Usage: cart-ungroup.sh [--system <system>] [-n] <folder>...
#
# A game folder (the folder given, or one directly in it) holding only
# versions of the game it's named after has its files moved back up a
# level, and is removed when empty. Other folders are left alone.
#
#   -n   dry run: say what would be moved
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
cart_dat_auto; cart_pc_auto
romset_ungroup "$@"
