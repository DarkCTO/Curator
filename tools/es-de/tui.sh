#!/usr/bin/env bash
# curator-tool-name: ES-DE
# curator-tool-desc: Set up the ES-DE emulator front end: install, ROM folders, gamelists
# curator-tool-frontend: yes
# curator-tool-player: yes
#
# Terminal UI for the ES-DE tool. Works on its own (./tui.sh from this
# folder) or from Curator (Curator > Frontends, or ./curator es-de).
#
#   Setup        app folder, ES-DE data folder, ROM folder, logs
#   Install      download or update ES-DE; put emulator AppImages where
#                ES-DE finds them (esde-install.sh)
#   ROM folders  one ES-DE entry per game, made from your game folders
#                without changing them (esde-roms.sh): a launcher that
#                merges base, update and DLC on first start, or a link to
#                the base game
#   Emulators    each system's default emulator (from ES-DE's system list):
#                downloaded from its own site and set up, e.g. Eden with the
#                Switch keys; alternatives on request (esde-emulators.sh)
#   Cache        the merged games: size limit (games played longest ago
#                removed first), space-saving mode (one at a time), clear
#                (esde-cache.sh)
#   Gamelists    fill a system's gamelist from a Curator scan, clean it,
#                hide/favorite/rename entries (esde-gamelist.sh)
#   Scrape       game metadata and media from ScreenScraper, with the
#                ScreenScraper login (set and removed here; esde-scrape.sh)
#   Launch       start ES-DE
#   Uninstall    undo all of the above (esde-uninstall.sh): ES-DE, emulator
#                links, ROM folder links, settings; optionally ES-DE's data
#
# The systems it knows come from Curator's game tools: a tool whose tui.sh
# says "# curator-esde-system: <system>" provides that system's games
# folder (tui.sh --games-dir) and scan (tui.sh --scan).
#
# "curator-tool-player: yes": Curator's Games screen plays games through it
# (with this tool's settings: ES-DE data folder, app folder):
#   tui.sh --play [--list] [--emulator <label>] [-n] <system> [--tool <tui.sh>] <file>...
# runs esde-play.sh: the game started the way ES-DE would start it.
#
# Settings: ${XDG_CONFIG_HOME:-~/.config}/curator/es-de.conf.
# Logs: tools/es-de/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/tui.sh"
source "$ESDE_TOOL_DIR/lib/esde.sh"
tui_require

if [ -n "${CURATOR_ROOT:-}" ]; then STANDALONE=0; TUI_BACKTITLE="Curator > ES-DE"
else STANDALONE=1; TUI_BACKTITLE="ES-DE"; fi
INSTALL_SH="$ESDE_TOOL_DIR/esde-install.sh"
EMU_SH="$ESDE_TOOL_DIR/esde-emulators.sh"
SCRAPE_SH="$ESDE_TOOL_DIR/esde-scrape.sh"
SS_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/curator/screenscraper.conf"
ROMS_SH="$ESDE_TOOL_DIR/esde-roms.sh"
GAMELIST_SH="$ESDE_TOOL_DIR/esde-gamelist.sh"
UNINSTALL_SH="$ESDE_TOOL_DIR/esde-uninstall.sh"
LOG_DIR="$ESDE_TOOL_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/es-de.conf"

# ---------------------------------------------------------------- settings

APP_DIR="$HOME/Applications"
DATA_DIR=""          # empty: ES-DE's default (~/ES-DE or $ESDE_APPDATA_DIR)
ROM_DIR=""           # empty: ES-DE's ROMDirectory setting, else ~/ROMs
ENTRY_MODE=merge     # merge: one launcher per game (merged on first start); base: links
CACHE_DIR=""         # empty: ${XDG_CACHE_HOME:-~/.cache}/curator/es-de
CACHE_LIMIT=""       # e.g. 100G; empty: no limit (esde-cache.sh reads it from here)
CACHE_MODE=normal    # saving: only one merged game kept at a time
SCRAPE_MEDIA=covers,backcovers,3dboxes,physicalmedia,marquees,screenshots,titlescreens,fanart,miximages
SCRAPE_REGION=us     # preferred region for names, dates and media
SCRAPE_LANG=en       # preferred language for descriptions and genres
SCRAPE_OVERWRITE=0   # 1: replace gamelist fields and media already there
declare -A SYS_DIR=()   # per system; empty: the game tool's games folder

