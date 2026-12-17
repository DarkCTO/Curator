#!/usr/bin/env bash
# curator-tool-name: Switch
# curator-tool-desc: Nintendo Switch: library, check, group, merge/split, compress, decrypt games
# curator-tool-games: yes
#
# Terminal UI for the Switch tool. Wraps switch-scan.sh, switch-check.sh,
# switch-group.sh, switch-ungroup.sh, switch-merge.sh, switch-split.sh,
# switch-compress.sh, switch-decompress.sh, switch-decrypt.sh and
# switch-encrypt.sh. Works on its own
# (./tui.sh from this folder - no Curator needed, so tools/switch/ can be
# copied anywhere) or from Curator's menu (./curator switch).
#
# Curator's Games screen calls it non-interactively too (the
# "curator-tool-games" contract, see Curator's README):
#   tui.sh --scan <dir>...                      switch-scan.sh --curator, with
#                                               this tool's keys/mode settings
#   tui.sh --game <id> <name> <summary> <file>...  the menu for one game;
#                                               exits 10 if files changed
#
# Settings are saved to ${XDG_CONFIG_HOME:-~/.config}/curator/switch.conf.
# Logs of every run are written to tools/switch/logs/.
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
COMPRESS_SH="$SWITCH_DIR/switch-compress.sh"
DECOMPRESS_SH="$SWITCH_DIR/switch-decompress.sh"
SPLIT_SH="$SWITCH_DIR/switch-split.sh"
DECRYPT_SH="$SWITCH_DIR/switch-decrypt.sh"
ENCRYPT_SH="$SWITCH_DIR/switch-encrypt.sh"
SCAN_SH="$SWITCH_DIR/switch-scan.sh"
CHECK_SH="$SWITCH_DIR/switch-check.sh"
GROUP_SH="$SWITCH_DIR/switch-group.sh"
UNGROUP_SH="$SWITCH_DIR/switch-ungroup.sh"
SMTOOL="$SWITCH_DIR/bin/smtool"
LOG_DIR="$SWITCH_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/switch.conf"

# ---------------------------------------------------------------- settings

INPUT_DIR=""
OUTPUT_DIR=""
KEYS_FILE="$HOME/.switch/prod.keys"
PURE=0
# Compress screen
COMPRESS_IN=""     # empty: the merge output folder if it exists, else the input folder
COMPRESS_OUT=""    # empty: compressed/ or decompressed/ inside COMPRESS_IN
C_LEVEL=18
C_BLOCK=0
C_KEEP=0
C_VERIFY=1
# Split screen
SPLIT_IN=""        # empty: the merge output folder if it exists, else the input folder
SPLIT_OUT=""       # empty: split/ inside SPLIT_IN
# Decrypt / encrypt screen
CRYPT_IN=""        # empty: the merge input folder
CRYPT_OUT=""       # empty: decrypted/ or encrypted/ inside CRYPT_IN
X_COMPAT=0
X_VERIFY=1
# Library screen
LIBRARY_DIR=""     # empty: the merge input folder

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
            COMPRESS_IN)  COMPRESS_IN="$value" ;;
            COMPRESS_OUT) COMPRESS_OUT="$value" ;;
            C_LEVEL)    [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -ge 1 ] && [ "$value" -le 22 ] && C_LEVEL="$value" ;;
            C_BLOCK)    [ "$value" = 1 ] && C_BLOCK=1 || C_BLOCK=0 ;;
            C_KEEP)     [ "$value" = 1 ] && C_KEEP=1 || C_KEEP=0 ;;
            C_VERIFY)   [ "$value" = 0 ] && C_VERIFY=0 || C_VERIFY=1 ;;
            SPLIT_IN)   SPLIT_IN="$value" ;;
            SPLIT_OUT)  SPLIT_OUT="$value" ;;
            CRYPT_IN)   CRYPT_IN="$value" ;;
            CRYPT_OUT)  CRYPT_OUT="$value" ;;
            X_COMPAT)   [ "$value" = 1 ] && X_COMPAT=1 || X_COMPAT=0 ;;
            X_VERIFY)   [ "$value" = 0 ] && X_VERIFY=0 || X_VERIFY=1 ;;
            LIBRARY_DIR) LIBRARY_DIR="$value" ;;
        esac
    done < "$CONF"
}

save_settings() {
    mkdir -p "$CONF_DIR"
    printf 'INPUT_DIR=%s\nOUTPUT_DIR=%s\nKEYS_FILE=%s\nPURE=%s\n' \
        "$INPUT_DIR" "$OUTPUT_DIR" "$KEYS_FILE" "$PURE" > "$CONF"
    printf 'COMPRESS_IN=%s\nCOMPRESS_OUT=%s\nC_LEVEL=%s\nC_BLOCK=%s\nC_KEEP=%s\nC_VERIFY=%s\n' \
        "$COMPRESS_IN" "$COMPRESS_OUT" "$C_LEVEL" "$C_BLOCK" "$C_KEEP" "$C_VERIFY" >> "$CONF"
    printf 'SPLIT_IN=%s\nSPLIT_OUT=%s\n' "$SPLIT_IN" "$SPLIT_OUT" >> "$CONF"
    printf 'CRYPT_IN=%s\nCRYPT_OUT=%s\nX_COMPAT=%s\nX_VERIFY=%s\n' "$CRYPT_IN" "$CRYPT_OUT" "$X_COMPAT" "$X_VERIFY" >> "$CONF"
    printf 'LIBRARY_DIR=%s\n' "$LIBRARY_DIR" >> "$CONF"
}

# Output folder actually used: the setting, or <input>/merged by default.
effective_output() {
    if [ -n "$OUTPUT_DIR" ]; then printf '%s' "$OUTPUT_DIR"
    elif [ -n "$INPUT_DIR" ]; then printf '%s' "$INPUT_DIR/merged"
    fi
}

