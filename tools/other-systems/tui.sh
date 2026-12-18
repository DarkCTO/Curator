#!/usr/bin/env bash
# curator-tool-name: Other systems
# curator-tool-desc: Every other system ES-DE knows: games found by folder name and extension
# curator-tool-games: yes
# curator-esde-generic: yes
#
# tui.sh - menu for systems that have no Curator tool of their own yet.
#
# Your games folder's system folders (named after an ES-DE system: nes,
# snes, psx, ... any case, up to two levels deep) are listed with their
# games: each file with an extension ES-DE accepts for the system
# (other-scan.sh). Pick a game for its details and checksums (CRC32, MD5,
# SHA-1, the ones ROM sets like No-Intro and Redump list). Systems a
# dedicated Curator tool handles (e.g. switch) are left to it.
#
# The system list (systems.tsv) is ES-DE's own; "Update the system list"
# rebuilds it from ES-DE's latest es_systems.xml (update-systems.sh).
#
# Curator calls it non-interactively too (see Curator's README, "Games"):
#   tui.sh --scan <dir>...                         other-scan.sh's games
#   tui.sh --game <id> <name> <summary> <file>...  the menu for one game
#   tui.sh --games-dir [<system>]                  the games folder, or one
#                                                  system's folder in it
#   tui.sh --systems [<dir>]                       the system folders found:
#                                                  "system<TAB>folder<TAB>
#                                                  games<TAB>full name"
# "curator-esde-generic: yes" tells the ES-DE tool to link these system
# folders into its ROM folder as they are.
#
# Settings are saved to ${XDG_CONFIG_HOME:-~/.config}/curator/other-systems.conf.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

OTHER_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$OTHER_DIR/lib/tui.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Tools > Other systems"
else
    STANDALONE=1; TUI_BACKTITLE="Other systems"
fi
SCAN_SH="$OTHER_DIR/other-scan.sh"
UPDATE_SH="$OTHER_DIR/update-systems.sh"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/other-systems.conf"
GAMES_DIR=""

load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in GAMES_DIR) GAMES_DIR="$value" ;; esac
    done < "$CONF"
}
save_settings() { mkdir -p "$CONF_DIR"; printf 'GAMES_DIR=%s\n' "$GAMES_DIR" > "$CONF"; }
games_dir() {
    local d=""
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"; elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"; fi
    printf '%s' "${d/#\~/$HOME}"
}

# claimed - the systems other Curator tools handle, comma-separated (their
# tui.sh says "# curator-esde-system: <system>")
claimed() {
    local root t s out=""
    for root in "${CURATOR_ROOT:-}/tools" "$OTHER_DIR/.."; do
        [ -d "$root" ] || continue
        for t in "$root"/*/tui.sh; do
            [ -f "$t" ] && [ "$(readlink -f "$t")" != "$OTHER_DIR/tui.sh" ] || continue
            for s in $(sed -n 's/^# curator-esde-system: *//p' "$t"); do out+="${out:+,}$s"; done
        done
    done
    printf '%s' "$out"
}
scan() { "$SCAN_SH" --skip "$(claimed)" "$@"; }

# ---------------------------------------------------------------- one game

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

file_details() {   # file_details <file>
    local f="$1" sys
    sys="$(cut -d/ -f1 <<< "$GAME_ID")"
    printf 'File:    %s\n' "$f"
    printf 'Size:    %s (%s bytes)\n' "$(human "$(stat -L -c %s "$f")")" "$(stat -L -c %s "$f")"
    printf 'Changed: %s\n' "$(date -r "$f" '+%Y-%m-%d %H:%M')"
    printf 'System:  %s (%s)\n' "$(awk -F'\t' -v s="$sys" '$1 == s { print $2 }' "$OTHER_DIR/systems.tsv")" "$sys"
    printf 'ES-DE accepts: %s\n' "$(awk -F'\t' -v s="$sys" '$1 == s { print $3 }' "$OTHER_DIR/systems.tsv")"
    case "${f,,}" in
        *.zip)
            if command -v unzip > /dev/null; then
                printf '\nInside the zip (CRC32 of each file, the value ROM sets list):\n'
                unzip -lv "$f" 2>/dev/null | awk 'NR > 3 && $1 ~ /^[0-9]+$/ && NF >= 8 { name = $8; for (i = 9; i <= NF; i++) name = name " " $i; printf "  %s  %10s  %s\n", $7, $1, name }'
            else
                printf '\n(install unzip to see what the zip holds)\n'
            fi ;;
    esac
}

file_hashes() {   # file_hashes <file>
    local f="$1"
    printf 'File:   %s\n\n' "$f"
    printf 'CRC32:  %s\n' "$(cksum -a crc32b "$f" 2>/dev/null | awk '{ printf "%08x", $1 }')"
    printf 'MD5:    %s\n' "$(md5sum < "$f" | cut -d' ' -f1)"
    printf 'SHA-1:  %s\n' "$(sha1sum < "$f" | cut -d' ' -f1)"
    printf 'SHA-256: %s\n' "$(sha256sum < "$f" | cut -d' ' -f1)"
    case "${f,,}" in *.zip|*.7z) printf '\n(These are the archive'"'"'s; ROM sets list the files inside it: see Details.)\n' ;; esac
}

show_text() {   # show_text <title> <command...>
    local title="$1" tmp; shift
    tmp="$(mktemp)"
    "$@" > "$tmp" 2>&1
    tui_textfile "$title" "$tmp"
    rm -f "$tmp"
}

