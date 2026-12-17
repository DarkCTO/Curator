#!/usr/bin/env bash
# switch-group.sh - organize Nintendo Switch game files into one folder per
# game: every file in <dir> moves into "<dir>/<Game name> [<base title
# ID>]/", with the game's base, updates and DLC together. The reverse of
# switch-ungroup.sh.
#
# Usage: switch-group.sh [-n] [-k prod.keys] [--pure-bash] [<dir-or-file> ...]
#   -n   dry run: show what would move, move nothing
#
# Only files directly inside <dir> are moved (files already in a subfolder
# stay where they are); a file given by name moves into a game folder next
# to it, unless it's already in its game's folder. Games are recognized by their content (the same
# scan as switch-scan.sh), not by file names. The folder name comes from
# the game's own name (its base game's, else its update's), falling back
# to the file name when the folder holds only DLC; characters that aren't
# allowed in file names on common file systems are replaced. When a folder
# for that title ID already exists (any name ending in "[<title ID>]"), it
# is reused. Nothing is ever overwritten: a file whose name is taken in its
# folder stays put, as does a file holding several games (a multi-game
# cartridge) or one that can't be read. Files are moved, never copied, so
# grouping is instant on the same drive.
#
# --pure-bash (alias --pure) scans with the bash implementation instead of
# bin/smtool. With no <dir>, uses the directory this script lives in.
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS="$HOME/.switch/prod.keys"
DRY=0
SCAN_ARGS=()
DIRS=()

usage() { sed -n '/^# Usage:/,/^#   -n/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        -n) DRY=1; shift ;;
        -k) KEYS="$2"; shift 2 ;;
        --pure|--pure-bash) SCAN_ARGS+=(--pure-bash); shift ;;
        -*) usage ;;
        *) DIRS+=("$1"); shift ;;
    esac
done
[ "${#DIRS[@]}" -gt 0 ] || DIRS=("$SCRIPT_DIR")

# safe_name <text> - usable as a folder name on Linux, Windows and macOS.
safe_name() {
    local n="$1"
    n="${n//:/ -}"
    n="$(printf '%s' "$n" | tr -d '\000-\037' | tr '/\\*?"<>|' '--______')"
    n="$(printf '%s' "$n" | sed 's/  */ /g; s/^[ .]*//; s/[ .]*$//')"
    printf '%s' "$n"
}

# group_in <dir> <scan target>... - groups the files the scan finds into
# game folders inside <dir>.
group_in() {
    local dir="$1" tsv kind f base tid type ver name dver pri n b target d
    shift
    tsv="$("$SCRIPT_DIR/switch-scan.sh" --tsv --shallow -k "$KEYS" "${SCAN_ARGS[@]+"${SCAN_ARGS[@]}"}" "$@")" || { echo "Scan failed for $dir" >&2; rc=1; return; }
    local -A NAME=() PRI=() BASES=() BAD=()
    local -a order=()
    while IFS=$'\t' read -r kind f base tid type ver name dver; do
        case "$kind" in
            FILE) order+=("$f") ;;
            ERROR) BAD[$f]="$base" ;;
            TITLE)
                case " ${BASES[$f]:-} " in *" $base "*) ;; *) BASES[$f]="${BASES[$f]:+${BASES[$f]} }$base" ;; esac
                pri=0
                if [ -n "$name" ]; then [ "$type" = Application ] && pri=3 || pri=2; fi
                if [ "$pri" -gt "${PRI[$base]:-0}" ]; then NAME[$base]="$name"; PRI[$base]="$pri"; fi
                if [ -z "${NAME[$base]:-}" ]; then
                    n="${f##*/}"; n="${n%.*}"; n="${n%%[*}"; n="${n%%(*}"
                    NAME[$base]="$n"; PRI[$base]=0
                fi ;;
        esac
    done <<< "$tsv"

    for f in "${order[@]+"${order[@]}"}"; do
        b="${BASES[$f]:-}"
        if [ -n "${BAD[$f]:-}" ] && [ -z "$b" ]; then
            echo "  skip  ${f##*/}: ${BAD[$f]}"; skipped=$((skipped + 1)); continue
        fi
        if [ -z "$b" ]; then echo "  skip  ${f##*/}: no titles found"; skipped=$((skipped + 1)); continue; fi
        if [[ "$b" == *" "* ]]; then echo "  skip  ${f##*/}: holds several games ($b)"; skipped=$((skipped + 1)); continue; fi
        if [[ "${dir,,}" == *"[$b]" ]]; then echo "  skip  ${f##*/}: already in its game folder"; skipped=$((skipped + 1)); continue; fi
        # reuse an existing folder for this title ID
        target=""
        while IFS= read -r -d '' d; do target="$d"; break; done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -iname "*\[$b\]" -print0)
        if [ -z "$target" ]; then
            n="$(safe_name "${NAME[$b]}")"
            target="$dir/${n:+$n }[${b^^}]"
        fi
        if [ -e "$target/${f##*/}" ]; then
            echo "  skip  ${f##*/}: already exists in ${target##*/}/"; skipped=$((skipped + 1)); continue
        fi
        echo "  move  ${f##*/}  ->  ${target##*/}/"
        if [ "$DRY" -eq 0 ]; then
            mkdir -p "$target" && mv -n -- "$f" "$target/" || { echo "  could not move ${f##*/}" >&2; rc=1; continue; }
        fi
        moved=$((moved + 1))
    done
}

moved=0; skipped=0; rc=0
declare -A FILE_DIRS=()
for input in "${DIRS[@]}"; do
    if [ -d "$input" ]; then
        group_in "$(cd "$input" && pwd)" "$input"
    elif [ -f "$input" ]; then
        d="$(cd "$(dirname "$input")" && pwd)"
        FILE_DIRS[$d]+="$d/${input##*/}"$'\n'
    else
        echo "Not found: $input" >&2; rc=1
    fi
done
for d in "${!FILE_DIRS[@]}"; do
    mapfile -t list < <(printf '%s' "${FILE_DIRS[$d]}")
    group_in "$d" "${list[@]}"
done
if [ "$DRY" -eq 1 ]; then echo "Dry run: $moved file(s) would move, $skipped left in place."
else echo "$moved file(s) moved, $skipped left in place."; fi
exit "$rc"