# show_path <path> <fallback> - the path with ~ for $HOME, or the fallback
# text when it's empty.
show_path() {
    if [ -n "$1" ]; then tui_tilde "$1"; else printf '%s' "$2"; fi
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

    if [ -x "$SMTOOL" ] && ! { "$SMTOOL" 2>&1 || true; } | grep -q nca-decrypt; then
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
    if [ "$PURE" -eq 1 ] && ! command -v zstd >/dev/null 2>&1; then
        s+=" zstd"
    fi
    if [ -z "$s" ]; then
        CHECK_ITEMS+=("tools" "[ OK ] Required programs: xxd, openssl$([ "$PURE" -eq 1 ] && echo ", zstd")")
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
            tools)  tui_msg "Required programs" "The Switch tools need xxd and openssl; pure-bash mode also needs the zstd program to compress.

Arch:          sudo pacman -S vim openssl zstd      (xxd ships with vim)
Debian/Ubuntu: sudo apt install xxd openssl zstd
Fedora:        sudo dnf install vim-common openssl zstd" ;;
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
            "input"  "Input folder:  $(show_path "$INPUT_DIR" "(not set)")" \
            "output" "Output folder: $(show_path "$out" "(set an input folder first)")" \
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
    done < <(ls -1t "$LOG_DIR"/merge-*.log "$LOG_DIR"/split-*.log "$LOG_DIR"/compress-*.log "$LOG_DIR"/decompress-*.log "$LOG_DIR"/decrypt-*.log "$LOG_DIR"/encrypt-*.log 2>/dev/null | head -n 30)
    if [ "${#items[@]}" -eq 0 ]; then
        tui_msg "Logs" "No logs yet. They are saved to $(tui_tilde "$LOG_DIR") after each run."
        return
    fi
    local choice
    while true; do
        choice="$(tui_menu "Logs" "Newest first:" "${items[@]}")" || return
        tui_textfile "$choice" "$LOG_DIR/$choice"
    done
}

# ---------------------------------------------------------------- compress

# Folder the Compress screen works on: its own setting, else the merge
# output folder (if it exists), else the merge input folder.
compress_input() {
    local out
    if [ -n "$COMPRESS_IN" ]; then printf '%s' "$COMPRESS_IN"; return; fi
    out="$(effective_output)"
    if [ -n "$out" ] && [ -d "$out" ]; then printf '%s' "$out"
    else printf '%s' "$INPUT_DIR"; fi
}

# compress_output <0|1> - output folder for compressing (0) or decompressing (1).
compress_output() {
    local in
    if [ -n "$COMPRESS_OUT" ]; then printf '%s' "$COMPRESS_OUT"; return; fi
    in="$(compress_input)"
    [ -n "$in" ] || return 0
    if [ "$1" -eq 1 ]; then printf '%s' "$in/decompressed"; else printf '%s' "$in/compressed"; fi
}

# count_ext <dir> <ext>... - files directly in <dir> with any of the extensions.
count_ext() {
    local d="$1" e; shift
    local -a args=()
    for e; do args+=(${args[0]+-o} -iname "*.$e"); done
    find "$d" -maxdepth 1 -type f \( "${args[@]}" \) 2>/dev/null | wc -l
}

describe_compress_dir() {
    local c d
    c="$(count_ext "$1" nsp xci)"; d="$(count_ext "$1" nsz xcz)"
    if [ "$c" -gt 0 ] && [ "$d" -gt 0 ]; then echo "$c to compress, $d compressed"
    elif [ "$c" -gt 0 ]; then echo "$c to compress"
    elif [ "$d" -gt 0 ]; then echo "$d compressed"
    fi
}

compress_set_input() {
    local d
    d="$(tui_pick_dir "Choose the folder with files to compress or decompress" "$(compress_input)" describe_compress_dir)" || return 1
    COMPRESS_IN="$d"
    save_settings
}

compress_set_output() {
    local d
    if [ -n "$COMPRESS_OUT" ] && tui_yesno "Compress output folder" "Output folder is currently:
$(tui_tilde "$COMPRESS_OUT")

Reset it to the default ('compressed' or 'decompressed' inside the folder being processed), or choose another folder?" "Reset" "Choose"; then
        COMPRESS_OUT=""
        save_settings
        return 0
    fi
    d="$(tui_pick_dir "Choose where compressed/decompressed files go" "${COMPRESS_OUT:-$(compress_input)}")" || return 1
    COMPRESS_OUT="$d"
    save_settings
}

compress_set_level() {
    local v
    v="$(tui_input "Compression level" "zstd level, 1-22. Higher is smaller and slower; 18 is the usual choice (nsz's default). 19-22 get much slower for little gain." "$C_LEVEL")" || return
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ] && [ "$v" -le 22 ]; then
        C_LEVEL="$v"; save_settings
    else
        tui_msg "Compression level" "Level must be a number from 1 to 22 (got: $v)."
    fi
}