load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            APP_DIR)  [ -n "$value" ] && APP_DIR="$value" ;;
            DATA_DIR) DATA_DIR="$value" ;;
            ROM_DIR)  ROM_DIR="$value" ;;
            ENTRY_MODE) [ "$value" = base ] && ENTRY_MODE=base || ENTRY_MODE=merge ;;
            CACHE_DIR) CACHE_DIR="$value" ;;
            CACHE_LIMIT) esde_size_bytes "$value" > /dev/null 2>&1 && CACHE_LIMIT="$value" ;;
            CACHE_MODE) [ "$value" = saving ] && CACHE_MODE=saving || CACHE_MODE=normal ;;
            SCRAPE_MEDIA) [[ "$value" =~ ^[a-z0-9,]+$ ]] && SCRAPE_MEDIA="$value" ;;
            SCRAPE_REGION) [[ "$value" =~ ^[a-z]{2,3}$ ]] && SCRAPE_REGION="$value" ;;
            SCRAPE_LANG) [[ "$value" =~ ^[a-z]{2}$ ]] && SCRAPE_LANG="$value" ;;
            SCRAPE_OVERWRITE) [ "$value" = 1 ] && SCRAPE_OVERWRITE=1 || SCRAPE_OVERWRITE=0 ;;
            SYS_*)    [[ "${key#SYS_}" =~ ^[a-z0-9_-]+$ ]] && SYS_DIR[${key#SYS_}]="$value" ;;
        esac
    done < "$CONF"
}
save_settings() {
    local s
    mkdir -p "$CONF_DIR"
    {
        printf 'APP_DIR=%s\nDATA_DIR=%s\nROM_DIR=%s\nENTRY_MODE=%s\nCACHE_DIR=%s\nCACHE_LIMIT=%s\nCACHE_MODE=%s\n' \
            "$APP_DIR" "$DATA_DIR" "$ROM_DIR" "$ENTRY_MODE" "$CACHE_DIR" "$CACHE_LIMIT" "$CACHE_MODE"
        printf 'SCRAPE_MEDIA=%s\nSCRAPE_REGION=%s\nSCRAPE_LANG=%s\nSCRAPE_OVERWRITE=%s\n' \
            "$SCRAPE_MEDIA" "$SCRAPE_REGION" "$SCRAPE_LANG" "$SCRAPE_OVERWRITE"
        for s in "${!SYS_DIR[@]}"; do [ -n "${SYS_DIR[$s]}" ] && printf 'SYS_%s=%s\n' "$s" "${SYS_DIR[$s]}"; done
    } > "$CONF"
}

data_dir() { if [ -n "$DATA_DIR" ]; then esde_expand "$DATA_DIR"; else esde_home; fi; }
settings_file() { printf '%s/settings/es_settings.xml' "$(data_dir)"; }
rom_dir() { if [ -n "$ROM_DIR" ]; then esde_expand "$ROM_DIR"; else esde_rom_dir "$(settings_file)"; fi; }
common_args() { COMMON=(-H "$(data_dir)" -r "$(rom_dir)"); }
cache_dir() { if [ -n "$CACHE_DIR" ]; then esde_expand "$CACHE_DIR"; else printf '%s/curator/es-de' "${XDG_CACHE_HOME:-$HOME/.cache}"; fi; }

# ---------------------------------------------------------------- systems

# discover_systems - fills SYSTEMS (names) and SYS_TOOL[system] (tui.sh)
# from the game tools next to this one (or in Curator), then adds the
# system folders a generic tool ("# curator-esde-generic: yes", e.g. Other
# systems) finds in the games folder: SYS_GENERIC[system]=1 and
# SYS_FOUND[system]=<folder>.
discover_systems() {
    SYSTEMS=(); declare -gA SYS_TOOL=() SYS_GENERIC=() SYS_FOUND=()
    local root t s d n full
    local -a generic=()
    for root in "${CURATOR_ROOT:-}/tools" "$ESDE_TOOL_DIR/.."; do
        [ -d "$root" ] || continue
        for t in "$root"/*/tui.sh; do
            [ -f "$t" ] || continue
            grep -q '^# curator-esde-generic: *yes' "$t" && generic+=("$(readlink -f "$t")")
            for s in $(sed -n 's/^# curator-esde-system: *//p' "$t"); do
                [[ "$s" =~ ^[a-z0-9_-]+$ ]] || continue
                [ -n "${SYS_TOOL[$s]:-}" ] && continue
                SYS_TOOL[$s]="$(readlink -f "$t")"; SYSTEMS+=("$s")
            done
        done
    done
    [ "${#generic[@]}" -gt 0 ] || return 0
    # its own games folder setting, else Curator's
    while IFS=$'\t' read -r s d n full; do
        [[ "$s" =~ ^[a-z0-9_-]+$ ]] || continue
        [ -z "${SYS_TOOL[$s]:-}" ] || continue
        SYS_TOOL[$s]="${generic[0]}"; SYS_GENERIC[$s]=1; SYS_FOUND[$s]="$d"; SYSTEMS+=("$s")
    done < <(bash "${generic[0]}" --systems 2>/dev/null)
}

# sys_folder <system> - the games folder for a system: this tool's setting,
# else the folder Other systems found, else the game tool's games folder -
# narrowed to the system's own subfolder when it has one (ROMS/switch,
# ROMS/nes: named after the ES-DE system), so each system's scan only sees
# its own games.
sys_folder() {
    local d sub
    if [ -n "${SYS_DIR[$1]:-}" ]; then printf '%s' "${SYS_DIR[$1]}"; return; fi
    if [ -n "${SYS_FOUND[$1]:-}" ]; then printf '%s' "${SYS_FOUND[$1]}"; return; fi
    [ -n "${SYS_TOOL[$1]:-}" ] || return 0
    d="$(bash "${SYS_TOOL[$1]}" --games-dir 2>/dev/null | head -n1)"
    [ -n "$d" ] || return 0
    if sub="$(esde_system_subdir "$(esde_expand "$d")" "$1")"; then printf '%s' "$sub"; else printf '%s' "$d"; fi
}

# link_state <system> - how the system's ROM folder entry looks now.
link_state() {
    local l n; l="$(rom_dir)/$1"
    if [ -f "$l/.curator-entries" ]; then
        n="$(grep -vc '^#' "$l/.curator-entries")"
        printf '%s game(s), %s mode' "$n" "$(sed -n '1s/.* mode=\([a-z]*\).*/\1/p' "$l/.curator-entries")"
    elif [ -L "$l" ] && [ -n "${SYS_GENERIC[$1]:-}" ]; then printf 'linked as is'
    elif [ -L "$l" ]; then printf 'old whole-folder link: set up again'
    elif [ -d "$l" ]; then printf 'a folder that is not Curator'"'"'s'
    else printf 'not set up'; fi
}

# ---------------------------------------------------------------- jobs

log_summary() { grep -v '^\s*$' "$1" | tail -n 6; }

run_job() {   # run_job <title> <log name> <command...>
    local title="$1" name="$2" log rc
    shift 2
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/$name-$(date +%Y%m%d-%H%M%S).log"
    clear
    echo "$TUI_BACKTITLE > $title"
    echo "Log: $log"
    echo
    "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    tui_pause "Finished (exit status $rc). Press Enter for the summary..."
    if tui_yesno "$title result" "$(log_summary "$log")

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
    return "$rc"
}

show_preview() {   # show_preview <title> <command...>
    local title="$1" tmp
    shift
    tmp="$(mktemp)"
    tui_info "$title

Working it out - nothing is changed..."
    "$@" > "$tmp" 2>&1
    sed -i -E 's/^==> //' "$tmp"
    [ -s "$tmp" ] || echo "(no output)" > "$tmp"
    tui_textfile "$title" "$tmp"
    rm -f "$tmp"
}

logs_menu() {   # logs_menu <title> <log name>...
    local title="$1" f n choice
    shift
    local -a pats=() items=()
    for n in "$@"; do pats+=("$LOG_DIR/$n-"*.log); done
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        items+=("$(basename "$f")" "$(log_summary "$f" | tail -n1 | cut -c1-80)")
    done < <(ls -1t "${pats[@]}" 2>/dev/null | head -n 40)
    [ "${#items[@]}" -gt 0 ] || { tui_msg "$title" "No logs yet. Each run saves one to $(tui_tilde "$LOG_DIR")."; return; }
    while true; do
        choice="$(tui_menu "$title" "Newest first:" "${items[@]}")" || return
        tui_textfile "$choice" "$LOG_DIR/$choice"
    done
}

esde_appimage() {   # the installed ES-DE AppImage, if any
    local f
    for f in "$(esde_expand "$APP_DIR")"/ES-DE*.AppImage; do [ -f "$f" ] && { printf '%s' "$f"; return 0; }; done
    command -v es-de 2>/dev/null
}

# ---------------------------------------------------------------- Setup

pick_setting_dir() {   # pick_setting_dir <var> <title> <default text>
    local var="$1" d
    local -n ref="$var"
    if [ -n "$ref" ] && tui_yesno "$2" "Currently:
$(tui_tilde "$ref")

Go back to the default ($3), or choose another folder?" "Default" "Choose"; then
        ref=""; save_settings; return 0
    fi
    d="$(tui_pick_dir "$2" "$(esde_expand "${ref:-$HOME}")")" || return 1
    ref="$(esde_tilde "$d")"; save_settings
}

setup_screen() {
    local choice app
    while true; do
        app="$(esde_appimage)"
        choice="$(tui_menu "Setup" "Where ES-DE and its files live. Saved to $(tui_tilde "$CONF")" \
            "app"   "App folder:      $(tui_tilde "$(esde_expand "$APP_DIR")") (ES-DE and emulator AppImages)" \
            "data"  "ES-DE data:      $(tui_tilde "$(data_dir)")$([ -z "$DATA_DIR" ] && echo " (default)")" \
            "rom"   "ROM folder:      $(tui_tilde "$(rom_dir)")$([ -z "$ROM_DIR" ] && echo " (ES-DE's setting)")" \
            "state" "ES-DE:           $([ -n "$app" ] && tui_tilde "$app" || echo "not installed (Install)")" \
            "logs"  "Logs of every job")" || return
        case "$choice" in
            app)  pick_setting_dir APP_DIR "App folder" "~/Applications"; [ -n "$APP_DIR" ] || APP_DIR="~/Applications"; save_settings ;;
            data) pick_setting_dir DATA_DIR "ES-DE data folder" "~/ES-DE" ;;
            rom)  pick_setting_dir ROM_DIR "ES-DE ROM folder" "ES-DE's setting, else ~/ROMs" ;;
            logs) logs_menu "Logs" install roms emulators prepare cache gamelist scrape uninstall ;;
        esac
    done
}

