#!/usr/bin/env bash
# curator-tool-name: eXo
# curator-tool-desc: eXo collections (eXoWin3x): one launcher per game in your games folder, played in rust-dos, the collection untouched
# curator-tool-converter: yes
# curator-tool-games: yes
# curator-esde-system: windows3x
# curator-esde-launchers: yes
#
# tui.sh - menu for the eXo converter (exo-convert.sh, exo-scan.sh).
#
#   Setup    the collection, your games folder, rust-dos, logs
#   Convert  one launcher per game into <games folder>/windows3x (preview
#            first); again later to bring it up to date
#   Browse   the converted games: play one, its extras, its configuration
#   Remove   take the launchers out again (the collection stays as it is)
#
# Curator's Games screen calls it non-interactively too (see Curator's
# README, "Games"):
#   tui.sh --scan <dir>...                         exo-scan.sh --curator
#   tui.sh --game <id> <name> <summary> <file>...  the menu for one game
#   tui.sh --games-dir                             prints the games folder
# "curator-esde-launchers: yes" tells the ES-DE tool that each game is a
# launcher that starts itself: ES-DE gets one entry per game and runs it.
#
# Settings: ${XDG_CONFIG_HOME:-~/.config}/curator/exo.conf (COLLECTION,
# GAMES_DIR, RUSTDOS: the launchers read RUSTDOS there too). Logs:
# tools/exo/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

EXO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$EXO_DIR/lib/tui.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Converters > eXo"
else
    STANDALONE=1; TUI_BACKTITLE="eXo"
fi
CONVERT_SH="$EXO_DIR/exo-convert.sh"
SCAN_SH="$EXO_DIR/exo-scan.sh"
LOG_DIR="$EXO_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/exo.conf"
COLLECTION=""; GAMES_DIR=""; RUSTDOS=""
LIB_CHANGED=0

load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            COLLECTION) COLLECTION="$value" ;;
            GAMES_DIR) GAMES_DIR="$value" ;;
            RUSTDOS) RUSTDOS="$value" ;;
        esac
    done < "$CONF"
}
save_settings() {
    mkdir -p "$CONF_DIR"
    printf 'COLLECTION=%s\nGAMES_DIR=%s\nRUSTDOS=%s\n' "$COLLECTION" "$GAMES_DIR" "$RUSTDOS" > "$CONF"
}
games_dir() {
    local d=""
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"; elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"; fi
    printf '%s' "${d/#\~/$HOME}"
}
# rustdos_label - where the launchers will find rust-dos
rustdos_label() {
    local f
    if [ -n "$RUSTDOS" ]; then
        [ -x "${RUSTDOS/#\~/$HOME}" ] && tui_tilde "$RUSTDOS" || echo "$(tui_tilde "$RUSTDOS") (not found!)"; return
    fi
    command -v rust-dos > /dev/null 2>&1 && { tui_tilde "$(command -v rust-dos)"; return; }
    shopt -s nullglob nocaseglob
    for f in ~/Applications/rust-dos*.AppImage ~/AppImages/rust-dos*.AppImage ~/.local/bin/rust-dos*.AppImage ~/bin/rust-dos*.AppImage ~/.cargo/bin/rust-dos; do
        [ -x "$f" ] && { shopt -u nullglob nocaseglob; tui_tilde "$f"; return; }
    done
    shopt -u nullglob nocaseglob
    echo "not found (Setup)"
}

# ---------------------------------------------------------------- jobs