compress_screen() {
    local choice in out_c out_d nc nd fmt keep verify
    while true; do
        in="$(compress_input)"
        out_c="$(compress_output 0)"; out_d="$(compress_output 1)"
        nc=0; nd=0
        if [ -n "$in" ] && [ -d "$in" ]; then nc="$(count_ext "$in" nsp xci)"; nd="$(count_ext "$in" nsz xcz)"; fi
        if [ "$C_BLOCK" -eq 1 ]; then fmt="Block (random access, slightly larger)"; else fmt="Solid (smallest)"; fi
        if [ "$C_KEEP" -eq 1 ]; then keep="Keep everything"; else keep="Drop update deltas and XCI system partitions (like nsz)"; fi
        if [ "$C_VERIFY" -eq 1 ]; then verify="On (decompress and hash-check every NCA)"; else verify="Off"; fi
        choice="$(tui_menu "Compress" "NSP/XCI -> NSZ/XCZ, and back. Compressed games install and run in tools that support NSZ/XCZ.
Mode: $(mode_label)" \
            "input"  "Folder:   $(show_path "$in" "(not set)")" \
            "output" "Output:   $(show_path "$COMPRESS_OUT" "compressed/ or decompressed/ inside the folder")" \
            "level"  "Level:    $C_LEVEL" \
            "format" "Format:   $fmt" \
            "keep"   "Contents: $keep" \
            "verify" "Verify:   $verify" \
            "run_c"  ">> Compress $nc file(s) (.nsp/.xci)" \
            "run_d"  ">> Decompress $nd file(s) (.nsz/.xcz)")" || return
        case "$choice" in
            input)  compress_set_input ;;
            output) compress_set_output ;;
            level)  compress_set_level ;;
            format) C_BLOCK=$(( 1 - C_BLOCK )); save_settings ;;
            keep)   C_KEEP=$(( 1 - C_KEEP )); save_settings ;;
            verify) C_VERIFY=$(( 1 - C_VERIFY )); save_settings ;;
            run_c)  compress_confirm 0 ;;
            run_d)  compress_confirm 1 ;;
        esac
    done
}

