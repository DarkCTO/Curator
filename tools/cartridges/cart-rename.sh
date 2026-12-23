#!/usr/bin/env bash
# cart-rename.sh - renames cartridge ROM files to their No-Intro names.
#
# Usage: cart-rename.sh [--system <system>] [-n] <file-or-folder>...
#
# Each ROM whose game data is in the No-Intro list (verified, or with a
# different header) gets No-Intro's file name: "Tetris (World) (Rev 1).gb",
# or "Tetris (World) (Rev 1).zip" / ".7z" for an archive holding that one
# ROM. When several copies of a game would get the same name, a verified
# copy gets it first. Only the file is renamed; the name of the ROM inside an archive
# stays (rewriting the archive would change its checksums), and is
# reported when it differs. Skipped: unknown dumps, archives holding
# several ROMs, and files whose new name is taken. Nothing is ever
# overwritten. Needs the No-Intro list (cart-dat.sh --system <system> update).
#
#   -n   dry run: say what would be renamed
set -uo pipefail
export LC_ALL=C
CART_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$CART_DIR/lib/cart.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
cart_args_system "$@" || exit 1
set -- "${CART_ARGS[@]+"${CART_ARGS[@]}"}"
DRY=0
[ "${1:-}" = -n ] && { DRY=1; shift; }
cart_dat_auto   # the newest No-Intro list first
cart_dat_ready 2>/dev/null || { echo "No No-Intro list installed: run cart-dat.sh --system $CART_SYSTEM update first." >&2; exit 1; }
[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be renamed."

declare -A COUNT=()
renamed=0; same=0; skipped=0; rc=0
rows="$(mktemp)"; trap 'rm -f "$rows"' EXIT
"$CART_DIR/cart-scan.sh" --tsv "$@" > "$rows"
# verified copies first, so they get the No-Intro name when several copies
# of a game would; tabs become \x1f so that empty fields survive read
awk -F'\t' '{ r = ($8 == "verified") ? 1 : ($8 == "header differs") ? 2 : ($8 == "byte order differs") ? 3 : 4; print r "\t" $0 }' "$rows" \
    | sort -t$'\t' -k1,1n -s | cut -f2- | tr '\t' '\037' > "$rows.us" && mv "$rows.us" "$rows"
while IFS=$'\x1f' read -r f _; do [ "$f" = ERROR ] || COUNT[$f]=$(( ${COUNT[$f]:-0} + 1 )); done < "$rows"

while IFS=$'\x1f' read -r f inner size crc dcrc fmt hname status game rname; do
    if [ "$f" = ERROR ]; then echo "! $inner"; rc=1; continue; fi
    if [ -z "$rname" ]; then echo "  skip (not in No-Intro): $f"; skipped=$((skipped + 1)); continue; fi
    if [ "${COUNT[$f]}" -gt 1 ]; then echo "  skip (holds ${COUNT[$f]} ROMs): $f"; skipped=$((skipped + 1)); continue; fi
    dir="$(dirname "$f")"; base="$(basename "$f")"
    if [ -n "$inner" ]; then new="${rname%.*}.${base##*.}"; else new="$rname"; fi
    new="${new//\//-}"
    note=""
    case "$status" in "header differs") note=" (No-Intro lists it without its header)" ;; "byte order differs") note=" (its byte order differs from No-Intro's)" ;; esac
    [ -n "$inner" ] && [ "$(basename "$inner")" != "$rname" ] && note+=" (the ROM inside is still \"$(basename "$inner")\")"
    if [ "$base" = "$new" ]; then same=$((same + 1)); continue; fi
    if [ -e "$dir/$new" ] && [ "$(stat -L -c %i "$dir/$new")" != "$(stat -L -c %i "$f")" ]; then
        echo "  skip (\"$new\" already exists): $f"; skipped=$((skipped + 1)); continue
    fi
    if [ "$DRY" -eq 1 ]; then
        echo "  would rename: $base -> $new$note"
    else
        if mv -n -- "$f" "$dir/$new.curator-tmp" && mv -n -- "$dir/$new.curator-tmp" "$dir/$new"; then
            echo "  renamed: $base -> $new$note"
        else
            echo "  couldn't rename $f" >&2; rc=1; continue
        fi
    fi
    renamed=$((renamed + 1))
done < "$rows"
echo "$renamed $([ "$DRY" -eq 1 ] && echo "to rename" || echo renamed), $same already named right, $skipped skipped."
exit "$rc"
