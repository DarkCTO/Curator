#!/usr/bin/env bash
# curator-tool-name: Switch
# curator-tool-desc: Nintendo Switch: merge base + update + DLC into one NSP per game
#
# Terminal UI for the Switch tool. Wraps switch-merge.sh. Works on its own
# (./tui.sh from this folder - no Curator needed, so tools/switch/ can be
# copied anywhere) or from Curator's menu (./curator switch).
#
# Settings are saved to ${XDG_CONFIG_HOME:-~/.config}/curator/switch.conf.
# Merge logs are written to tools/switch/logs/.
set -uo pipefail

SWITCH_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# Uses the tool's own bundled copy of the menu helpers, so this works the
# same whether it's started from Curator or used on its own.
source "$SWITCH_DIR/lib/tui.sh"
tui_require

# The `curator` launcher exports CURATOR_ROOT; without it we're standalone.
if [ -n "${CURATOR_ROOT:-}" ]; then
    STANDALONE=0
    TUI_BACKTITLE="Curator > Tools > Switch"
else
    STANDALONE=1
    TUI_BACKTITLE="Switch"
fi
MERGE_SH="$SWITCH_DIR/switch-merge.sh"
SMTOOL="$SWITCH_DIR/bin/smtool"
LOG_DIR="$SWITCH_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/switch.conf"

# ---------------------------------------------------------------- settings

INPUT_DIR=""
OUTPUT_DIR=""
KEYS_FILE="$HOME/.switch/prod.keys"
PURE=0

# The config is parsed as plain KEY=value lines (never sourced), and only
# known keys are accepted.
load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            INPUT_DIR)  INPUT_DIR="$value" ;;
            OUTPUT_DIR) OUTPUT_DIR="$value" ;;
            KEYS_FILE)  KEYS_FILE="$value" ;;
            PURE)       [ "$value" = 1 ] && PURE=1 || PURE=0 ;;
        esac
    done < "$CONF"
}

save_settings() {
    mkdir -p "$CONF_DIR"
    printf 'INPUT_DIR=%s\nOUTPUT_DIR=%s\nKEYS_FILE=%s\nPURE=%s\n' \
        "$INPUT_DIR" "$OUTPUT_DIR" "$KEYS_FILE" "$PURE" > "$CONF"
}

# Output folder actually used: the setting, or <input>/merged by default.
effective_output() {
    if [ -n "$OUTPUT_DIR" ]; then printf '%s' "$OUTPUT_DIR"
    elif [ -n "$INPUT_DIR" ]; then printf '%s' "$INPUT_DIR/merged"
    fi
}

mode_label() {
    if [ "$PURE" -eq 1 ]; then echo "Pure bash (slow, no compiled helper)"
    else echo "Fast (compiled smtool)"; fi
}

# Folder-browser annotation: how many game files a folder holds.
describe_game_dir() {
    local n
    n="$(find "$1" -maxdepth 1 -type f \( -iname '*.nsp' -o -iname '*.xci' \) 2>/dev/null | wc -l)"
    case "$n" in
        0) echo "" ;;
        1) echo "1 game file" ;;
        *) echo "$n game files" ;;
    esac
}

count_game_files() {
    find "$1" -maxdepth 1 -type f \( -iname '*.nsp' -o -iname '*.xci' \) 2>/dev/null | wc -l
}

# ------------------------------------------------------------ setup checks

have_build_deps() {
    command -v make >/dev/null 2>&1 && command -v cc >/dev/null 2>&1 \
        && printf '#include <openssl/evp.h>\n#include <zstd.h>\n' | cc -E -x c - >/dev/null 2>&1
}

