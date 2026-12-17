#!/usr/bin/env bash
# esde-cache.sh - looks after the merged games cache.
#
# Usage: esde-cache.sh [options] status [--tsv]
#        esde-cache.sh [options] clear [<system>/<id>...]
#        esde-cache.sh [options] fit <bytes> [--keep <entry dir>]
#
# Games with an update or DLC are merged on their first start and kept in
# the cache (<cache>/<system>/<title id>/), which can grow large. This keeps
# it in check, following the cache settings of the ES-DE tool (Cache screen;
# es-de.conf: CACHE_LIMIT, CACHE_MODE):
#
#   status  what's in the cache: each merged game, its size and when it was
#           last played, the total, the limit and the mode. --tsv prints
#           ENTRY<TAB><system>/<id><TAB><bytes><TAB><last used><TAB><file>
#           lines and a TOTAL<TAB><bytes><TAB><limit bytes><TAB><mode> line.
#   clear   removes the given merged games, or all of them.
#   fit     makes room before a game uses the cache (esde-launch.sh runs
#           it): <bytes> is the space the coming merge needs (0 when the
#           game is already in the cache), --keep the game's own entry.
#           Space-saving mode: every other merged game is removed (one in
#           the cache at a time). Otherwise, with a size limit: the merged
#           games played longest ago are removed until the cache, plus the
#           coming merge, fits under the limit. Without a limit: nothing.
#
# Merged games are copies; the games they were made from aren't touched.
# A game being merged right now is never removed.
#
# Options:
#   -n            dry run: say what would be removed, remove nothing
#   -c <dir>      the cache folder (default: the ES-DE tool's setting, else
#                 ${XDG_CACHE_HOME:-~/.cache}/curator/es-de)
#   --limit <s>   size limit, e.g. 100G (default: the setting; empty = none)
#   --mode <m>    normal or saving (default: the setting)
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

DRY=0; ROOT=""; TSV=0; KEEP=""
LIMIT="$(esde_conf_get CACHE_LIMIT)"; MODE="$(esde_conf_get CACHE_MODE)"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -c) ROOT="$2"; shift 2 ;;
        --limit) LIMIT="$2"; shift 2 ;;
        --mode) MODE="$2"; shift 2 ;;
        --tsv) TSV=1; shift ;;
        --keep) KEEP="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ "${#ARGS[@]}" -ge 1 ] || { usage >&2; exit 1; }
[ -n "$ROOT" ] || ROOT="$(esde_cache_root)"
ROOT="$(esde_expand "$ROOT")"; ROOT="${ROOT%/}"
LIMIT_B="$(esde_size_bytes "$LIMIT")" || { echo "Not a size: $LIMIT (use e.g. 100G)" >&2; exit 1; }
case "${MODE:-normal}" in normal|"") MODE=normal ;; saving) ;; *) echo "Mode must be normal or saving: $MODE" >&2; exit 1 ;; esac
[ -z "$KEEP" ] || KEEP="$(readlink -f "$KEEP" 2>/dev/null || printf '%s' "$KEEP")"
hsize() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 B"; }

# entries - one line per merged game, least recently used first:
#   <last used epoch> <TAB> <bytes> <TAB> <dir> <TAB> <system>/<id> <TAB> <file>
entries() {
    local d sys id used size f
    [ -d "$ROOT" ] || return 0
    while IFS= read -r -d '' d; do
        id="$(basename "$d")"; sys="$(basename "$(dirname "$d")")"
        f=""; for f in "$d"/*.nsp; do [ -f "$f" ] && break; f=""; done
        if [ -f "$d/.last-used" ]; then used="$(stat -c %Y "$d/.last-used")"
        elif [ -n "$f" ]; then used="$(stat -c %Y "$f")"
        else used="$(stat -c %Y "$d")"; fi
        size="$(du -sb "$d" 2>/dev/null | cut -f1)"
        printf '%s\t%s\t%s\t%s\t%s\n' "$used" "${size:-0}" "$d" "$sys/$id" "$(basename "${f:-(no merged file)}")"
    done < <(find "$ROOT" -mindepth 2 -maxdepth 2 -type d -regextype posix-extended -regex '.*/[0-9a-f]{16}' -print0) \
        | sort -t$'\t' -k1,1n
}

# busy <dir> - a merge is running in it right now.
busy() { [ -f "$1/.lock" ] && ! flock -n "$1/.lock" true 2>/dev/null; }

