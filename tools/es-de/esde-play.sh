#!/usr/bin/env bash
# esde-play.sh - plays a game the way ES-DE would start it, without ES-DE
# running: Curator's Games screen uses it for "Play".
#
# Usage: esde-play.sh [options] <system> <file>...
#        esde-play.sh [options] --list <system>
#
# The emulator command comes from ES-DE's own es_systems.xml (the installed
# ES-DE's, so it matches the version you run; your custom_systems/ entry
# wins, like in ES-DE): the emulator you picked for the system in ES-DE
# (Other settings > Alternative emulators), else ES-DE's default for it.
# When that emulator isn't installed, the first of the system's other
# commands whose emulator (and RetroArch core) is there is used, and that
# is said. Emulators and cores are found with ES-DE's find rules, and
# ES-DE's variables (%ROM%, %CORE_RETROARCH%, %STARTDIR%, %BASENAME%,
# %INJECT%, ...) are filled in the same way. Commands that need Wine or
# Proton (%PRECOMMAND_...%) aren't run.
#
# Of several files, the one ES-DE would list for the game is played: a
# .m3u (multi-disc), else a .cue/.gdi/.ccd/.chd, else the first one with an
# extension the system accepts. With --tool <tui.sh>, a game tool that
# makes playable files (tui.sh --playable: the Switch's base game, update
# and DLC merged once and cached) is asked for one first, through
# esde-launch.sh --prepare, like the ES-DE entries do. A game that is a
# Curator launcher (a script saying "# curator-launcher:", which starts
# the game itself: an eXo game in rust-dos) is run as it is.
#
#   --list          the system's commands: "<n><TAB><label><TAB>ready|missing
#                   <TAB><note>" (the one used marked with * in <note>)
#   --emulator <l>  use this command (its label, as --list shows, or its
#                   number) instead
#   --tool <f>      the game's Curator tool (its tui.sh)
#   -n              dry run: print the command, start nothing
#   -H <dir>        ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   -d <dir>        app folder, where ES-DE's AppImage is (default ~/Applications)
#
# The emulator runs in the foreground; its output goes to
# tools/es-de/logs/play-<date>.log. ESDE_RESOURCES_DIR=<dir> reads
# es_systems.xml and es_find_rules.xml from there instead.
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

HOME_DIR="$(esde_home)"; APP_DIR="$HOME/Applications"; DRY=0; LIST=0; WANT=""; TOOL=""
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -n) DRY=1; shift ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        -d) APP_DIR="$2"; shift 2 ;;
        --list) LIST=1; shift ;;
        --emulator) WANT="$2"; shift 2 ;;
        --tool) TOOL="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
