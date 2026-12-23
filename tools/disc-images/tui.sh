#!/usr/bin/env bash
# curator-tool-name: Disc images
# curator-tool-desc: Compress disc games: CD/DVD/Dreamcast images to CHD, GameCube/Wii to RVZ, Wii U to WUX, and back; Wii to WBFS
#
# tui.sh - menu for disc.sh.
#
#   Compress    a folder (or one image): .cue/.bin, .gdi and .iso become
#               CHD, GameCube and Wii images (and WBFS) RVZ, Wii U .wud
#               WUX; previewed first; each original is deleted only once
#               the new file checks out
#   Decompress  .chd/.rvz/.wux back to the images they were, byte for byte
#               (a .wbfs to its scrubbed .iso)
#   WBFS        Wii games to .wbfs for a USB loader on a Wii (copies)
#   Verify      read .chd/.rvz/.wux/.wbfs files all through and check them
#   Info        what one image holds
#   Setup       games folder, the Wii key, logs
#
# Settings: ${XDG_CONFIG_HOME:-~/.config}/curator/disc-images.conf. Logs:
# tools/disc-images/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

D_TOOL="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$D_TOOL/lib/tui.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Tools > Disc images"
else
    STANDALONE=1; TUI_BACKTITLE="Disc images"
fi
DISC_SH="$D_TOOL/disc.sh"
LOG_DIR="$D_TOOL/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/disc-images.conf"
WII_KEY="$CONF_DIR/wii-keys.bin"
GAMES_DIR=""
KEEP=0              # keep the originals

load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            GAMES_DIR) GAMES_DIR="$value" ;;
            KEEP) [ "$value" = 1 ] && KEEP=1 ;;
        esac
    done < "$CONF"
}
save_settings() {
    mkdir -p "$CONF_DIR"
    printf 'GAMES_DIR=%s\nKEEP=%s\n' "$GAMES_DIR" "$KEEP" > "$CONF"
}
games_dir() {
    local d=""
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"; elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"; fi
    d="${d/#\~/$HOME}"
    [ -d "$d" ] || d="$HOME"
    printf '%s' "$d"
}
keep_args() { [ "$KEEP" -eq 1 ] && printf '%s\n' --keep; }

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
show_output() {   # show_output <title> <command...>
    local title="$1" tmp; shift
    tmp="$(mktemp)"
    tui_run_gauge "$title" "Working it out..." "$tmp" "$@"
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

# browse_file <title> <start dir> <regex of names to show> - a file
# browser: folders and the matching files; prints the chosen path
browse_file() {
    local title="$1" cur="$2" re="$3" choice typed n
    [ -d "$cur" ] || cur="$HOME"
    cur="$(cd "$cur" && pwd)"
    while true; do
        local -a items=("<type>" "Type a path...")
        [ "$cur" != / ] && items+=("../" "Up one level")
        while IFS= read -r -d '' n; do items+=("${n##*/}/" ""); done < <(find "$cur" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print0 2>/dev/null | sort -z)
        while IFS= read -r -d '' n; do
            [[ "${n,,}" =~ $re ]] && items+=("${n##*/}" "$(numfmt --to=iec --suffix=B "$(stat -c %s "$n")" 2>/dev/null)")
        done < <(find "$cur" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -print0 2>/dev/null | sort -z)
        choice="$(tui_menu "$title" "$(tui_tilde "$cur")" "${items[@]}")" || return 1
        case "$choice" in
            "<type>")
                typed="$(tui_input "$title" "Path (~ is allowed):" "$(tui_tilde "$cur")/")" || continue
                typed="${typed/#\~/$HOME}"
                if [ -f "$typed" ]; then printf '%s\n' "$typed"; return 0
                elif [ -d "$typed" ]; then cur="$(cd "$typed" && pwd)"
                else tui_msg "$title" "Not found: $typed"; fi ;;
            "../") cur="$(dirname "$cur")" ;;
            */) cur="$cur/${choice%/}"; cur="${cur//\/\//\/}" ;;
            *) printf '%s\n' "$cur/$choice"; return 0 ;;
        esac
    done
}

# pick_target <title> <regex> - a folder (everything in it) or one file
pick_target() {
    local title="$1" re="$2" how
    how="$(tui_menu "$title" "Which images?" \
        "folder" "Every one in a folder (and its subfolders)" \
        "file"   "One image")" || return 1
    if [ "$how" = folder ]; then tui_pick_dir "$title: the folder" "$(games_dir)"
    else browse_file "$title: the image" "$(games_dir)" "$re"; fi
}

# ---------------------------------------------------------------- screens