# compress_confirm <0|1> - checks, a confirmation, then run_compress.
compress_confirm() {
    local dec="$1" in out n what verb free parent lines="" i
    in="$(compress_input)"
    if [ -z "$in" ] || [ ! -d "$in" ]; then
        compress_set_input || return
        in="$(compress_input)"
    fi
    run_checks
    if [ "$CHECK_FAILS" -gt 0 ]; then
        for (( i = 1; i < ${#CHECK_ITEMS[@]}; i += 2 )); do
            [[ "${CHECK_ITEMS[i]}" == "[FAIL]"* ]] && lines+="${CHECK_ITEMS[i]}"$'\n'
        done
        tui_msg "Not ready" "Fix these first (Switch > Setup checks):

$lines"
        return
    fi
    if [ "$dec" -eq 1 ]; then n="$(count_ext "$in" nsz xcz)"; what=".nsz or .xcz"; verb="Decompress"
    else n="$(count_ext "$in" nsp xci)"; what=".nsp or .xci"; verb="Compress"; fi
    if [ "$n" -eq 0 ]; then
        tui_msg "Nothing to do" "No $what files in:
$(tui_tilde "$in")

Only files directly in this folder are used (not subfolders)."
        return
    fi
    out="$(compress_output "$dec")"
    parent="$out"; while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
    free="$(df -h --output=avail "$parent" 2>/dev/null | tail -n1 | tr -d ' ')"
    local opts=""
    [ "$dec" -eq 0 ] && opts="
Level:   $C_LEVEL, $([ "$C_BLOCK" -eq 1 ] && echo block || echo solid)$([ "$C_KEEP" -eq 1 ] && echo ", keep everything")$([ "$C_VERIFY" -eq 1 ] && echo ", verify")"
    tui_yesno "$verb" "$verb $n file(s)?

Input:   $(tui_tilde "$in")
Output:  $(tui_tilde "$out") (${free:-?} free)
Mode:    $(mode_label)$opts

Existing output files are skipped. Every NCA is hash-checked when decompressing." "$verb" "Cancel" || return
    run_compress "$dec" "$in" "$out"
}

# run_compress <0|1> <in> <out> - runs switch-compress.sh in the plain
# terminal with a live log, saves the log, then shows the summary.
run_compress() {
    local dec="$1" in="$2" out="$3" log rc summary done_lines name
    local -a args=(-o "$out" -k "$KEYS_FILE")
    local script="$COMPRESS_SH"
    [ "$PURE" -eq 1 ] && args+=(--pure-bash)
    if [ "$dec" -eq 1 ]; then
        script="$DECOMPRESS_SH"; name=decompress
    else
        name=compress
        args+=(-l "$C_LEVEL")
        [ "$C_BLOCK" -eq 1 ] && args+=(-B)
        [ "$C_KEEP" -eq 1 ] && args+=(-K)
        [ "$C_VERIFY" -eq 1 ] && args+=(-V)
    fi
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/$name-$(date +%Y%m%d-%H%M%S).log"

    clear
    echo "$TUI_BACKTITLE > Compress"
    echo "Input:  $in"
    echo "Output: $out"
    echo "Log:    $log"
    echo "Press Ctrl+C to stop."
    echo

    trap 'echo; echo "==> Interrupted by user"' INT
    "$script" "${args[@]}" "$in" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    trap - INT

    tui_pause "Finished (exit status $rc). Press Enter for the summary..."

    summary="$(sed -n '/^==> Batch summary/,$p' "$log")"
    done_lines="$(grep -E '^==> \[.*\] Done in ' "$log" | sed -E 's/^==> \[(.*)\] Done in ([0-9]+s): ([^/]*) \/.*/  \1\n      \3 in \2/')"
    [ -n "$summary" ] || summary="The run stopped before finishing (exit status $rc).
Check the log for errors."
    [ -n "$done_lines" ] && summary+=$'\n\nCreated:\n'"$done_lines"
    if tui_yesno "${name^} result" "$summary

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
}

# ---------------------------------------------------------------- split

split_input() {
    local out
    if [ -n "$SPLIT_IN" ]; then printf '%s' "$SPLIT_IN"; return; fi
    out="$(effective_output)"
    if [ -n "$out" ] && [ -d "$out" ]; then printf '%s' "$out"
    else printf '%s' "$INPUT_DIR"; fi
}

split_output() {
    local in
    if [ -n "$SPLIT_OUT" ]; then printf '%s' "$SPLIT_OUT"; return; fi
    in="$(split_input)"
    if [ -n "$in" ]; then printf '%s' "$in/split"; fi
}

describe_split_dir() {
    local n
    n="$(count_ext "$1" nsp nsz xci xcz)"
    if [ "$n" -gt 0 ]; then echo "$n game file(s)"; fi
}

split_set_input() {
    local d
    d="$(tui_pick_dir "Choose the folder with files to split" "$(split_input)" describe_split_dir)" || return 1
    SPLIT_IN="$d"
    save_settings
}

split_set_output() {
    local d
    if [ -n "$SPLIT_OUT" ] && tui_yesno "Split output folder" "Output folder is currently:
$(tui_tilde "$SPLIT_OUT")

Reset it to the default (a 'split' folder inside the folder being split), or choose another folder?" "Reset" "Choose"; then
        SPLIT_OUT=""
        save_settings
        return 0
    fi
    d="$(tui_pick_dir "Choose where split files go" "${SPLIT_OUT:-$(split_input)}")" || return 1
    SPLIT_OUT="$d"
    save_settings
}

# split_ready - an existing folder with game files, and the checks pass.
split_ready() {
    local in lines="" i
    in="$(split_input)"
    if [ -z "$in" ] || [ ! -d "$in" ]; then
        split_set_input || return 1
        in="$(split_input)"
    fi
    run_checks
    if [ "$CHECK_FAILS" -gt 0 ]; then
        for (( i = 1; i < ${#CHECK_ITEMS[@]}; i += 2 )); do
            [[ "${CHECK_ITEMS[i]}" == "[FAIL]"* ]] && lines+="${CHECK_ITEMS[i]}"$'\n'
        done
        tui_msg "Not ready" "Fix these first (Switch > Setup checks):

$lines"
        return 1
    fi
    if [ "$(count_ext "$in" nsp nsz xci xcz)" -eq 0 ]; then
        tui_msg "Nothing to split" "No .nsp, .nsz, .xci or .xcz files in:
$(tui_tilde "$in")

Only files directly in this folder are used (not subfolders)."
        return 1
    fi
}

split_args() {
    SPLIT_ARGS=(-o "$(split_output)" -k "$KEYS_FILE")
    [ "$PURE" -eq 1 ] && SPLIT_ARGS+=(--pure-bash)
    return 0
}

split_preview() {
    split_ready || return
    local tmp
    tmp="$(mktemp)"
    split_args
    tui_info "Reading $(tui_tilde "$(split_input)")

Listing the titles inside each file. This only takes a few seconds per file."
    "$SPLIT_SH" -n "${SPLIT_ARGS[@]}" "$(split_input)" > "$tmp" 2>&1
    sed -i -E 's/^==> //' "$tmp"
    tui_textfile "Split preview: $(tui_tilde "$(split_input)")" "$tmp"
    rm -f "$tmp"
}

split_run() {
    split_ready || return
    local in out log rc summary free parent
    in="$(split_input)"; out="$(split_output)"
    parent="$out"; while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
    free="$(df -h --output=avail "$parent" 2>/dev/null | tail -n1 | tr -d ' ')"
    tui_yesno "Split" "Split every file in this folder that holds more than one title?

Input:   $(tui_tilde "$in") ($(count_ext "$in" nsp nsz xci xcz) files)
Output:  $(tui_tilde "$out") (${free:-?} free)
Mode:    $(mode_label)

Each title (game, update, DLC) gets its own NSP, or NSZ if it was compressed. Files are copied, not changed, so the outputs together are about as large as the inputs. A merged file splits into the game (with its update already applied) and each DLC: the original base and update files can't be recovered from a merge." "Split" "Cancel" || return
    split_args
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/split-$(date +%Y%m%d-%H%M%S).log"

    clear
    echo "$TUI_BACKTITLE > Split"
    echo "Input:  $in"
    echo "Output: $out"
    echo "Log:    $log"
    echo "Press Ctrl+C to stop."
    echo

    trap 'echo; echo "==> Interrupted by user"' INT
    "$SPLIT_SH" "${SPLIT_ARGS[@]}" "$in" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    trap - INT

    tui_pause "Finished (exit status $rc). Press Enter for the summary..."
    summary="$(sed -n '/^==> Batch summary/,$p' "$log")"
    [ -n "$summary" ] || summary="The split stopped before finishing (exit status $rc).
Check the log for errors."
    if tui_yesno "Split result" "$summary

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
}

split_screen() {
    local choice in n
    while true; do
        in="$(split_input)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp nsz xci xcz)"
        choice="$(tui_menu "Split" "Splits files holding several titles (a merged game, a bundled base + update + DLC, a multi-game cartridge) into one NSP per title. The reverse of Merge.
Mode: $(mode_label)" \
            "input"   "Folder:  $(show_path "$in" "(not set)")" \
            "output"  "Output:  $(show_path "$SPLIT_OUT" "split/ inside the folder")" \
            "preview" ">> Preview: list the titles in each file" \
            "run"     ">> Split $n file(s) (.nsp/.nsz/.xci/.xcz)")" || return
        case "$choice" in
            input)   split_set_input ;;
            output)  split_set_output ;;
            preview) split_preview ;;
            run)     split_run ;;
        esac
    done
}

# ---------------------------------------------------------------- decrypt / encrypt

crypt_input() {
    if [ -n "$CRYPT_IN" ]; then printf '%s' "$CRYPT_IN"; else printf '%s' "$INPUT_DIR"; fi
}

# crypt_output <0|1> - output folder for decrypting (0) or encrypting (1).
crypt_output() {
    local in
    if [ -n "$CRYPT_OUT" ]; then printf '%s' "$CRYPT_OUT"; return; fi
    in="$(crypt_input)"
    [ -n "$in" ] || return 0
    if [ "$1" -eq 1 ]; then printf '%s' "$in/encrypted"; else printf '%s' "$in/decrypted"; fi
}

describe_crypt_dir() {
    local n
    n="$(count_ext "$1" nsp xci)"
    if [ "$n" -gt 0 ]; then echo "$n game file(s)"; fi
}

crypt_set_input() {
    local d
    d="$(tui_pick_dir "Choose the folder with files to decrypt or encrypt" "$(crypt_input)" describe_crypt_dir)" || return 1
    CRYPT_IN="$d"
    save_settings
}

crypt_set_output() {
    local d
    if [ -n "$CRYPT_OUT" ] && tui_yesno "Decrypt/encrypt output folder" "Output folder is currently:
$(tui_tilde "$CRYPT_OUT")

Reset it to the default ('decrypted' or 'encrypted' inside the folder being processed), or choose another folder?" "Reset" "Choose"; then
        CRYPT_OUT=""
        save_settings
        return 0
    fi
    d="$(tui_pick_dir "Choose where decrypted/encrypted files go" "${CRYPT_OUT:-$(crypt_input)}")" || return 1
    CRYPT_OUT="$d"
    save_settings
}

crypt_screen() {
    local choice in n fmt verify
    while true; do
        in="$(crypt_input)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp xci)"
        if [ "$X_COMPAT" -eq 1 ]; then fmt="Readable by other tools (--compat)"; else fmt="Lossless (default)"; fi
        if [ "$X_VERIFY" -eq 1 ]; then verify="On (re-encrypt and check every NCA)"; else verify="Off"; fi
        choice="$(tui_menu "Decrypt / encrypt" "Decrypts the NCAs inside NSP/XCI files with your keys, or encrypts decrypted files back to the exact original (every NCA hash-checked). Compressed files must be decompressed first.
Mode: $(mode_label)" \
            "input"  "Folder:   $(show_path "$in" "(not set)")" \
            "output" "Output:   $(show_path "$CRYPT_OUT" "decrypted/ or encrypted/ inside the folder")" \
            "format" "Format:   $fmt" \
            "verify" "Verify:   $verify" \
            "run_d"  ">> Decrypt $n file(s) (.nsp/.xci)" \
            "run_e"  ">> Encrypt $n file(s) (.nsp/.xci)")" || return
        case "$choice" in
            input)  crypt_set_input ;;
            output) crypt_set_output ;;
            format)
                if [ "$X_COMPAT" -eq 0 ]; then
                    tui_yesno "Format" "Lossless (default): headers and sections are decrypted, nothing else changes. Other tools may misread the files, since the headers still say the sections are encrypted.

