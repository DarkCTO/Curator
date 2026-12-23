#!/usr/bin/env bash
# curator-tool-name: NES
# curator-tool-desc: Nintendo Entertainment System: verify games against No-Intro, check headers, rename
# curator-tool-games: yes
# curator-esde-system: nes
#
# tui.sh - menu for the NES tool.
#
#   Setup    games folder, the No-Intro list (download, import, status), logs
#   Browse   your games by title (nes-scan.sh): pick one for its files,
#            check them (header, mapper, checksums, No-Intro match) and
#            rename them to their No-Intro names
#   Verify   the whole games folder against the No-Intro list (a report)
#   Rename   rename every verified game to its No-Intro name (preview first)
#   Compress zip every game as No-Intro sets have it: a TorrentZip holding
#            just the ROM, so the zip matches too (nes-compress.sh)
#   Decompress  unzip every game (nes-decompress.sh)
#   Group    put the regional versions of each game (No-Intro's
#            Parent/Clone list) into one folder (nes-group.sh)
#   Ungroup  move them back (nes-ungroup.sh)
#
# Curator's Games screen calls it non-interactively too (see Curator's
# README, "Games"):
#   tui.sh --scan <dir>...                         nes-scan.sh --curator
#   tui.sh --game <id> <name> <summary> <file>...  the menu for one game;
#                                                  exits 10 if files changed
#   tui.sh --games-dir                             prints the games folder
# "curator-esde-system: nes" tells the ES-DE tool this tool's games are
# ES-DE's nes system.
#
# Settings: ${XDG_CONFIG_HOME:-~/.config}/curator/nintendo-nes.conf (nes.conf
# before the tool was renamed: still read). Logs: tools/nintendo-nes/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/tui.sh"
source "$NES_DIR/lib/nes.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Tools > NES"
else
    STANDALONE=1; TUI_BACKTITLE="NES"
fi
SCAN_SH="$NES_DIR/nes-scan.sh"
CHECK_SH="$NES_DIR/nes-check.sh"
RENAME_SH="$NES_DIR/nes-rename.sh"
COMPRESS_SH="$NES_DIR/nes-compress.sh"
DECOMPRESS_SH="$NES_DIR/nes-decompress.sh"
GROUP_SH="$NES_DIR/nes-group.sh"
UNGROUP_SH="$NES_DIR/nes-ungroup.sh"
FILTER_SH="$NES_DIR/nes-filter.sh"
UNFILTER_SH="$NES_DIR/nes-unfilter.sh"
DAT_SH="$NES_DIR/nes-dat.sh"
LOG_DIR="$NES_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/nintendo-nes.conf"
GAMES_DIR=""
FILTER_TAGS=""      # the tags last ticked in Filter, "|"-separated ("-": none)
FILTER_LATEST=""    # 1: keep only the latest revision; 0: don't ("": never chosen)
FILTER_ONE=""       # 1: one version of each game (1G1R)
FILTER_PREFER="USA, World, Europe, En, Japan"   # 1G1R: the tags to keep first, in order
LIB_CHANGED=0

load_settings() {
    [ -f "$CONF" ] || [ ! -f "$CONF_DIR/nes.conf" ] || cp "$CONF_DIR/nes.conf" "$CONF"
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            GAMES_DIR) GAMES_DIR="$value" ;;
            FILTER_TAGS) FILTER_TAGS="$value" ;;
            FILTER_LATEST) FILTER_LATEST="$value" ;;
            FILTER_ONE) FILTER_ONE="$value" ;;
            FILTER_PREFER) [ -n "$value" ] && FILTER_PREFER="$value" ;;
        esac
    done < "$CONF"
}
save_settings() {
    mkdir -p "$CONF_DIR"
    {
        printf 'GAMES_DIR=%s\n' "$GAMES_DIR"
        [ -z "$FILTER_TAGS" ] || printf 'FILTER_TAGS=%s\n' "$FILTER_TAGS"
        [ -z "$FILTER_LATEST" ] || printf 'FILTER_LATEST=%s\n' "$FILTER_LATEST"
        [ -z "$FILTER_ONE" ] || printf 'FILTER_ONE=%s\n' "$FILTER_ONE"
        printf 'FILTER_PREFER=%s\n' "$FILTER_PREFER"
    } > "$CONF"
}
# system_subdir <folder> <system> - the system's own folder inside a main
# ROM folder: a subfolder named after its ES-DE system (<name> in ES-DE's
# es_systems.xml), any case, directly inside or one level down (ROMS/nes,
# ROMS/Nintendo/nes); the folder itself when it's named so. Fails if none.
system_subdir() {
    local root="${1%/}" sys="$2" d depth
    [ -d "$root" ] || return 1
    [ "$(basename "$root" | tr 'A-Z' 'a-z')" = "$sys" ] && { printf '%s' "$root"; return 0; }
    for depth in 1 2; do
        d="$(find -L "$root" -mindepth "$depth" -maxdepth "$depth" -type d -iname "$sys" ! -path '*/.*' -print 2>/dev/null | LC_ALL=C sort | head -n1)"
        [ -n "$d" ] && { printf '%s' "$d"; return 0; }
    done
    return 1
}