# remove <dir> <label> <bytes> - removes one merged game (unless busy).
remove() {
    if busy "$1"; then echo "  kept: $2 (being merged right now)"; return 1; fi
    if [ "$DRY" -eq 1 ]; then echo "  would remove: $2 ($(hsize "$3"))"; return 0; fi
    rm -rf -- "$1" && echo "  removed: $2 ($(hsize "$3"))"
}

cmd_status() {
    local used size d key f total=0 n=0
    while IFS=$'\t' read -r used size d key f; do
        total=$((total + size)); n=$((n + 1))
        if [ "$TSV" -eq 1 ]; then printf 'ENTRY\t%s\t%s\t%s\t%s\n' "$key" "$size" "$used" "$f"
        else printf '  %-9s  %s  %s\n                    %s\n' "$(hsize "$size")" "$(date -d "@$used" '+%F %R')" "$key" "$f"; fi
    done < <(entries)
    if [ "$TSV" -eq 1 ]; then printf 'TOTAL\t%s\t%s\t%s\n' "$total" "$LIMIT_B" "$MODE"; return; fi
    echo "Cache: $(esde_tilde "$ROOT")"
    echo "$n merged game(s), $(hsize "$total") in all; limit: $([ "$LIMIT_B" -gt 0 ] && hsize "$LIMIT_B" || echo none); mode: $([ "$MODE" = saving ] && echo "space-saving (one merged game at a time)" || echo normal)"
    [ -d "$ROOT" ] && echo "Free on that disk: $(df -h --output=avail "$ROOT" | tail -n1 | tr -d ' ')"
}

cmd_clear() {
    local used size d key f n=0 freed=0 want=" ${ARGS[*]:1} "
    while IFS=$'\t' read -r used size d key f; do
        [ "${#ARGS[@]}" -gt 1 ] && [[ "$want" != *" $key "* ]] && continue
        remove "$d" "$key $f" "$size" && { n=$((n + 1)); freed=$((freed + size)); }
    done < <(entries)
    [ "$DRY" -eq 1 ] || find "$ROOT" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null
    echo "$n merged game(s) $([ "$DRY" -eq 1 ] && echo "would be removed" || echo removed), $(hsize "$freed") $([ "$DRY" -eq 1 ] && echo "would be freed" || echo freed)."
}

cmd_fit() {
    local need="${ARGS[1]:-}" used size d key f total=0 keep_size=0 n=0 freed=0
    [[ "$need" =~ ^[0-9]+$ ]] || { echo "fit needs the bytes the merge needs (0 if none)" >&2; return 1; }
    local -a list=()
    while IFS=$'\t' read -r used size d key f; do
        if [ -n "$KEEP" ] && [ "$d" = "$KEEP" ]; then keep_size="$size"; continue; fi
        list+=("$size"$'\t'"$d"$'\t'"$key $f"); total=$((total + size))
    done < <(entries)
    # the game's own entry: replaced if a merge is coming, else it stays
    [ "$need" -gt 0 ] && keep_size=0
    if [ "$MODE" = saving ]; then
        for e in "${list[@]+"${list[@]}"}"; do
            IFS=$'\t' read -r size d key <<< "$e"
            remove "$d" "$key" "$size" && { n=$((n + 1)); freed=$((freed + size)); }
        done
        echo "Space-saving mode: $n other merged game(s) $([ "$DRY" -eq 1 ] && echo "would be removed" || echo removed) ($(hsize "$freed"))."
        return 0
    fi
    [ "$LIMIT_B" -gt 0 ] || { echo "No cache limit: nothing removed."; return 0; }
    local after=$((total + keep_size + need))
    for e in "${list[@]+"${list[@]}"}"; do
        [ "$after" -le "$LIMIT_B" ] && break
        IFS=$'\t' read -r size d key <<< "$e"
        if remove "$d" "$key" "$size"; then n=$((n + 1)); freed=$((freed + size)); after=$((after - size)); fi
    done
    echo "Cache limit $(hsize "$LIMIT_B"): $n merged game(s) $([ "$DRY" -eq 1 ] && echo "would be removed" || echo removed) ($(hsize "$freed")); the cache $([ "$DRY" -eq 1 ] && echo "would be" || echo "will be") about $(hsize "$after")."
    if [ "$after" -gt "$LIMIT_B" ]; then
        echo "Note: still over the limit$([ "$need" -gt "$LIMIT_B" ] && echo ": this game's merge alone ($(hsize "$need")) is bigger than the limit")."
    fi
    return 0
}

case "${ARGS[0]}" in
    status) cmd_status ;;
    clear)  cmd_clear ;;
    fit)    cmd_fit ;;
    *) echo "Unknown command: ${ARGS[0]}" >&2; usage >&2; exit 1 ;;
esac