# ---------------------------------------------------------------- Install

find_appimages() {   # AppImages in common download places, not yet installed
    local f app
    app="$(esde_expand "$APP_DIR")"
    find "$HOME/Downloads" "$HOME" -maxdepth 1 -type f -iname '*.AppImage' 2>/dev/null | sort -u | while IFS= read -r f; do
        case "$(basename "$f")" in ES-DE*) continue ;; esac
        [ -e "$app/$(basename "$f")" ] && continue
        printf '%s\n' "$f"
    done
}

add_emulator() {
    local -a items=() found=()
    local f choice
    mapfile -t found < <(find_appimages)
    for f in "${found[@]+"${found[@]}"}"; do items+=("$(basename "$f")" "$(tui_tilde "$(dirname "$f")")"); done
    items+=("<other>" "Type the path of another AppImage...")
    choice="$(tui_menu "Add an emulator" "ES-DE finds emulator AppImages in $(tui_tilde "$(esde_expand "$APP_DIR")") (e.g. Eden*.AppImage for the Switch). Pick one to link there; the file stays where it is." "${items[@]}")" || return
    if [ "$choice" = "<other>" ]; then
        f="$(tui_pick_file "Emulator AppImage" "$HOME/Downloads/")" || return
    else
        for f in "${found[@]}"; do [ "$(basename "$f")" = "$choice" ] && break; done
    fi
    show_preview "Add emulator: preview" "$INSTALL_SH" -n --no-esde -d "$APP_DIR" --emulator "$f"
    tui_yesno "Add emulator" "Link $(basename "$f") into $(tui_tilde "$(esde_expand "$APP_DIR")")?" "Link" "Cancel" || return
    run_job "Add emulator" install "$INSTALL_SH" --no-esde -d "$APP_DIR" --emulator "$f"
}

install_screen() {
    local choice app
    while true; do
        app="$(esde_appimage)"
        choice="$(tui_menu "Install" "ES-DE: $([ -n "$app" ] && tui_tilde "$app" || echo "not installed")
Downloads the official AppImage from es-de.org (MD5-checked) into $(tui_tilde "$(esde_expand "$APP_DIR")"), then the default emulator of each system you have games for (Emulators screen)." \
            "preview" ">> Preview: is there a newer ES-DE? (nothing is changed)" \
            "run"     ">> $([ -n "$app" ] && echo "Update" || echo "Install") ES-DE" \
            "emu"     "   Add an emulator AppImage (link it where ES-DE finds it)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            preview) discover_systems; roms_args
                     show_preview "Install preview" install_and_emulators -n ;;
            run)     discover_systems; roms_args
                     run_job "Install ES-DE" install install_and_emulators ;;
            emu)     add_emulator ;;
            logs)    logs_menu "Install logs" install ;;
        esac
    done
}

# ---------------------------------------------------------------- ROM folders

roms_args() {   # ROMS_ARGS=(<system>=<folder>...) for systems with a folder
    ROMS_ARGS=()
    local s d
    for s in "${SYSTEMS[@]}"; do
        d="$(sys_folder "$s")"
        [ -n "$d" ] && ROMS_ARGS+=("$s=$(esde_expand "$d")")
    done
}

system_folder_menu() {   # system_folder_menu <system>
    local s="$1" d
    if [ -n "${SYS_DIR[$s]:-}" ] && tui_yesno "$s folder" "Currently:
$(tui_tilde "${SYS_DIR[$s]}")

Go back to the folder $(basename "$(dirname "${SYS_TOOL[$s]}")") uses, or choose another?" "Default" "Choose"; then
        SYS_DIR[$s]=""; save_settings; return
    fi
    d="$(tui_pick_dir "Games folder for $s" "$(esde_expand "$(sys_folder "$s")")")" || return
    SYS_DIR[$s]="$d"; save_settings
}