Readable by other tools (--compat): sections are also marked unencrypted so tools like hactool and emulators read them directly. The original settings are recorded inside each file, so encrypting still restores the exact original.

Use the readable format?" "Readable" "Lossless" && X_COMPAT=1
                else
                    X_COMPAT=0
                fi
                save_settings ;;
            verify) X_VERIFY=$(( 1 - X_VERIFY )); save_settings ;;
            run_d)  crypt_confirm 0 ;;
            run_e)  crypt_confirm 1 ;;
        esac
    done
}

# crypt_confirm <0|1> - checks, a confirmation, then run_crypt.
crypt_confirm() {
    local enc="$1" in out n verb free parent lines="" i
    in="$(crypt_input)"
    if [ -z "$in" ] || [ ! -d "$in" ]; then
        crypt_set_input || return
        in="$(crypt_input)"
    fi
    run_checks
    if [ "$CHECK_FAILS" -gt 0 ]; then
        for (( i = 1; i < ${#CHECK_ITEMS[@]}; i += 2 )); do
            [[ "${CHECK_ITEMS[i]}" == "[FAIL]"* ]] && lines+="${CHECK_ITEMS[i]}"$'\n'
        done
        tui_msg "Not ready" "Fix these first (Switch > Setup checks):

$lines"
        return
    fi
    n="$(count_ext "$in" nsp xci)"
    if [ "$enc" -eq 1 ]; then verb="Encrypt"; else verb="Decrypt"; fi
    if [ "$n" -eq 0 ]; then
        tui_msg "Nothing to do" "No .nsp or .xci files in:
$(tui_tilde "$in")

Only files directly in this folder are used (not subfolders)."
        return
    fi
    out="$(crypt_output "$enc")"
    parent="$out"; while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
    free="$(df -h --output=avail "$parent" 2>/dev/null | tail -n1 | tr -d ' ')"
    tui_yesno "$verb" "$verb $n file(s)?

Input:   $(tui_tilde "$in")
Output:  $(tui_tilde "$out") (${free:-?} free)
Mode:    $(mode_label)
Format:  $([ "$X_COMPAT" -eq 1 ] && echo "readable by other tools (--compat)" || echo "lossless")

Outputs are the same size as the inputs. Files already in the wanted state are copied unchanged; existing output files are skipped." "$verb" "Cancel" || return
    run_crypt "$enc" "$in" "$out"
}

# run_crypt <0|1> <in> <out> - runs switch-decrypt.sh / switch-encrypt.sh in
# the plain terminal with a live log, saves the log, then shows the summary.
run_crypt() {
    local enc="$1" in="$2" out="$3" log rc summary name script
    local -a args=(-o "$out" -k "$KEYS_FILE")
    [ "$PURE" -eq 1 ] && args+=(--pure-bash)
    [ "$X_COMPAT" -eq 1 ] && args+=(--compat)
    if [ "$enc" -eq 1 ]; then
        script="$ENCRYPT_SH"; name=encrypt
    else
        script="$DECRYPT_SH"; name=decrypt
        [ "$X_VERIFY" -eq 1 ] && args+=(-V)
    fi
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/$name-$(date +%Y%m%d-%H%M%S).log"

    clear
    echo "$TUI_BACKTITLE > ${name^}"
    echo "Input:  $in"
    echo "Output: $out"
    echo "Log:    $log"
    echo "Press Ctrl+C to stop."
    echo

    trap 'echo; echo "==> Interrupted by user"' INT
    "$script" "${args[@]}" "$in" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    trap - INT

    tui_pause "Finished (exit status $rc). Press Enter for the summary..."
    summary="$(sed -n '/^==> Batch summary/,$p' "$log")"
    [ -n "$summary" ] || summary="The run stopped before finishing (exit status $rc).
Check the log for errors."
    if tui_yesno "${name^} result" "$summary

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
}

# ---------------------------------------------------------------- library
# Library > games (grouped by switch-scan.sh) > a game's files > a file's
# components, with the operations that fit each level.

LIB_CHANGED=0      # 1 once an operation moved or created files

library_dir() { printf '%s' "${LIBRARY_DIR:-$INPUT_DIR}"; }

lib_args() {
    LIB_ARGS=(-k "$KEYS_FILE")
    [ "$PURE" -eq 1 ] && LIB_ARGS+=(--pure-bash)
    return 0
}

# lib_ready - the blocking setup checks pass (else tells the user).
lib_ready() {
    local lines="" i
    run_checks
    [ "$CHECK_FAILS" -eq 0 ] && return 0
    for (( i = 1; i < ${#CHECK_ITEMS[@]}; i += 2 )); do
        [[ "${CHECK_ITEMS[i]}" == "[FAIL]"* ]] && lines+="${CHECK_ITEMS[i]}"$'\n'
    done
    tui_msg "Not ready" "Fix these first (Switch > Setup checks):

$lines"
    return 1
}

# run_job <title> <log name> <command...> - runs a command in the plain
# terminal with its output live, saves a log, then offers to show it.
run_job() {
    local title="$1" name="$2" log rc
    shift 2
    mkdir -p "$LOG_DIR"
    log="$LOG_DIR/$name-$(date +%Y%m%d-%H%M%S).log"
    clear
    echo "$TUI_BACKTITLE > $title"
    echo "Log: $log"
    echo "Press Ctrl+C to stop."
    echo
    trap 'echo; echo "==> Interrupted by user"' INT
    "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    trap - INT
    tui_pause "Finished (exit status $rc). Press Enter to continue..."
    if tui_yesno "$title" "$(tail -n 12 "$log")

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
    return "$rc"
}

# show_report <title> <command...> - runs a report command behind a "please
# wait" box and shows its output.
show_report() {
    local title="$1" tmp
    shift
    tmp="$(mktemp)"
    tui_info "$title

Reading the file..."
    "$@" > "$tmp" 2>&1
    tui_textfile "$title" "$tmp"
    rm -f "$tmp"
}

# library_scan <dir> - fills LIB_IDS (games in name order), LIB_NAME[id],
# LIB_SUM[id], LIB_FILES[id] (newline-separated) and LIB_FSUM[path].
library_scan() {
    local dir="$1" tmp kind a b c d rc
    tmp="$(mktemp -d)"
    lib_args
    tui_info "Scanning $(tui_tilde "$dir") and its subfolders

Reading each game file's titles. This takes a moment per file."
    "$SCAN_SH" --curator "${LIB_ARGS[@]}" "$dir" > "$tmp/list" 2> "$tmp/err"
    rc=$?
    LIB_IDS=(); LIB_ERRORS=()
    declare -gA LIB_NAME=() LIB_SUM=() LIB_FILES=() LIB_FSUM=()
    if [ "$rc" -ne 0 ]; then
        tui_msg "Scan failed" "switch-scan.sh exited with status $rc:

$(tail -n 20 "$tmp/err")"
        rm -rf "$tmp"; return 1
    fi
    while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
            GROUP) LIB_IDS+=("$a"); LIB_NAME[$a]="$b"; LIB_SUM[$a]="$c" ;;
            FILE)  LIB_FILES[$a]+="$b"$'\n'; LIB_FSUM[$b]="$c" ;;
            ERROR) LIB_ERRORS+=("$a") ;;
        esac
    done < "$tmp/list"
    rm -rf "$tmp"
}

library_games() {
    local dir choice id i
    dir="$(library_dir)"
    library_scan "$dir" || return
    while true; do
        local -a items=()
        for (( i = 0; i < ${#LIB_IDS[@]}; i++ )); do
            id="${LIB_IDS[i]}"
            items+=("$((i + 1))" "${LIB_NAME[$id]}  ($(sed 's/, [0-9]* files\{0,1\}$//' <<< "${LIB_SUM[$id]}"))")
        done
        [ "${#LIB_ERRORS[@]}" -eq 0 ] || items+=("problems" "${#LIB_ERRORS[@]} file(s) couldn't be read")
        if [ "${#items[@]}" -eq 0 ]; then
            tui_msg "Library" "No game files (.nsp, .nsz, .xci, .xcz) in $(tui_tilde "$dir") or its subfolders."
            return
        fi
        choice="$(tui_menu "Library" "$(tui_tilde "$dir"): ${#LIB_IDS[@]} game(s). Pick one for its files and what you can do with them." "${items[@]}")" || return
        if [ "$choice" = problems ]; then
            tui_msg "Unreadable files" "$(printf '%s\n' "${LIB_ERRORS[@]}")"
            continue
        fi
        id="${LIB_IDS[choice - 1]}"
        LIB_CHANGED=0
        local -a files=()
        mapfile -t files < <(printf '%s' "${LIB_FILES[$id]}")
        game_menu "$id" "${LIB_NAME[$id]}" "${LIB_SUM[$id]}" "${files[@]}"
        if [ "$LIB_CHANGED" -eq 1 ]; then library_scan "$dir" || return; fi
    done
}

# game_menu <id> <name> <summary> <file>... - one game: its files, and
# check / merge / group / ungroup for all of them.
game_menu() {
    local id="$1" name="$2" summary="$3" choice i f d bt="$TUI_BACKTITLE"
    shift 3
    local -a files=("$@")
    TUI_BACKTITLE="$bt > ${name% \[*}"
    while true; do
        local -a items=()
        for (( i = 0; i < ${#files[@]}; i++ )); do
            f="${files[i]}"
            [ -f "$f" ] || continue
            items+=("$((i + 1))" "${LIB_FSUM[$f]:-$(basename "$f")}: $(basename "$f")")
        done
        items+=("check"   ">> Check every file (details, problems)"
                "merge"   ">> Merge into one installable NSP"
                "group"   ">> Group: move the files into the game's folder"
                "ungroup" ">> Ungroup: move the files out of the game's folder")
        choice="$(tui_menu "$name" "$summary
Pick a file for its details and operations, or an operation for the whole game." "${items[@]}")" || break
        case "$choice" in
            check)   show_report "Check: $name" "$CHECK_SH" "${LIB_ARGS[@]}" "${files[@]}" ;;
            merge)   game_merge "${files[@]}" ;;
            group)
                lib_args
                run_job "Group" group "$GROUP_SH" "${LIB_ARGS[@]}" "${files[@]}"
                LIB_CHANGED=1; break ;;
            ungroup)
                local -a dirs=()
                for f in "${files[@]}"; do
                    d="$(dirname "$f")"
                    [[ "${d##*/}" =~ \[[0-9A-Fa-f]{16}\]$ ]] || continue
                    [[ " ${dirs[*]-} " == *" $d "* ]] || dirs+=("$d")
                done
                if [ "${#dirs[@]}" -eq 0 ]; then
                    tui_msg "Ungroup" "None of this game's files are in a game folder (a folder named \"... [title ID]\")."
                    continue
                fi
                run_job "Ungroup" ungroup "$UNGROUP_SH" "${dirs[@]}"
                LIB_CHANGED=1; break ;;
            *)  file_menu "${files[choice - 1]}" ;;
        esac
        lib_args
    done
    TUI_BACKTITLE="$bt"
}

game_merge() {
    local -a nsp=() f
    local out
    for f in "$@"; do case "${f,,}" in *.nsp|*.xci) nsp+=("$f") ;; esac; done
    if [ "${#nsp[@]}" -eq 0 ]; then
        tui_msg "Merge" "Merging needs .nsp or .xci files; this game only has compressed ones. Decompress them first (pick a file, then Decompress)."
        return
    fi
    out="$(dirname "${nsp[0]}")/merged"
    tui_yesno "Merge" "Merge ${#nsp[@]} file(s) into one installable NSP?

Output:  $(tui_tilde "$out")
Mode:    $(mode_label)$([ "${#nsp[@]}" -lt "$#" ] && echo "

Compressed files (.nsz/.xcz) are left out: decompress them first to include them.")" "Merge" "Cancel" || return
    lib_ready || return
    merge_args
    run_job "Merge" merge "$MERGE_SH" -o "$out" "${MERGE_ARGS[@]}" "${nsp[@]}"
    LIB_CHANGED=1
}

# file_menu <path> - one file: check, components, and the per-file jobs.
file_menu() {
    local f="$1" choice dir ext
    dir="$(dirname "$f")"; ext="${f##*.}"; ext="${ext,,}"
    while true; do
        [ -f "$f" ] || return
        local -a items=("check" "Check: titles, tickets, NCAs, problems"
                        "verify" "Check and verify every hash (reads the whole file)"
                        "parts" "Components: look inside one NCA, ticket...")
        case "$ext" in
            nsp|xci) items+=("compress" "Compress to .$([ "$ext" = nsp ] && echo nsz || echo xcz) (into compressed/)"
                             "decrypt" "Decrypt (into decrypted/)"
                             "encrypt" "Encrypt a decrypted file back (into encrypted/)") ;;
            nsz|xcz) items+=("decompress" "Decompress to .$([ "$ext" = nsz ] && echo nsp || echo xci) (into decompressed/)") ;;
        esac
        items+=("split" "Split into one file per title (into split/)")
        choice="$(tui_menu "$(basename "$f")" "${LIB_FSUM[$f]:-}
$(tui_tilde "$dir")" "${items[@]}")" || return
        lib_args
        case "$choice" in
            check)  show_report "Check: $(basename "$f")" "$CHECK_SH" "${LIB_ARGS[@]}" "$f" ;;
            verify)
                clear; echo "Verifying $(basename "$f") - this reads the whole file..."
                local tmp; tmp="$(mktemp)"
                "$CHECK_SH" -V "${LIB_ARGS[@]}" "$f" > "$tmp" 2>&1
                tui_textfile "Check + verify: $(basename "$f")" "$tmp"; rm -f "$tmp" ;;
            parts)  components_menu "$f" ;;
            compress)   lib_ready && { run_compress 0 "$f" "$dir/compressed"; LIB_CHANGED=1; } ;;
            decompress) lib_ready && { run_compress 1 "$f" "$dir/decompressed"; LIB_CHANGED=1; } ;;
            decrypt)    lib_ready && { run_crypt 0 "$f" "$dir/decrypted"; LIB_CHANGED=1; } ;;
            encrypt)    lib_ready && { run_crypt 1 "$f" "$dir/encrypted"; LIB_CHANGED=1; } ;;
            split)
                lib_ready || continue
                run_job "Split" split "$SPLIT_SH" -o "$dir/split" "${LIB_ARGS[@]}" "$f"
                LIB_CHANGED=1 ;;
        esac
    done
}