# Runs every check. Sets CHECK_FAILS (blocking problems) and fills
# CHECK_ITEMS with menu pairs: <tag> "<[ OK ]|[FAIL]|[WARN]> description".
run_checks() {
    CHECK_FAILS=0
    CHECK_ITEMS=()
    local s

    if [ -r "$KEYS_FILE" ]; then
        CHECK_ITEMS+=("keys" "[ OK ] Keys file: $(tui_tilde "$KEYS_FILE")")
    else
        CHECK_FAILS=$((CHECK_FAILS + 1))
        CHECK_ITEMS+=("keys" "[FAIL] Keys file not found: $(tui_tilde "$KEYS_FILE")")
    fi

    if [ -x "$SMTOOL" ] && ! { "$SMTOOL" 2>&1 || true; } | grep -q ncz-compress; then
        CHECK_FAILS=$((CHECK_FAILS + 1))
        CHECK_ITEMS+=("smtool" "[FAIL] smtool is out of date (select to rebuild)")
    elif [ -x "$SMTOOL" ]; then
        CHECK_ITEMS+=("smtool" "[ OK ] smtool is built (select to rebuild)")
    elif [ "$PURE" -eq 1 ]; then
        CHECK_ITEMS+=("smtool" "[WARN] smtool not built; pure-bash mode is on (much slower)")
    else
        CHECK_FAILS=$((CHECK_FAILS + 1))
        CHECK_ITEMS+=("smtool" "[FAIL] smtool not built (select to build it)")
    fi

    s=""
    command -v xxd >/dev/null 2>&1 || s+=" xxd"
    command -v openssl >/dev/null 2>&1 || s+=" openssl"
    if [ -z "$s" ]; then
        CHECK_ITEMS+=("tools" "[ OK ] Required programs: xxd, openssl")
    else
        CHECK_FAILS=$((CHECK_FAILS + 1))
        CHECK_ITEMS+=("tools" "[FAIL] Missing programs:$s")
    fi

    if have_build_deps; then
        CHECK_ITEMS+=("build" "[ OK ] Build tools: cc, make, OpenSSL and zstd headers")
    elif [ -x "$SMTOOL" ]; then
        CHECK_ITEMS+=("build" "[WARN] Build tools missing (only needed to rebuild smtool)")
    else
        CHECK_ITEMS+=("build" "[WARN] Build tools missing: needed to build smtool")
    fi

    if [ -z "$INPUT_DIR" ]; then
        CHECK_ITEMS+=("input" "[WARN] No input folder chosen yet")
    elif [ -d "$INPUT_DIR" ]; then
        CHECK_ITEMS+=("input" "[ OK ] Input: $(tui_tilde "$INPUT_DIR") ($(count_game_files "$INPUT_DIR") game files)")
    else
        CHECK_ITEMS+=("input" "[WARN] Input folder missing: $(tui_tilde "$INPUT_DIR")")
    fi

    local out free parent
    out="$(effective_output)"
    if [ -n "$out" ]; then
        parent="$out"
        while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
        free="$(df -h --output=avail "$parent" 2>/dev/null | tail -n1 | tr -d ' ')"
        if [ -w "$parent" ]; then
            CHECK_ITEMS+=("output" "[ OK ] Output: $(tui_tilde "$out") (${free:-?} free)")
        else
            CHECK_ITEMS+=("output" "[WARN] Output not writable: $(tui_tilde "$out")")
        fi
    fi
}

build_smtool() {
    if ! have_build_deps; then
        tui_msg "Build smtool" "Building smtool needs a C compiler (cc), make and the OpenSSL and zstd development headers.

Arch:          sudo pacman -S base-devel openssl zstd
Debian/Ubuntu: sudo apt install build-essential libssl-dev libzstd-dev
Fedora:        sudo dnf install gcc make openssl-devel libzstd-devel"
        return
    fi
    clear
    echo "==> Building smtool (make -C tools/switch/src/smtool)"
    echo
    if make -C "$SWITCH_DIR/src/smtool"; then
        echo; echo "==> smtool built: $SMTOOL"
    else
        echo; echo "==> Build FAILED - see the errors above."
    fi
    tui_pause
}

setup_screen() {
    local choice
    while true; do
        run_checks
        local head="All required checks passed."
        [ "$CHECK_FAILS" -gt 0 ] && head="$CHECK_FAILS problem(s) must be fixed before merging."
        choice="$(tui_menu "Setup checks" "$head Select an item to fix or change it." "${CHECK_ITEMS[@]}")" || return
        case "$choice" in
            keys)   set_keys ;;
            smtool) build_smtool ;;
            tools)  tui_msg "Required programs" "switch-merge needs xxd and openssl.