prepare_all() {   # prepare_all <system> - runs every launcher with --prepare
    local d f n=0 bad=0
    d="$(rom_dir)/$1"
    for f in "$d"/*.sh; do
        [ -f "$f" ] || continue
        n=$((n + 1))
        echo "==> $(basename "$f" .sh)"
        if bash "$f" --prepare; then :; else bad=$((bad + 1)); fi
    done
    echo "$n game(s) checked, $((n - bad)) ready$([ "$bad" -eq 0 ] || echo ", $bad failed (see above)")."
    [ "$bad" -eq 0 ]
}

roms_screen() {
    local choice s d mode
    while true; do
        discover_systems
        if [ "$ENTRY_MODE" = merge ]; then mode="Merge: one launcher per game; base, update and DLC merged on first start"
        else mode="Base: one link per game to its base file (no update or DLC)"; fi
        local -a items=()
        for s in "${SYSTEMS[@]}"; do
            d="$(sys_folder "$s")"
            items+=("$s" "$(printf '%-8s %s  [%s]' "$s:" "$([ -n "$d" ] && tui_tilde "$d" || echo "(no folder: choose one)")" "$(link_state "$s")")")
        done
        items+=("mode"    "Entries: $mode"
                "cache"   "Cache:   $(cache_summary) >"
                "preview" ">> Preview: the entries ES-DE will list (nothing is changed)"
                "run"     ">> Make the entries in $(tui_tilde "$(rom_dir)")"
                "prep"    ">> Prepare all games now (merge them ahead of the first start)"
                "unlink"  "   Remove Curator's entries"
                "logs"    "   Logs of past runs")
        choice="$(tui_menu "ROM folders" "ES-DE lists one entry per game, made in its ROM folder $(tui_tilde "$(rom_dir)"); updates and DLC aren't listed on their own. Systems without a Curator tool of their own (found by Other systems) are linked as they are. Your games folders aren't changed. Pick a system to choose its games folder." "${items[@]}")" || return
        roms_args
        common_args
        local -a margs=(-m "$ENTRY_MODE" -c "$(cache_dir)")
        case "$choice" in
            mode)  [ "$ENTRY_MODE" = merge ] && ENTRY_MODE=base || ENTRY_MODE=merge; save_settings ;;
            cache) cache_screen ;;
            preview) show_preview "ROM folders preview" "$ROMS_SH" -n "${COMMON[@]}" "${margs[@]}" "${ROMS_ARGS[@]}" ;;
            run)
                [ "${#ROMS_ARGS[@]}" -gt 0 ] || { tui_msg "ROM folders" "No system has a games folder yet."; continue; }
                run_job "Make entries" roms roms_and_emulators "${COMMON[@]}" "${margs[@]}" "${ROMS_ARGS[@]}" ;;
            prep)
                for s in "${SYSTEMS[@]}"; do
                    ls "$(rom_dir)/$s/"*.sh >/dev/null 2>&1 || continue
                    if [ "$CACHE_MODE" = saving ]; then
                        tui_msg "Prepare games" "Space-saving mode keeps only one merged game in the cache, so preparing them all ahead would just remove each one again. Each game is merged when you start it instead (Cache screen to change the mode)."
                        break
                    fi
                    local warn=""
                    [ -n "$CACHE_LIMIT" ] && warn="

The cache limit is $CACHE_LIMIT: if the games don't all fit, the ones prepared first are removed again to stay under it."
                    tui_yesno "Prepare games" "Merge every $s game now, so they start right away later? This can take a long time and needs about as much free space in $(tui_tilde "$(cache_dir)") as the games themselves.$warn" "Prepare" "Cancel" || continue
                    run_job "Prepare $s games" prepare prepare_all "$s"
                done ;;
            unlink)
                tui_yesno "Remove entries" "Remove Curator's entries from $(tui_tilde "$(rom_dir)")? Your games aren't touched." "Remove" "Cancel" || continue
                run_job "Remove entries" roms "$ROMS_SH" -u "${COMMON[@]}" "${SYSTEMS[@]}" ;;
            logs) logs_menu "ROM folder logs" roms emulators prepare cache ;;
            *) system_folder_menu "$choice" ;;
        esac
    done
}

# ---------------------------------------------------------------- Emulators

# install_and_emulators [-n] - installs ES-DE, then the default emulator of
# each system with games (ROMS_ARGS).
install_and_emulators() {
    local rc=0
    "$INSTALL_SH" "$@" -d "$APP_DIR" || rc=1
    if [ "${#ROMS_ARGS[@]}" -gt 0 ]; then
        echo
        "$EMU_SH" "$@" -d "$APP_DIR" -H "$(data_dir)" setup "${ROMS_ARGS[@]}" || rc=1
    fi
    return "$rc"
}

# roms_and_emulators <esde-roms.sh args> - makes the entries, then sets up
# the default emulator of each system with games.
roms_and_emulators() {
    local rc=0
    "$ROMS_SH" "$@" || rc=1
    echo
    "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" setup "${ROMS_ARGS[@]}" || rc=1
    return "$rc"
}

emu_args() {   # EMU_ARGS: every system, with its games folder if it has one
    local s d
    EMU_ARGS=()
    for s in "${SYSTEMS[@]}"; do
        d="$(sys_folder "$s")"
        if [ -n "$d" ]; then EMU_ARGS+=("$s=$(esde_expand "$d")"); else EMU_ARGS+=("$s"); fi
    done
}

emulator_menu() {   # emulator_menu <system> <NAME> <label> <state> <path> <known> <default> <how>
    local sys="$1" name="$2" label="$3" state="$4" path="$5" known="$6" def="$7" how="${8:--}" choice
    local arg="$sys"   # no folder: set it up whether or not it has games yet
    local what
    case "$state" in
        curator) what="Downloaded by Curator: $(tui_tilde "$path")" ;;
        found)   what="Installed (yours): $(tui_tilde "$path")" ;;
        *)       what="Not installed.$([ "$known" = yes ] || echo " Curator has no download, package or Flatpak for it: install it yourself, or add its AppImage from the Install screen.")" ;;
    esac
    local -a items=()
    case "$state:$known" in
        missing:yes) case "$how" in
                         appimage)  items+=("setup" ">> Download its AppImage, with the core ES-DE uses") ;;
                         package*)  items+=("setup" ">> Install the system's package ${how#package:} (asks for your password)") ;;
                         flatpak*)  items+=("setup" ">> Install its Flatpak (${how#flatpak:}) from Flathub, for your user") ;;
                         *)         items+=("setup" ">> Download the latest release and set it up") ;;
                     esac ;;
        curator:*)   items+=("setup" ">> Update to the latest release; set up its files again") ;;
        found:*)     items+=("setup" ">> Set up its files (e.g. keys) where it reads them") ;;
    esac
    [ "${#items[@]}" -gt 0 ] && items+=("preview" ">> Preview: what that would do (nothing is changed)")
    [ "${#items[@]}" -gt 0 ] || { tui_msg "$label" "$what"; return; }
    choice="$(tui_menu "$label" "$what
$([ "$def" = yes ] && echo "ES-DE's default for $sys." || echo "An alternative for $sys: pick it for a game or the system in ES-DE (Alternative emulators).")" "${items[@]}")" || return
    case "$choice" in
        setup)   run_job "Set up $label" emulators "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" setup --emulator "$name" "$arg" ;;
        preview) show_preview "Set up $label: preview" "$EMU_SH" -n -d "$APP_DIR" -H "$(data_dir)" setup --emulator "$name" "$arg" ;;
    esac
}

controllers_menu() {
    local choice
    while true; do
        choice="$(tui_menu "Controllers" "RetroArch uses a controller only when it has a profile for it (which buttons are which); without one, only the keyboard works. Curator installs libretro's controller profiles where the RetroArch ES-DE runs reads them (setting up RetroArch does this too)." \
            "check" ">> Check: the controllers connected now, and whether RetroArch maps them" \
            "setup" ">> Install or update the controller profiles")" || return
        case "$choice" in
            check) show_preview "Controllers" "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" controllers ;;
            setup) run_job "Controller profiles" emulators "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" controllers setup ;;
        esac
    done
}

emulators_screen() {
    local choice state tmp line
    local -a f
    while true; do
        discover_systems; emu_args; roms_args
        tmp="$(mktemp)"
        tui_info "Emulators

Reading ES-DE's system list..."
        "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" status --tsv "${EMU_ARGS[@]}" > "$tmp" 2>/dev/null
        local -a items=()
        declare -A row=()
        while IFS= read -r line; do
            IFS=$'\t' read -r -a f <<< "$line"
            case "${f[0]}" in
                SYSTEM) items+=("${f[1]}" "$(printf '%s  %s' "${f[1]}:" "$([ "${f[2]}" -lt 0 ] && echo "(no games folder)" || echo "${f[2]} game file(s)")")") ;;
                EMU)
                    row["${f[1]}:${f[2]}"]="$line"
                    case "${f[4]}" in
                        curator) state="downloaded by Curator" ;;
                        found)   state="installed: $(tui_tilde "${f[5]}")" ;;
                        *)       case "${f[8]:--}" in
                                     download|appimage) state="not installed (can be downloaded)" ;;
                                     package*) state="not installed (system package: ${f[8]#package:})" ;;
                                     flatpak*) state="not installed (Flatpak: ${f[8]#flatpak:})" ;;
                                     *) state="not installed" ;;
                                 esac ;;
                    esac
                    items+=("${f[1]}:${f[2]}" "  $([ "${f[7]}" = yes ] && echo "*" || echo " ") ${f[3]}: $state") ;;
            esac
        done < "$tmp"
        rm -f "$tmp"
        items+=("preview" ">> Preview: what Set up would do (nothing is changed)"
                "setup"   ">> Set up the default emulator of each system with games"
                "update"  ">> Update the emulators Curator downloaded"
                "pads"    "   Controllers: check that RetroArch maps yours"
                "own"     "   Add your own emulator AppImage (link it where ES-DE finds it)"
                "logs"    "   Logs of past runs")
        choice="$(tui_menu "Emulators" "ES-DE starts each system's games in its default emulator (*), e.g. Eden for the Switch; the others are alternatives. Curator gets the default for each system you have games for: the AppImage from the emulator's own release page when there is one, else the system's package or its Flatpak; and sets it up (e.g. copies the Switch keys). Emulators you have already are used as they are." "${items[@]}")" || return
        case "$choice" in
            preview) show_preview "Emulators: preview" "$EMU_SH" -n -d "$APP_DIR" -H "$(data_dir)" setup "${ROMS_ARGS[@]}" ;;
            setup)
                [ "${#ROMS_ARGS[@]}" -gt 0 ] || { tui_msg "Emulators" "No system has a games folder yet (ROMs screen)."; continue; }
                run_job "Set up emulators" emulators "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" setup "${ROMS_ARGS[@]}" ;;
            update)  run_job "Update emulators" emulators "$EMU_SH" -d "$APP_DIR" -H "$(data_dir)" update ;;
            own)     add_emulator ;;
            pads)    controllers_menu ;;
            logs)    logs_menu "Emulator logs" emulators install ;;
            *:*)
                IFS=$'\t' read -r -a f <<< "${row[$choice]}"
                emulator_menu "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" "${f[6]}" "${f[7]}" "${f[8]:--}" ;;
        esac
    done
}

# ---------------------------------------------------------------- Cache

CACHE_SH="$ESDE_TOOL_DIR/esde-cache.sh"

cache_free() {   # free space where the cache is (or would be)
    local d
    d="$(cache_dir)"; while [ ! -d "$d" ]; do d="$(dirname "$d")"; done
    df -h --output=avail "$d" | tail -n1 | tr -d ' '
}
cache_status() {   # sets C_GAMES C_TOTAL
    local kind rest
    C_GAMES=0; C_TOTAL=0
    while IFS=$'\t' read -r kind rest; do
        case "$kind" in
            ENTRY) C_GAMES=$((C_GAMES + 1)) ;;
            TOTAL) C_TOTAL="${rest%%$'\t'*}" ;;
        esac
    done < <(bash "$CACHE_SH" -c "$(cache_dir)" status --tsv 2>/dev/null)
}
hsize() { numfmt --to=iec --suffix=B --format='%.1f' "${1:-0}"; }
cache_limit_text() {
    if [ "$CACHE_MODE" = saving ]; then echo "space-saving (one game at a time)"
    elif [ -n "$CACHE_LIMIT" ]; then echo "limit $CACHE_LIMIT"
    else echo "no limit"; fi
}
cache_summary() {
    cache_status
    printf '%s, %s game(s), %s, %s; %s free' "$(tui_tilde "$(cache_dir)")" "$C_GAMES" "$(hsize "$C_TOTAL")" "$(cache_limit_text)" "$(cache_free)"
}

set_cache_limit() {
    local v
    while true; do
        v="$(tui_input "Cache size limit" "Most the merged games cache may hold, e.g. 100G or 1.5T. Before a game is merged, the games played longest ago are removed until the new merge fits under it (its size is estimated from the game's files).

Leave empty for no limit." "$CACHE_LIMIT")" || return
        v="${v// /}"
        if [ -z "$v" ] || esde_size_bytes "$v" > /dev/null 2>&1; then break; fi
        tui_msg "Cache size limit" "\"$v\" isn't a size. Use a number with K, M, G or T, e.g. 100G."
    done
    CACHE_LIMIT="$v"; save_settings
    [ -n "$v" ] || return 0
    cache_status
    if [ "$C_TOTAL" -gt "$(esde_size_bytes "$v")" ] && \
        tui_yesno "Cache size limit" "The cache holds $(hsize "$C_TOTAL"), over the new limit of $v. Remove the games played longest ago now, to get under it? (Otherwise it's done before the next merge.)" "Remove now" "Later"; then
        run_job "Apply cache limit" cache bash "$CACHE_SH" -c "$(cache_dir)" fit 0
    fi
}

cache_entry_menu() {   # cache_entry_menu <key> <bytes> <used> <file>
    tui_yesno "$1" "$(basename "$4")
$(hsize "$2"), last played $(date -d "@$3" '+%F %R')

Remove this merged game from the cache? Its own files aren't touched; it's merged again the next time it's started." "Remove" "Back" || return
    run_job "Remove from cache" cache bash "$CACHE_SH" -c "$(cache_dir)" clear "$1"
}

cache_logs() {
    local f
    local -a items=()
    for f in "$(cache_dir)"/*/launch.log; do
        [ -f "$f" ] && items+=("$(basename "$(dirname "$f")")" "$(tail -n1 "$f" | cut -c1-80)")
    done
    [ "${#items[@]}" -gt 0 ] || { tui_msg "Launch logs" "No games started from ES-DE yet."; return; }
    f="$(tui_menu "Launch logs" "What happened each time a game was started from ES-DE (merging, cache clean-up, the emulator):" "${items[@]}")" || return
    tui_textfile "launch.log ($f)" "$(cache_dir)/$f/launch.log"
}