game_menu() {   # game_menu <id> <name> <summary> <file>...
    GAME_ID="$1"; local name="$2" summary="$3" choice f; shift 3
    f="$1"
    while true; do
        local -a items=()
        tui_game_items items   # Curator's (Play...), first
        items+=("details" "Details: size, date, system$([[ "${f,,}" == *.zip ]] && echo ", what the zip holds")"
                "hashes"  "Checksums: CRC32, MD5, SHA-1, SHA-256")
        choice="$(tui_menu "$name" "$summary
$(tui_tilde "$f")" "${items[@]}")" || return 0
        case "$choice" in
            @*)      tui_game_pick "$choice" && { GAME_PICKED=1; return 0; } ;;
            details) show_text "$name: details" file_details "$f" ;;
            hashes)  tui_info "Reading $(basename "$f")..."; show_text "$name: checksums" file_hashes "$f" ;;
        esac
    done
}

# ---------------------------------------------------------------- menus

games_screen() {   # games_screen <system> <folder>
    local sys="$1" dir="$2" tmp choice i
    local -a ids=() names=() sums=() files=() items=()
    tmp="$(mktemp)"
    "$SCAN_SH" --only "$sys" "$dir" > "$tmp" 2>/dev/null
    while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
            GROUP) ids+=("$a"); names+=("$b"); sums+=("$c") ;;
            FILE)  files+=("$b") ;;
        esac
    done < "$tmp"
    rm -f "$tmp"
    [ "${#ids[@]}" -gt 0 ] || { tui_msg "$sys" "No games found in $(tui_tilde "$dir")."; return; }
    for i in "${!ids[@]}"; do items+=("$((i + 1))" "${names[i]}"); done
    while true; do
        choice="$(tui_menu "$sys: ${#ids[@]} game(s)" "$(tui_tilde "$dir")" "${items[@]}")" || return
        i=$((choice - 1))
        game_menu "${ids[i]}" "${names[i]}" "${sums[i]}" "${files[i]}"
    done
}

systems_screen() {
    local g tmp choice
    local -a sys=() dirs=() items=()
    g="$(games_dir)"
    [ -n "$g" ] && [ -d "$g" ] || { tui_msg "Systems" "Choose your games folder first (Setup)."; return; }
    tui_info "Looking for system folders in $(tui_tilde "$g")..."
    tmp="$(mktemp)"
    scan --systems "$g" > "$tmp" 2>/dev/null
    while IFS=$'\t' read -r s d n full; do
        sys+=("$s"); dirs+=("$d")
        items+=("${#sys[@]}" "$(printf '%-12s %-36s %4s game(s)  %s' "$s" "${full:0:36}" "$n" "$(tui_tilde "$d")")")
    done < "$tmp"
    rm -f "$tmp"
    if [ "${#sys[@]}" -eq 0 ]; then
        tui_msg "Systems" "No system folders found in $(tui_tilde "$g").

Name each system's folder after its ES-DE system, e.g. nes, snes, megadrive, psx, n64, gba (any case; up to two levels deep). Systems handled by their own Curator tool ($(claimed | sed 's/,/, /g')) aren't listed here."
        return
    fi
    while true; do
        choice="$(tui_menu "Systems" "System folders in $(tui_tilde "$g") without a Curator tool of their own. ES-DE (Frontends > ES-DE) links each into its ROM folder." "${items[@]}")" || return
        games_screen "${sys[choice - 1]}" "${dirs[choice - 1]}"
    done
}

setup_screen() {
    local choice d
    while true; do
        choice="$(tui_menu "Setup" "Saved to $(tui_tilde "$CONF")" \
            "folder" "Games folder: $(if [ -n "$GAMES_DIR" ]; then tui_tilde "$GAMES_DIR"; elif [ -n "$(games_dir)" ]; then echo "$(tui_tilde "$(games_dir)") (Curator's)"; else echo "not set"; fi)" \
            "update" "Update the system list from ES-DE ($(wc -l < "$OTHER_DIR/systems.tsv") systems now)")" || return
        case "$choice" in
            folder) d="$(tui_pick_dir "Your games folder (holding the system folders)" "${GAMES_DIR:-$(games_dir)}")" && { GAMES_DIR="$d"; save_settings; } ;;
            update) show_text "Update the system list" "$UPDATE_SH" ;;
        esac
    done
}

main() {
    load_settings
    local choice quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "Other systems" "Games of every system ES-DE knows that has no Curator tool of its own yet, found by folder name and file extension.
Games folder: $(if [ -n "$(games_dir)" ]; then tui_tilde "$(games_dir)"; else echo "not set yet (Setup)"; fi)" \
            "Systems" "The system folders found, and their games" \
            "Setup"   "Games folder; update the system list")" || break
        case "$choice" in
            Systems) systems_screen ;;
            Setup)   setup_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

case "${1:-}" in
    --scan) shift; load_settings; scan "$@"; exit $? ;;
    --systems)
        shift; load_settings
        d="${1:-$(games_dir)}"
        [ -n "$d" ] || exit 0
        scan --systems "$d"; exit $? ;;
    --games-dir)
        load_settings
        if [ -n "${2:-}" ]; then
            g="$(games_dir)"; [ -n "$g" ] || exit 0
            scan --systems --only "$2" "$g" | head -n1 | cut -f2
        else
            games_dir; echo
        fi
        exit 0 ;;
    --game)
        shift
        [ $# -ge 4 ] || { echo "usage: tui.sh --game <id> <name> <summary> <file>..." >&2; exit 1; }
        tui_require; load_settings
        [ "$STANDALONE" -eq 0 ] && TUI_BACKTITLE="Curator > Games"
        game_menu "$@"
        [ "${GAME_PICKED:-0}" -eq 1 ] && exit 20   # one of Curator's items (Play)
        [ "$STANDALONE" -eq 1 ] && clear
        exit 0 ;;
esac
tui_require
main
