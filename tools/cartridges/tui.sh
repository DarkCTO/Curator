#!/usr/bin/env bash
# curator-tool-name: Cartridges
# curator-tool-desc: Game Boy, GBA, N64, Mega Drive, Master System, PC Engine, Atari, WonderSwan and more: verify against No-Intro, rename, zip, 1G1R
# curator-tool-games: yes
# curator-esde-system: gb
# curator-esde-system: gbc
# curator-esde-system: gba
# curator-esde-system: n64
# curator-esde-system: nds
# curator-esde-system: virtualboy
# curator-esde-system: pokemini
# curator-esde-system: megadrive
# curator-esde-system: genesis
# curator-esde-system: mastersystem
# curator-esde-system: gamegear
# curator-esde-system: sg-1000
# curator-esde-system: sega32x
# curator-esde-system: pcengine
# curator-esde-system: tg16
# curator-esde-system: supergrafx
# curator-esde-system: atari2600
# curator-esde-system: atari5200
# curator-esde-system: atari7800
# curator-esde-system: atarilynx
# curator-esde-system: ngp
# curator-esde-system: ngpc
# curator-esde-system: wonderswan
# curator-esde-system: wonderswancolor
# curator-esde-system: colecovision
# curator-esde-system: intellivision
# curator-esde-system: vectrex
# curator-esde-system: msx1
# curator-esde-system: msx2
# curator-esde-system: gamecom
#
# tui.sh - menu for the cartridges tool: the cartridge and handheld
# systems in systems.tsv (NES and SNES have their own tools).
#
# Your games folder is a main ROM folder with a subfolder per system, named
# as ES-DE names them (ROMS/gb, ROMS/gba, ROMS/megadrive...: see
# systems.tsv), or one system's folder. The menu works on every system it
# finds there, or on the one you pick (System).
#
#   Setup    games folder, the No-Intro lists (download, import, status), logs
#   System   all systems, or one
#   Browse   your games by title (cart-scan.sh): pick one for its files,
#            check them (header, checksums, No-Intro match), rename them
#   Verify   the games against the No-Intro lists (a report)
#   Rename   rename every verified game to its No-Intro name (preview first)
#   Compress zip every game as No-Intro sets have it: a TorrentZip holding
#            just the ROM (cart-compress.sh); Decompress undoes it
#   Group    put the regional versions of each game (No-Intro's
#            Parent/Clone list) into one folder (cart-group.sh); Ungroup
#   Filter   move games you don't want into filtered/ (one system at a time)
#
# Curator's Games screen calls it non-interactively too (see Curator's
# README, "Games"):
#   tui.sh --scan <dir>...                         cart-scan.sh --curator
#   tui.sh --game <id> <name> <summary> <file>...  the menu for one game
#                                                  (id: <system>/<crc>);
#                                                  exits 10 if files changed
#   tui.sh --games-dir                             prints the games folder
# The "curator-esde-system" lines tell the ES-DE tool which systems' games
# this tool has; a game's system is the start of its id.
#
# Settings: ${XDG_CONFIG_HOME:-~/.config}/curator/cartridges.conf. Logs:
# tools/cartridges/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

CART_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$CART_DIR/lib/tui.sh"
source "$CART_DIR/lib/cart.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Tools > Cartridges"
else
    STANDALONE=1; TUI_BACKTITLE="Cartridges"
fi
SCAN_SH="$CART_DIR/cart-scan.sh"
CHECK_SH="$CART_DIR/cart-check.sh"
RENAME_SH="$CART_DIR/cart-rename.sh"
COMPRESS_SH="$CART_DIR/cart-compress.sh"
DECOMPRESS_SH="$CART_DIR/cart-decompress.sh"
GROUP_SH="$CART_DIR/cart-group.sh"
UNGROUP_SH="$CART_DIR/cart-ungroup.sh"
FILTER_SH="$CART_DIR/cart-filter.sh"
UNFILTER_SH="$CART_DIR/cart-unfilter.sh"
DAT_SH="$CART_DIR/cart-dat.sh"
LOG_DIR="$CART_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/cartridges.conf"
GAMES_DIR=""
SYSTEM=""          # the system the menu works on ("": every one found)
FILTER_TAGS=""      # the tags last ticked in Filter, "|"-separated ("-": none)
FILTER_LATEST=""    # 1: keep only the latest revision; 0: don't ("": never chosen)
FILTER_ONE=""       # 1: one version of each game (1G1R)
FILTER_PREFER="USA, World, Europe, En, Japan"   # 1G1R: the tags to keep first, in order
LIB_CHANGED=0

