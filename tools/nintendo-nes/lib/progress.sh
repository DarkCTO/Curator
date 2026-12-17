#!/usr/bin/env bash
# lib/progress.sh - progress for long jobs ("reading 120/1000 files").
# Kept identical in every tool that uses it.
#
#   progress <n> <total> <what> [<item>]   report it
#   progress_done                          clear it
#
# With CURATOR_PROGRESS=<file> (the menus set it), the latest progress is
# written there as "n<TAB>total<TAB>what<TAB>item" for the menu to show (a
# gauge, or a status line). Otherwise, on a terminal, it's one line on
# stderr that updates in place (when stdout goes elsewhere, so the two
# never mix). Otherwise (a log, a pipe) nothing is shown.
progress() {
    if [ -n "${CURATOR_PROGRESS:-}" ]; then
        printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" > "$CURATOR_PROGRESS.part" 2>/dev/null \
            && mv -f "$CURATOR_PROGRESS.part" "$CURATOR_PROGRESS" 2>/dev/null
    elif [ -t 2 ] && ! [ -t 1 ]; then
        local item="${4:-}"; [ "${#item}" -gt 50 ] && item="${item:0:47}..."
        printf '\r\033[K  %s %s/%s%s' "$3" "$1" "$2" "${item:+: $item}" >&2
    fi
    return 0
}
progress_done() {
    if [ -n "${CURATOR_PROGRESS:-}" ]; then rm -f "$CURATOR_PROGRESS" 2>/dev/null
    elif [ -t 2 ] && ! [ -t 1 ]; then printf '\r\033[K' >&2; fi
    return 0
}