Arch:          sudo pacman -S vim openssl      (xxd ships with vim)
Debian/Ubuntu: sudo apt install xxd openssl
Fedora:        sudo dnf install vim-common openssl" ;;
            build)  build_smtool ;;
            input)  set_input ;;
            output) set_output ;;
        esac
    done
}

# ---------------------------------------------------------------- settings screen

set_input() {
    local d
    d="$(tui_pick_dir "Choose the folder with your game files" "${INPUT_DIR:-$HOME}" describe_game_dir)" || return 1
    INPUT_DIR="$d"
    save_settings
}

set_output() {
    local d
    if [ -n "$OUTPUT_DIR" ] && tui_yesno "Output folder" "Output folder is currently:
$(tui_tilde "$OUTPUT_DIR")

Reset it to the default (a 'merged' folder inside the input folder), or choose another folder?" "Reset" "Choose"; then
        OUTPUT_DIR=""
        save_settings
        return 0
    fi
    d="$(tui_pick_dir "Choose where merged NSPs go" "${OUTPUT_DIR:-${INPUT_DIR:-$HOME}}")" || return 1
    OUTPUT_DIR="$d"
    save_settings
}

set_keys() {
    local f
    f="$(tui_pick_file "Keys file (prod.keys)" "$KEYS_FILE")" || return 1
    KEYS_FILE="$f"
    save_settings
}

settings_screen() {
    local choice out
    while true; do
        out="$(effective_output)"
        [ -z "$OUTPUT_DIR" ] && [ -n "$out" ] && out="$out (default)"
        choice="$(tui_menu "Settings" "Saved to $(tui_tilde "$CONF")" \
            "input"  "Input folder:  ${INPUT_DIR:+$(tui_tilde "$INPUT_DIR")}${INPUT_DIR:-(not set)}" \
            "output" "Output folder: ${out:+$(tui_tilde "$out")}${out:-(set an input folder first)}" \
            "keys"   "Keys file:     $(tui_tilde "$KEYS_FILE")" \
            "mode"   "Mode:          $(mode_label)")" || return
        case "$choice" in
            input)  set_input ;;
            output) set_output ;;
            keys)   set_keys ;;
            mode)   PURE=$(( 1 - PURE )); save_settings ;;
        esac
    done
}

# ---------------------------------------------------------------- scan & merge

