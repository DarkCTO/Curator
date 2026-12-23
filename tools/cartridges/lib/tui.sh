#!/usr/bin/env bash
# lib/tui.sh - shared whiptail helpers for Curator's terminal UI.
#
# Source this file; don't run it. Every helper prints the user's choice on
# stdout and returns whiptail's status: 0 = OK/Yes, 1 = Cancel/Back/No,
# 255 = Esc. Callers typically do:
#     choice="$(tui_menu ...)" || return
#
# Set TUI_BACKTITLE to a breadcrumb such as "Curator > Tools > Switch".
#
# Each tool bundles an identical copy at tools/<name>/lib/tui.sh, so its
# menu also works when the tool is used on its own, without Curator. After
# changing this file, refresh the copies from the Curator root:
#     for d in tools/*/lib; do cp lib/tui.sh "$d/tui.sh"; done

TUI_BACKTITLE="${TUI_BACKTITLE:-Curator}"

tui_require() {
    command -v whiptail >/dev/null 2>&1 || {
        echo "Curator's terminal UI needs whiptail (Arch: pacman -S libnewt; Debian/Ubuntu: apt install whiptail)." >&2
        exit 1
    }
}

# Sets TUI_H/TUI_W to a box size that fits the current terminal.
_tui_dims() {
    local lines cols
    lines="$(tput lines 2>/dev/null || echo 24)"
    cols="$(tput cols 2>/dev/null || echo 80)"
    TUI_H=$(( lines - 4 )); (( TUI_H > 32 )) && TUI_H=32; (( TUI_H < 10 )) && TUI_H=10
    TUI_W=$(( cols - 6 ));  (( TUI_W > 116 )) && TUI_W=116; (( TUI_W < 40 )) && TUI_W=40
}

