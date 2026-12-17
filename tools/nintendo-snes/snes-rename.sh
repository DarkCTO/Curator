#!/usr/bin/env bash
# snes-rename.sh - renames SNES ROM files to their No-Intro names.
#
# Usage: snes-rename.sh [-n] <file-or-folder>...
#
# Each ROM whose game data is in the No-Intro list (verified, or behind a
# copier header) gets No-Intro's file name: "Super Mario World (USA).sfc",
# or "Super Mario World (USA).zip" / ".7z" for an archive holding that one
# ROM. A loose ROM with a copier header keeps its extension (.smc, ...),
# since it isn't No-Intro's .sfc byte for byte. When several copies of a game would get the same name, a verified
# copy gets it first. Only the file is renamed; the name of the ROM inside an archive
# stays (rewriting the archive would change its checksums), and is
# reported when it differs. Skipped: unknown dumps, archives holding
# several ROMs, and files whose new name is taken. Nothing is ever
# overwritten. Needs the No-Intro list (snes-dat.sh update).
#
#   -n   dry run: say what would be renamed
set -uo pipefail
export LC_ALL=C
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"
DRY=0
[ "${1:-}" = -n ] && { DRY=1; shift; }
[ $# -gt 0 ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
snes_dat_auto   # the newest No-Intro list first
snes_dat_ready 2>/dev/null || { echo "No No-Intro list installed: run snes-dat.sh update first." >&2; exit 1; }
[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be renamed."

declare -A COUNT=()
renamed=0; same=0; skipped=0; rc=0
rows="$(mktemp)"; trap 'rm -f "$rows"' EXIT
"$SNES_DIR/snes-scan.sh" --tsv "$@" > "$rows"
# verified copies first, so they get the No-Intro name when several copies
# of a game would; tabs become \x1f so that empty fields survive read
awk -F'\t' '{ r = ($8 == "verified") ? 1 : ($8 == "copier header") ? 2 : 3; print r "\t" $0 }' "$rows" \
    | sort -t$'\t' -k1,1n -s | cut -f2- | tr '\t' '\037' > "$rows.us" && mv "$rows.us" "$rows"
while IFS=$'\x1f' read -r f _; do [ "$f" = ERROR ] || COUNT[$f]=$(( ${COUNT[$f]:-0} + 1 )); done < "$rows"

while IFS=$'\x1f' read -r f inner size crc dcrc layout chip status game rname; do
    if [ "$f" = ERROR ]; then echo "! $inner"; rc=1; continue; fi
    if [ -z "$rname" ]; then echo "  skip (not in No-Intro): $f"; skipped=$((skipped + 1)); continue; fi
    if [ "${COUNT[$f]}" -gt 1 ]; then echo "  skip (holds ${COUNT[$f]} ROMs): $f"; skipped=$((skipped + 1)); continue; fi
    dir="$(dirname "$f")"; base="$(basename "$f")"
    if [ -n "$inner" ] || [ "$status" != verified ]; then new="${rname%.*}.${base##*.}"; else new="$rname"; fi
    new="${new//\//-}"
    note=""
    [ "$status" = "copier header" ] && note=" (it has a copier header)"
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