convert_screen() {   # convert_screen compress|decompress
    local cmd="$1" title re t extra="" mode=""
    local -a opts=()
    if [ "$cmd" = compress ]; then title="Compress"; re='\.(cue|gdi|iso|gcm|wud|wbfs)$'; else title="Decompress"; re='\.(chd|rvz|wux|wbfs)$'; fi
    t="$(pick_target "$title" "$re")" || return
    if [ "$cmd" = compress ]; then
        mode="$(tui_menu "$title" "A .iso that isn't GameCube/Wii becomes a CD CHD, or a DVD one when it's a PSP disc or bigger than a CD. PS2 discs can be either (Redump's list says which)." \
            "auto" "Decide per image (recommended)" \
            "cd"   "Every .iso is a CD" \
            "dvd"  "Every .iso is a DVD")" || return
        [ "$mode" = auto ] || opts+=("--$mode")
    fi
    mapfile -t -O "${#opts[@]}" opts < <(keep_args)
    show_output "$title: what would be done" "$DISC_SH" "$cmd" -n "${opts[@]+"${opts[@]}"}" "$t"
    if [ "$KEEP" -eq 1 ]; then extra="The originals are kept (Setup)."
    else extra="Each original is deleted once the new file has been read back and checks out (Setup can keep them)."; fi
    tui_yesno "$title" "Go ahead? $extra" || return
    run_job "$title" "$cmd" "$DISC_SH" "$cmd" "${opts[@]+"${opts[@]}"}" "$t"
}

wbfs_screen() {
    local t split
    t="$(pick_target "WBFS" '\.(iso|rvz)$')" || return
    split="$(tui_menu "WBFS" "Where will the WBFS files go? A FAT32 drive can't hold a file over 4 GiB." \
        "whole" "One file per game (an exFAT/NTFS/ext drive, or a game under 4 GiB)" \
        "split" "Pieces of 4 GiB (x.wbfs, x.wbf1...) for a FAT32 drive")" || return
    local -a opts=(); [ "$split" = split ] && opts+=(--split)
    show_output "WBFS: what would be done" "$DISC_SH" wbfs -n "${opts[@]+"${opts[@]}"}" "$t"
    tui_yesno "WBFS" "Go ahead? Each .wbfs goes next to its image, which is kept: a WBFS holds only the blocks the game uses, not the whole disc. Needs the Wii common key (Setup)." || return
    run_job "WBFS" wbfs "$DISC_SH" wbfs "${opts[@]+"${opts[@]}"}" "$t"
}

verify_screen() {
    local t
    t="$(pick_target "Verify" '\.(chd|rvz|wux|wbfs)$')" || return
    run_job "Verify" verify "$DISC_SH" verify "$t"
}

info_screen() {
    local f
    f="$(browse_file "Info" "$(games_dir)" '\.(chd|rvz|wux|wbfs|iso|gcm|wud|cue|gdi)$')" || return
    show_output "$(basename "$f")" "$DISC_SH" info "$f"
}

wii_key_screen() {
    local f sz
    f="$(browse_file "The Wii common key (16 bytes, or a keys file holding it)" "$HOME" '.')" || return
    sz="$(stat -c %s "$f" 2>/dev/null || echo 0)"
    [ "$sz" -gt 0 ] && [ "$sz" -le 4096 ] || { tui_msg "Wii key" "That isn't a key file ($sz bytes)."; return; }
    mkdir -p "$CONF_DIR"
    install -m 600 "$f" "$WII_KEY" && tui_msg "Wii key" "Copied to $(tui_tilde "$WII_KEY"). It's checked when a Wii image is compressed (a wrong key is refused)."
}

setup_screen() {
    local choice d
    while true; do
        choice="$(tui_menu "Setup" "Settings: $(tui_tilde "$CONF")" \
            "folder" "Games folder (where the pickers start): $(tui_tilde "$(games_dir)")" \
            "keep"   "Keep the originals after converting: $([ "$KEEP" -eq 1 ] && echo yes || echo "no (deleted once checked)")" \
            "wiikey" "Wii common key (to compress Wii images, make WBFS): $([ -s "$WII_KEY" ] && echo "set" || echo "not set")" \
            "logs"   "Logs of past runs")" || return
        case "$choice" in
            folder) d="$(tui_pick_dir "Your games folder" "$(games_dir)")" && { GAMES_DIR="$d"; save_settings; } ;;
            keep)   KEEP=$((1 - KEEP)); save_settings ;;
            wiikey) wii_key_screen ;;
            logs)   logs_menu ;;
        esac
    done
}

main() {
    load_settings
    local choice quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "Disc images" "CHD for CD, DVD and Dreamcast games (PlayStation, Saturn, PC Engine CD, PS2, PSP...), RVZ for GameCube and Wii (Dolphin), WUX for Wii U (Cemu). All go back to the original images byte for byte.
Games folder: $(tui_tilde "$(games_dir)")" \
            "Compress"   "Disc images to CHD / RVZ / WUX (previewed first)" \
            "Decompress" "CHD / RVZ / WUX back to the original images" \
            "WBFS"       "Wii games to WBFS for a USB loader on a Wii (copies)" \
            "Verify"     "Read CHD / RVZ / WUX / WBFS files through and check them" \
            "Info"       "What an image holds" \
            "Setup"      "Games folder, keep originals, Wii key, logs")" || break
        case "$choice" in
            Compress)   convert_screen compress ;;
            WBFS)       wbfs_screen ;;
            Decompress) convert_screen decompress ;;
            Verify)     verify_screen ;;
            Info)       info_screen ;;
            Setup)      setup_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

tui_require
main
