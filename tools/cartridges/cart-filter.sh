#!/usr/bin/env bash
# cart-filter.sh - moves games you don't want out of the way, into filtered/.
#
# Usage: cart-filter.sh [--system <system>] [-n] [--tag <tag>]... [--latest] [--one [--prefer <tags>]] <games folder>
#        cart-filter.sh [--system <system>] [-n] --files <games folder> <file>...
#        cart-filter.sh [--system <system>] --list <games folder>
#
# No-Intro names carry tags: "(Pirate)", "(Beta)", "(Proto 2)", "(Rev 1)",
# "(USA, Europe)", "(Virtual Console)"... The files of games with any of the
# given tags go into <games folder>/filtered/, keeping their path, and
# --latest also moves older revisions of a game you have a newer one of
# ("(Rev 1)" when "(Rev 2)" is there, same name and region; "(v1.0)" when
# "(v1.1)" is). The name used is No-Intro's for a known dump, else the file's.
# --files: those files, by hand. --list: the tags in the folder and how many
# files have each. Curator still lists filtered games; front ends leave
# them out. Nothing is overwritten; cart-unfilter.sh puts them back.
#
#   -n           dry run: say what would be moved
#   --tag <tag>  a tag ("Proto" stands for "Proto 1", "Proto 2"...; "Rev"
#                for any revision); give it again for more
#   --latest     keep only the latest revision of each game
#   --one        one game, one ROM (1G1R): keep one version of each game.
#                What is one game: retool's clone list (Tengen's Tetris
#                isn't Nintendo's), else No-Intro's Parent/Clone list, else
#                the names without tags. The one kept, as retool chooses:
#                a release before a Beta/Proto/Demo, Pirate or bad dump;
#                then the tag earliest in --prefer (default "USA, World,
#                Europe, En, Japan"); the clone list's priority; the
#                original before a rerelease (Virtual Console, a
#                collection); licensed before unlicensed; the newest
#                revision; retool's promoted, then demoted editions; the
#                shortest name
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
case " $* " in *" --one "*|*" --list "*) cart_pc_auto ;; esac   # 1G1R: the Parent/Clone list
romset_filter "$@"
