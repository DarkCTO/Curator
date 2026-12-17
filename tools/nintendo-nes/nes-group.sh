#!/usr/bin/env bash
# nes-group.sh - puts the regional versions of a game into one folder.
#
# Usage: nes-group.sh [-n] [--all] <folder>...
#
# No-Intro links the versions of a game (regions, revisions) in its
# Parent/Clone list: "Takahashi Meijin no Bouken-jima (Japan)" and
# "Adventure Island (USA)" are the same game. Their files go into one folder
# named after the game (its USA name, else World, else Europe):
# <folder>/Adventure Island/. Only games you have two or more files of
# (--all: every known game); only files directly in the folder; nothing is
# overwritten. nes-ungroup.sh undoes it. The Parent/Clone list is fetched
# first (see lib/romset.sh: only this system's DAT, when it changed).
#
#   -n      dry run: say what would be moved
#   --all   also games you have one file of
set -uo pipefail
export LC_ALL=C
NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/nes.sh"
source "$NES_DIR/lib/romset.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
nes_dat_auto; nes_pc_auto
romset_group "$@"