cache_screen() {
    local choice key bytes used file kind mode
    while true; do
        cache_status
        local -a items=()
        declare -A ent=()
        while IFS=$'\t' read -r kind key bytes used file; do
            [ "$kind" = ENTRY ] || continue
            ent[$key]="$bytes"$'\t'"$used"$'\t'"$file"
            items+=("$key" "$(printf '%9s  %s  %s' "$(hsize "$bytes")" "$(date -d "@$used" '+%F')" "$(basename "$file" | cut -c1-60)")")
        done < <(bash "$CACHE_SH" -c "$(cache_dir)" status --tsv 2>/dev/null)
        if [ "$CACHE_MODE" = saving ]; then mode="Space-saving: only the game being started is kept (others removed first)"
        else mode="Normal: merged games are kept for the next start"; fi
        items+=("folder"  "Folder:  $(tui_tilde "$(cache_dir)")"
                "limit"   "Limit:   $([ -n "$CACHE_LIMIT" ] && echo "$CACHE_LIMIT (games played longest ago removed first)" || echo "none")"
                "mode"    "Mode:    $mode"
                "preview" ">> Preview: what Clear all would remove (nothing is changed)"
                "clear"   ">> Clear all: remove every merged game"
                "launch"  "   Launch logs (merging and clean-up when games start)"
                "logs"    "   Logs of past clear-ups")
        choice="$(tui_menu "Cache" "Games with an update or DLC are merged on their first start and kept here. Your game files aren't touched. Pick a game to remove it.
$C_GAMES merged game(s), $(hsize "$C_TOTAL") in all; $(cache_free) free; $(cache_limit_text)" "${items[@]}")" || return
        case "$choice" in
            folder)  pick_setting_dir CACHE_DIR "Cache for merged games (needs about as much space as the games)" "~/.cache/curator/es-de" ;;
            limit)   set_cache_limit ;;
            mode)
                if [ "$CACHE_MODE" = saving ]; then CACHE_MODE=normal; save_settings
                elif tui_yesno "Space-saving mode" "Keep only one merged game in the cache: every time a game that needs merging is started, the other merged games are removed first. Uses the least space, but games are merged again (minutes, for big ones) when you switch between them." "Turn on" "Cancel"; then
                    CACHE_MODE=saving; save_settings
                    [ "$C_GAMES" -le 1 ] || ! tui_yesno "Space-saving mode" "The cache holds $C_GAMES merged games. Remove them all now? (Otherwise it's done the next time a game is started.)" "Remove now" "Later" || \
                        run_job "Clear cache" cache bash "$CACHE_SH" -c "$(cache_dir)" clear
                fi ;;
            preview) show_preview "Clear cache preview" bash "$CACHE_SH" -n -c "$(cache_dir)" clear ;;
            clear)
                [ "$C_GAMES" -gt 0 ] || { tui_msg "Cache" "The cache is empty."; continue; }
                tui_yesno "Clear cache" "Remove all $C_GAMES merged game(s) ($(hsize "$C_TOTAL"))? Your game files aren't touched; each game is merged again the next time it's started." "Clear" "Cancel" || continue
                run_job "Clear cache" cache bash "$CACHE_SH" -c "$(cache_dir)" clear ;;
            launch)  cache_logs ;;
            logs)    logs_menu "Cache logs" cache ;;
            *)       [ -n "${ent[$choice]:-}" ] && { IFS=$'\t' read -r bytes used file <<< "${ent[$choice]}"; cache_entry_menu "$choice" "$bytes" "$used" "$file"; } ;;
        esac
    done
}

