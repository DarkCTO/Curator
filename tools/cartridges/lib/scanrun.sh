#!/usr/bin/env bash
# lib/scanrun.sh - reads many files quickly: several at once, and only the
# ones that changed since the last scan. Kept identical in every tool that
# uses it (needs lib/progress.sh).
#
# The tool defines scan_file <file>, printing what it found in the file:
# "R<US>field<US>..." lines (one per ROM; <US> is \x1f), or "E<US>message"
# when it couldn't read it. $SCAN_W is the worker's number, for temporary
# file names. Nothing printed means nothing of interest in the file.
#
#   scan_read <out> <file>...   writes "<file><US>R<US>fields..." and
#                               "<file><US>E<US>message" lines to <out>,
#                               in the order of the files
#
# SCAN_CACHE=<file> keeps what each file held, by its path, size, time and
# inode, so an unchanged file isn't read again (files with errors are read
# again every time). SCAN_TAG=<text> names the format: a different one
# throws the cache away (tools pass a checksum of their scripts).
# CURATOR_JOBS=<n> files read at once (default: the number of CPUs);
# CURATOR_SCAN_CACHE=0 reads every file again.

scan_read() {
    local out="$1"; shift
    local -a stamps=() todo=() pids=()
    local -A CST=() CROWS=() NEW=() NST=()
    local f p s rest line rows i j w d total usecache=0 US=$'\x1f' NL=$'\n'
    d="$(mktemp -d)"
    [ -n "${SCAN_CACHE:-}" ] && usecache=1
    # each file's size, time and inode
    if [ $# -gt 0 ]; then
        mapfile -d '' stamps < <(printf '%s\0' "$@" | xargs -0 stat -L --printf '%n\0%s:%.9Y:%i\0' -- 2>/dev/null)
        for ((i = 0; i + 1 < ${#stamps[@]}; i += 2)); do NST[${stamps[i]}]="${stamps[i + 1]}"; done
    fi
    # what the cache has
    if [ "$usecache" -eq 1 ] && [ "${CURATOR_SCAN_CACHE:-1}" != 0 ] && [ -s "$SCAN_CACHE" ]; then
        {
            IFS= read -r line
            if [ "$line" = "#${SCAN_TAG:-}" ]; then
                while IFS="$US" read -r p s rest; do CST[$p]="$s"; CROWS[$p]+="$rest$NL"; done
            fi
        } < "$SCAN_CACHE"
    fi
    for f; do
        s="${NST[$f]:-}"
        [ -n "$s" ] && [ "${CST[$f]:-}" = "$s" ] && continue
        todo+=("$f")
    done
    # the rest, read by workers
    total=${#todo[@]}
    if [ "$total" -gt 0 ]; then
        j="$(curator_jobs)"
        [ $(( (total + 3) / 4 )) -lt "$j" ] && j=$(( (total + 3) / 4 ))
        for i in "${!todo[@]}"; do printf '%s\0' "${todo[i]}" >> "$d/in.$(( i % j ))"; done
        for ((w = 0; w < j; w++)); do
            (
                SCAN_W=$w; c=0
                while IFS= read -r -d '' f <&3; do
                    scan_file "$f" > "$d/r.$w" 2>/dev/null
                    if [ -s "$d/r.$w" ]; then
                        while IFS= read -r line; do printf '%s\x1f%s\n' "$f" "$line"; done < "$d/r.$w"
                    else
                        printf '%s\x1fN\n' "$f"
                    fi
                    c=$((c + 1)); printf '%s\t%s\n' "$c" "${f##*/}" > "$d/n.$w"
                done 3< "$d/in.$w" > "$d/out.$w"
            ) < /dev/null &
            pids+=($!)
        done
        progress_wait "$d" "$total" "reading" "${pids[@]}"
        progress_done
        for ((w = 0; w < j; w++)); do
            while IFS="$US" read -r p rest; do NEW[$p]+="$rest$NL"; done < "$d/out.$w"
        done
    fi
    # everything, in order
    for f; do
        if [ -n "${NEW[$f]+x}" ]; then rows="${NEW[$f]}"; else rows="${CROWS[$f]:-}"; fi
        while [ -n "$rows" ]; do
            line="${rows%%"$NL"*}"; rows="${rows#*"$NL"}"
            case "$line" in R"$US"*|E"$US"*) printf '%s\x1f%s\n' "$f" "$line" ;; esac
        done
    done > "$out"
    # the cache: what's new, and what's kept (unchanged, or not scanned this
    # time and still there); written again only when something changed
    local -A GONE=()
    if [ "$usecache" -eq 1 ]; then
        for p in "${!CST[@]}"; do [ -n "${NST[$p]+x}" ] || [ -e "$p" ] || GONE[$p]=1; done
    fi
    if [ "$usecache" -eq 1 ] && { [ "$total" -gt 0 ] || [ "${#GONE[@]}" -gt 0 ]; }; then
        mkdir -p "$(dirname "$SCAN_CACHE")" 2>/dev/null
        {
            printf '#%s\n' "${SCAN_TAG:-}"
            for p in "${!CST[@]}"; do
                [ -n "${NEW[$p]+x}" ] && continue
                [ -z "${GONE[$p]:-}" ] || continue
                rows="${CROWS[$p]}"
                while [ -n "$rows" ]; do line="${rows%%"$NL"*}"; rows="${rows#*"$NL"}"; printf '%s\x1f%s\x1f%s\n' "$p" "${CST[$p]}" "$line"; done
            done
            for p in "${!NEW[@]}"; do
                rows="${NEW[$p]}"; s="${NST[$p]:-}"
                [ -n "$s" ] || continue
                [[ "$p" == *"$NL"* || "$NL$rows" == *"${NL}E$US"* ]] && continue   # read again next time
                while [ -n "$rows" ]; do line="${rows%%"$NL"*}"; rows="${rows#*"$NL"}"; printf '%s\x1f%s\x1f%s\n' "$p" "$s" "$line"; done
            done
        } > "$SCAN_CACHE.$$" 2>/dev/null && mv -f "$SCAN_CACHE.$$" "$SCAN_CACHE" 2>/dev/null
        rm -f "$SCAN_CACHE.$$" 2>/dev/null
    fi
    rm -rf "$d"
}
