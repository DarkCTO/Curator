#!/usr/bin/env bash
# other-scan.sh - finds games of every system ES-DE knows, by folder name
# and file extension, for systems no dedicated Curator tool handles yet.
#
# Usage: other-scan.sh [--systems] [--skip <system,...>] [--only <system>]
#                      <folder>...
#
# A system folder is a folder named after an ES-DE system (systems.tsv,
# from ES-DE's es_systems.xml: "nes", "snes", "psx", ...; any case): the
# folder given, or one up to two levels inside it (e.g. ROMS/nes or
# ROMS/Nintendo/nes). Its games are the files inside (subfolders included,
# hidden ones skipped) with one of the extensions ES-DE accepts for that
# system. Files that a .cue, .gdi or .m3u next to them points to (a disc's
# tracks, a multi-disc game's discs) belong to that file instead of being
# games of their own. Files are only read by name and size.
#
# Output (Curator's scan format, see the README's "Games"):
#   GROUP<TAB><system>/<path in the system folder><TAB><name><TAB><summary>
#   FILE<TAB><id><TAB><path><TAB><summary>
# With --systems, one line per system folder found instead:
#   <system><TAB><folder><TAB><games><TAB><full name>
# (folders without games aren't listed)
#
#   --skip <list>   systems to leave out (handled by other tools), comma-
#                   separated
#   --only <sys>    only this system
set -uo pipefail
export LC_ALL=C

OTHER_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
SYSTEMS_TSV="${OTHER_SYSTEMS_TSV:-$OTHER_DIR/systems.tsv}"
LIST=0; ONLY=""
declare -A SKIP=() FULL=() EXTS=()
INPUTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --systems) LIST=1; shift ;;
        --skip) for s in ${2//,/ }; do SKIP[$s]=1; done; shift 2 ;;
        --only) ONLY="$2"; shift 2 ;;
        -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 1 ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || { echo "usage: other-scan.sh [--systems] [--skip <list>] <folder>..." >&2; exit 1; }
[ -r "$SYSTEMS_TSV" ] || { echo "System list not found: $SYSTEMS_TSV" >&2; exit 1; }
while IFS=$'\t' read -r name full ext; do
    [ -n "$name" ] || continue
    FULL[$name]="$full"; EXTS[$name]=" $ext "
done < "$SYSTEMS_TSV"

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

# system folders: "<system>\t<folder>" lines, each folder once
find_system_dirs() {
    local in d b sys
    declare -A seen=()
    for in in "${INPUTS[@]}"; do
        [ -d "$in" ] || { echo "Not a folder: $in" >&2; continue; }
        while IFS= read -r -d '' d; do
            b="$(basename "$d")"; sys="${b,,}"
            [ -n "${FULL[$sys]:-}" ] || continue
            [ -z "${SKIP[$sys]:-}" ] || continue
            [ -z "$ONLY" ] || [ "$sys" = "$ONLY" ] || continue
            d="$(cd "$d" && pwd -P)"
            [ -z "${seen[$d]:-}" ] || continue
            seen[$d]=1
            printf '%s\t%s\n' "$sys" "$d"
        done < <(find -L "$in" -maxdepth 2 -type d ! -name '.*' -print0 2>/dev/null)
    done
}

# games <system> <folder> - "path\tsize" for each game file, sorted
games() {
    local sys="$1" dir="$2" f ext line ref rdir
    declare -A PART=()
    local -a files=()
    while IFS= read -r -d '' f; do
        ext="${f##*.}"; [ "$ext" != "$f" ] || continue
        case "${EXTS[$sys]}" in *" .${ext,,} "*) files+=("$f") ;; esac
    done < <(find -L "$dir" -mindepth 1 \( -name '.*' -prune \) -o -type f -print0 2>/dev/null)
    # the files a .cue / .gdi / .m3u points to are part of it
    for f in "${files[@]+"${files[@]}"}"; do
        rdir="$(dirname "$f")"
        case "${f,,}" in
            *.cue) while IFS= read -r ref; do [ -n "$ref" ] && PART["$rdir/$ref"]=1; done \
                       < <(sed -nE 's/\r$//; s/^[[:space:]]*FILE[[:space:]]+"([^"]+)".*/\1/p; s/^[[:space:]]*FILE[[:space:]]+([^" ]+)[[:space:]].*/\1/p' "$f" 2>/dev/null) ;;
            *.gdi) while IFS= read -r ref; do [ -n "$ref" ] && PART["$rdir/$ref"]=1; done \
                       < <(awk 'NR > 1 { if (match($0, /"[^"]+"/)) print substr($0, RSTART + 1, RLENGTH - 2); else if (NF >= 5) print $5 }' "$f" 2>/dev/null | tr -d '\r') ;;
            *.m3u) while IFS= read -r ref; do
                       ref="${ref%$'\r'}"; [ -n "$ref" ] && [[ "$ref" != \#* ]] || continue
                       case "$ref" in /*) PART["$ref"]=1 ;; *) PART["$rdir/$ref"]=1 ;; esac
                   done < "$f" ;;
        esac
    done
    for f in "${files[@]+"${files[@]}"}"; do
        [ -z "${PART[$f]:-}" ] || continue
        printf '%s\t%s\n' "$f" "$(stat -L -c %s "$f")"
    done | sort
}

while IFS=$'\t' read -r sys dir; do
    if [ "$LIST" -eq 1 ]; then
        n="$(games "$sys" "$dir" | grep -c .)"
        [ "$n" -gt 0 ] && printf '%s\t%s\t%s\t%s\n' "$sys" "$dir" "$n" "${FULL[$sys]}"
        continue
    fi
    while IFS=$'\t' read -r f size; do
        [ -n "$f" ] || continue
        rel="${f#"$dir"/}"; base="$(basename "$f")"; ext="${base##*.}"; name="${base%.*}"
        id="$sys/$rel"
        printf 'GROUP\t%s\t%s\t%s\n' "$id" "$name" "${FULL[$sys]}, ${ext,,}, $(human "$size")"
        printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "${FULL[$sys]} game (.${ext,,}, $(human "$size"))"
    done < <(games "$sys" "$dir")
done < <(find_system_dirs)
exit 0
