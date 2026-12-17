#!/usr/bin/env bash
# switch-ungroup.sh - flatten game folders made by switch-group.sh: every
# game file in "<dir>/<name> [<title ID>]/" moves back into <dir>, and the
# folder is removed once empty. The reverse of switch-group.sh.
#
# Usage: switch-ungroup.sh [-n] [<dir> ...]
#   -n   dry run: show what would move, move nothing
#   <dir> is a folder holding game folders, or a game folder itself (its
#   files then move up into its parent).
#
# Only folders directly inside <dir> whose name ends in a 16-digit title ID
# in brackets are touched, and only their .nsp/.nsz/.xci/.xcz files move;
# anything else in such a folder (and the folder with it) stays. Nothing is
# ever overwritten: a file whose name is already taken in <dir> stays in
# its folder. Doesn't read the files, so it needs no keys. With no <dir>,
# uses the directory this script lives in.
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY=0
DIRS=()

usage() { sed -n '/^# Usage:/,/^#   -n/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        -n) DRY=1; shift ;;
        -*) usage ;;
        *) DIRS+=("$1"); shift ;;
    esac
done
[ "${#DIRS[@]}" -gt 0 ] || DIRS=("$SCRIPT_DIR")

# flatten <game folder> <into> - moves the folder's game files into <into>.
flatten() {
    local sub="$1" dir="$2" f
    while IFS= read -r -d '' f; do
        if [ -e "$dir/${f##*/}" ]; then
            echo "  skip  ${sub##*/}/${f##*/}: already exists in $(basename "$dir")/"; skipped=$((skipped + 1)); continue
        fi
        echo "  move  ${sub##*/}/${f##*/}  ->  ./"
        if [ "$DRY" -eq 0 ]; then
            mv -n -- "$f" "$dir/" || { echo "  could not move ${f##*/}" >&2; rc=1; continue; }
        fi
        moved=$((moved + 1))
    done < <(find "$sub" -mindepth 1 -maxdepth 1 -type f \
        \( -iname '*.nsp' -o -iname '*.nsz' -o -iname '*.xci' -o -iname '*.xcz' \) -print0 | sort -z)
    if [ "$DRY" -eq 0 ]; then
        if rmdir -- "$sub" 2>/dev/null; then removed=$((removed + 1))
        else echo "  kept  ${sub##*/}/ (it still holds other files)"; fi
    fi
}

is_game_folder() { [[ "${1##*/}" =~ \[[0-9A-Fa-f]{16}\]$ ]]; }

moved=0; skipped=0; removed=0; rc=0
for dir in "${DIRS[@]}"; do
    [ -d "$dir" ] || { echo "Not a folder: $dir" >&2; rc=1; continue; }
    dir="$(cd "$dir" && pwd)"
    if is_game_folder "$dir"; then
        flatten "$dir" "$(dirname "$dir")"
        continue
    fi
    while IFS= read -r -d '' sub; do
        is_game_folder "$sub" && flatten "$sub" "$dir"
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
done
if [ "$DRY" -eq 1 ]; then echo "Dry run: $moved file(s) would move."
else echo "$moved file(s) moved, $removed folder(s) removed, $skipped left in place."; fi
exit "$rc"