components_menu() {
    local f="$1" tmp kind name size desc choice s
    tmp="$(mktemp)"
    lib_args
    tui_info "Listing the components of $(basename "$f")..."
    "$CHECK_SH" --components "${LIB_ARGS[@]}" "$f" > "$tmp" 2>/dev/null
    local -a items=()
    while IFS=$'\t' read -r kind name size desc; do
        [ "$kind" = COMPONENT ] || continue
        s="$(numfmt --to=iec --suffix=B "$size" 2>/dev/null || echo "$size B")"
        items+=("$name" "$desc, $s")
    done < "$tmp"
    rm -f "$tmp"
    [ "${#items[@]}" -gt 0 ] || { tui_msg "Components" "Couldn't read the file's components."; return; }
    while true; do
        choice="$(tui_menu "Components: $(basename "$f")" "Pick one for its full details (sections, files inside)." "${items[@]}")" || return
        show_report "$choice" "$CHECK_SH" -c "$choice" "${LIB_ARGS[@]}" "$f"
    done
}

library_set_dir() {
    local d
    d="$(tui_pick_dir "Choose your game library folder" "$(library_dir)" describe_game_dir)" || return 1
    LIBRARY_DIR="$d"
    save_settings
}

library_screen() {
    local choice dir
    while true; do
        dir="$(library_dir)"
        choice="$(tui_menu "Library" "Your games grouped by title, from every file in the library folder and its subfolders. Pick a game to see its files and what you can do with them (check, merge, group...).
Mode: $(mode_label)" \
            "folder"  "Folder:  $(show_path "$dir" "(not set)")" \
            "browse"  ">> Browse games" \
            "group"   ">> Group: move every file into a folder per game" \
            "ungroup" ">> Ungroup: move files out of the game folders")" || return
        case "$choice" in
            folder) library_set_dir ;;
            browse|group|ungroup)
                if [ -z "$dir" ] || [ ! -d "$dir" ]; then library_set_dir || continue; dir="$(library_dir)"; fi
                case "$choice" in
                    browse)  lib_ready && library_games ;;
                    group)
                        lib_ready || continue
                        lib_args
                        tui_yesno "Group" "Move every game file directly in