# ---------------------------------------------------------------- Gamelists

entry_menu() {   # entry_menu <system> <kind> <path> <name> <hidden> <favorite>
    local s="$1" kind="$2" p="$3" name="$4" hid="$5" fav="$6" choice v
    [ "$hid" = hidden ] || hid=""
    [ "$fav" = favorite ] || fav=""
    choice="$(tui_menu "$name" "$kind: $p" \
        "name"   "Rename" \
        "hidden" "$([ -n "$hid" ] && echo "Show it again (now hidden)" || echo "Hide it")" \
        "fav"    "$([ -n "$fav" ] && echo "Remove from favorites" || echo "Add to favorites")")" || return
    common_args
    case "$choice" in
        name)
            v="$(tui_input "Rename" "Name shown in ES-DE:" "$name")" || return
            "$GAMELIST_SH" "${COMMON[@]}" set "$s" "$p" name "$v" >/dev/null 2>"$TMPF" || tui_msg "Rename" "$(cat "$TMPF")" ;;
        hidden)
            if [ -n "$hid" ]; then "$GAMELIST_SH" "${COMMON[@]}" set "$s" "$p" hidden >/dev/null 2>"$TMPF"
            else "$GAMELIST_SH" "${COMMON[@]}" set "$s" "$p" hidden true >/dev/null 2>"$TMPF"; fi || tui_msg "Hide" "$(cat "$TMPF")" ;;
        fav)
            if [ -n "$fav" ]; then "$GAMELIST_SH" "${COMMON[@]}" set "$s" "$p" favorite >/dev/null 2>"$TMPF"
            else "$GAMELIST_SH" "${COMMON[@]}" set "$s" "$p" favorite true >/dev/null 2>"$TMPF"; fi || tui_msg "Favorite" "$(cat "$TMPF")" ;;
    esac
}

entries_menu() {   # entries_menu <system>
    local s="$1" choice i kind p name hid fav
    while true; do
        common_args
        local -a rows=() items=()
        mapfile -t rows < <("$GAMELIST_SH" "${COMMON[@]}" list "$s")
        [ "${#rows[@]}" -gt 0 ] || { tui_msg "Entries" "The $s gamelist is empty. Sync it first."; return; }
        for (( i = 0; i < ${#rows[@]}; i++ )); do
            IFS=$'\t' read -r kind p name hid fav <<< "${rows[i]}"
            items+=("$((i + 1))" "$([ "$kind" = folder ] && echo "[folder] ")${name:-$(basename "$p")}$([ "$hid" = hidden ] && echo "  (hidden)")$([ "$fav" = favorite ] && echo "  *")")
        done
        choice="$(tui_menu "Entries: $s" "Pick an entry to rename, hide or favorite it. * = favorite." "${items[@]}")" || return
        IFS=$'\t' read -r kind p name hid fav <<< "${rows[choice - 1]}"
        entry_menu "$s" "$kind" "$p" "$name" "$hid" "$fav"
    done
}

gamelist_screen() {   # gamelist_screen <system>
    local s="$1" choice gl
    while true; do
        common_args
        gl="$(data_dir)/gamelists/$s/gamelist.xml"
        choice="$(tui_menu "Gamelist: $s" "$(tui_tilde "$gl")$([ -f "$gl" ] || echo " (not created yet)")
Sync gives each game entry its real name and drops entries for games that are gone. Your own edits (favorites, ratings, scraped data) are kept. Quit ES-DE before changing gamelists." \
            "preview" ">> Preview sync: what would change (nothing is changed)" \
            "sync"    ">> Sync from a scan of $(tui_tilde "$(rom_dir)/$s")" \
            "cpre"    ">> Preview clean: entries for files that are gone" \
            "clean"   ">> Clean: remove entries for files that are gone" \
            "entries" "   Entries: rename, hide, favorite" \
            "view"    "   View the gamelist file" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            preview) show_preview "Sync preview: $s" "$GAMELIST_SH" -n "${COMMON[@]}" sync "$s" ;;
            sync)    run_job "Sync gamelist: $s" gamelist "$GAMELIST_SH" "${COMMON[@]}" sync "$s" ;;
            cpre)    show_preview "Clean preview: $s" "$GAMELIST_SH" -n "${COMMON[@]}" clean "$s" ;;
            clean)   run_job "Clean gamelist: $s" gamelist "$GAMELIST_SH" "${COMMON[@]}" clean "$s" ;;
            entries) entries_menu "$s" ;;
            view)    if [ -f "$gl" ]; then tui_textfile "gamelist.xml: $s" "$gl"; else tui_msg "Gamelist" "Not created yet: sync first."; fi ;;
            logs)    logs_menu "Gamelist logs" gamelist ;;
        esac
    done
}

gamelists_screen() {
    local choice s
    while true; do
        discover_systems
        local -a items=()
        for s in "${SYSTEMS[@]}"; do items+=("$s" "$(link_state "$s")"); done
        [ "${#items[@]}" -gt 0 ] || { tui_msg "Gamelists" "No game tool provides an ES-DE system."; return; }
        choice="$(tui_menu "Gamelists" "Pick a system:" "${items[@]}")" || return
        if [ ! -e "$(rom_dir)/$choice" ]; then
            tui_msg "Gamelists" "$choice isn't in the ROM folder yet: link it in ROM folders first."
            continue
        fi
        gamelist_screen "$choice"
    done
}

# ---------------------------------------------------------------- Uninstall

uninstall_screen() {
    local choice data backup
    while true; do
        data="$(data_dir)"
        choice="$(tui_menu "Uninstall" "Undoes what this tool set up: the ES-DE AppImage it downloaded, the emulator links (or moves) it made, the system links in the ROM folder, the ROM folder if it created it, and ES-DE's ROM folder setting. Your game files are never touched. Changes made since are left alone.
ES-DE's data ($(tui_tilde "$data"): settings, gamelists, scraped media) is kept unless you choose to delete it." \
            "preview" ">> Preview: what would be removed (nothing is changed)" \
            "run"     ">> Uninstall, keeping ES-DE's data" \
            "ppre"    ">> Preview: uninstall and delete ES-DE's data" \
            "purge"   ">> Uninstall and delete ES-DE's data" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            preview) show_preview "Uninstall preview" "$UNINSTALL_SH" -n -H "$data" ;;
            ppre)    show_preview "Uninstall + delete data preview" "$UNINSTALL_SH" -n --purge -H "$data" ;;
            run)
                tui_yesno "Uninstall" "Uninstall what this tool set up, keeping ES-DE's data in $(tui_tilde "$data")?" "Uninstall" "Cancel" || continue
                run_job "Uninstall" uninstall "$UNINSTALL_SH" -H "$data" ;;
            purge)
                backup="$HOME/ES-DE-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
                if tui_yesno "Back up first?" "Save ES-DE's data folder $(tui_tilde "$data") (gamelists, scraped media, settings) to
