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

# curator_jobs - how many workers to run at once: CURATOR_JOBS, else the
# number of CPUs
curator_jobs() {
    local j="${CURATOR_JOBS:-}"
    [[ "$j" =~ ^[1-9][0-9]*$ ]] || j="$(nproc 2>/dev/null || echo 1)"
    echo "$j"
}

# progress_wait <dir> <total> <what> <pid>... - reports the progress of
# workers, each writing "count<TAB>item" to <dir>/n.<worker>, until they've
# all finished
progress_wait() {
    local d="$1" total="$2" what="$3" p f k item last s running; shift 3
    while :; do
        running=0
        for p; do kill -0 "$p" 2>/dev/null && { running=1; break; }; done
        s=0; last=""
        for f in "$d"/n.*; do
            [ -f "$f" ] || continue
            k=""; item=""; IFS=$'\t' read -r k item < "$f" 2>/dev/null
            [[ "$k" =~ ^[0-9]+$ ]] || k=0
            s=$(( s + k )); [ -n "$item" ] && last="$item"
        done
        progress "$s" "$total" "$what" "$last"
        [ "$running" -eq 1 ] || break
        sleep 0.25
    done
    wait "$@" 2>/dev/null
    return 0
}