$(tui_tilde "$dir")
into a folder per game, named \"<Game name> [<title ID>]\"?

Files already in subfolders aren't touched. Nothing is overwritten. Ungroup moves them back." "Group" "Cancel" \
                            && run_job "Group" group "$GROUP_SH" "${LIB_ARGS[@]}" "$dir" ;;
                    ungroup)
                        tui_yesno "Ungroup" "Move the game files out of every game folder (\"... [title ID]\") in
$(tui_tilde "$dir")
back into it, removing the folders once empty?" "Ungroup" "Cancel" \
                            && run_job "Ungroup" ungroup "$UNGROUP_SH" "$dir" ;;
                esac ;;
        esac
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
        choice="$(TUI_CANCEL_LABEL="$quit_label" tui_menu "Switch" "Browse and check your Nintendo Switch games, sort them into game folders, merge base games, updates and DLC into one installable NSP per game (or split them apart), compress games to NSZ/XCZ (or decompress them), and decrypt them (or encrypt them back).
$input_desc" \
            "Setup"    "Setup checks: $setup_desc" \
            "Settings" "Input/output folders, keys file, mode" \
            "Library"  "Browse your games by title: check files, group, merge..." \
            "Scan"     "Scan & preview: see which games will be merged" \
            "Merge"    "Merge everything in the input folder" \
            "Split"    "Split files holding several titles into one NSP per title" \
            "Compress" "Compress NSP/XCI to NSZ/XCZ, or decompress back" \
            "Decrypt"  "Decrypt NSP/XCI with your keys, or encrypt back" \
            "Logs"     "View previous logs")" || break
        case "$choice" in
            Setup)    setup_screen ;;
            Settings) settings_screen ;;
            Library)  library_screen ;;
            Scan)     scan_screen ;;
            Merge)    merge_screen ;;
            Split)    split_screen ;;
            Compress) compress_screen ;;
            Decrypt)  crypt_screen ;;
            Logs)     logs_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

# Non-interactive entry points for Curator's Games screen.
case "${1:-}" in
    --scan)
        shift
        load_settings
        lib_args
        exec "$SCAN_SH" --curator "${LIB_ARGS[@]}" "$@" ;;
    --game)
        shift
        [ $# -ge 4 ] || { echo "usage: tui.sh --game <id> <name> <summary> <file>..." >&2; exit 1; }
        load_settings
        lib_args
        [ "$STANDALONE" -eq 0 ] && TUI_BACKTITLE="Curator > Games"
        id="$1"; name="$2"; summary="$3"; shift 3
        # each file's part in the game ("Base v0", "Update ...") for the menu
        declare -A LIB_FSUM=()
        while IFS=$'\t' read -r kind gid path fsum; do
            [ "$kind" = FILE ] && [ "$gid" = "$id" ] && LIB_FSUM[$path]="$fsum"
        done < <("$SCAN_SH" --curator --no-names "${LIB_ARGS[@]}" "$@" 2>/dev/null)
        game_menu "$id" "$name" "$summary" "$@"
        [ "$STANDALONE" -eq 1 ] && clear
        [ "$LIB_CHANGED" -eq 1 ] && exit 10
        exit 0 ;;
esac

main