$(tui_tilde "$backup")
before deleting it?" "Back up" "No backup"; then
                    tui_yesno "Uninstall" "Uninstall, back up $(tui_tilde "$data") to $(tui_tilde "$backup"), then delete it?" "Uninstall" "Cancel" || continue
                    run_job "Uninstall" uninstall "$UNINSTALL_SH" --purge --backup "$backup" -H "$data"
                else
                    tui_yesno "Uninstall" "Uninstall and DELETE $(tui_tilde "$data") with no backup? Gamelists and scraped media there will be gone." "Delete" "Cancel" || continue
                    run_job "Uninstall" uninstall "$UNINSTALL_SH" --purge -H "$data"
                fi ;;
            logs) logs_menu "Uninstall logs" uninstall ;;
        esac
    done
}

# ---------------------------------------------------------------- main

# ---------------------------------------------------------------- Scrape

# The ScreenScraper login lives in its own file, only readable by you. It's
# read and written with shell built-ins, so it never shows on a command line.
ss_get() {   # ss_get <KEY>
    local k v line
    [ -r "$SS_CONF" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        k="${line%%=*}"; v="${line#*=}"
        [ "$k" = "$1" ] && [ "$k" != "$line" ] && { printf '%s' "${v%$'\r'}"; return 0; }
    done < "$SS_CONF"
}
ss_save() {   # ss_save <devid> <devpassword> <ssid> <sspassword>
    local tmp
    mkdir -p "$(dirname "$SS_CONF")"
    tmp="$SS_CONF.new.$$"
    ( umask 077; printf 'DEVID=%s\nDEVPASSWORD=%s\nSSID=%s\nSSPASSWORD=%s\n' "$@" > "$tmp" ) && chmod 600 "$tmp" && mv -f "$tmp" "$SS_CONF"
}
ss_ask() {   # ss_ask <var> <title> <text> <hidden 0|1> [<default>]
    local -n out="$1"
    local v
    while true; do
        if [ "$4" -eq 1 ]; then v="$(tui_password "$2" "$3")" || return 1
        else v="$(tui_input "$2" "$3" "${5:-}")" || return 1; fi
        v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
        [ -n "$v" ] && [[ "$v" != *$'\n'* ]] && { out="$v"; return 0; }
        tui_msg "$2" "It can't be empty."
    done
}

ss_set_dev() {
    local id pw
    ss_ask id "Developer credentials" "Curator's ScreenScraper developer ID (devid).

ScreenScraper gives these to the developer of a scraper: after your developer account was created, log out and back in on screenscraper.fr; the link to your developer area is under your user name. They're saved in $(tui_tilde "$SS_CONF"), only readable by you." 0 "$(ss_get DEVID)" || return
    ss_ask pw "Developer credentials" "Developer password (devpassword) for $id:" 1 || return
    ss_save "$id" "$pw" "$(ss_get SSID)" "$(ss_get SSPASSWORD)"
    ss_check
}
ss_set_account() {
    local id pw
    [ -n "$(ss_get DEVID)" ] || { tui_msg "ScreenScraper account" "Set the developer credentials first."; return; }
    ss_ask id "ScreenScraper account" "Your ScreenScraper user name. Your account level sets how many games a day you can scrape and how fast (without it, the anonymous limits apply)." 0 "$(ss_get SSID)" || return
    ss_ask pw "ScreenScraper account" "Password for $id:" 1 || return
    ss_save "$(ss_get DEVID)" "$(ss_get DEVPASSWORD)" "$id" "$pw"
    ss_check
}
ss_check() {
    local out
    tui_info "ScreenScraper

Checking the login..."
    out="$("$SCRAPE_SH" account 2>&1)"
    tui_msg "ScreenScraper login" "$out"
}
ss_remove() {
    local choice
    [ -f "$SS_CONF" ] || { tui_msg "Remove login" "No login is saved."; return; }
    if [ -n "$(ss_get SSID)" ]; then
        choice="$(tui_menu "Remove login" "What should be removed from $(tui_tilde "$SS_CONF")?" \
            "account" "Your ScreenScraper account ($(ss_get SSID)); keep the developer credentials" \
            "all"     "Everything: account and developer credentials (deletes the file)")" || return
    else
        tui_yesno "Remove login" "Delete the developer credentials ($(tui_tilde "$SS_CONF"))?" "Delete" "Cancel" || return
        choice=all
    fi
    case "$choice" in
        account) ss_save "$(ss_get DEVID)" "$(ss_get DEVPASSWORD)" "" ""; tui_msg "Remove login" "Your account was removed; the developer credentials stay." ;;
        all)     rm -f "$SS_CONF"; tui_msg "Remove login" "The login was deleted." ;;
    esac
}

scrape_systems() {   # SCRAPE_SYS: systems that have a folder in the ROM folder
    local s
    SCRAPE_SYS=()
    discover_systems
    for s in "${SYSTEMS[@]}"; do [ -d "$(rom_dir)/$s" ] && SCRAPE_SYS+=("$s"); done
}
scrape_args() {
    SCRAPE_ARGS=(-r "$(rom_dir)" -H "$(data_dir)" --media "$SCRAPE_MEDIA" --region "$SCRAPE_REGION" --lang "$SCRAPE_LANG")
    [ "$SCRAPE_OVERWRITE" -eq 1 ] && SCRAPE_ARGS+=(--overwrite)
}

scrape_media_menu() {
    local m on picked
    local -a items=()
    for m in covers backcovers 3dboxes physicalmedia marquees screenshots titlescreens fanart miximages videos manuals; do
        on=off; [[ ",$SCRAPE_MEDIA," == *",$m,"* ]] && on=on
        items+=("$m" "$(case "$m" in
            covers) echo "Box art (front)" ;; backcovers) echo "Box art (back)" ;; 3dboxes) echo "3D box" ;;
            physicalmedia) echo "Cartridge / disc" ;; marquees) echo "Logo (wheel)" ;; screenshots) echo "Screenshot" ;;
            titlescreens) echo "Title screen" ;; fanart) echo "Fan art" ;; miximages) echo "Mix image (box, screen and logo)" ;;
            videos) echo "Video (a few MB each)" ;; manuals) echo "Manual (PDF, large)" ;; esac)" "$on")
    done
    picked="$(tui_checklist "Media to download" "Space ticks or unticks; Enter saves." "${items[@]}")" || return
    SCRAPE_MEDIA="$(printf '%s' "$picked" | paste -sd, -)"; SCRAPE_MEDIA="${SCRAPE_MEDIA:-none}"
    save_settings
}