load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            GAMES_DIR) GAMES_DIR="$value" ;;
            SYSTEM) cart_known "$value" && SYSTEM="$value" ;;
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
        printf 'SYSTEM=%s\n' "$SYSTEM"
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

# games_dir - the games folder: this tool's, else Curator's
games_dir() {
    local d=""
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"; elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"; fi
    printf '%s' "${d/#\~/$HOME}"
}

# found_systems - the systems in the games folder: "system<TAB>folder"
# lines (the folder itself when it's one system's), just the one picked in
# System if there is one
found_systems() {
    local g s d
    g="$(games_dir)"; [ -d "$g" ] || return 0
    if s="$(cart_system_of "$g")"; then
        [ -z "$SYSTEM" ] || [ "$SYSTEM" = "$s" ] && printf '%s\t%s\n' "$s" "$g"; return 0
    fi
    while IFS=$'\t' read -r s _; do
        [ -z "$SYSTEM" ] || [ "$SYSTEM" = "$s" ] || continue
        d="$(system_subdir "$g" "$s")" && printf '%s\t%s\n' "$s" "$d"
    done < <(cart_systems)
}
system_label() { grep "^$1	" "$CART_SYSTEMS" | cut -f2; }
system_title() { if [ -n "$SYSTEM" ]; then system_label "$SYSTEM"; else echo "all systems"; fi; }

# per_system <script> [<args>...] - runs a cart-*.sh script on each system
# found, with its folder last
per_system() {
    local sh="$1" s d rc=0 n=0; shift
    while IFS=$'\t' read -r s d; do
        n=$((n + 1))
        printf '== %s (%s)\n' "$(system_label "$s")" "$d"
        "$sh" --system "$s" "$@" "$d" || rc=1
        echo
    done < <(found_systems)
    [ "$n" -gt 0 ] || echo "No system folders in $(games_dir)$([ -n "$SYSTEM" ] && echo " for $(system_label "$SYSTEM")"): name them after ES-DE's systems (ROMS/gb, ROMS/gba...)."
    return "$rc"
}

# one_system - the system Filter/Unfilter work on: the one picked, else
# asks (sets ONE_SYS and ONE_DIR)
one_system() {
    local -a items=() ; local s d choice
    local -A DIRS=()
    while IFS=$'\t' read -r s d; do items+=("$s" "$(system_label "$s"): $(tui_tilde "$d")"); DIRS[$s]="$d"; done < <(found_systems)
    [ "${#items[@]}" -gt 0 ] || { tui_msg "Cartridges" "No system folders in $(tui_tilde "$(games_dir)") (name them after ES-DE's systems: ROMS/gb, ROMS/gba...)."; return 1; }
    if [ "${#items[@]}" -eq 2 ]; then choice="${items[0]}"
    else choice="$(tui_menu "Which system?" "Filtering works on one system's folder at a time:" "${items[@]}")" || return 1; fi
    ONE_SYS="$choice"; ONE_DIR="${DIRS[$choice]}"
}

# sys_dir_of <system> <file> - the system's folder a file is in
sys_dir_of() {
    local d; d="$(dirname "$2")"
    while [ "$d" != / ] && [ -n "$d" ]; do
        [ "$(basename "$d" | tr 'A-Z' 'a-z')" = "$1" ] && { printf '%s' "$d"; return 0; }
        d="$(dirname "$d")"
    done
    dirname "$2"
}

system_screen() {
    local -a items=("all" "Every system found in the games folder") ; local s l n choice
    local -A HAVE=()
    while IFS=$'\t' read -r s _; do HAVE[$s]=1; done < <(SYSTEM="" found_systems)
    while IFS=$'\t' read -r s l; do
        n=""; [ -n "${HAVE[$s]:-}" ] && n=" (in your games folder)"
        items+=("$s" "$l$n")
    done < <(cart_systems)
    choice="$(tui_menu "System" "The menu works on: $(system_title)" "${items[@]}")" || return
    [ "$choice" = all ] && SYSTEM="" || SYSTEM="$choice"
    save_settings
}

