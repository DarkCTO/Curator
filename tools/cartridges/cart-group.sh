#!/usr/bin/env bash
# cart-group.sh - puts the regional versions of a game into one folder.
#
# Usage: cart-group.sh [--system <system>] [-n] [--all] <folder>...
#
# No-Intro links the versions of a game (regions, revisions) in its
# Parent/Clone list: "Takahashi Meijin no Bouken-jima (Japan)" and
# "Adventure Island (USA)" are the same game. Their files go into one folder
# named after the game (its USA name, else World, else Europe):
# <folder>/Adventure Island/. Only games you have two or more files of
# (--all: every known game); only files directly in the folder; nothing is
# overwritten. cart-ungroup.sh undoes it. The Parent/Clone list is fetched
# first (see lib/romset.sh: only this system's DAT, when it changed).
#
#   -n      dry run: say what would be moved
#   --all   also games you have one file of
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
romset_group "$@"