# Height for a box holding <text>: its line count (with wrapping) plus
# <extra> rows of chrome, capped at the terminal-fitted TUI_H.
_tui_fit_height() {
    local text="$1" extra="$2" inner rows=0 line
    inner=$(( TUI_W - 4 ))
    while IFS= read -r line; do
        rows=$(( rows + 1 + ${#line} / inner ))
    done <<< "$text"
    rows=$(( rows + extra ))
    (( rows > TUI_H )) && rows=$TUI_H
    echo "$rows"
}

# whiptail draws on stdout and writes the answer to stderr; swap them so
# the answer can be captured with $(...).
_tui_wt() {
    whiptail --backtitle "$TUI_BACKTITLE" "$@" 3>&1 1>&2 2>&3
}

# tui_menu <title> <text> <tag> <description> [<tag> <description> ...]
tui_menu() {
    local title="$1" text="$2"
    shift 2
    _tui_dims
    local items=$(( $# / 2 )) list
    list=$(( TUI_H - 8 - $(wc -l <<< "$text") + 1 ))
    (( items < list )) && list=$items
    (( list < 1 )) && list=1
    _tui_wt --title "$title" --ok-button "Select" --cancel-button "${TUI_CANCEL_LABEL:-Back}" \
        --menu "$text" "$TUI_H" "$TUI_W" "$list" "$@"
}

# tui_msg <title> <text>
tui_msg() {
    _tui_dims
    _tui_wt --title "$1" --scrolltext --msgbox "$2" "$(_tui_fit_height "$2" 7)" "$TUI_W"
}

# tui_yesno <title> <text> [<yes label> <no label>]
tui_yesno() {
    _tui_dims
    _tui_wt --title "$1" --yes-button "${3:-Yes}" --no-button "${4:-No}" \
        --yesno "$2" "$(_tui_fit_height "$2" 7)" "$TUI_W"
}

# tui_input <title> <text> [<default>]
tui_input() {
    _tui_dims
    _tui_wt --title "$1" --inputbox "$2" "$(_tui_fit_height "$2" 9)" "$TUI_W" "${3:-}"
}

# tui_password <title> <text> - like tui_input, typing hidden.
tui_password() {
    _tui_dims
    _tui_wt --title "$1" --passwordbox "$2" "$(_tui_fit_height "$2" 9)" "$TUI_W"
}

# tui_checklist <title> <text> <tag> <description> <on|off> ... - prints
# the checked tags, one per line.
tui_checklist() {
    local title="$1" text="$2" out
    shift 2
    _tui_dims
    local items=$(( $# / 3 )) list
    list=$(( TUI_H - 8 - $(wc -l <<< "$text") + 1 ))
    (( items < list )) && list=$items
    (( list < 1 )) && list=1
    out="$(_tui_wt --title "$title" --separate-output --checklist "$text" "$TUI_H" "$TUI_W" "$list" "$@")" || return 1
    printf '%s\n' "$out"
}

# tui_textfile <title> <file> - scrollable viewer for a file. whiptail
# focuses the text (for scrolling) first, so Enter alone doesn't close
# it; the title says how.
tui_textfile() {
    _tui_dims
    _tui_wt --title "$1  (arrows/PgUp/PgDn scroll, Tab then Enter closes)" \
        --scrolltext --textbox "$2" "$TUI_H" "$TUI_W"
}

# tui_info <text> - "please wait" box that stays on screen while the next
# command runs. TERM=ansi works around whiptail clearing the infobox
# instantly in terminals with an alternate screen (xterm-256color etc.).
tui_info() {
    _tui_dims
    TERM=ansi whiptail --backtitle "$TUI_BACKTITLE" --infobox "$1" "$(_tui_fit_height "$1" 2)" "$TUI_W"
}

# tui_pause - wait for Enter after plain-terminal output.
tui_pause() {
    printf '\n%s' "${1:-Press Enter to continue...}"
    read -r _ </dev/tty
}

# tui_tilde <path> - shorten $HOME to ~ for display.
tui_tilde() {
    local p="$1"
    [[ "$p" == "$HOME"* ]] && p="~${p#"$HOME"}"
    printf '%s' "$p"
}

# tui_pick_dir <title> <start_dir> [<glob description fn>]
# Folder browser. Prints the chosen absolute path. If a third argument is
# given, it names a function called as `fn <dir>` to describe each
# subfolder (e.g. "3 game files"); its output is shown beside the name.
tui_pick_dir() {
    local title="$1" cur="${2:-$HOME}" describe="${3:-}"
    [ -d "$cur" ] || cur="$HOME"
    cur="$(cd "$cur" && pwd)"
    local choice typed sub d count
    while true; do
        local -a items=("<use>" "Use this folder")
        items+=("<type>" "Type a path...")
        command -v fzf >/dev/null 2>&1 && items+=("<find>" "Search folders below here with fzf...")
        [ "$cur" != "/" ] && items+=("../" "Up one level")
        count=0
        while IFS= read -r -d '' d; do
            sub="${d##*/}"
            count=$((count + 1))
            if [ -n "$describe" ] && [ "$count" -le 200 ]; then
                items+=("$sub/" "$("$describe" "$d")")
            else
                items+=("$sub/" "")
            fi
        done < <(find "$cur" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print0 2>/dev/null | sort -z)

        choice="$(tui_menu "$title" "$(tui_tilde "$cur")" "${items[@]}")" || return 1
        case "$choice" in
            "<use>")  printf '%s\n' "$cur"; return 0 ;;
            "<type>")
                typed="$(tui_input "$title" "Folder path (~ is allowed):" "$cur")" || continue
                typed="${typed/#\~/$HOME}"
                if [ -d "$typed" ]; then cur="$(cd "$typed" && pwd)"
                else tui_msg "$title" "Not a folder: $typed"; fi
                ;;
            "<find>")
                clear
                typed="$(find "$cur" -mindepth 1 -maxdepth 5 -type d ! -path '*/.*' 2>/dev/null \
                         | fzf --prompt "folder> " --header "Pick a folder under $(tui_tilde "$cur") (Esc to cancel)")" || continue
                [ -d "$typed" ] && cur="$(cd "$typed" && pwd)"
                ;;
            "../")    cur="$(dirname "$cur")" ;;
            *)        [ -d "$cur/${choice%/}" ] && cur="$cur/${choice%/}" ;;
        esac
        cur="${cur//\/\//\/}"
    done
}

# tui_pick_file <title> <current_path> - simple path prompt for a file.
tui_pick_file() {
    local title="$1" cur="$2" typed
    while true; do
        typed="$(tui_input "$title" "File path (~ is allowed):" "$(tui_tilde "$cur")")" || return 1
        typed="${typed/#\~/$HOME}"
        if [ -f "$typed" ]; then printf '%s\n' "$typed"; return 0; fi
        tui_yesno "$title" "File not found:"$'\n'"$typed"$'\n\n'"Use this path anyway?" "Use it" "Try again" \
            && { printf '%s\n' "$typed"; return 0; }
    done
}

# Curator's Games screen puts its own items (Play...) at the top of a
# tool's game menu (tui.sh --game): CURATOR_GAME_ITEMS holds "key<TAB>label"
# lines (keys start with @) and CURATOR_GAME_PICK a file.
# tui_game_items <array name> - adds those items to the array.
# tui_game_pick <choice> - for one of them: writes it to that file and
# succeeds; the tool then exits with status 20 so Curator acts on it (and
# opens the game menu again).
tui_game_items() {
    local -n _tgi_items="$1"
    local k l
    [ -n "${CURATOR_GAME_ITEMS:-}" ] || return 0
    while IFS=$'\t' read -r k l; do [[ "$k" == @* ]] && _tgi_items+=("$k" "$l"); done <<< "$CURATOR_GAME_ITEMS"
    return 0
}
tui_game_pick() {
    [[ "$1" == @* ]] && [ -n "${CURATOR_GAME_PICK:-}" ] || return 1
    printf '%s\n' "$1" > "$CURATOR_GAME_PICK"
}

# ---------------------------------------------------------------- progress
# Jobs report progress (lib/progress.sh in the tools) to the file named by
# CURATOR_PROGRESS: "n<TAB>total<TAB>what<TAB>item".

# tui_progress_text <file> - "reading 120/1000 files: Game.zip" (empty if none)
tui_progress_text() {
    local n t what item
    [ -s "$1" ] || return 0
    IFS=$'\t' read -r n t what item < "$1" 2>/dev/null || return 0
    [[ "$n" =~ ^[0-9]+$ && "$t" =~ ^[0-9]+$ ]] || return 0
    printf '%s %s/%s%s' "$what" "$n" "$t" "${item:+: $item}"
}

# tui_gauge_wait <pid> <file> <title> <text> - a progress bar until the
# process ends, from the progress it writes to <file>
tui_gauge_wait() {
    local pid="$1" file="$2" title="$3" text="$4" n t what item pct line
    _tui_dims
    while kill -0 "$pid" 2>/dev/null; do
        pct=0; line="Working..."
        if [ -s "$file" ] && IFS=$'\t' read -r n t what item < "$file" 2>/dev/null && [[ "$n" =~ ^[0-9]+$ && "$t" =~ ^[1-9][0-9]*$ ]]; then
            pct=$(( n * 100 / t )); [ "$pct" -gt 100 ] && pct=100
            line="$what $n/$t"; [ -n "$item" ] && line+=$'\n'"${item:0:$(( TUI_W - 8 ))}"
        fi
        printf 'XXX\n%s\n%s\n\n%s\nXXX\n' "$pct" "$text" "$line"
        sleep 0.3
    done | whiptail --backtitle "$TUI_BACKTITLE" --title "$title" --gauge "$text"$'\n\n \n ' 12 "$TUI_W" 0   # (whiptail sizes the text to the first one: room for the progress lines)
    wait "$pid" 2>/dev/null
}

# tui_gauge_open <title> <text> - a progress bar that stays up while the
# caller works (one bar for a job in several steps, without blinking):
# tui_gauge_set <percent> <text> updates it, tui_gauge_close takes it down
# (call it before the next screen).
TUI_GAUGE_FD=""; TUI_GAUGE_PID=""
tui_gauge_open() {
    tui_gauge_close
    _tui_dims
    # whiptail sizes the text to the first one: room for two more lines
    exec {TUI_GAUGE_FD}> >(whiptail --backtitle "$TUI_BACKTITLE" --title "$1" --gauge "$2"$'\n\n \n ' 12 "$TUI_W" 0 2>/dev/null)
    TUI_GAUGE_PID=$!
}
tui_gauge_set() {
    [ -n "$TUI_GAUGE_FD" ] || return 0
    printf 'XXX\n%s\n%s\nXXX\n' "$1" "$2" >&"$TUI_GAUGE_FD" 2>/dev/null
    return 0
}
tui_gauge_close() {
    [ -n "$TUI_GAUGE_FD" ] || return 0
    exec {TUI_GAUGE_FD}>&-
    wait "$TUI_GAUGE_PID" 2>/dev/null
    TUI_GAUGE_FD=""; TUI_GAUGE_PID=""
}

# tui_run_gauge <title> <text> <out> <command...> - runs the command with
# its output (stdout and stderr) in <out>, showing a progress bar from the
# progress it reports (CURATOR_PROGRESS); returns its exit status
tui_run_gauge() {
    local title="$1" text="$2" out="$3" prog pid rc; shift 3
    prog="$(mktemp)"; rm -f "$prog"
    CURATOR_PROGRESS="$prog" "$@" > "$out" 2>&1 &
    pid=$!
    tui_gauge_wait "$pid" "$prog" "$title" "$text"; rc=$?
    rm -f "$prog" "$prog.part"
    return "$rc"
}

# tui_status_start <file> <label> - keeps the bottom line of the terminal
# for the progress of a job whose output scrolls above it (call right
# after clear); tui_status_stop gives the line back.
TUI_STATUS_PID=""
tui_status_start() {
    local file="$1" label="$2" lines
    lines="$(tput lines 2>/dev/null || echo 24)"
    [ -t 1 ] && [ "$lines" -gt 5 ] || return 0
    printf '\033[1;%dr\033[H' $(( lines - 1 )) > /dev/tty
    (
        while sleep 0.5; do
            local p cols; p=" $label  $(tui_progress_text "$file") "
            cols="$(tput cols 2>/dev/null || echo 80)"; p="${p:0:$(( cols - 1 ))}"
            printf '\0337\033[%d;1H\033[2K\033[7m%s\033[0m\0338' "$lines" "$p" > /dev/tty
        done
    ) &
    TUI_STATUS_PID=$!
}
tui_status_stop() {
    local lines
    [ -n "$TUI_STATUS_PID" ] || return 0
    kill "$TUI_STATUS_PID" 2>/dev/null; wait "$TUI_STATUS_PID" 2>/dev/null; TUI_STATUS_PID=""
    lines="$(tput lines 2>/dev/null || echo 24)"
    printf '\0337\033[%d;1H\033[2K\033[r\0338' "$lines" > /dev/tty   # (resetting the region homes the cursor)
}
