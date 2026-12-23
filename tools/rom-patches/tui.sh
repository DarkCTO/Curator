#!/usr/bin/env bash
# curator-tool-name: ROM patches
# curator-tool-desc: Apply IPS, UPS and BPS patches (translations, hacks), find the ROM a patch is for, make patches
#
# tui.sh - menu for patch.sh.
#
#   Apply    pick a patch; a UPS/BPS patch's ROM is looked for in your
#            games folder (by its checksum), an IPS one you pick; the
#            patched copy goes next to the ROM (the ROM isn't changed)
#   Info     what a patch is for and what it makes
#   Find     where a patch's ROM is in your games folder
#   Create   a patch from an original and a modified ROM
#   Batch    every patch in a folder, each to the ROM its checksum (or
#            readme) names; previewed first
#   Setup    games folder, patches folder, logs
#
# Settings: ${XDG_CONFIG_HOME:-~/.config}/curator/rom-patches.conf. Logs:
# tools/rom-patches/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

P_TOOL="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$P_TOOL/lib/tui.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Tools > ROM patches"
else
    STANDALONE=1; TUI_BACKTITLE="ROM patches"
fi
PATCH_SH="$P_TOOL/patch.sh"
LOG_DIR="$P_TOOL/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/rom-patches.conf"
GAMES_DIR=""
PATCH_DIR=""        # where patches were last picked from

load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            GAMES_DIR) GAMES_DIR="$value" ;;
            PATCH_DIR) PATCH_DIR="$value" ;;
        esac
    done < "$CONF"
}
save_settings() {
    mkdir -p "$CONF_DIR"
    printf 'GAMES_DIR=%s\nPATCH_DIR=%s\n' "$GAMES_DIR" "$PATCH_DIR" > "$CONF"
}
games_dir() {
    local d=""
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"; elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"; fi
    printf '%s' "${d/#\~/$HOME}"
}
patch_dir() {
    local d="${PATCH_DIR:-$HOME/Downloads}"
    [ -d "$d" ] || d="$HOME"
    printf '%s' "$d"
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

# pick_patch - a patch file, or one patch inside an archive ("pack.zip#X.bps")
pick_patch() {
    local f n
    local -a names=() items=()
    f="$(browse_file "Pick a patch" "$(patch_dir)" '\.(ips|ups|bps|zip|7z)$')" || return 1
    PATCH_DIR="$(dirname "$f")"; save_settings
    case "${f,,}" in
        *.zip|*.7z)
            mapfile -t names < <(if [[ "${f,,}" == *.zip ]]; then unzip -Z1 "$f" 2>/dev/null; else 7z l -slt "$f" 2>/dev/null | sed -n 's/^Path = //p' | tail -n +2; fi | grep -iE '\.(ips|ups|bps)$')
            [ "${#names[@]}" -gt 0 ] || { tui_msg "Patch" "No .ips, .ups or .bps patch in $(basename "$f")."; return 1; }
            if [ "${#names[@]}" -eq 1 ]; then printf '%s\n' "$f#${names[0]}"; return 0; fi
            for n in "${names[@]}"; do items+=("$n" ""); done
            n="$(tui_menu "$(basename "$f")" "It holds ${#names[@]} patches (often one per ROM version, or headered/unheadered: its readme says). Which one?" "${items[@]}")" || return 1
            printf '%s\n' "$f#$n" ;;
        *) printf '%s\n' "$f" ;;
    esac
}

# ---------------------------------------------------------------- screens