set -- "${ARGS[@]}"
[ $# -ge 1 ] || { usage >&2; exit 1; }
SYS="$1"; shift
[ "$LIST" -eq 1 ] || [ $# -ge 1 ] || { echo "No game file given." >&2; exit 1; }
# a game that is a Curator launcher (it starts itself: an eXo game in
# rust-dos, say) is run as it is
if [ "$LIST" -eq 0 ] && [ -f "$1" ] && head -n 5 "$1" 2>/dev/null | grep -q '^# curator-launcher:'; then
    [ "$DRY" -eq 1 ] && { echo "Would run: bash $1"; exit 0; }
    exec bash "$1"
fi
HOME_DIR="$(esde_expand "$HOME_DIR")"; APP_DIR="$(esde_expand "$APP_DIR")"
TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
esde_resources || exit 1

mapfile -t CMDS < <(esde_system_commands "$SYS")
[ "${#CMDS[@]}" -gt 0 ] || { echo "ES-DE has no system called \"$SYS\"." >&2; exit 1; }

# picked_label - the emulator chosen for the system in ES-DE (its gamelist)
picked_label() {
    local g="$HOME_DIR/gamelists/$SYS/gamelist.xml"
    [ -f "$g" ] || return 0
    awk '/<alternativeEmulator>/ { a = 1 } a && match($0, /<label>[^<]*<\/label>/) { print substr($0, RSTART + 7, RLENGTH - 15); exit } /<\/alternativeEmulator>/ { a = 0 }' "$g" \
        | { IFS= read -r l || true; l="$(xml_unescape "$l")"; printf '%s' "${l/, game merged by Curator/}"; }
}

# check <command> - why it can't run (prints nothing when it can); sets
# EMUS (NAME -> path) and CORE_DIR
declare -A EMUS
CORE_DIR=""
check() {
    local c="$1" e p core
    case "$c" in PLACEHOLDER*|"") echo "no emulator set for it"; return ;; esac
    [[ "$c" == *%PRECOMMAND_* || "$c" == *%ROMRAWWIN%* ]] && { echo "needs Wine or Proton"; return; }
    while [[ "$c" =~ %EMULATOR_([A-Za-z0-9_!.-]+)% ]]; do
        e="${BASH_REMATCH[1]}"; c="${c/"%EMULATOR_$e%"/}"
        if p="$(find_emulator "$e" | head -n1)" && [ -n "$p" ]; then EMUS[$e]="$p"
        elif [ "$e" = OS-SHELL ]; then EMUS[$e]="$(command -v bash)"
        else echo "$e isn't installed"; return; fi
    done
    if [[ "$1" =~ %CORE_RETROARCH%/([^\ \"]+) ]]; then
        core="${BASH_REMATCH[1]}"
        p="$(find_core "$core")" || { echo "the RetroArch core $core isn't installed"; return; }
        CORE_DIR="$(dirname "$p")"
    fi
}

# choose - sets PICK (index into CMDS) and NOTE
PICK=-1; NOTE=""
choose() {
    local i label cmd why want="$WANT" picked
    picked="$(picked_label)"
    if [ -n "$want" ]; then
        [[ "$want" =~ ^[0-9]+$ ]] && [ "$want" -ge 1 ] && [ "$want" -le "${#CMDS[@]}" ] && want="${CMDS[want-1]%%$'\t'*}"
    else
        want="$picked"
    fi
    if [ -n "$want" ]; then
        for i in "${!CMDS[@]}"; do
            label="${CMDS[i]%%$'\t'*}"; cmd="${CMDS[i]#*$'\t'}"
            [ "$label" = "$want" ] || continue
            why="$(check "$cmd")"
            if [ -z "$why" ]; then PICK=$i; return 0; fi
            [ -n "$WANT" ] && { echo "Can't use $label: $why." >&2; return 1; }
            NOTE="$label (picked in ES-DE): $why; "
            break
        done
        [ -n "$WANT" ] && [ "$PICK" -lt 0 ] && { echo "$SYS has no emulator command \"$WANT\" (esde-play.sh --list $SYS)." >&2; return 1; }
    fi
    for i in "${!CMDS[@]}"; do
        label="${CMDS[i]%%$'\t'*}"; cmd="${CMDS[i]#*$'\t'}"
        why="$(check "$cmd")"
        if [ -z "$why" ]; then
            [ "$i" -gt 0 ] && [ -z "$NOTE" ] && NOTE="${CMDS[0]%%$'\t'*} (ES-DE's default): $(check "${CMDS[0]#*$'\t'}"); "
            PICK=$i; return 0
        fi
    done
    echo "No emulator for $SYS is installed: $(check "${CMDS[0]#*$'\t'}") (ES-DE's default: ${CMDS[0]%%$'\t'*}). Set one up in Curator > Frontends > ES-DE > Emulators." >&2
    return 1
}

if [ "$LIST" -eq 1 ]; then
    choose 2>/dev/null
    for i in "${!CMDS[@]}"; do
        label="${CMDS[i]%%$'\t'*}"; why="$(check "${CMDS[i]#*$'\t'}")"
        mark=""; [ "$i" -eq "$PICK" ] && mark="*"
        printf '%s\t%s\t%s\t%s\n' "$((i + 1))" "${label:-command $((i + 1))}" "$([ -z "$why" ] && echo ready || echo missing)" "$mark${why}$([ "$i" -eq 0 ] && echo "${why:+; }ES-DE's default")"
    done
    exit 0
fi

# ---------------------------------------------------------------- the file

FILES=("$@")
for f in "${FILES[@]}"; do [ -f "$f" ] || { echo "Not found: $f" >&2; exit 1; }; done
ROM=""
if [ -n "$TOOL" ] && [ -f "$TOOL" ] && grep -q -- '--playable)' "$TOOL"; then
    if [ "$DRY" -eq 1 ]; then
        ROM="$(bash "$TOOL" --playable -n "$(esde_cache_root)/$SYS" "${FILES[@]}" 2>/dev/null | tail -n1)"
        case "$ROM" in ready$'\t'*) ROM="${ROM#ready$'\t'}" ;; *) ROM="(the merged game, made in $(esde_cache_root)/$SYS)" ;; esac
    else
        echo "Getting the game ready (the first time, its base game, update and DLC are merged: this can take a few minutes)..."
        ROM="$(bash "$ESDE_TOOL_DIR/esde-launch.sh" --prepare "$SYS" - "$TOOL" "$(esde_cache_root)/$SYS" "${FILES[@]}")" || exit 1
    fi
else
    EXTS=" $(system_info "$SYS" | sed -n 's/^EXT\t//p' | tr 'A-Z' 'a-z') "
    for pref in m3u cue gdi ccd chd; do
        for f in "${FILES[@]}"; do [ "${f##*.}" = "$pref" ] || [ "$(tr 'A-Z' 'a-z' <<< "${f##*.}")" = "$pref" ] && { ROM="$f"; break 2; }; done
    done
    if [ -z "$ROM" ]; then
        for f in "${FILES[@]}"; do [[ "$EXTS" == *" .$(tr 'A-Z' 'a-z' <<< "${f##*.}") "* ]] && { ROM="$f"; break; }; done
    fi
    [ -n "$ROM" ] || ROM="${FILES[0]}"
fi

# ---------------------------------------------------------------- the command

choose || exit 1
LABEL="${CMDS[PICK]%%$'\t'*}"; CMD="${CMDS[PICK]#*$'\t'}"
check "$CMD" > /dev/null
CMD="$(xml_unescape "$CMD")"

GAMEDIR="$(dirname "$ROM")"; FNAME="$(basename "$ROM")"; BASE="${FNAME%.*}"
ROMPATH="$(esde_rom_dir "$HOME_DIR/settings/es_settings.xml")"
FIRST_EMU=""
# words: split on spaces outside double quotes (quotes removed), as ES-DE does
WORDS=(); w=""; q=0; inword=0
for (( i = 0; i < ${#CMD}; i++ )); do
    ch="${CMD:i:1}"
    if [ "$ch" = '"' ]; then q=$((1 - q)); inword=1
    elif [ "$ch" = ' ' ] && [ "$q" -eq 0 ]; then [ "$inword" -eq 1 ] && WORDS+=("$w"); w=""; inword=0
    else w+="$ch"; inword=1; fi
done
[ "$inword" -eq 1 ] && WORDS+=("$w")

fill() {   # fill <word> - ES-DE's variables filled in
    local v="$1" e
    while [[ "$v" =~ %EMULATOR_([A-Za-z0-9_!.-]+)% ]]; do
        e="${BASH_REMATCH[1]}"; v="${v/"%EMULATOR_$e%"/${EMUS[$e]}}"
        [ -n "$FIRST_EMU" ] || FIRST_EMU="${EMUS[$e]}"
    done
    v="${v//%CORE_RETROARCH%/$CORE_DIR}"
    v="${v//%ROMRAW%/$ROM}"; v="${v//%ROM%/$ROM}"
    v="${v//%ROMPATH%/$ROMPATH}"
    v="${v//%BASENAME%/$BASE}"; v="${v//%FILENAME%/$FNAME}"
    v="${v//%GAMEDIRRAW%/$GAMEDIR}"; v="${v//%GAMEDIR%/$GAMEDIR}"; v="${v//%GAMEENTRYDIR%/$GAMEDIR}"
    v="${v//%EMUDIR%/$(dirname "${FIRST_EMU:-/}")}"
    v="${v//\\;/;}"
    [[ "$v" == "~/"* ]] && v="$HOME/${v#\~/}"
    printf '%s' "$v"
}

ARGV=(); START=""
for w in "${WORDS[@]}"; do
    case "$w" in
        %ENABLESHORTCUTS%|%RUNINBACKGROUND%|%HIDEWINDOW%|%ESCAPESPECIALS%) continue ;;
        %STARTDIR%=*) START="${w#%STARTDIR%=}"; continue ;;
        %INJECT%=*)
            inj="$(fill "${w#%INJECT%=}")"; [[ "$inj" == /* ]] || inj="$GAMEDIR/$inj"
            if [ -f "$inj" ] && [ "$(stat -c %s "$inj")" -le 4096 ]; then
                read -r -a more <<< "$(tr '\n' ' ' < "$inj")"; ARGV+=("${more[@]}")
            fi
            continue ;;
    esac
    ARGV+=("$(fill "$w")")
done
[ -n "$START" ] && START="$(fill "$START")"
[ "${#ARGV[@]}" -gt 0 ] || { echo "ES-DE's command for $SYS is empty." >&2; exit 1; }

[ -n "$NOTE" ] && echo "Note: ${NOTE%; }, so $LABEL is used."
if [ "$DRY" -eq 1 ]; then
    echo "Would play: $ROM"
    echo "With: $LABEL"
    [ -n "$START" ] && echo "In: $START"
    printf 'Command:'; printf ' %q' "${ARGV[@]}"; echo
    exit 0
fi
PLAY_LOGS="${ESDE_PLAY_LOG_DIR:-$ESDE_TOOL_DIR/logs}"; mkdir -p "$PLAY_LOGS"
LOG="$PLAY_LOGS/play-$(date +%Y%m%d-%H%M%S).log"
{ echo "Playing: $ROM"; echo "With: $LABEL"; [ -n "$START" ] && echo "In: $START"; printf 'Command:'; printf ' %q' "${ARGV[@]}"; echo; echo; } > "$LOG"
echo "Playing $(basename "$ROM") with $LABEL. Close the emulator to come back."
echo "Log: $LOG"
if [ -n "$START" ]; then mkdir -p "$START" && cd "$START" || exit 1; fi
"${ARGV[@]}" < /dev/null >> "$LOG" 2>&1
rc=$?
echo "Exit status: $rc" >> "$LOG"
[ "$rc" -eq 0 ] || echo "The emulator exited with status $rc. Its output: $LOG"
exit "$rc"