log_summary() { grep -v '^\s*$' "$1" | tail -n 4; }
run_job() {   # run_job <title> <log name> <command...>
    local title="$1" name="$2" log rc
    shift 2
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/$name-$(date +%Y%m%d-%H%M%S).log"
    clear
    printf '%s > %s\nLog: %s\n\n' "$TUI_BACKTITLE" "$title" "$log"
    "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    tui_pause "Finished (exit status $rc). Press Enter for the summary..."
    tui_yesno "$title result" "$(log_summary "$log")

Log: $(tui_tilde "$log")" "View log" "Close" && tui_textfile "$(basename "$log")" "$log"
    return "$rc"
}
show_preview() {   # show_preview <title> <command...>
    local title="$1" tmp; shift
    tmp="$(mktemp)"
    tui_run_gauge "$title" "Working it out - nothing is changed..." "$tmp" "$@"
    [ -s "$tmp" ] || echo "(no output)" > "$tmp"
    tui_textfile "$title" "$tmp"
    rm -f "$tmp"
}
logs_menu() {
    local f choice
    local -a items=()
    while IFS= read -r f; do
        [ -f "$f" ] && items+=("$(basename "$f")" "$(log_summary "$f" | tail -n1 | cut -c1-70)")
    done < <(ls -1t "$LOG_DIR"/*.log 2>/dev/null | head -n 40)
    [ "${#items[@]}" -gt 0 ] || { tui_msg "Logs" "No logs yet. Each run saves one to $(tui_tilde "$LOG_DIR")."; return; }
    while true; do
        choice="$(tui_menu "Logs" "Newest first:" "${items[@]}")" || return
        tui_textfile "$choice" "$LOG_DIR/$choice"
    done
}
need_setup() {
    [ -d "$(games_dir)" ] || { tui_msg "eXo" "Choose your games folder first (Setup)."; return 1; }
    [ "${1:-}" = games ] && return 0
    [ -d "$COLLECTION/eXo" ] || { tui_msg "eXo" "Choose the eXo collection first (Setup): the folder you downloaded, with eXo/ and Content/ in it."; return 1; }
}

# ---------------------------------------------------------------- one game

game_menu() {   # game_menu <id> <name> <summary> <file>...
    local id="$1" name="$2" summary="$3" choice f launcher="$4" conf
    shift 3
    local -a files=("$@") items=()
    local S gd
    S="$(dirname "$launcher")/$(cut -d/ -f2 <<< "$id")"
    gd="$S/eXo/$(cut -d/ -f2 <<< "$id")/$(sed -n 's/^configs=//p' "$S/.curator-exo" 2>/dev/null)/$(cut -d/ -f3- <<< "$id")"
    conf="$gd/dosbox.conf"
    while true; do
        items=(); tui_game_items items   # Curator's (Play...), first
        [ -n "${CURATOR_GAME_ITEMS:-}" ] || items+=("play" "Play it (rust-dos)")
        items+=("conf" "eXo's configuration (dosbox.conf)")
        [ -d "$gd/Extras" ] && items+=("extras" "Its extras (manuals, alternate launchers): open the folder")
        for f in "${files[@]}"; do items+=("$f" "  $(basename "$f")"); done
        choice="$(tui_menu "$name" "$summary
rust-dos: $(rustdos_label)" "${items[@]}")" || return 0
        case "$choice" in
            @*)     tui_game_pick "$choice" && { GAME_PICKED=1; return 0; } ;;
            play)   clear; RUSTDOS="${RUSTDOS/#\~/$HOME}" bash "$launcher"; tui_pause "The game ended. Press Enter..." ;;
            conf)   tui_textfile "dosbox.conf" "$conf" ;;
            extras)
                if command -v xdg-open > /dev/null 2>&1; then xdg-open "$gd/Extras" > /dev/null 2>&1 &
                else tui_msg "Extras" "$(tui_tilde "$gd/Extras")"; fi ;;
            *) [ -f "$choice" ] && case "$choice" in *.txt|*.bat|*.conf|*.sh) tui_textfile "$(basename "$choice")" "$choice" ;;
                    *) command -v xdg-open > /dev/null 2>&1 && xdg-open "$choice" > /dev/null 2>&1 & ;; esac ;;
        esac
    done
}

# ---------------------------------------------------------------- screens

browse_screen() {
    local tmp choice i
    need_setup games || return
    while true; do
        tmp="$(mktemp)"
        tui_run_gauge "Browse" "Reading the converted games..." "$tmp" "$SCAN_SH" --curator "$(games_dir)"
        local -a ids=() names=() sums=() items=()
        declare -A FILES=()
        while IFS=$'\t' read -r kind a b c; do
            case "$kind" in
                GROUP) ids+=("$a"); names+=("$b"); sums+=("$c") ;;
                FILE)  FILES[$a]+="$b"$'\n' ;;
            esac
        done < "$tmp"
        rm -f "$tmp"
        [ "${#ids[@]}" -gt 0 ] || { tui_msg "Browse" "No converted games in $(tui_tilde "$(games_dir)") yet (Convert)."; return; }
        for i in "${!ids[@]}"; do items+=("$((i + 1))" "${names[i]}"); done
        choice="$(tui_menu "Browse: ${#ids[@]} game(s)" "$(tui_tilde "$(games_dir)")" "${items[@]}")" || return
        i=$((choice - 1))
        local -a gf=()
        mapfile -t gf < <(printf '%s' "${FILES[${ids[i]}]}")
        game_menu "${ids[i]}" "${names[i]}" "${sums[i]}" "${gf[@]}"
        unset FILES
    done
}

setup_screen() {
    local choice d f
    while true; do
        choice="$(tui_menu "Setup" "Settings: $(tui_tilde "$CONF")" \
            "collection" "eXo collection: $([ -n "$COLLECTION" ] && tui_tilde "$COLLECTION" || echo "not set")" \
            "folder"     "Games folder: $(if [ -n "$GAMES_DIR" ]; then tui_tilde "$GAMES_DIR"; elif [ -n "$(games_dir)" ]; then echo "$(tui_tilde "$(games_dir)") (Curator's)"; else echo "not set"; fi)" \
            "rustdos"    "rust-dos: $(rustdos_label)" \
            "logs"       "Logs of past runs")" || return
        case "$choice" in
            collection) d="$(tui_pick_dir "The eXo collection (the folder with eXo/ and Content/)" "${COLLECTION:-$HOME/Downloads}")" || continue
                [ -d "$d/eXo" ] || { tui_msg "Setup" "No eXo/ folder in $(tui_tilde "$d"): pick the folder you downloaded."; continue; }
                COLLECTION="$d"; save_settings ;;
            folder) d="$(tui_pick_dir "Your games folder" "${GAMES_DIR:-$(games_dir)}")" && { GAMES_DIR="$d"; save_settings; } ;;
            rustdos)
                f="$(tui_pick_file "rust-dos (its AppImage or program; empty: look for it)" "${RUSTDOS:-$HOME/Applications/}")" || continue
                RUSTDOS="$f"; [ -d "$f" ] && RUSTDOS=""; save_settings ;;
            logs) logs_menu ;;
        esac
    done
}

main() {
    load_settings
    local choice quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "eXo" "eXo collections as part of your games folder: one launcher per game, played in rust-dos with eXo's own configuration. The collection isn't changed or copied.
Collection: $([ -n "$COLLECTION" ] && tui_tilde "$COLLECTION" || echo "not set (Setup)") - games folder: $([ -n "$(games_dir)" ] && tui_tilde "$(games_dir)" || echo "not set (Setup)")
rust-dos: $(rustdos_label)" \
            "Setup"   "The collection, games folder, rust-dos, logs" \
            "Convert" "Make (or bring up to date) a launcher per game" \
            "Browse"  "The converted games: play, extras, configuration" \
            "Remove"  "Take the launchers out (the collection stays)")" || break
        case "$choice" in
            Setup) setup_screen ;;
            Browse) browse_screen ;;
            Convert)
                need_setup || continue
                show_preview "Convert preview" "$CONVERT_SH" -n "$COLLECTION" "$(games_dir)"
                tui_yesno "Convert" "Convert as previewed? The collection is only read." "Convert" "Cancel" || continue
                run_job "Convert" convert "$CONVERT_SH" "$COLLECTION" "$(games_dir)" ;;
            Remove)
                need_setup games || continue
                show_preview "Remove preview" "$CONVERT_SH" -n --remove "$(games_dir)"
                tui_yesno "Remove" "Remove the launchers and the converter's folders as previewed? The collection isn't touched." "Remove" "Cancel" || continue
                run_job "Remove" remove "$CONVERT_SH" --remove "$(games_dir)" ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

case "${1:-}" in
    --scan) shift; exec "$SCAN_SH" --curator "$@" ;;
    --games-dir) load_settings; games_dir; echo; exit 0 ;;
    --game)
        shift
        [ $# -ge 4 ] || { echo "usage: tui.sh --game <id> <name> <summary> <file>..." >&2; exit 1; }
        tui_require; load_settings
        [ "$STANDALONE" -eq 0 ] && TUI_BACKTITLE="Curator > Games"
        game_menu "$@"
        [ "${GAME_PICKED:-0}" -eq 1 ] && exit 20
        [ "$STANDALONE" -eq 1 ] && clear
        [ "$LIB_CHANGED" -eq 1 ] && exit 10
        exit 0 ;;
esac
tui_require
main
