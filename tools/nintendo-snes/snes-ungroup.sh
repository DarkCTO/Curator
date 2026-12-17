#!/usr/bin/env bash
# snes-ungroup.sh - undoes snes-group.sh.
#
# Usage: snes-ungroup.sh [-n] <folder>...
#
# A game folder (the folder given, or one directly in it) holding only
# versions of the game it's named after has its files moved back up a
# level, and is removed when empty. Other folders are left alone.
#
#   -n   dry run: say what would be moved
set -uo pipefail
export LC_ALL=C
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"
source "$SNES_DIR/lib/romset.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
snes_dat_auto; snes_pc_auto
romset_ungroup "$@"