scrape_fix() {   # scrape_fix <system> - pick the game for unmatched entries
    local s="$1" e id tmp
    local -a items=()
    tmp="$(mktemp)"
    scrape_args
    "$SCRAPE_SH" -n "${SCRAPE_ARGS[@]}" "$s" > "$tmp" 2>&1
    while IFS= read -r e; do items+=("$e" ""); done < <(sed -n 's/^  \(.*\): would look up .*/\1/p' "$tmp")
    rm -f "$tmp"
    [ "${#items[@]}" -gt 0 ] || { tui_msg "Pick a game" "Every $s game has been found on ScreenScraper."; return; }
    e="$(tui_menu "Pick a game: $s" "Games not found on ScreenScraper yet. Pick one, then give its ScreenScraper game number: search for it on screenscraper.fr, and the number is in the game page's address (gameid=...)." "${items[@]}")" || return
    while true; do
        id="$(tui_input "Pick a game: $e" "ScreenScraper game number for $e:")" || return
        [[ "$id" =~ ^[0-9]+$ ]] && break
        tui_msg "Pick a game" "That's not a number."
    done
    run_job "Scrape $e" scrape "$SCRAPE_SH" "${SCRAPE_ARGS[@]}" --only "$e" --id "$e=$id" "$s"
}

scrape_screen() {
    local choice dev acc s
    while true; do
        scrape_systems
        dev="$(ss_get DEVID)"; acc="$(ss_get SSID)"
        local -a items=(
            "dev"      "Developer credentials: $([ -n "$dev" ] && echo "set ($dev)" || echo "not set (needed)")"
            "account"  "ScreenScraper account: $([ -n "$acc" ] && echo "$acc" || echo "not set (anonymous limits)")"
            "check"    "   Check the login (your limits and today's use)"
            "remove"   "   Remove the login"
            "media"    "Media:    ${SCRAPE_MEDIA//,/, }"
            "region"   "Region:   $SCRAPE_REGION (names, dates and media; else world, us, eu, jp)"
            "lang"     "Language: $SCRAPE_LANG (descriptions and genres; else en)"
            "over"     "Existing: $([ "$SCRAPE_OVERWRITE" -eq 1 ] && echo "replaced by what ScreenScraper has" || echo "kept (only missing fields and media are filled in)")"
            "preview"  ">> Preview: the games, and which are looked up (nothing is asked or changed)"
            "run"      ">> Scrape ${SCRAPE_SYS[*]:-(no system folder yet)}"
            "fix"      "   Pick the game for one ScreenScraper didn't match"
            "logs"     "   Logs of past runs")
        choice="$(tui_menu "Scrape" "Game descriptions, ratings, dates, box art, screenshots and logos from ScreenScraper (screenscraper.fr), for the games in ES-DE's ROM folder $(tui_tilde "$(rom_dir)"). What's found is kept, so running it again only asks about new games. Quit ES-DE first: it rewrites gamelists when it exits." "${items[@]}")" || return
        scrape_args
        case "$choice" in
            dev)     ss_set_dev ;;
            account) ss_set_account ;;
            check)   [ -n "$dev" ] && ss_check || tui_msg "Check the login" "Set the developer credentials first." ;;
            remove)  ss_remove ;;
            media)   scrape_media_menu ;;
            region)  s="$(tui_input "Region" "Preferred region code: us, eu, jp, wor (world), fr, de, uk, au, kr, ..." "$SCRAPE_REGION")" || continue
                     [[ "$s" =~ ^[a-z]{2,3}$ ]] && { SCRAPE_REGION="$s"; save_settings; } || tui_msg "Region" "Use a short code such as us or eu." ;;
            lang)    s="$(tui_input "Language" "Preferred language code: en, fr, de, es, it, pt, ja, ..." "$SCRAPE_LANG")" || continue
                     [[ "$s" =~ ^[a-z]{2}$ ]] && { SCRAPE_LANG="$s"; save_settings; } || tui_msg "Language" "Use a two-letter code such as en." ;;
            over)    SCRAPE_OVERWRITE=$((1 - SCRAPE_OVERWRITE)); save_settings ;;
            preview) [ "${#SCRAPE_SYS[@]}" -gt 0 ] || { tui_msg "Scrape" "No system folder in $(tui_tilde "$(rom_dir)") yet (ROMs screen)."; continue; }
                     show_preview "Scrape preview" "$SCRAPE_SH" -n "${SCRAPE_ARGS[@]}" "${SCRAPE_SYS[@]}" ;;
            run)
                [ -n "$dev" ] || { tui_msg "Scrape" "Set the developer credentials first."; continue; }
                [ "${#SCRAPE_SYS[@]}" -gt 0 ] || { tui_msg "Scrape" "No system folder in $(tui_tilde "$(rom_dir)") yet (ROMs screen)."; continue; }
                if esde_running; then tui_msg "Scrape" "ES-DE is running: quit it first, so it doesn't overwrite the gamelists when it exits."; continue; fi
                run_job "Scrape" scrape "$SCRAPE_SH" "${SCRAPE_ARGS[@]}" "${SCRAPE_SYS[@]}" ;;
            fix)
                [ -n "$dev" ] || { tui_msg "Scrape" "Set the developer credentials first."; continue; }
                for s in "${SCRAPE_SYS[@]}"; do scrape_fix "$s"; done ;;
            logs)    logs_menu "Scrape logs" scrape ;;
        esac
    done
}

launch_esde() {
    local app; app="$(esde_appimage)"
    [ -n "$app" ] || { tui_msg "Launch" "ES-DE isn't installed yet: see Install."; return; }
    clear
    echo "Starting ES-DE ($(tui_tilde "$app"))... it runs until you quit it."
    if [ -n "$DATA_DIR" ]; then ESDE_APPDATA_DIR="$(data_dir)" "$app"; else "$app"; fi
    tui_pause
}

main() {
    load_settings
    TMPF="$(mktemp)"; trap 'rm -f "$TMPF"' EXIT
    local choice app quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        app="$(esde_appimage)"
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "ES-DE" "ES-DE (EmulationStation Desktop Edition) is a front end that lists your games by system and launches them in emulators.
ES-DE: $([ -n "$app" ] && tui_tilde "$app" || echo "not installed")   ROM folder: $(tui_tilde "$(rom_dir)")" \
            "Setup"     "App folder, ES-DE data folder, ROM folder, logs" \
            "Install"   "Install or update ES-DE; add emulator AppImages" \
            "ROMs"      "ROM folders: one entry per game, from your game folders" \
            "Emulators" "Each system's default emulator: download, set up, update" \
            "Cache"     "Merged games: size limit, space-saving mode, clear" \
            "Gamelists" "Name games, link game folders, hide updates and DLC" \
            "Scrape"    "Descriptions, ratings, box art and screenshots from ScreenScraper" \
            "Launch"    "Start ES-DE" \
            "Uninstall" "Remove ES-DE and undo this tool's setup")" || break
        case "$choice" in
            Setup)     setup_screen ;;
            Install)   install_screen ;;
            ROMs)      roms_screen ;;
            Emulators) emulators_screen ;;
            Cache)     cache_screen ;;
            Gamelists) gamelists_screen ;;
            Scrape)    scrape_screen ;;
            Launch)    launch_esde ;;
            Uninstall) uninstall_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

if [ "${1:-}" = --play ]; then
    shift; load_settings
    hd=(); [ -n "$DATA_DIR" ] && hd=(-H "$DATA_DIR")
    exec bash "$ESDE_TOOL_DIR/esde-play.sh" -d "$APP_DIR" "${hd[@]}" "$@"
fi
main
