#!/usr/bin/env bash
# snes-unfilter.sh - puts filtered games back where they were.
#
# Usage: snes-unfilter.sh [-n] [--tag <why>]... <games folder> [<file>...]
#        snes-unfilter.sh --list <games folder>
#
# Moves the files snes-filter.sh put in <games folder>/filtered/ back to
# their place: all of them, those filtered for one of the given reasons (a
# tag such as Pirate, "older revision", "by hand"), or the given files.
# --list: why the files there were filtered, and how many. Nothing is
# overwritten; filtered/ goes once it's empty.
#
#   -n           dry run: say what would be moved
#   --tag <why>  only files filtered for this reason; give it again for more
set -uo pipefail
export LC_ALL=C
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"
source "$SNES_DIR/lib/romset.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
romset_unfilter "$@"
