#!/usr/bin/env bash
# exo-scan.sh - lists the eXo games converted into your games folder.
#
# Usage: exo-scan.sh [--curator] <folder>...
#
# A folder is a games folder (its system subfolders are looked in:
# windows3x for eXoWin3x, see packs.tsv) or a system folder itself. Each
# game is its launcher (exo-convert.sh made it); the game's zip in the
# collection and its extras (manuals...) are listed with it.
#
#   --curator  Curator's scan format (README's "Games"):
#              GROUP<TAB>id<TAB>name<TAB>summary, FILE<TAB>id<TAB>path<TAB>summary,
#              ERROR<TAB>message. The id is <system>/<pack>/<eXo's game folder>.
set -uo pipefail
export LC_ALL=C
EXO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PACKS="$EXO_DIR/packs.tsv"
OUT=list
[ "${1:-}" = --curator ] && { OUT=curator; shift; }
[ $# -gt 0 ] || { echo "usage: exo-scan.sh [--curator] <folder>..." >&2; exit 1; }
err() { if [ "$OUT" = curator ]; then printf 'ERROR\t%s\n' "$1"; else echo "! $1"; fi; }
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

declare -A SYSPACK=()
while IFS=$'\t' read -r pack _ sys _; do SYSPACK[$sys]+="$pack "; done < <(grep -v '^#' "$PACKS")

# sys_dirs <folder> - "system<TAB>folder" for the system folders in it
sys_dirs() {
    local root="${1%/}" s d b
    b="$(basename "$root" | tr 'A-Z' 'a-z')"
    [ -n "${SYSPACK[$b]:-}" ] && { printf '%s\t%s\n' "$b" "$root"; return; }
    for s in "${!SYSPACK[@]}"; do
        d="$(find -L "$root" -mindepth 1 -maxdepth 2 -type d -iname "$s" ! -path '*/.*' 2>/dev/null | LC_ALL=C sort | head -n1)"
        [ -n "$d" ] && printf '%s\t%s\n' "$s" "$d"
    done
}

n=0
for in in "$@"; do
    [ -d "$in" ] || { err "Not found: $in"; continue; }
    while IFS=$'\t' read -r sys d; do
        for f in "$d"/*.sh; do
            [ -f "$f" ] || continue
            IFS=$'\t' read -r tag pack gdir < <(head -n 3 "$f" | sed -n 's/^# curator-launcher: //p' | head -n1)
            [ "${tag:-}" = exo ] || continue
            name="$(basename "$f" .sh)"; id="$sys/$pack/$gdir"
            S="$d/$pack"; cfg="$(sed -n 's/^configs=//p' "$S/.curator-exo" 2>/dev/null)"
            gd="$S/eXo/$pack/$cfg/$gdir"
            if [ ! -f "$gd/dosbox.conf" ]; then err "$name: its configuration is missing (convert the collection again)"; continue; fi
            zip="$S/eXo/$pack/$name.zip"
            sum="$pack, played with rust-dos"
            [ -d "$gd/Extras" ] && sum+=", extras"
            [ -e "$zip" ] || sum+=", game zip missing"
            n=$((n + 1))
            if [ "$OUT" = curator ]; then
                printf 'GROUP\t%s\t%s\t%s\n' "$id" "$name" "$sum"
                printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "launcher (rust-dos)"
                [ -e "$zip" ] && printf 'FILE\t%s\t%s\t%s\n' "$id" "$(readlink -f "$zip")" "game zip in the collection, $(human "$(stat -L -c %s "$zip")")"
                [ -d "$gd/Extras" ] && while IFS= read -r -d '' x; do
                    printf 'FILE\t%s\t%s\t%s\n' "$id" "$x" "extra"
                done < <(find "$gd/Extras" -maxdepth 1 -type f -print0 2>/dev/null | sort -z)
            else
                printf '%s  [%s]\n    %s\n' "$name" "$sum" "$f"
            fi
        done
    done < <(sys_dirs "$in")
done
[ "$OUT" = curator ] || echo "$n game(s)."
exit 0