# games_dir - the games folder (this tool's, else Curator's), narrowed to
# its nes subfolder when it's a main ROM folder holding one
games_dir() {
    local d="" sub
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"; elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"; fi
    d="${d/#\~/$HOME}"
    [ -n "$d" ] || return 0
    if sub="$(system_subdir "$d" nes)"; then printf '%s' "$sub"; else printf '%s' "$d"; fi
}
dat_label() {
    if nes_dat_ready 2>/dev/null; then echo "No-Intro list $(nes_dat_version)"; else echo "no No-Intro list yet (downloaded before verifying)"; fi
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
    local prog; prog="$(mktemp)"; rm -f "$prog"
    tui_status_start "$prog" "$title:"
    CURATOR_PROGRESS="$prog" "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    tui_status_stop; rm -f "$prog" "$prog.part"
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
need_games_dir() {
    local g; g="$(games_dir)"
    if [ -z "$g" ] || [ ! -d "$g" ]; then
        tui_msg "NES" "Choose your games folder first (Setup)."; return 1
    fi
}

# ---------------------------------------------------------------- one game

game_menu() {   # game_menu <id> <name> <summary> <file>...
    local id="$1" name="$2" summary="$3" choice f
    shift 3
    local -a files=("$@") items=()
    while true; do
        items=(); tui_game_items items   # Curator's (Play...), first
        items+=("check" "Check: header, mapper, checksums, No-Intro match" "rename" "Rename to the No-Intro name"
                "zips" "Zip check: TorrentZip? the ROM against No-Intro's checksums"
                "compress" "Compress: zip it as No-Intro sets have it (TorrentZip)"
                "decompress" "Decompress: unzip it")
        local nf=0 nk=0
        for f in "${files[@]}"; do if [[ "$f" == */filtered/* ]]; then nf=$((nf + 1)); else nk=$((nk + 1)); fi; done
        [ "$nk" -gt 0 ] && items+=("filter" "Filter it: move it into filtered/, out of the front ends")
        [ "$nf" -gt 0 ] && items+=("unfilter" "Unfilter it: put it back (it's in filtered/)")
        for f in "${files[@]}"; do items+=("$f" "  $(basename "$f")"); done
        choice="$(tui_menu "$name" "$summary
$(dat_label)" "${items[@]}")" || return 0
        case "$choice" in
            @*)     tui_game_pick "$choice" && { GAME_PICKED=1; return 0; } ;;
            check)  show_preview "$name: check" "$CHECK_SH" "${files[@]}" ;;
            rename)
                show_preview "$name: rename preview" "$RENAME_SH" -n "${files[@]}"
                tui_yesno "Rename" "Rename as previewed?" "Rename" "Cancel" || continue
                run_job "Rename" rename "$RENAME_SH" "${files[@]}"
                LIB_CHANGED=1; return 0 ;;
            zips) show_preview "$name: zip check" "$COMPRESS_SH" --check "${files[@]}" ;;
            filter|unfilter)
                need_games_dir || continue
                local -a sel=()
                for f in "${files[@]}"; do
                    if [ "$choice" = filter ]; then [[ "$f" == */filtered/* ]] || sel+=("$f")
                    else [[ "$f" == */filtered/* ]] && sel+=("$f"); fi
                done
                if [ "$choice" = filter ]; then
                    show_preview "$name: filter preview" "$FILTER_SH" -n --files "$(games_dir)" "${sel[@]}"
                    tui_yesno "Filter" "Move it into filtered/ as previewed? Unfilter puts it back." "Filter" "Cancel" || continue
                    run_job "Filter" filter "$FILTER_SH" --files "$(games_dir)" "${sel[@]}"
                else
                    show_preview "$name: unfilter preview" "$UNFILTER_SH" -n "$(games_dir)" "${sel[@]}"
                    tui_yesno "Unfilter" "Put it back as previewed?" "Unfilter" "Cancel" || continue
                    run_job "Unfilter" unfilter "$UNFILTER_SH" "$(games_dir)" "${sel[@]}"
                fi
                LIB_CHANGED=1; return 0 ;;
            compress|decompress)
                local sh="$COMPRESS_SH"; [ "$choice" = decompress ] && sh="$DECOMPRESS_SH"
                show_preview "$name: $choice preview" "$sh" -n "${files[@]}"
                tui_yesno "${choice^}" "${choice^} as previewed?" "${choice^}" "Cancel" || continue
                run_job "${choice^}" "$choice" "$sh" "${files[@]}"
                LIB_CHANGED=1; return 0 ;;
            *) show_preview "$(basename "$choice")" "$CHECK_SH" "$choice" ;;
        esac
    done
}

# ---------------------------------------------------------------- screens

# filter_screen - tick the tags (and older revisions) to move into filtered/
FILTER_FIRST=(Pirate Beta Proto Demo Sample Alpha Promo Kiosk Unl Aftermarket Program "[b]" "[BIOS]")
FILTER_DEFAULT="Pirate|Beta|Proto|Demo|Sample|Alpha"
filter_screen() {
    need_games_dir || return
    local g tmp sel t c revn onen on picked pref hint
    local -a items=() args=()
    local -A CNT=() SEEN=()
    g="$(games_dir)"; tmp="$(mktemp)"
    tui_run_gauge "Filter" "Reading the tags in $(tui_tilde "$g")..." "$tmp" "$FILTER_SH" --list --prefer "$FILTER_PREFER" "$g"
    while IFS=$'\t' read -r t c; do [ -n "$t" ] && [[ "$c" =~ ^[0-9]+$ ]] && CNT[$t]="$c"; done < "$tmp"
    revn="${CNT[@rev]:-0}"; onen="${CNT[@one]:-0}"; unset 'CNT[@rev]' 'CNT[@one]'
    [ "${#CNT[@]}" -gt 0 ] || [ "$revn" -gt 0 ] || { rm -f "$tmp"; tui_msg "Filter" "No games with tags in $(tui_tilde "$g") (or nothing left to filter)."; return; }
    picked="${FILTER_TAGS:-$FILTER_DEFAULT}"
    on() { case "|$picked|" in *"|$1|"*) echo ON ;; *) echo OFF ;; esac; }
    items+=("@one" "One game, one ROM (1G1R): one version of each game, by your order, next ($onen file(s) with: $FILTER_PREFER)" "$([ "${FILTER_ONE:-0}" = 1 ] && echo ON || echo OFF)")
    items+=("@latest" "Older revisions: keep just the latest of each game ($revn file(s))" "$([ "${FILTER_LATEST:-1}" = 1 ] && echo ON || echo OFF)")
    for t in "${FILTER_FIRST[@]}"; do
        [ -n "${CNT[$t]:-}" ] || continue
        items+=("$t" "$(printf '%s file(s)' "${CNT[$t]}")" "$(on "$t")"); SEEN[$t]=1
    done
    while IFS=$'\t' read -r c t; do
        [ -n "${SEEN[$t]:-}" ] && continue
        items+=("$t" "$(printf '%s file(s)' "$c")" "$(on "$t")")
    done < <(for t in "${!CNT[@]}"; do printf '%s\t%s\n' "${CNT[$t]}" "$t"; done | sort -t$'\t' -k1,1nr -k2,2)
    rm -f "$tmp"
    sel="$(tui_checklist "Filter" "Games whose No-Intro name has a ticked tag go into $(tui_tilde "$g")/filtered/, out of the front ends (Curator still lists them; Unfilter puts them back). Any ticked tag is enough: ticking Japan also takes \"(Japan, USA)\"." "${items[@]}")" || return
    FILTER_LATEST=0; FILTER_ONE=0; FILTER_TAGS=""
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        case "$t" in
            @latest) FILTER_LATEST=1; args+=(--latest) ;;
            @one) FILTER_ONE=1 ;;
            *) FILTER_TAGS+="${FILTER_TAGS:+|}$t"; args+=(--tag "$t") ;;
        esac
    done <<< "$sel"
    if [ "$FILTER_ONE" -eq 1 ]; then
        # the order: the region and language tags here, most files first, as a hint
        hint="$(for t in "${!CNT[@]}"; do case "$t" in USA|Europe|Japan|World|Asia|Korea|China|Taiwan|Brazil|Australia|Canada|France|Germany|Spain|Italy|Netherlands|Sweden|Russia|UK|Hong\ Kong|Scandinavia|En|Ja|Fr|De|Es|It|Nl|Sv|Pt|Ru|Ko|Zh) printf '%s\t%s\n' "${CNT[$t]}" "$t" ;; esac; done | sort -t$'\t' -k1,1nr | cut -f2 | head -16 | paste -sd, | sed 's/,/, /g')"
        pref="$(tui_input "One game, one ROM" "What is one game: retool's clone lists (hand-made: Tengen's Tetris isn't Nintendo's), else No-Intro's Parent/Clone list. The one kept, as retool chooses: a release before a Beta/Proto/Demo or Pirate; then the tag earliest in this list; then the original before a rerelease (Virtual Console, a collection), licensed before unlicensed, the newest revision. A game with none of these tags still keeps one version.

Tags here: $hint

Your order, comma-separated:" "$FILTER_PREFER")" || return
        [ -n "${pref// /}" ] && FILTER_PREFER="$pref"
        args+=(--one --prefer "$FILTER_PREFER")
    fi
    [ -n "$FILTER_TAGS" ] || FILTER_TAGS="-"
    save_settings
    [ "${#args[@]}" -gt 0 ] || { tui_msg "Filter" "Nothing ticked: nothing to filter."; return; }
    show_preview "Filter preview" "$FILTER_SH" -n "${args[@]}" "$g"
    tui_yesno "Filter" "Move the files as previewed into $(tui_tilde "$g")/filtered/? Unfilter puts them back." "Filter" "Cancel" || return
    run_job "Filter" filter "$FILTER_SH" "${args[@]}" "$g"
}

# unfilter_screen - put filtered games back: all, or those filtered for some reasons
unfilter_screen() {
    need_games_dir || return
    local g tmp sel t c n=0 all=1
    local -a items=() args=()
    g="$(games_dir)"; tmp="$(mktemp)"
    "$UNFILTER_SH" --list "$g" > "$tmp" 2>/dev/null
    while IFS=$'\t' read -r t c; do [ -n "$t" ] && { items+=("$t" "$c file(s)" ON); n=$((n + 1)); }; done < <(sort -t$'\t' -k2,2nr "$tmp")
    rm -f "$tmp"
    [ "$n" -gt 0 ] || { tui_msg "Unfilter" "Nothing is filtered in $(tui_tilde "$g")."; return; }
    sel="$(tui_checklist "Unfilter" "Put back the games filtered for the ticked reasons (to their place in $(tui_tilde "$g")). A file filtered for two reasons comes back when either is ticked." "${items[@]}")" || return
    [ -n "$sel" ] || return
    [ "$(grep -c . <<< "$sel")" -eq "$n" ] || all=0
    if [ "$all" -eq 0 ]; then while IFS= read -r t; do [ -n "$t" ] && args+=(--tag "$t"); done <<< "$sel"; fi
    show_preview "Unfilter preview" "$UNFILTER_SH" -n "${args[@]+"${args[@]}"}" "$g"
    tui_yesno "Unfilter" "Put the files back as previewed?" "Unfilter" "Cancel" || return
    run_job "Unfilter" unfilter "$UNFILTER_SH" "${args[@]+"${args[@]}"}" "$g"
}

browse_screen() {
    local g tmp choice i
    need_games_dir || return
    g="$(games_dir)"
    while true; do
        tmp="$(mktemp)"
        tui_run_gauge "Browse" "Reading the NES games in $(tui_tilde "$g")..." "$tmp" "$SCAN_SH" --curator "$g"
        local -a ids=() names=() sums=() items=()
        declare -A FILES=()
        while IFS=$'\t' read -r kind a b c; do
            case "$kind" in
                GROUP) ids+=("$a"); names+=("$b"); sums+=("$c") ;;
                FILE)  FILES[$a]+="$b"$'\n' ;;
            esac
        done < "$tmp"
        rm -f "$tmp"
        [ "${#ids[@]}" -gt 0 ] || { tui_msg "Browse" "No NES games found in $(tui_tilde "$g")."; return; }
        for i in "${!ids[@]}"; do items+=("$((i + 1))" "$(printf '%s  [%s]' "${names[i]}" "${sums[i]}")"); done
        choice="$(tui_menu "Browse: ${#ids[@]} game(s)" "$(tui_tilde "$g") - $(dat_label)" "${items[@]}")" || return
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
        choice="$(tui_menu "Setup" "Settings: $(tui_tilde "$CONF")
The No-Intro list is kept in $(tui_tilde "$NES_DATA")" \
            "folder" "Games folder: $(if [ -n "$GAMES_DIR" ]; then tui_tilde "$GAMES_DIR"; elif [ -n "$(games_dir)" ]; then echo "$(tui_tilde "$(games_dir)") (Curator's)"; else echo "not set"; fi)" \
            "dat"    "No-Intro list: $(dat_label | sed 's/^No-Intro list //') - check for a newer one now (also done before every verify)" \
            "import" "Use a No-Intro DAT you downloaded (clrmamepro format)" \
            "logs"   "Logs of past runs")" || return
        case "$choice" in
            folder) d="$(tui_pick_dir "Your games folder" "${GAMES_DIR:-$(games_dir)}")" && { GAMES_DIR="$d"; save_settings; } ;;
            dat)    run_job "No-Intro list" dat "$DAT_SH" update ;;
            import) f="$(tui_pick_file "The No-Intro NES DAT" "$HOME/Downloads/")" && run_job "No-Intro list" dat "$DAT_SH" import "$f" ;;
            logs)   logs_menu ;;
        esac
    done
}

main() {
    load_settings
    local choice quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "NES" "Nintendo Entertainment System games: verified against the No-Intro list, headers checked, named properly.
Games folder: $(if [ -n "$(games_dir)" ]; then tui_tilde "$(games_dir)"; else echo "not set yet (Setup)"; fi) - $(dat_label)" \
            "Setup"  "Games folder, No-Intro list, logs" \
            "Browse" "Your games by title: check, rename" \
            "Verify" "Verify every game against the No-Intro list (a report)" \
            "Rename" "Rename every known game to its No-Intro name" \
            "Compress"   "Zip every game as No-Intro sets have it (TorrentZip, just the ROM)" \
            "Zips"       "Check the zips: TorrentZip, and each ROM against No-Intro's checksums" \
            "Decompress" "Unzip every game" \
            "Group"      "Put the regional versions of each game into one folder" \
            "Ungroup"    "Move them back out of those folders" \
            "Filter"     "Move games you don't want (Pirate, Beta, older revisions...) into filtered/" \
            "Unfilter"   "Put filtered games back")" || break
        case "$choice" in
            Setup)  setup_screen ;;
            Filter) filter_screen ;;
            Unfilter) unfilter_screen ;;
            Browse) browse_screen ;;
            Verify)
                need_games_dir || continue
                run_job "Verify" verify "$SCAN_SH" "$(games_dir)" ;;
            Rename)
                need_games_dir || continue
                show_preview "Rename preview" "$RENAME_SH" -n "$(games_dir)"
                tui_yesno "Rename" "Rename the games in $(tui_tilde "$(games_dir)") as previewed? Nothing is overwritten." "Rename" "Cancel" || continue
                run_job "Rename" rename "$RENAME_SH" "$(games_dir)" ;;
            Zips)
                need_games_dir || continue
                show_preview "Zips: how they stand against No-Intro" "$COMPRESS_SH" --check "$(games_dir)" ;;
            Compress|Decompress|Group|Ungroup)
                need_games_dir || continue
                local sh what
                case "$choice" in
                    Compress)   sh="$COMPRESS_SH";   what="Zip the games in $(tui_tilde "$(games_dir)") as previewed? Each new zip is checked before the old file is removed." ;;
                    Decompress) sh="$DECOMPRESS_SH"; what="Unzip the games in $(tui_tilde "$(games_dir)") as previewed? Each ROM is checked before its zip is removed." ;;
                    Group)      sh="$GROUP_SH";      what="Move the files as previewed? Ungroup moves them back." ;;
                    Ungroup)    sh="$UNGROUP_SH";    what="Move the files back as previewed?" ;;
                esac
                show_preview "$choice preview" "$sh" -n "$(games_dir)"
                tui_yesno "$choice" "$what" "$choice" "Cancel" || continue
                run_job "$choice" "${choice,,}" "$sh" "$(games_dir)" ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

case "${1:-}" in
    --scan)
        shift
        # a main ROM folder: just its nes subfolder, if it has one
        dirs=(); for a in "$@"; do if sub="$(system_subdir "$a" nes)"; then dirs+=("$sub"); else dirs+=("$a"); fi; done
        exec "$SCAN_SH" --curator "${dirs[@]}" ;;
    --games-dir) load_settings; games_dir; echo; exit 0 ;;
    --game)
        shift
        [ $# -ge 4 ] || { echo "usage: tui.sh --game <id> <name> <summary> <file>..." >&2; exit 1; }
        tui_require; load_settings
        [ "$STANDALONE" -eq 0 ] && TUI_BACKTITLE="Curator > Games"
        game_menu "$@"
        [ "${GAME_PICKED:-0}" -eq 1 ] && exit 20   # one of Curator's items (Play)
        [ "$STANDALONE" -eq 1 ] && clear
        [ "$LIB_CHANGED" -eq 1 ] && exit 10
        exit 0 ;;
esac
tui_require
main