dat_label() {
    local n=0 have=0 s
    if [ -n "$SYSTEM" ]; then
        ( cart_use "$SYSTEM"; if cart_dat_ready 2>/dev/null; then echo "No-Intro list $(cart_dat_version)"; else echo "no No-Intro list yet (downloaded before verifying)"; fi )
        return
    fi
    while IFS=$'\t' read -r s _; do n=$((n + 1)); ( cart_use "$s"; cart_dat_ready 2>/dev/null ) && have=$((have + 1)); done < <(found_systems)
    echo "No-Intro lists for $have of $n system(s) found (the others downloaded before verifying)"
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
        tui_msg "Cartridges" "Choose your games folder first (Setup)."; return 1
    fi
}

# ---------------------------------------------------------------- one game

game_menu() {   # game_menu <id> <name> <summary> <file>...
    local id="$1" name="$2" summary="$3" choice f sys gsys
    shift 3
    local -a files=("$@") items=()
    sys="${id%%/*}"; cart_known "$sys" || sys="$(cart_system_of "$1")" || sys=""
    local -a S=(); [ -n "$sys" ] && S=(--system "$sys")
    gsys="$(sys_dir_of "$sys" "$1")"
    while true; do
        items=(); tui_game_items items   # Curator's (Play...), first
        items+=("check" "Check: header, checksums, No-Intro match" "rename" "Rename to the No-Intro name"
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
            check)  show_preview "$name: check" "$CHECK_SH" "${S[@]}" "${files[@]}" ;;
            rename)
                show_preview "$name: rename preview" "$RENAME_SH" "${S[@]}" -n "${files[@]}"
                tui_yesno "Rename" "Rename as previewed?" "Rename" "Cancel" || continue
                run_job "Rename" rename "$RENAME_SH" "${S[@]}" "${files[@]}"
                LIB_CHANGED=1; return 0 ;;
            zips) show_preview "$name: zip check" "$COMPRESS_SH" "${S[@]}" --check "${files[@]}" ;;
            filter|unfilter)
                local -a sel=()
                for f in "${files[@]}"; do
                    if [ "$choice" = filter ]; then [[ "$f" == */filtered/* ]] || sel+=("$f")
                    else [[ "$f" == */filtered/* ]] && sel+=("$f"); fi
                done
                if [ "$choice" = filter ]; then
                    show_preview "$name: filter preview" "$FILTER_SH" "${S[@]}" -n --files "$gsys" "${sel[@]}"
                    tui_yesno "Filter" "Move it into filtered/ as previewed? Unfilter puts it back." "Filter" "Cancel" || continue
                    run_job "Filter" filter "$FILTER_SH" "${S[@]}" --files "$gsys" "${sel[@]}"
                else
                    show_preview "$name: unfilter preview" "$UNFILTER_SH" "${S[@]}" -n "$gsys" "${sel[@]}"
                    tui_yesno "Unfilter" "Put it back as previewed?" "Unfilter" "Cancel" || continue
                    run_job "Unfilter" unfilter "$UNFILTER_SH" "${S[@]}" "$gsys" "${sel[@]}"
                fi
                LIB_CHANGED=1; return 0 ;;
            compress|decompress)
                local sh="$COMPRESS_SH"; [ "$choice" = decompress ] && sh="$DECOMPRESS_SH"
                show_preview "$name: $choice preview" "$sh" "${S[@]}" -n "${files[@]}"
                tui_yesno "${choice^}" "${choice^} as previewed?" "${choice^}" "Cancel" || continue
                run_job "${choice^}" "$choice" "$sh" "${S[@]}" "${files[@]}"
                LIB_CHANGED=1; return 0 ;;
            *) show_preview "$(basename "$choice")" "$CHECK_SH" "${S[@]}" "$choice" ;;
        esac
    done
}

# ---------------------------------------------------------------- screens

# filter_screen - tick the tags (and older revisions) to move into filtered/
FILTER_FIRST=(Pirate Beta Proto Demo Sample Alpha Promo Kiosk Unl Aftermarket Program "[b]" "[BIOS]")
FILTER_DEFAULT="Pirate|Beta|Proto|Demo|Sample|Alpha"
filter_screen() {
    need_games_dir || return
    one_system || return
    local g tmp sel t c revn onen on picked pref hint
    local -a items=() args=(--system "$ONE_SYS")
    local -A CNT=() SEEN=()
    g="$ONE_DIR"; tmp="$(mktemp)"
    tui_run_gauge "Filter" "Reading the tags in $(tui_tilde "$g")..." "$tmp" "$FILTER_SH" --system "$ONE_SYS" --list --prefer "$FILTER_PREFER" "$g"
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
    [ "${#args[@]}" -gt 2 ] || { tui_msg "Filter" "Nothing ticked: nothing to filter."; return; }
    show_preview "Filter preview" "$FILTER_SH" -n "${args[@]}" "$g"
    tui_yesno "Filter" "Move the files as previewed into $(tui_tilde "$g")/filtered/? Unfilter puts them back." "Filter" "Cancel" || return
    run_job "Filter" filter "$FILTER_SH" "${args[@]}" "$g"
}

# unfilter_screen - put filtered games back: all, or those filtered for some reasons
unfilter_screen() {
    need_games_dir || return
    one_system || return
    local g tmp sel t c n=0 all=1
    local -a items=() args=(--system "$ONE_SYS")
    g="$ONE_DIR"; tmp="$(mktemp)"
    "$UNFILTER_SH" --system "$ONE_SYS" --list "$g" > "$tmp" 2>/dev/null
    while IFS=$'\t' read -r t c; do [ -n "$t" ] && { items+=("$t" "$c file(s)" ON); n=$((n + 1)); }; done < <(sort -t$'\t' -k2,2nr "$tmp")
    rm -f "$tmp"
    [ "$n" -gt 0 ] || { tui_msg "Unfilter" "Nothing is filtered in $(tui_tilde "$g")."; return; }
    sel="$(tui_checklist "Unfilter" "Put back the games filtered for the ticked reasons (to their place in $(tui_tilde "$g")). A file filtered for two reasons comes back when either is ticked." "${items[@]}")" || return
    [ -n "$sel" ] || return
    [ "$(grep -c . <<< "$sel")" -eq "$n" ] || all=0
    if [ "$all" -eq 0 ]; then while IFS= read -r t; do [ -n "$t" ] && args+=(--tag "$t"); done <<< "$sel"; fi
    show_preview "Unfilter preview" "$UNFILTER_SH" -n "${args[@]}" "$g"
    tui_yesno "Unfilter" "Put the files back as previewed?" "Unfilter" "Cancel" || return
    run_job "Unfilter" unfilter "$UNFILTER_SH" "${args[@]}" "$g"
}

browse_screen() {
    local g tmp choice i
    need_games_dir || return
    g="$(games_dir)"
    while true; do
        tmp="$(mktemp)"
        local -a dirs=(); local s d
        while IFS=$'\t' read -r s d; do dirs+=("$d"); done < <(found_systems)
        [ "${#dirs[@]}" -gt 0 ] || { rm -f "$tmp"; tui_msg "Browse" "No $(system_title) folders in $(tui_tilde "$g") (name them after ES-DE's systems: ROMS/gb, ROMS/gba...)."; return; }
        tui_run_gauge "Browse" "Reading the $(system_title) games in $(tui_tilde "$g")..." "$tmp" "$SCAN_SH" --curator "${dirs[@]}"
        local -a ids=() names=() sums=() items=()
        declare -A FILES=()
        while IFS=$'\t' read -r kind a b c; do
            case "$kind" in
                GROUP) ids+=("$a"); names+=("$b"); sums+=("$c") ;;
                FILE)  FILES[$a]+="$b"$'\n' ;;
            esac
        done < "$tmp"
        rm -f "$tmp"
        [ "${#ids[@]}" -gt 0 ] || { tui_msg "Browse" "No $(system_title) games found in $(tui_tilde "$g")."; return; }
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
The No-Intro lists are kept in $(tui_tilde "$CART_DATA_ROOT")" \
            "folder" "Games folder: $(if [ -n "$GAMES_DIR" ]; then tui_tilde "$GAMES_DIR"; elif [ -n "$(games_dir)" ]; then echo "$(tui_tilde "$(games_dir)") (Curator's)"; else echo "not set"; fi)" \
            "dat"    "No-Intro lists: $(dat_label | sed 's/^No-Intro lists\{0,1\} //') - check for newer ones now (also done before every verify)" \
            "status" "No-Intro lists: which systems have one, which version" \
            "import" "Use a No-Intro DAT you downloaded (clrmamepro format) for one system" \
            "logs"   "Logs of past runs")" || return
        case "$choice" in
            folder) d="$(tui_pick_dir "Your games folder" "${GAMES_DIR:-$(games_dir)}")" && { GAMES_DIR="$d"; save_settings; } ;;
            dat)    run_job "No-Intro lists" dat dat_update_all ;;
            status) show_preview "No-Intro lists" "$DAT_SH" status --all ;;
            import)
                local s; s="$SYSTEM"
                [ -n "$s" ] || { one_system && s="$ONE_SYS"; } || continue
                f="$(tui_pick_file "The No-Intro $(system_label "$s") DAT" "$HOME/Downloads/")" && run_job "No-Intro list" dat "$DAT_SH" --system "$s" import "$f" ;;
            logs)   logs_menu ;;
        esac
    done
}

dat_update_all() {
    local s d rc=0
    while IFS=$'\t' read -r s d; do
        printf '== %s\n' "$(system_label "$s")"
        "$DAT_SH" --system "$s" update || rc=1
    done < <(found_systems)
    return "$rc"
}

main() {
    load_settings
    local choice quit="Back"
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "Cartridges" "Cartridge and handheld games (Game Boy, GBA, N64, Mega Drive, PC Engine, Atari...): verified against the No-Intro lists, named properly.
Games folder: $(if [ -n "$(games_dir)" ]; then tui_tilde "$(games_dir)"; else echo "not set yet (Setup)"; fi) - $(dat_label)" \
            "Setup"  "Games folder, No-Intro lists, logs" \
            "System" "Working on: $(system_title)" \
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
            System) system_screen ;;
            Filter) filter_screen ;;
            Unfilter) unfilter_screen ;;
            Browse) browse_screen ;;
            Verify)
                need_games_dir || continue
                run_job "Verify" verify per_system "$SCAN_SH" ;;
            Rename)
                need_games_dir || continue
                show_preview "Rename preview" per_system "$RENAME_SH" -n
                tui_yesno "Rename" "Rename the games in $(tui_tilde "$(games_dir)") as previewed? Nothing is overwritten." "Rename" "Cancel" || continue
                run_job "Rename" rename per_system "$RENAME_SH" ;;
            Zips)
                need_games_dir || continue
                show_preview "Zips: how they stand against No-Intro" per_system "$COMPRESS_SH" --check ;;
            Compress|Decompress|Group|Ungroup)
                need_games_dir || continue
                local sh what
                case "$choice" in
                    Compress)   sh="$COMPRESS_SH";   what="Zip the games in $(tui_tilde "$(games_dir)") as previewed? Each new zip is checked before the old file is removed." ;;
                    Decompress) sh="$DECOMPRESS_SH"; what="Unzip the games in $(tui_tilde "$(games_dir)") as previewed? Each ROM is checked before its zip is removed." ;;
                    Group)      sh="$GROUP_SH";      what="Move the files as previewed? Ungroup moves them back." ;;
                    Ungroup)    sh="$UNGROUP_SH";    what="Move the files back as previewed?" ;;
                esac
                show_preview "$choice preview" per_system "$sh" -n
                tui_yesno "$choice" "$what" "$choice" "Cancel" || continue
                run_job "$choice" "${choice,,}" per_system "$sh" ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

case "${1:-}" in
    --scan)
        shift
        # a main ROM folder: each system's subfolder (cart-scan.sh finds them)
        exec "$SCAN_SH" --curator "$@" ;;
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
