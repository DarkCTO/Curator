#!/usr/bin/env bash
# nes-ungroup.sh - undoes nes-group.sh.
#
# Usage: nes-ungroup.sh [-n] <folder>...
#
# A game folder (the folder given, or one directly in it) holding only
# versions of the game it's named after has its files moved back up a
# level, and is removed when empty. Other folders are left alone.
#
#   -n   dry run: say what would be moved
set -uo pipefail
export LC_ALL=C
NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/nes.sh"
source "$NES_DIR/lib/romset.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
nes_dat_auto; nes_pc_auto
romset_ungroup "$@"