apply_screen() {
    local patch tmp rom fmt choice out g
    local -a items=() found=()
    patch="$(pick_patch)" || return
    tmp="$(mktemp)"
    "$PATCH_SH" info "$patch" > "$tmp" 2>&1 || { tui_textfile "Patch" "$tmp"; rm -f "$tmp"; return; }
    fmt="$(sed -n 's/^Format: *\([A-Z]*\).*/\1/p' "$tmp")"
    g="$(games_dir)"
    if [ "$fmt" != IPS ] && [ -d "$g" ]; then
        tui_run_gauge "Apply" "Looking for the ROM this patch is for in $(tui_tilde "$g")..." "$tmp.find" "$PATCH_SH" find "$patch" "$g"
        mapfile -t found < <(sed -n 's/^  found: \(.*\)$/\1/p' "$tmp.find" | sed 's/ (with a [0-9]*-byte header.*//')
    fi
    for rom in "${found[@]+"${found[@]}"}"; do items+=("$rom" ""); done
    items+=("<pick>" "Pick the ROM yourself...")
    if [ "${#found[@]}" -gt 0 ]; then
        choice="$(tui_menu "Apply: which ROM?" "$(cat "$tmp")

Found in your games folder:" "${items[@]}")" || { rm -f "$tmp" "$tmp.find"; return; }
    else
        choice="$(tui_menu "Apply: which ROM?" "$(cat "$tmp")
$([ "$fmt" = IPS ] && echo "
An IPS patch has no checksums: pick the ROM its readme names (region, revision, headered or not)." || echo "
Not found in $(tui_tilde "${g:-your games folder}").")" "${items[@]}")" || { rm -f "$tmp" "$tmp.find"; return; }
    fi
    rm -f "$tmp" "$tmp.find"
    if [ "$choice" = "<pick>" ]; then
        rom="$(browse_file "Pick the ROM" "${g:-$HOME}" '.')" || return
    else rom="$choice"; fi
    # the patched copy's name: next to the ROM, by default
    local rn="${rom##*/}"; rn="${rn%%#*}"; [[ "$rom" == *#* ]] && rn="${rom##*#}"; rn="${rn##*/}"
    local pn="${patch##*/}"; pn="${pn##*#}"; pn="${pn%.*}"
    local ext="${rn##*.}" stem="${rn%.*}"
    out="$(dirname "${rom%%#*}")/$stem [$pn].$ext"
    out="$(tui_input "Apply" "The patched copy (the ROM itself isn't changed; nothing is overwritten):" "$out")" || return
    out="${out/#\~/$HOME}"
    run_job "Apply" apply "$PATCH_SH" apply -o "$out" "$rom" "$patch"
}

info_screen() {
    local patch
    patch="$(pick_patch)" || return
    show_output "Patch info" "$PATCH_SH" info "$patch"
}

find_screen() {
    local patch g
    g="$(games_dir)"
    [ -d "$g" ] || { tui_msg "Find" "Choose your games folder first (Setup)."; return; }
    patch="$(pick_patch)" || return
    show_output "Find the ROM" "$PATCH_SH" find "$patch" "$g"
}

create_screen() {
    local a b out
    a="$(browse_file "The original ROM" "$(games_dir)" '.')" || return
    b="$(browse_file "The modified ROM" "$(dirname "$a")" '.')" || return
    out="$(dirname "$b")/$(basename "${b%.*}").bps"
    out="$(tui_input "Create" "The patch (.bps recommended: it carries checksums and any size; .ips, .ups also work):" "$out")" || return
    out="${out/#\~/$HOME}"
    run_job "Create" create "$PATCH_SH" create "$a" "$b" "$out"
}

batch_screen() {
    local d g
    g="$(games_dir)"
    [ -d "$g" ] || { tui_msg "Batch" "Choose your games folder first (Setup)."; return; }
    d="$(tui_pick_dir "A folder of patches (subfolders too)" "$(patch_dir)")" || return
    show_output "Batch: what would be done" "$PATCH_SH" batch -n --roms "$g" "$d"
    tui_yesno "Batch" "Apply them? Each patched copy goes next to its ROM; nothing is overwritten." || return
    run_job "Batch" batch "$PATCH_SH" batch --roms "$g" "$d"
}

setup_screen() {
    local choice d
    while true; do
        choice="$(tui_menu "Setup" "Settings: $(tui_tilde "$CONF")" \
            "folder"  "Games folder (where a patch's ROM is looked for): $(if [ -n "$GAMES_DIR" ]; then tui_tilde "$GAMES_DIR"; elif [ -n "$(games_dir)" ]; then echo "$(tui_tilde "$(games_dir)") (Curator's)"; else echo "not set"; fi)" \
            "patches" "Patches folder (where Apply starts): $(tui_tilde "$(patch_dir)")" \
            "logs"    "Logs of past runs")" || return
        case "$choice" in
            folder)  d="$(tui_pick_dir "Your games folder" "${GAMES_DIR:-$(games_dir)}")" && { GAMES_DIR="$d"; save_settings; } ;;
            patches) d="$(tui_pick_dir "Your patches folder" "$(patch_dir)")" && { PATCH_DIR="$d"; save_settings; } ;;
            logs)    logs_menu ;;
        esac
    done
}

main() {
    load_settings
    local choice quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "ROM patches" "IPS, UPS and BPS patches: translations, hacks, fixes. The ROM is never changed: the patched copy goes next to it.
Games folder: $(if [ -n "$(games_dir)" ]; then tui_tilde "$(games_dir)"; else echo "not set yet (Setup)"; fi)" \
            "Apply"  "Apply a patch (its ROM looked for in your games folder)" \
            "Info"   "What a patch is for and what it makes" \
            "Find"   "Where a patch's ROM is in your games folder" \
            "Create" "Make a patch from an original and a modified ROM" \
            "Batch"  "Every patch in a folder, each to the ROM its checksum names" \
            "Setup"  "Games folder, patches folder, logs")" || break
        case "$choice" in
            Apply)  apply_screen ;;
            Info)   info_screen ;;
            Find)   find_screen ;;
            Create) create_screen ;;
            Batch)  batch_screen ;;
            Setup)  setup_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

tui_require
main
