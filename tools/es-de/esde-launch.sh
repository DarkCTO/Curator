#!/usr/bin/env bash
# esde-launch.sh - what a Curator game entry in ES-DE runs.
#
# Usage: esde-launch.sh [--prepare] <system> <emulator> <tool> <cache> <file>...
#
# The launchers esde-roms.sh writes (one per game, in merge mode) call this
# with the game's files. It asks the game's Curator tool (<tool> is its
# tui.sh) for one playable file (tui.sh --playable <cache> <file>...: for
# the Switch, the base, update and DLC merged once and cached), then starts
# the emulator on it. --prepare only makes the playable file and prints its
# path, without starting anything (to prepare games ahead of time).
#
# Emulators are found the way ES-DE's own find rules look for them
# (installed program, then the usual AppImage and Flatpak places).
# ESDE_LAUNCH_EMULATOR=<path> overrides the search.
#
# Before a game uses the cache, esde-cache.sh fit makes room for it (the
# cache size limit, or space-saving mode: one merged game at a time), from
# the tool's estimate (tui.sh --playable -n). A merge can take minutes on
# first launch; a desktop notification says so (notify-send, if
# available). Output goes to <cache>/launch.log.
set -uo pipefail

PREPARE=0
[ "${1:-}" = "--prepare" ] && { PREPARE=1; shift; }
[ $# -ge 5 ] || { echo "usage: esde-launch.sh [--prepare] <system> <emulator> <tool> <cache> <file>..." >&2; exit 1; }
SYS="$1"; EMU="$2"; TOOL="$3"; CACHE="$4"; shift 4
FILES=("$@")
mkdir -p "$CACHE"
LOG="$CACHE/launch.log"

notify() {   # notify <title> <text>
    [ "$PREPARE" -eq 1 ] && { echo "$1: $2" >&2; return; }
    command -v notify-send >/dev/null 2>&1 && notify-send -a Curator "$1" "$2" 2>/dev/null
    return 0
}
fail() { echo "$(date '+%F %T') $*" >> "$LOG"; notify "Couldn't start the game" "$*"; echo "$*" >&2; exit 1; }

# find_emulator <name> - the emulator's path, like ES-DE's find rules.
find_emulator() {
    local -a sys=() static=() p f
    shopt -s nullglob          # the AppImage patterns below expand to what exists
    case "$SYS:$1" in
        switch:eden)
            sys=(eden dev.eden_emu.eden)
            static=(~/Applications/Eden*.AppImage ~/AppImages/Eden*.AppImage ~/.local/share/applications/Eden*.AppImage
                    ~/.local/bin/Eden*.AppImage ~/bin/Eden*.AppImage
                    /var/lib/flatpak/exports/bin/dev.eden_emu.eden ~/.local/share/flatpak/exports/bin/dev.eden_emu.eden) ;;
        switch:ryujinx)
            sys=(Ryujinx Ryujinx.Ava ryujinx io.github.ryubing.Ryujinx org.ryujinx.Ryujinx)
            static=(~/Applications/*yujinx*.AppImage ~/AppImages/*yujinx*.AppImage ~/.local/share/applications/*yujinx*.AppImage
                    ~/.local/bin/*yujinx*.AppImage ~/bin/*yujinx*.AppImage
                    /var/lib/flatpak/exports/bin/io.github.ryubing.Ryujinx ~/.local/share/flatpak/exports/bin/io.github.ryubing.Ryujinx
                    /var/lib/flatpak/exports/bin/org.ryujinx.Ryujinx ~/.local/share/flatpak/exports/bin/org.ryujinx.Ryujinx
                    ~/Applications/publish/Ryujinx ~/.local/share/applications/publish/Ryujinx ~/.local/bin/publish/Ryujinx ~/bin/publish/Ryujinx) ;;
        *) return 1 ;;
    esac
    if [ -n "${ESDE_LAUNCH_EMULATOR:-}" ]; then printf '%s' "$ESDE_LAUNCH_EMULATOR"; return 0; fi
    for p in "${sys[@]}"; do command -v "$p" >/dev/null 2>&1 && { command -v "$p"; return 0; }; done
    for f in "${static[@]}"; do [ -x "$f" ] && [ -f "$f" ] && { printf '%s' "$f"; return 0; }; done
    return 1
}

# emulator command lines (as in ES-DE's own es_systems.xml)
emu_args() {
    case "$SYS:$EMU" in
        switch:eden)    EMU_ARGS=(-f -g "$1") ;;
        switch:ryujinx) EMU_ARGS=("$1") ;;
    esac
}

[ -f "$TOOL" ] || fail "The Curator tool for $SYS is missing: $TOOL (run Curator > Frontends > ES-DE > ROM folders again)."
if [ "$PREPARE" -eq 0 ]; then
    emulator="$(find_emulator "$EMU")" || fail "Emulator not found: $EMU. Add its AppImage in Curator > Frontends > ES-DE > Install."
fi

# make room in the cache first (esde-cache.sh fit: the cache limit or
# space-saving mode), using the tool's estimate of what the merge needs
keep=""; need=0
check="$(bash "$TOOL" --playable -n "$CACHE" "${FILES[@]}" 2>/dev/null | tail -n1)"
case "$check" in
    merge$'\t'*) IFS=$'\t' read -r _ need keep <<< "$check" ;;
    ready$'\t'*) p="${check#ready$'\t'}"; case "$p" in "$CACHE"/*) keep="$(dirname "$p")" ;; esac ;;
esac
if [ -n "$keep" ]; then
    bash "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/esde-cache.sh" -c "$(dirname "$CACHE")" fit "$need" --keep "$keep" 2>&1 \
        | sed "s/^/$(date '+%F %T')   cache: /" >> "$LOG"
fi

# make the playable file; say so if it takes a while (a merge)
out="$(mktemp)"; err="$(mktemp)"
bash "$TOOL" --playable "$CACHE" "${FILES[@]}" > "$out" 2> "$err" &
pid=$!
for _ in 1 2 3 4; do sleep 0.5; kill -0 "$pid" 2>/dev/null || break; done
if kill -0 "$pid" 2>/dev/null; then
    notify "Preparing the game" "Merging its base game, update and DLC. This happens on the first launch only and can take a few minutes."
fi
wait "$pid"; rc=$?
{ echo "$(date '+%F %T') ${FILES[0]}"; sed 's/^/  /' "$err"; } >> "$LOG"
playable="$(head -n1 "$out")"
msg="$(tail -n 3 "$err")"
rm -f "$out" "$err"
[ "$rc" -eq 0 ] && [ -f "$playable" ] || fail "Couldn't prepare the game: ${msg:-unknown error}"
case "$playable" in "$CACHE"/*) touch "$(dirname "$playable")/.last-used" ;; esac   # for "played longest ago"

if [ "$PREPARE" -eq 1 ]; then printf '%s\n' "$playable"; exit 0; fi
emu_args "$playable"
echo "$(date '+%F %T')   start: $emulator ${EMU_ARGS[*]}" >> "$LOG"
exec "$emulator" "${EMU_ARGS[@]}"