# Makes sure an input folder is chosen and the blocking checks pass.
# Returns 1 (after telling the user why) if a merge/scan can't run.
ready_to_run() {
    if [ -z "$INPUT_DIR" ] || [ ! -d "$INPUT_DIR" ]; then
        set_input || return 1
    fi
    run_checks
    if [ "$CHECK_FAILS" -gt 0 ]; then
        local lines="" i
        for (( i = 1; i < ${#CHECK_ITEMS[@]}; i += 2 )); do
            [[ "${CHECK_ITEMS[i]}" == "[FAIL]"* ]] && lines+="${CHECK_ITEMS[i]}"$'\n'
        done
        tui_msg "Not ready" "Fix these first (Switch > Setup checks):

$lines"
        return 1
    fi
    if [ "$(count_game_files "$INPUT_DIR")" -eq 0 ]; then
        tui_msg "No game files" "No .nsp or .xci files in:
$(tui_tilde "$INPUT_DIR")

Only files directly in this folder are used (not subfolders)."
        return 1
    fi
}

merge_args() {
    MERGE_ARGS=(-k "$KEYS_FILE")
    [ "$PURE" -eq 1 ] && MERGE_ARGS+=(--pure)
    return 0
}

# Turns `switch-merge.sh --list` output into a readable report. Mirrors
# the script's own grouping: per base title, the highest-version base and
# update are used, every DLC is included, and a title with no base is
# skipped. Sets PLAN_READY (titles that will merge).
build_report() {
    local list_file="$1" report_file="$2"
    awk -F'\t' '
        function base(p) { sub(/.*\//, "", p); return p }
        function title_name(f,   n) { n = base(f); sub(/\.[^.]*$/, "", n); sub(/ *\[.*$/, "", n); return n }
        $1 == "ENTRY" {
            type = $2; id = $3; ver = $4 + 0; src = $5
            if (!(id in seen)) { seen[id] = 1; order[++ng] = id }
            if (type == "Application") {
                if (!(id in bsrc) || ver > bver[id]) { if (id in bsrc) skipped[id] = skipped[id] "  (ignored) older base v" bver[id] ": " base(bsrc[id]) "\n"; bsrc[id] = src; bver[id] = ver }
                else skipped[id] = skipped[id] "  (ignored) older base v" ver ": " base(src) "\n"
            } else if (type == "Patch") {
                if (!(id in usrc) || ver > uver[id]) { if (id in usrc) skipped[id] = skipped[id] "  (ignored) older update v" uver[id] ": " base(usrc[id]) "\n"; usrc[id] = src; uver[id] = ver }
                else skipped[id] = skipped[id] "  (ignored) older update v" ver ": " base(src) "\n"
            } else if (type == "AddOnContent") {
                dlc[id] = dlc[id] "  DLC          " base(src) "\n"; ndlc[id]++
            } else {
                skipped[id] = skipped[id] "  (ignored) unknown type " type ": " base(src) "\n"
            }
            next
        }
        $1 == "ERROR" { errs = errs "  " base($2) "\n      " $3 "\n"; nerr++ }
        END {
            ready = 0; body = ""
            for (i = 1; i <= ng; i++) {
                id = order[i]
                name = (id in bsrc) ? title_name(bsrc[id]) : ((id in usrc) ? title_name(usrc[id]) : "")
                body = body sprintf("%s  [%s]\n", (name != "" ? name : "Unknown title"), toupper(id))
                if (id in bsrc) body = body sprintf("  Base         %s\n", base(bsrc[id]))
                if (id in usrc) body = body sprintf("  Update       %s  (v%d)\n", base(usrc[id]), uver[id])
                body = body dlc[id] skipped[id]
                if (id in bsrc) {
                    ready++
                    what = "base"; if (id in usrc) what = what " + update"
                    if (ndlc[id] > 0) what = what " + " ndlc[id] " DLC"
                    body = body "  -> will merge: " what "\n\n"
                } else {
                    body = body "  !! No base game found: this title will be SKIPPED\n\n"
                }
            }
            printf "%d title(s) found, %d ready to merge", ng, ready
            if (ng - ready > 0) printf ", %d will be skipped", ng - ready
            if (nerr > 0) printf ", %d unreadable file(s)", nerr
            printf "\n\n%s", body
            if (nerr > 0) printf "Unreadable files (not included):\n%s", errs
            print ready > "/dev/stderr"
        }
    ' "$list_file" > "$report_file" 2> "$report_file.ready"
    PLAN_READY="$(cat "$report_file.ready")"
    rm -f "$report_file.ready"
}

scan_screen() {
    ready_to_run || return
    local tmp rc
    tmp="$(mktemp -d)"
    merge_args
    tui_info "Scanning $(tui_tilde "$INPUT_DIR")

Reading each game file's metadata. This only takes a few seconds per file."
    "$MERGE_SH" --list "${MERGE_ARGS[@]}" "$INPUT_DIR" > "$tmp/list" 2> "$tmp/err"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        tui_msg "Scan failed" "switch-merge.sh --list exited with status $rc:

$(tail -n 20 "$tmp/err")"
        rm -rf "$tmp"
        return
    fi
    build_report "$tmp/list" "$tmp/report"
    tui_textfile "Preview: $(tui_tilde "$INPUT_DIR")" "$tmp/report"
    rm -rf "$tmp"
    if [ "${PLAN_READY:-0}" -gt 0 ]; then
        tui_yesno "Merge now?" "Merge the $PLAN_READY title(s) that are ready?

Output folder: $(tui_tilde "$(effective_output)")" "Merge" "Not now" && run_merge
    fi
}

merge_screen() {
    ready_to_run || return
    local out free parent
    out="$(effective_output)"
    parent="$out"; while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
    free="$(df -h --output=avail "$parent" 2>/dev/null | tail -n1 | tr -d ' ')"
    tui_yesno "Merge" "Merge every game in the input folder into one NSP per title?

Input:   $(tui_tilde "$INPUT_DIR") ($(count_game_files "$INPUT_DIR") files)
Output:  $(tui_tilde "$out") (${free:-?} free)
Keys:    $(tui_tilde "$KEYS_FILE")
Mode:    $(mode_label)

Merged files are about as large as all of a game's inputs combined. Use Scan & preview first to see exactly what will be merged." "Merge" "Cancel" || return
    run_merge
}

# Runs the merge in the plain terminal (so its live log, and its prompt
# for a corrupted game name, work normally), saves a log, then shows the
# batch summary.
run_merge() {
    local out log rc summary
    out="$(effective_output)"
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/merge-$(date +%Y%m%d-%H%M%S).log"
    merge_args

    clear
    echo "$TUI_BACKTITLE > Merge"
    echo "Input:  $INPUT_DIR"
    echo "Output: $out"
    echo "Log:    $log"
    echo "Press Ctrl+C to stop."
    echo

    # Ctrl+C stops switch-merge.sh but not this menu.
    trap 'echo; echo "==> Interrupted by user"' INT
    "$MERGE_SH" -o "$out" "${MERGE_ARGS[@]}" "$INPUT_DIR" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    trap - INT

    tui_pause "Merge finished (exit status $rc). Press Enter for the summary..."

    summary="$(sed -n '/^==> Batch summary/,$p' "$log")"
    local done_lines
    done_lines="$(grep -E '^==> \[[0-9a-f]+\] Done: ' "$log" | sed -E 's/^==> \[[0-9a-f]+\] Done: /  /')"
    if [ -z "$summary" ]; then
        summary="The merge stopped before finishing (exit status $rc).
Check the log for errors."
    fi
    [ -n "$done_lines" ] && summary+=$'\n\nCreated:\n'"$done_lines"
    if tui_yesno "Merge result" "$summary

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
}

logs_screen() {
    local -a items=()
    local f
    while IFS= read -r f; do
        items+=("$(basename "$f")" "$(grep -m1 '^==> Batch summary' "$f" | sed 's/^==> //')")
    done < <(ls -1t "$LOG_DIR"/merge-*.log 2>/dev/null | head -n 30)
    if [ "${#items[@]}" -eq 0 ]; then
        tui_msg "Merge logs" "No merge logs yet. They are saved to $(tui_tilde "$LOG_DIR") after each merge."
        return
    fi
    local choice
    while true; do
        choice="$(tui_menu "Merge logs" "Newest first:" "${items[@]}")" || return
        tui_textfile "$choice" "$LOG_DIR/$choice"
    done
}

# ---------------------------------------------------------------- main menu

main() {
    load_settings
    local choice setup_desc input_desc quit_label="Back"
    [ "$STANDALONE" -eq 1 ] && quit_label="Quit"
    while true; do
        run_checks
        if [ "$CHECK_FAILS" -eq 0 ]; then setup_desc="All required checks passed"
        else setup_desc="$CHECK_FAILS problem(s) to fix"; fi
        if [ -n "$INPUT_DIR" ]; then input_desc="Input: $(tui_tilde "$INPUT_DIR")"
        else input_desc="No input folder chosen yet"; fi
        choice="$(TUI_CANCEL_LABEL="$quit_label" tui_menu "Switch" "Merge Nintendo Switch base games, updates and DLC into one installable NSP per game.
$input_desc" \
            "Setup"    "Setup checks: $setup_desc" \
            "Settings" "Input/output folders, keys file, mode" \
            "Scan"     "Scan & preview: see which games will be merged" \
            "Merge"    "Merge everything in the input folder" \
            "Logs"     "View previous merge logs")" || break
        case "$choice" in
            Setup)    setup_screen ;;
            Settings) settings_screen ;;
            Scan)     scan_screen ;;
            Merge)    merge_screen ;;
            Logs)     logs_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

main
