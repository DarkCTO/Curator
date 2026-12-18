#!/usr/bin/env bash
# curator-tool-name: DATs
# curator-tool-desc: No-Intro, Redump and TOSEC lists: get the latest, keep them up to date
#
# tui.sh - menu for dats.sh: the No-Intro and Redump DATs (lists of known
# good dumps that games are verified against).
#
#   Status        the DATs you have
#   Yours         the DATs for the system folders in your games folder
#   No-Intro      pick No-Intro DATs (cartridge systems)
#   Redump        pick Redump DATs (disc systems)
#   TOSEC         pick TOSEC platforms (home computers, older systems)
#   Everything    every DAT of all three
#   Update        refresh the ones you have (only changed ones download)
#   Import        a DAT or zip you downloaded (DAT-o-MATIC's daily pack)
#   Logs
#
# Logs: tools/dats/logs/. DATs: ${XDG_DATA_HOME:-~/.local/share}/curator/dats/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
set -uo pipefail

DATS_TOOL="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$DATS_TOOL/lib/tui.sh"

if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0; TUI_BACKTITLE="Curator > Tools > DATs"
else
    STANDALONE=1; TUI_BACKTITLE="DATs"
fi
DATS_SH="$DATS_TOOL/dats.sh"
LOG_DIR="$DATS_TOOL/logs"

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
    tui_info "$title

Working it out..."
    "$@" > "$tmp" 2>&1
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

# pick_screen <source> - a checklist of what the source offers
pick_screen() {
    local src="$1" label tmp picked
    case "$src" in redump) label=Redump ;; tosec) label=TOSEC ;; *) label=No-Intro ;; esac
    if [ "$src" = tosec ] && ! ls "${DATS_PACK_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/curator/dats}"/TOSEC-*.zip > /dev/null 2>&1; then
        tui_yesno "TOSEC" "TOSEC publishes all its DATs as one pack, about 100 MB. It's downloaded once (and again only when a newer release is out), then every platform comes from it." "Download" "Cancel" || return
        clear; echo "Downloading TOSEC's DAT pack..."
    else
        tui_info "Reading what $label offers..."
    fi
    tmp="$(mktemp)"
    if ! "$DATS_SH" list --tsv "$src" > "$tmp" 2> "$tmp.err" || [ ! -s "$tmp" ]; then
        tui_msg "$label" "Couldn't read what $label offers:

$(tail -n 3 "$tmp.err")"
        rm -f "$tmp" "$tmp.err"; return
    fi
    local -a items=()
    while IFS=$'\t' read -r _ id name have; do
        items+=("$id" "$([ "$src" != no-intro ] && echo "$name")$([ "$have" = 1 ] && echo "  (have)")" "$([ "$have" = 1 ] && echo ON || echo OFF)")
    done < "$tmp"
    rm -f "$tmp" "$tmp.err"
    picked="$(tui_checklist "$label DATs" "Space ticks a DAT, Enter gets the ticked ones (ones you have are only downloaded again if they changed)." "${items[@]}")" || return
    [ -n "$picked" ] || return
    local -a args=()
    while IFS= read -r id; do [ -n "$id" ] && args+=("$src:$id"); done <<< "$picked"
    run_job "Get $label DATs" get "$DATS_SH" get "${args[@]}"
}

main() {
    local choice quit="Back" f
    [ "$STANDALONE" -eq 1 ] && quit="Quit"
    while true; do
        choice="$(TUI_CANCEL_LABEL="$quit" tui_menu "DATs" "No-Intro (cartridge systems), Redump (discs) and TOSEC (home computers, older systems) list every known good dump; games are verified against them. Get the latest ones here.
Kept in $(tui_tilde "${DATS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/curator/dats}")" \
            "Status"     "The DATs you have" \
            "Yours"      "Get the DATs for the systems in your games folder" \
            "No-Intro"   "Pick No-Intro DATs" \
            "Redump"     "Pick Redump DATs" \
            "TOSEC"      "Pick TOSEC platforms" \
            "Everything" "Get every No-Intro, Redump and TOSEC DAT" \
            "Update"     "Refresh the ones you have (only changed ones download)" \
            "Import"     "A DAT or zip you downloaded (e.g. DAT-o-MATIC's daily pack)" \
            "Logs"       "Logs of past runs")" || break
        case "$choice" in
            Status)     show_output "Status" "$DATS_SH" status ;;
            Yours)
                show_output "Your systems: preview" "$DATS_SH" -n get --mine
                tui_yesno "Yours" "Get these?" "Get" "Cancel" && run_job "Your systems" get "$DATS_SH" get --mine ;;
            No-Intro)   pick_screen no-intro ;;
            Redump)     pick_screen redump ;;
            TOSEC)      pick_screen tosec ;;
            Everything) tui_yesno "Everything" "Download every No-Intro, Redump and TOSEC DAT (about 4,900 files, about 500 MB unpacked)? Ones you have are only downloaded again if they changed." "Get" "Cancel" \
                            && run_job "Everything" get "$DATS_SH" get --all ;;
            Update)     run_job "Update" update "$DATS_SH" update ;;
            Import)     f="$(tui_pick_file "A DAT file or a zip of them" "$HOME/Downloads/")" && run_job "Import" import "$DATS_SH" import "$f" ;;
            Logs)       logs_menu ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

tui_require
main
