#!/usr/bin/env bash
# curator-tool-name: Switch
# curator-tool-desc: Nintendo Switch: browse, check, merge/split, compress, decrypt, group games
# curator-tool-games: yes
# curator-esde-system: switch
#
# Terminal UI for the Switch tool. Works on its own (./tui.sh from this
# folder - no Curator needed, so tools/nintendo-switch/ can be copied anywhere) or
# from Curator's menu (./curator nintendo-switch).
#
#   Setup     games folder, keys, mode, smtool build, required programs, logs
#   Browse    games grouped by title (switch-scan.sh) > a game's files >
#             a file's components, with the operations of each level
#   Merge, Split, Compress, Decompress, Decrypt, Encrypt, Group, Ungroup
#             batch jobs over a folder, one per script: switch-merge.sh, switch-split.sh,
#             switch-compress.sh / switch-decompress.sh, switch-decrypt.sh /
#             switch-encrypt.sh, switch-group.sh, switch-ungroup.sh
#
# Every job works on the games folder from Setup unless it's given its own
# folder, and keeps its own options. Each batch screen has a Preview (the
# job's dry run: what would be written, moved or skipped, without changing
# anything) and its own logs. Without a games folder of its own, the tool
# uses Curator's (Curator > Setup), when started from Curator.
#
# Curator's Games screen also calls it non-interactively (the
# "curator-tool-games" contract, see Curator's README):
#   tui.sh --scan <dir>...                         switch-scan.sh --curator,
#                                                  with this tool's settings
#   tui.sh --game <id> <name> <summary> <file>...  the menu for one game;
#                                                  exits 10 if files changed
#   tui.sh --games-dir                             prints the games folder
#   tui.sh --playable [-n] <cache dir> <file>...   prints one bootable file
#                                                  for a game (switch-playable.sh:
#                                                  merged and cached if needed;
#                                                  -n: what that would need)
#   tui.sh --system-files                          the files emulators need,
#                                                  "<kind><TAB><path>" lines:
#                                                  prod.keys, title.keys
# "curator-esde-system: switch" tells the ES-DE tool this tool's games are
# ES-DE's switch system.
#
# Settings are saved to ${XDG_CONFIG_HOME:-~/.config}/curator/switch.conf.
# Logs of every run are written to tools/nintendo-switch/logs/.
# Bash only: started as "sh curator" (a POSIX shell, or bash in POSIX mode,
# which leaves $'\t' unexpanded in "${array[...]}"), start again under bash.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in :*|*posix*) exec env -u SHELLOPTS -u POSIXLY_CORRECT bash "$0" "$@" ;; esac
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
SPLIT_SH="$SWITCH_DIR/switch-split.sh"
COMPRESS_SH="$SWITCH_DIR/switch-compress.sh"
DECOMPRESS_SH="$SWITCH_DIR/switch-decompress.sh"
DECRYPT_SH="$SWITCH_DIR/switch-decrypt.sh"
ENCRYPT_SH="$SWITCH_DIR/switch-encrypt.sh"
GROUP_SH="$SWITCH_DIR/switch-group.sh"
UNGROUP_SH="$SWITCH_DIR/switch-ungroup.sh"
SCAN_SH="$SWITCH_DIR/switch-scan.sh"
BUNDLE_SH="$SWITCH_DIR/switch-bundle.sh"
CHECK_SH="$SWITCH_DIR/switch-check.sh"
SMTOOL="$SWITCH_DIR/bin/smtool"
LOG_DIR="$SWITCH_DIR/logs"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/curator"
CONF="$CONF_DIR/switch.conf"

# ---------------------------------------------------------------- settings
# Empty folder settings mean "the default": the games folder for inputs, a
# job-named folder inside the input for outputs.

GAMES_DIR=""
KEYS_FILE="$HOME/.switch/prod.keys"
PURE=0
BROWSE_DIR=""
MERGE_IN="";    MERGE_OUT=""
SPLIT_IN="";    SPLIT_OUT=""
COMPRESS_IN=""; COMPRESS_OUT=""; C_LEVEL=18; C_BLOCK=0; C_KEEP=1; C_VERIFY=1
DECOMPRESS_IN=""; DECOMPRESS_OUT=""
CRYPT_IN="";    CRYPT_OUT="";    X_COMPAT=0; X_VERIFY=1
ENCRYPT_IN="";  ENCRYPT_OUT="";  E_COMPAT=0
GROUP_DIR=""
UNGROUP_DIR=""
BUNDLE_IN="";   BUNDLE_OUT="";   BUNDLE_EMU=""

# Plain KEY=value lines, never sourced; only known keys are accepted.
# INPUT_DIR / OUTPUT_DIR are read from older configs (games folder and
# merge output).
load_settings() {
    [ -f "$CONF" ] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            GAMES_DIR|INPUT_DIR) [ -n "$value" ] && GAMES_DIR="$value" ;;
            OUTPUT_DIR)   [ -n "$value" ] && MERGE_OUT="$value" ;;
            KEYS_FILE)    KEYS_FILE="$value" ;;
            PURE)         [ "$value" = 1 ] && PURE=1 || PURE=0 ;;
            BROWSE_DIR|LIBRARY_DIR) BROWSE_DIR="$value" ;;
            MERGE_IN)     MERGE_IN="$value" ;;
            MERGE_OUT)    [ -n "$value" ] && MERGE_OUT="$value" ;;
            SPLIT_IN)     SPLIT_IN="$value" ;;
            SPLIT_OUT)    SPLIT_OUT="$value" ;;
            COMPRESS_IN)  COMPRESS_IN="$value" ;;
            COMPRESS_OUT) COMPRESS_OUT="$value" ;;
            C_LEVEL)      [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -ge 1 ] && [ "$value" -le 22 ] && C_LEVEL="$value" ;;
            C_BLOCK)      [ "$value" = 1 ] && C_BLOCK=1 || C_BLOCK=0 ;;
            # The old C_KEEP key is ignored: it was saved as 0 while dropping was
            # the default. Keeping everything is now the default; C_DROP=1 opts out.
            C_DROP)       [ "$value" = 1 ] && C_KEEP=0 || C_KEEP=1 ;;
            C_VERIFY)     [ "$value" = 0 ] && C_VERIFY=0 || C_VERIFY=1 ;;
            DECOMPRESS_IN)  DECOMPRESS_IN="$value" ;;
            DECOMPRESS_OUT) DECOMPRESS_OUT="$value" ;;
            CRYPT_IN)     CRYPT_IN="$value" ;;
            CRYPT_OUT)    CRYPT_OUT="$value" ;;
            X_COMPAT)     [ "$value" = 1 ] && X_COMPAT=1 || X_COMPAT=0 ;;
            X_VERIFY)     [ "$value" = 0 ] && X_VERIFY=0 || X_VERIFY=1 ;;
            ENCRYPT_IN)   ENCRYPT_IN="$value" ;;
            ENCRYPT_OUT)  ENCRYPT_OUT="$value" ;;
            E_COMPAT)     [ "$value" = 1 ] && E_COMPAT=1 || E_COMPAT=0 ;;
            GROUP_DIR)    GROUP_DIR="$value" ;;
            UNGROUP_DIR)  UNGROUP_DIR="$value" ;;
            BUNDLE_IN)    BUNDLE_IN="$value" ;;
            BUNDLE_OUT)   BUNDLE_OUT="$value" ;;
            BUNDLE_EMU)   BUNDLE_EMU="$value" ;;
        esac
    done < "$CONF"
}

save_settings() {
    mkdir -p "$CONF_DIR"
    {
        printf 'GAMES_DIR=%s\nKEYS_FILE=%s\nPURE=%s\nBROWSE_DIR=%s\n' "$GAMES_DIR" "$KEYS_FILE" "$PURE" "$BROWSE_DIR"
        printf 'MERGE_IN=%s\nMERGE_OUT=%s\nSPLIT_IN=%s\nSPLIT_OUT=%s\n' "$MERGE_IN" "$MERGE_OUT" "$SPLIT_IN" "$SPLIT_OUT"
        printf 'COMPRESS_IN=%s\nCOMPRESS_OUT=%s\nC_LEVEL=%s\nC_BLOCK=%s\nC_DROP=%s\nC_VERIFY=%s\n' \
            "$COMPRESS_IN" "$COMPRESS_OUT" "$C_LEVEL" "$C_BLOCK" "$(( 1 - C_KEEP ))" "$C_VERIFY"
        printf 'DECOMPRESS_IN=%s\nDECOMPRESS_OUT=%s\n' "$DECOMPRESS_IN" "$DECOMPRESS_OUT"
        printf 'CRYPT_IN=%s\nCRYPT_OUT=%s\nX_COMPAT=%s\nX_VERIFY=%s\n' "$CRYPT_IN" "$CRYPT_OUT" "$X_COMPAT" "$X_VERIFY"
        printf 'ENCRYPT_IN=%s\nENCRYPT_OUT=%s\nE_COMPAT=%s\n' "$ENCRYPT_IN" "$ENCRYPT_OUT" "$E_COMPAT"
        printf 'GROUP_DIR=%s\nUNGROUP_DIR=%s\n' "$GROUP_DIR" "$UNGROUP_DIR"
        printf 'BUNDLE_IN=%s\nBUNDLE_OUT=%s\nBUNDLE_EMU=%s\n' "$BUNDLE_IN" "$BUNDLE_OUT" "$BUNDLE_EMU"
    } > "$CONF"
}

# games_dir - the default folder of every job: Setup's, else Curator's.
# system_subdir <folder> <system> - the system's own folder inside a main
# ROM folder: a subfolder named after its ES-DE system (<name> in ES-DE's
# es_systems.xml), any case, directly inside or one level down (ROMS/switch,
# ROMS/Nintendo/switch); the folder itself when it's named so. Fails if none.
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
# its switch subfolder when it's a main ROM folder holding one
games_dir() {
    local d="" sub
    if [ -n "$GAMES_DIR" ]; then d="$GAMES_DIR"
    elif [ -n "${CURATOR_GAMES_DIR:-}" ]; then d="$CURATOR_GAMES_DIR"
    fi
    [ -n "$d" ] || return 0
    if sub="$(system_subdir "${d/#\~/$HOME}" switch)"; then printf '%s' "$sub"; else printf '%s' "$d"; fi
}

# job_in <setting> - a job's input folder: its own setting, else the games folder.
job_in() { if [ -n "$1" ]; then printf '%s' "$1"; else games_dir; fi; }

# job_out <setting> <input> <default subfolder> - a job's output folder.
job_out() {
    if [ -n "$1" ]; then printf '%s' "$1"
    elif [ -n "$2" ]; then printf '%s' "$2/$3"
    fi
}

# show_path <path> <fallback> - the path with ~ for $HOME, or the fallback
# text when it's empty.
show_path() {
    if [ -n "$1" ]; then tui_tilde "$1"; else printf '%s' "$2"; fi
}

# in_label <own setting> - "Folder: ..." text saying where it comes from.
in_label() {
    if [ -n "$1" ]; then tui_tilde "$1"
    elif [ -n "$(games_dir)" ]; then printf '%s (games folder)' "$(tui_tilde "$(games_dir)")"
    else printf '(not set: choose one, or set the games folder in Setup)'
    fi
}

mode_label() {
    if [ "$PURE" -eq 1 ]; then echo "Pure bash (slow, no compiled helper)"
    else echo "Fast (compiled smtool)"; fi
}

# count_ext <dir> <ext>... - files directly in <dir> with any of the extensions.
count_ext() {
    local d="$1" e; shift
    local -a args=()
    for e; do args+=(${args[0]+-o} -iname "*.$e"); done
    find "$d" -maxdepth 1 -type f \( "${args[@]}" \) 2>/dev/null | wc -l
}

# Folder-browser annotation: how many game files a folder holds.
describe_game_dir() {
    local n
    n="$(count_ext "$1" nsp nsz xci xcz)"
    case "$n" in 0) echo "" ;; 1) echo "1 game file" ;; *) echo "$n game files" ;; esac
}

free_space() {
    local parent="$1"
    while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done
    df -h --output=avail "$parent" 2>/dev/null | tail -n1 | tr -d ' '
}

# pick_job_dir <setting var> <title> [<describe fn>] - choose a folder for a
# job setting, or reset it to its default.
pick_job_dir() {
    local var="$1" title="$2" describe="${3:-}" d cur
    local -n ref="$var"
    if [ -n "$ref" ] && tui_yesno "$title" "Currently:
$(tui_tilde "$ref")

Go back to the default, or choose another folder?" "Default" "Choose"; then
        ref=""; save_settings; return 0
    fi
    cur="${ref:-$(games_dir)}"
    d="$(tui_pick_dir "$title" "${cur:-$HOME}" $describe)" || return 1
    ref="$d"
    save_settings
}

# ------------------------------------------------------------ checks

have_build_deps() {
    command -v make >/dev/null 2>&1 && command -v cc >/dev/null 2>&1 \
        && printf '#include <openssl/evp.h>\n#include <zstd.h>\n' | cc -E -x c - >/dev/null 2>&1
}

# Runs every check. Sets CHECK_FAILS (blocking problems) and fills
# CHECK_ITEMS with Setup menu pairs: <tag> "<[ OK ]|[FAIL]|[WARN]> text".
run_checks() {
    CHECK_FAILS=0
    CHECK_ITEMS=()
    local s g
    g="$(games_dir)"
    if [ -z "$g" ]; then
        CHECK_ITEMS+=("games" "[WARN] Games folder: not set (every job's default folder)")
    elif [ -d "$g" ]; then
        CHECK_ITEMS+=("games" "[ OK ] Games folder: $(tui_tilde "$g")$([ -z "$GAMES_DIR" ] && echo " (Curator's)") - $(describe_game_dir "$g")")
    else
        CHECK_ITEMS+=("games" "[WARN] Games folder missing: $(tui_tilde "$g")")
    fi
    if [ -r "$KEYS_FILE" ]; then
        CHECK_ITEMS+=("keys" "[ OK ] Keys file: $(tui_tilde "$KEYS_FILE")")
    else
        CHECK_FAILS=$((CHECK_FAILS + 1))
        CHECK_ITEMS+=("keys" "[FAIL] Keys file not found: $(tui_tilde "$KEYS_FILE")")
    fi
    CHECK_ITEMS+=("mode" "       Mode: $(mode_label) (select to switch)")
    if [ -x "$SMTOOL" ] && ! { "$SMTOOL" 2>&1 || true; } | grep -q nca-read; then
        if [ "$PURE" -eq 1 ]; then CHECK_ITEMS+=("smtool" "[WARN] smtool is out of date; pure-bash mode is on (select to rebuild)")
        else CHECK_FAILS=$((CHECK_FAILS + 1)); CHECK_ITEMS+=("smtool" "[FAIL] smtool is out of date (select to rebuild)"); fi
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
    if [ "$PURE" -eq 1 ] && ! command -v zstd >/dev/null 2>&1; then s+=" zstd"; fi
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
}

# job_ready - the blocking checks pass (else says what to fix).
job_ready() {
    local lines="" i
    run_checks
    [ "$CHECK_FAILS" -eq 0 ] && return 0
    for (( i = 1; i < ${#CHECK_ITEMS[@]}; i += 2 )); do
        [[ "${CHECK_ITEMS[i]}" == "[FAIL]"* ]] && lines+="${CHECK_ITEMS[i]}"$'\n'
    done
    tui_msg "Not ready" "Fix these first (Switch > Setup):

$lines"
    return 1
}

# need_dir <dir> <setting var> <title> - makes sure a job has an existing
# input folder, asking for one if not. Sets ND to the folder.
need_dir() {
    ND="$1"
    if [ -z "$ND" ] || [ ! -d "$ND" ]; then
        pick_job_dir "$2" "$3" describe_game_dir || return 1
        local -n r="$2"; ND="$r"
        [ -d "$ND" ] || return 1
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
    echo "==> Building smtool (make -C tools/nintendo-switch/src/smtool)"
    echo
    if make -C "$SWITCH_DIR/src/smtool"; then echo; echo "==> smtool built: $SMTOOL"
    else echo; echo "==> Build FAILED - see the errors above."; fi
    tui_pause
}

# ---------------------------------------------------------------- running jobs

job_args() {
    JOB_ARGS=(-k "$KEYS_FILE")
    [ "$PURE" -eq 1 ] && JOB_ARGS+=(--pure-bash)
    return 0
}

# log_summary <log> - the "Batch summary" section, else the last lines.
log_summary() {
    local s
    s="$(sed -n '/^==> Batch summary/,$p' "$1")"
    [ -n "$s" ] || s="$(grep -v '^\s*$' "$1" | tail -n 8)"
    printf '%s' "$s"
}

# run_job <title> <log name> <command...> - runs a job in the plain
# terminal with its output live, saves a log, then shows the summary.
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
    tui_pause "Finished (exit status $rc). Press Enter for the summary..."
    if tui_yesno "$title result" "$(log_summary "$log")

Log: $(tui_tilde "$log")" "View log" "Close"; then
        tui_textfile "$(basename "$log")" "$log"
    fi
    return "$rc"
}

# show_preview <title> <command...> - runs a dry run (or any report) behind
# a "please wait" box and shows its output.
show_preview() {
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

# logs_menu <title> <log name>... - past runs of the given jobs, newest first.
logs_menu() {
    local title="$1" f n choice
    shift
    local -a pats=() items=()
    for n in "$@"; do pats+=("$LOG_DIR/$n-"*.log); done
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        items+=("$(basename "$f")" "$(log_summary "$f" | head -n1 | sed 's/^==> //' | cut -c1-80)")
    done < <(ls -1t "${pats[@]}" 2>/dev/null | head -n 40)
    if [ "${#items[@]}" -eq 0 ]; then
        tui_msg "$title" "No logs yet. Each run saves one to $(tui_tilde "$LOG_DIR")."
        return
    fi
    while true; do
        choice="$(tui_menu "$title" "Newest first:" "${items[@]}")" || return
        tui_textfile "$choice" "$LOG_DIR/$choice"
    done
}
ALL_LOGS=(merge split compress decompress decrypt encrypt group ungroup)

# confirm <title> <text> <button> - a yes/no before a batch job.
confirm() { tui_yesno "$1" "$2" "$3" "Cancel"; }

# ---------------------------------------------------------------- Setup

set_games_dir() {
    local d
    d="$(tui_pick_dir "Choose your games folder (every job's default)" "$(games_dir)" describe_game_dir)" || return 1
    GAMES_DIR="$d"
    save_settings
}

set_keys() {
    local f
    f="$(tui_pick_file "Keys file (prod.keys)" "$KEYS_FILE")" || return 1
    KEYS_FILE="$f"
    save_settings
}

setup_screen() {
    local choice head
    while true; do
        run_checks
        head="All required checks passed."
        [ "$CHECK_FAILS" -gt 0 ] && head="$CHECK_FAILS problem(s) must be fixed before running a job."
        choice="$(tui_menu "Setup" "$head Select an item to change or fix it.
Saved to $(tui_tilde "$CONF")" "${CHECK_ITEMS[@]}" \
            "logs" "       Logs of every job")" || return
        case "$choice" in
            games)  set_games_dir ;;
            keys)   set_keys ;;
            mode)   PURE=$(( 1 - PURE )); save_settings ;;
            smtool) build_smtool ;;
            build)  build_smtool ;;
            tools)  tui_msg "Required programs" "The Switch tools need xxd and openssl; pure-bash mode also needs the zstd program to compress.

Arch:          sudo pacman -S vim openssl zstd      (xxd ships with vim)
Debian/Ubuntu: sudo apt install xxd openssl zstd
Fedora:        sudo dnf install vim-common openssl zstd" ;;
            logs)   logs_menu "Logs" "${ALL_LOGS[@]}" ;;
        esac
    done
}

# ---------------------------------------------------------------- Merge

# Turns `switch-merge.sh --list` output into a readable report. Mirrors
# the script's own grouping: per base title, the highest-version base and
# update are used, every DLC is included, and a title with no base is
# skipped.
build_report() {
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
        }'
}

merge_preview() {
    local in="$1" out="$2"
    job_args
    "$MERGE_SH" --list "${JOB_ARGS[@]}" "$in" 2>&1 | build_report
    printf '\nOutput folder: %s\n' "$out"
}

merge_screen() {
    local choice in out n
    while true; do
        in="$(job_in "$MERGE_IN")"; out="$(job_out "$MERGE_OUT" "$in" merged)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp xci)"
        choice="$(tui_menu "Merge" "Merges each game's base, update and DLC (.nsp/.xci) into one installable NSP per game. The reverse of Split.
Mode: $(mode_label)" \
            "input"   "Folder:  $(in_label "$MERGE_IN")" \
            "output"  "Output:  $(show_path "$MERGE_OUT" "merged/ inside the folder")" \
            "preview" ">> Preview: what will be merged (nothing is changed)" \
            "run"     ">> Merge $n file(s)" \
            "logs"    "   Logs of past merges")" || return
        case "$choice" in
            input)  pick_job_dir MERGE_IN "Folder to merge" describe_game_dir ;;
            output) pick_job_dir MERGE_OUT "Where merged NSPs go" ;;
            logs)   logs_menu "Merge logs" merge ;;
            preview|run)
                need_dir "$in" MERGE_IN "Folder to merge" || continue; in="$ND"
                out="$(job_out "$MERGE_OUT" "$in" merged)"
                job_ready || continue
                if [ "$choice" = preview ]; then
                    show_preview "Merge preview: $(tui_tilde "$in")" merge_preview "$in" "$out"
                else
                    confirm "Merge" "Merge every game in this folder into one NSP per game?

Folder:  $(tui_tilde "$in") ($(count_ext "$in" nsp xci) files)
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)

Merged files are about as large as all of a game's inputs combined. Preview shows exactly what will be merged." "Merge" || continue
                    job_args
                    run_job "Merge" merge "$MERGE_SH" -o "$out" "${JOB_ARGS[@]}" "$in"
                fi ;;
        esac
    done
}

# ---------------------------------------------------------------- Bundle

bundle_emu_args() {   # BEMU: --emulator <file> when one is set
    BEMU=(); [ -n "$BUNDLE_EMU" ] && BEMU=(--emulator "${BUNDLE_EMU/#\~/$HOME}")
}

bundle_screen() {
    local choice in out n emu
    while true; do
        in="$(job_in "$BUNDLE_IN")"; out="$(job_out "$BUNDLE_OUT" "$in" bundles)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp xci)"
        emu="$(show_path "$BUNDLE_EMU" "found where ES-DE looks: ~/Applications/Eden*.AppImage")"
        choice="$(tui_menu "Bundle" "Makes each game one executable file for Linux (an AppImage), like nes-bundler: the game (base, update and DLC merged), the Eden emulator and your keys, started full screen with a double click. Saves and settings go in a \"<bundle>.data\" folder next to it.
A bundle holds your console keys and the game: it's for your own use. Never share it.
Mode: $(mode_label)" \
            "input"    "Folder:   $(in_label "$BUNDLE_IN")" \
            "output"   "Output:   $(show_path "$BUNDLE_OUT" "bundles/ inside the folder")" \
            "emulator" "Emulator: $emu" \
            "preview"  ">> Preview: what will be made (nothing is changed)" \
            "run"      ">> Bundle the games in $n file(s)" \
            "logs"     "   Logs of past bundles")" || return
        case "$choice" in
            input)  pick_job_dir BUNDLE_IN "Folder of games to bundle" describe_game_dir ;;
            output) pick_job_dir BUNDLE_OUT "Where bundles go" ;;
            emulator)
                local f
                f="$(tui_pick_file "The Eden AppImage to put in bundles (empty: found automatically)" "${BUNDLE_EMU:-$HOME/Applications/}")" || continue
                [ -z "$f" ] || [ -f "${f/#\~/$HOME}" ] || { tui_msg "Bundle" "Not a file: $f"; continue; }
                BUNDLE_EMU="$f"; save_settings ;;
            logs)   logs_menu "Bundle logs" bundle ;;
            preview|run)
                need_dir "$in" BUNDLE_IN "Folder of games to bundle" || continue; in="$ND"
                out="$(job_out "$BUNDLE_OUT" "$in" bundles)"
                job_ready || continue
                job_args; bundle_emu_args
                if [ "$choice" = preview ]; then
                    show_preview "Bundle preview: $(tui_tilde "$in")" "$BUNDLE_SH" -n -o "$out" "${BEMU[@]+"${BEMU[@]}"}" "${JOB_ARGS[@]}" "$in"
                else
                    confirm "Bundle" "Make one executable per game in this folder?

Folder:  $(tui_tilde "$in") ($n files)
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)

Each bundle is about as large as its game plus the emulator; games with an update or DLC are merged first (in the cache, removed afterwards). The bundles hold your keys: keep them to yourself." "Bundle" || continue
                    run_job "Bundle" bundle "$BUNDLE_SH" -o "$out" "${BEMU[@]+"${BEMU[@]}"}" "${JOB_ARGS[@]}" "$in"
                fi ;;
        esac
    done
}

# ---------------------------------------------------------------- Split

split_screen() {
    local choice in out n
    while true; do
        in="$(job_in "$SPLIT_IN")"; out="$(job_out "$SPLIT_OUT" "$in" split)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp nsz xci xcz)"
        choice="$(tui_menu "Split" "Splits files holding several titles (a merged game, a bundled base + update + DLC, a multi-game cartridge) into one NSP per title. The reverse of Merge.
Mode: $(mode_label)" \
            "input"   "Folder:  $(in_label "$SPLIT_IN")" \
            "output"  "Output:  $(show_path "$SPLIT_OUT" "split/ inside the folder")" \
            "preview" ">> Preview: the titles in each file and what each becomes" \
            "run"     ">> Split $n file(s) (.nsp/.nsz/.xci/.xcz)" \
            "logs"    "   Logs of past splits")" || return
        case "$choice" in
            input)  pick_job_dir SPLIT_IN "Folder to split" describe_game_dir ;;
            output) pick_job_dir SPLIT_OUT "Where split files go" ;;
            logs)   logs_menu "Split logs" split ;;
            preview|run)
                need_dir "$in" SPLIT_IN "Folder to split" || continue; in="$ND"
                out="$(job_out "$SPLIT_OUT" "$in" split)"
                job_ready || continue
                job_args
                if [ "$choice" = preview ]; then
                    show_preview "Split preview: $(tui_tilde "$in")" "$SPLIT_SH" -n -o "$out" "${JOB_ARGS[@]}" "$in"
                else
                    confirm "Split" "Split every file in this folder that holds more than one title?

Folder:  $(tui_tilde "$in") ($(count_ext "$in" nsp nsz xci xcz) files)
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)

Each title gets its own NSP (or NSZ if it was compressed). Files are copied, not changed. A merged file splits into the game (with its update already applied) and each DLC." "Split" || continue
                    run_job "Split" split "$SPLIT_SH" -o "$out" "${JOB_ARGS[@]}" "$in"
                fi ;;
        esac
    done
}

# ---------------------------------------------------------------- Compress / Decompress

compress_args() {   # <0|1 decompress>
    job_args
    if [ "$1" -eq 0 ]; then
        JOB_ARGS+=(-l "$C_LEVEL")
        [ "$C_BLOCK" -eq 1 ] && JOB_ARGS+=(-B)
        [ "$C_KEEP" -eq 1 ] || JOB_ARGS+=(--drop)
        [ "$C_VERIFY" -eq 1 ] && JOB_ARGS+=(-V)
    fi
    return 0
}

compress_set_level() {
    local v
    v="$(tui_input "Compression level" "zstd level, 1-22. Higher is smaller and slower; 18 is the usual choice (nsz's default). 19-22 get much slower for little gain." "$C_LEVEL")" || return
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ] && [ "$v" -le 22 ]; then C_LEVEL="$v"; save_settings
    else tui_msg "Compression level" "Level must be a number from 1 to 22 (got: $v)."; fi
}

compress_screen() {
    local choice in out n fmt keep verify
    while true; do
        in="$(job_in "$COMPRESS_IN")"; out="$(job_out "$COMPRESS_OUT" "$in" compressed)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp xci)"
        if [ "$C_BLOCK" -eq 1 ]; then fmt="Block (random access, slightly larger)"; else fmt="Solid (smallest)"; fi
        if [ "$C_KEEP" -eq 1 ]; then keep="Keep everything (decompresses byte-identical)"; else keep="Drop update deltas and XCI system partitions (like nsz, not byte-identical)"; fi
        if [ "$C_VERIFY" -eq 1 ]; then verify="On (decompress and hash-check every NCA)"; else verify="Off"; fi
        choice="$(tui_menu "Compress" "NSP/XCI -> NSZ/XCZ. Compressed games install and run in tools that support NSZ/XCZ. The reverse of Decompress.
Mode: $(mode_label)" \
            "input"   "Folder:   $(in_label "$COMPRESS_IN")" \
            "output"  "Output:   $(show_path "$COMPRESS_OUT" "compressed/ inside the folder")" \
            "level"   "Level:    $C_LEVEL" \
            "format"  "Format:   $fmt" \
            "keep"    "Contents: $keep" \
            "verify"  "Verify:   $verify" \
            "preview" ">> Preview: what each file becomes (nothing is changed)" \
            "run"     ">> Compress $n file(s) (.nsp/.xci)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            input)  pick_job_dir COMPRESS_IN "Folder to compress" describe_game_dir ;;
            output) pick_job_dir COMPRESS_OUT "Where compressed files go" ;;
            level)  compress_set_level ;;
            format) C_BLOCK=$(( 1 - C_BLOCK )); save_settings ;;
            keep)   C_KEEP=$(( 1 - C_KEEP )); save_settings ;;
            verify) C_VERIFY=$(( 1 - C_VERIFY )); save_settings ;;
            logs)   logs_menu "Compress logs" compress ;;
            preview|run)
                need_dir "$in" COMPRESS_IN "Folder to compress" || continue; in="$ND"
                out="$(job_out "$COMPRESS_OUT" "$in" compressed)"
                job_ready || continue
                compress_args 0
                if [ "$choice" = preview ]; then
                    show_preview "Compress preview: $(tui_tilde "$in")" "$COMPRESS_SH" -n -o "$out" "${JOB_ARGS[@]}" "$in"
                    continue
                fi
                n="$(count_ext "$in" nsp xci)"
                [ "$n" -gt 0 ] || { tui_msg "Nothing to do" "No .nsp or .xci files directly in $(tui_tilde "$in")."; continue; }
                confirm "Compress" "Compress $n file(s)?

Folder:  $(tui_tilde "$in")
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)
Level:   $C_LEVEL, $([ "$C_BLOCK" -eq 1 ] && echo block || echo solid)$([ "$C_KEEP" -eq 1 ] && echo ", keep everything" || echo ", drop deltas/partitions")$([ "$C_VERIFY" -eq 1 ] && echo ", verify")

Existing output files are skipped." "Compress" || continue
                run_job "Compress" compress "$COMPRESS_SH" -o "$out" "${JOB_ARGS[@]}" "$in" ;;
        esac
    done
}

decompress_screen() {
    local choice in out n
    while true; do
        in="$(job_in "$DECOMPRESS_IN")"; out="$(job_out "$DECOMPRESS_OUT" "$in" decompressed)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsz xcz)"
        choice="$(tui_menu "Decompress" "NSZ/XCZ -> NSP/XCI, byte-for-byte the files they were compressed from (every NCA hash-checked). The reverse of Compress.
Mode: $(mode_label)" \
            "input"   "Folder:  $(in_label "$DECOMPRESS_IN")" \
            "output"  "Output:  $(show_path "$DECOMPRESS_OUT" "decompressed/ inside the folder")" \
            "preview" ">> Preview: what each file becomes (nothing is changed)" \
            "run"     ">> Decompress $n file(s) (.nsz/.xcz)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            input)  pick_job_dir DECOMPRESS_IN "Folder to decompress" describe_game_dir ;;
            output) pick_job_dir DECOMPRESS_OUT "Where decompressed files go" ;;
            logs)   logs_menu "Decompress logs" decompress ;;
            preview|run)
                need_dir "$in" DECOMPRESS_IN "Folder to decompress" || continue; in="$ND"
                out="$(job_out "$DECOMPRESS_OUT" "$in" decompressed)"
                job_ready || continue
                compress_args 1
                if [ "$choice" = preview ]; then
                    show_preview "Decompress preview: $(tui_tilde "$in")" "$DECOMPRESS_SH" -n -o "$out" "${JOB_ARGS[@]}" "$in"
                    continue
                fi
                n="$(count_ext "$in" nsz xcz)"
                [ "$n" -gt 0 ] || { tui_msg "Nothing to do" "No .nsz or .xcz files directly in $(tui_tilde "$in")."; continue; }
                confirm "Decompress" "Decompress $n file(s)?

Folder:  $(tui_tilde "$in")
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)

Existing output files are skipped." "Decompress" || continue
                run_job "Decompress" decompress "$DECOMPRESS_SH" -o "$out" "${JOB_ARGS[@]}" "$in" ;;
        esac
    done
}

# ---------------------------------------------------------------- Decrypt / Encrypt

crypt_args() {   # <0|1 encrypt>
    job_args
    if [ "$1" -eq 0 ]; then
        [ "$X_COMPAT" -eq 1 ] && JOB_ARGS+=(--compat)
        [ "$X_VERIFY" -eq 1 ] && JOB_ARGS+=(-V)
    else
        [ "$E_COMPAT" -eq 1 ] && JOB_ARGS+=(--compat)
    fi
    return 0
}

decrypt_screen() {
    local choice in out n fmt verify
    while true; do
        in="$(job_in "$CRYPT_IN")"; out="$(job_out "$CRYPT_OUT" "$in" decrypted)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp xci)"
        if [ "$X_COMPAT" -eq 1 ]; then fmt="Readable by other tools (--compat)"; else fmt="Lossless (default)"; fi
        if [ "$X_VERIFY" -eq 1 ]; then verify="On (re-encrypt and check every NCA)"; else verify="Off"; fi
        choice="$(tui_menu "Decrypt" "Decrypts the NCAs inside NSP/XCI files with your keys. Compressed files must be decompressed first. The reverse of Encrypt.
Mode: $(mode_label)" \
            "input"   "Folder:  $(in_label "$CRYPT_IN")" \
            "output"  "Output:  $(show_path "$CRYPT_OUT" "decrypted/ inside the folder")" \
            "format"  "Format:  $fmt" \
            "verify"  "Verify:  $verify" \
            "preview" ">> Preview: which NCAs would be decrypted in each file" \
            "run"     ">> Decrypt $n file(s) (.nsp/.xci)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            input)  pick_job_dir CRYPT_IN "Folder to decrypt" describe_game_dir ;;
            output) pick_job_dir CRYPT_OUT "Where decrypted files go" ;;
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
            logs)   logs_menu "Decrypt logs" decrypt ;;
            preview|run)
                need_dir "$in" CRYPT_IN "Folder to decrypt" || continue; in="$ND"
                out="$(job_out "$CRYPT_OUT" "$in" decrypted)"
                job_ready || continue
                crypt_args 0
                if [ "$choice" = preview ]; then
                    show_preview "Decrypt preview: $(tui_tilde "$in")" "$DECRYPT_SH" -n -o "$out" "${JOB_ARGS[@]}" "$in"
                    continue
                fi
                n="$(count_ext "$in" nsp xci)"
                [ "$n" -gt 0 ] || { tui_msg "Nothing to do" "No .nsp or .xci files directly in $(tui_tilde "$in")."; continue; }
                confirm "Decrypt" "Decrypt $n file(s)?

Folder:  $(tui_tilde "$in")
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)
Format:  $fmt

Outputs are the same size as the inputs. Files already decrypted are copied unchanged; existing output files are skipped." "Decrypt" || continue
                run_job "Decrypt" decrypt "$DECRYPT_SH" -o "$out" "${JOB_ARGS[@]}" "$in" ;;
        esac
    done
}

encrypt_screen() {
    local choice in out n guess
    while true; do
        in="$(job_in "$ENCRYPT_IN")"; out="$(job_out "$ENCRYPT_OUT" "$in" encrypted)"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp xci)"
        if [ "$E_COMPAT" -eq 1 ]; then guess="Guess sections other tools marked unencrypted (--compat)"; else guess="Off (files from Decrypt don't need it)"; fi
        choice="$(tui_menu "Encrypt" "Encrypts decrypted NSP/XCI files back to the exact originals (every NCA hash-checked). The reverse of Decrypt.
Mode: $(mode_label)" \
            "input"   "Folder:  $(in_label "$ENCRYPT_IN")" \
            "output"  "Output:  $(show_path "$ENCRYPT_OUT" "encrypted/ inside the folder")" \
            "compat"  "Other tools' files: $guess" \
            "preview" ">> Preview: which NCAs would be encrypted in each file" \
            "run"     ">> Encrypt $n file(s) (.nsp/.xci)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            input)  pick_job_dir ENCRYPT_IN "Folder to encrypt" describe_game_dir ;;
            output) pick_job_dir ENCRYPT_OUT "Where encrypted files go" ;;
            compat) E_COMPAT=$(( 1 - E_COMPAT )); save_settings ;;
            logs)   logs_menu "Encrypt logs" encrypt ;;
            preview|run)
                need_dir "$in" ENCRYPT_IN "Folder to encrypt" || continue; in="$ND"
                out="$(job_out "$ENCRYPT_OUT" "$in" encrypted)"
                job_ready || continue
                crypt_args 1
                if [ "$choice" = preview ]; then
                    show_preview "Encrypt preview: $(tui_tilde "$in")" "$ENCRYPT_SH" -n -o "$out" "${JOB_ARGS[@]}" "$in"
                    continue
                fi
                n="$(count_ext "$in" nsp xci)"
                [ "$n" -gt 0 ] || { tui_msg "Nothing to do" "No .nsp or .xci files directly in $(tui_tilde "$in")."; continue; }
                confirm "Encrypt" "Encrypt $n file(s)?

Folder:  $(tui_tilde "$in")
Output:  $(tui_tilde "$out") ($(free_space "$out") free)
Mode:    $(mode_label)

Outputs are the same size as the inputs. Files already encrypted are copied unchanged; existing output files are skipped." "Encrypt" || continue
                run_job "Encrypt" encrypt "$ENCRYPT_SH" -o "$out" "${JOB_ARGS[@]}" "$in" ;;
        esac
    done
}

# ---------------------------------------------------------------- Group / Ungroup

count_game_folders() {
    find "$1" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | grep -cE '\[[0-9A-Fa-f]{16}\]$'
}

group_screen() {
    local choice in n
    while true; do
        in="$(job_in "$GROUP_DIR")"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_ext "$in" nsp nsz xci xcz)"
        choice="$(tui_menu "Group" "Moves every game file directly in the folder into a folder per game, \"<Game name> [<title ID>]\", with its updates and DLC. Nothing is overwritten. The reverse of Ungroup.
Mode: $(mode_label)" \
            "input"   "Folder:  $(in_label "$GROUP_DIR")" \
            "preview" ">> Preview: where each file would move (nothing is changed)" \
            "run"     ">> Group $n file(s)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            input) pick_job_dir GROUP_DIR "Folder to group" describe_game_dir ;;
            logs)  logs_menu "Group logs" group ;;
            preview|run)
                need_dir "$in" GROUP_DIR "Folder to group" || continue; in="$ND"
                job_ready || continue
                job_args
                if [ "$choice" = preview ]; then
                    show_preview "Group preview: $(tui_tilde "$in")" "$GROUP_SH" -n "${JOB_ARGS[@]}" "$in"
                else
                    confirm "Group" "Move every game file directly in
$(tui_tilde "$in")
into a folder per game?

Files already in subfolders aren't touched. Ungroup moves them back." "Group" || continue
                    run_job "Group" group "$GROUP_SH" "${JOB_ARGS[@]}" "$in"
                fi ;;
        esac
    done
}

ungroup_screen() {
    local choice in n
    while true; do
        in="$(job_in "$UNGROUP_DIR")"
        n=0; [ -n "$in" ] && [ -d "$in" ] && n="$(count_game_folders "$in")"
        choice="$(tui_menu "Ungroup" "Moves the game files out of every game folder (\"... [title ID]\") back into the folder, and removes each game folder once empty. Nothing is overwritten. The reverse of Group." \
            "input"   "Folder:  $(in_label "$UNGROUP_DIR")" \
            "preview" ">> Preview: which files would move (nothing is changed)" \
            "run"     ">> Ungroup $n game folder(s)" \
            "logs"    "   Logs of past runs")" || return
        case "$choice" in
            input) pick_job_dir UNGROUP_DIR "Folder to ungroup" describe_game_dir ;;
            logs)  logs_menu "Ungroup logs" ungroup ;;
            preview|run)
                need_dir "$in" UNGROUP_DIR "Folder to ungroup" || continue; in="$ND"
                if [ "$choice" = preview ]; then
                    show_preview "Ungroup preview: $(tui_tilde "$in")" "$UNGROUP_SH" -n "$in"
                else
                    confirm "Ungroup" "Move the game files out of every game folder in
$(tui_tilde "$in")
back into it, removing the folders once empty?" "Ungroup" || continue
                    run_job "Ungroup" ungroup "$UNGROUP_SH" "$in"
                fi ;;
        esac
    done
}

# ---------------------------------------------------------------- Browse
# Games (grouped by switch-scan.sh) > a game's files > a file's components,
# with the operations that fit each level.

LIB_CHANGED=0      # 1 once an operation moved or created files

# show_report <title> <command...> - a report behind a "please wait" box.
show_report() {
    local title="$1" tmp
    shift
    tmp="$(mktemp)"
    tui_info "$title

Reading..."
    "$@" > "$tmp" 2>&1
    tui_textfile "$title" "$tmp"
    rm -f "$tmp"
}

# library_scan <dir> - fills LIB_IDS (games in name order), LIB_NAME[id],
# LIB_SUM[id], LIB_FILES[id] (newline-separated) and LIB_FSUM[path].
library_scan() {
    local dir="$1" tmp kind a b c rc
    tmp="$(mktemp -d)"
    job_args
    tui_info "Scanning $(tui_tilde "$dir") and its subfolders

Reading each game file's titles. This takes a moment per file."
    "$SCAN_SH" --curator "${JOB_ARGS[@]}" "$dir" > "$tmp/list" 2> "$tmp/err"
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

browse_screen() {
    local dir choice id i
    dir="$(job_in "$BROWSE_DIR")"
    need_dir "$dir" BROWSE_DIR "Folder to browse" || return; dir="$ND"
    job_ready || return
    library_scan "$dir" || return
    while true; do
        local -a items=("folder" "Folder: $(in_label "$BROWSE_DIR") (change)" "rescan" "Scan again")
        for (( i = 0; i < ${#LIB_IDS[@]}; i++ )); do
            id="${LIB_IDS[i]}"
            items+=("$((i + 1))" "${LIB_NAME[$id]}  ($(sed 's/, [0-9]* files\{0,1\}$//' <<< "${LIB_SUM[$id]}"))")
        done
        [ "${#LIB_ERRORS[@]}" -eq 0 ] || items+=("problems" "${#LIB_ERRORS[@]} file(s) couldn't be read")
        choice="$(tui_menu "Browse" "$(tui_tilde "$dir") and its subfolders: ${#LIB_IDS[@]} game(s). Pick one for its files and what you can do with them." "${items[@]}")" || return
        case "$choice" in
            folder)
                pick_job_dir BROWSE_DIR "Folder to browse" describe_game_dir || continue
                dir="$(job_in "$BROWSE_DIR")"
                [ -d "$dir" ] || continue
                library_scan "$dir" || return ;;
            rescan)   library_scan "$dir" || return ;;
            problems) tui_msg "Unreadable files" "$(printf '%s\n' "${LIB_ERRORS[@]}")" ;;
            *)
                id="${LIB_IDS[choice - 1]}"
                LIB_CHANGED=0
                local -a files=()
                mapfile -t files < <(printf '%s' "${LIB_FILES[$id]}")
                game_menu "$id" "${LIB_NAME[$id]}" "${LIB_SUM[$id]}" "${files[@]}"
                if [ "$LIB_CHANGED" -eq 1 ]; then library_scan "$dir" || return; fi ;;
        esac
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
        tui_game_items items   # Curator's (Play...), first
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
        job_args
        case "$choice" in
            @*)      tui_game_pick "$choice" && { GAME_PICKED=1; break; } ;;
            check)   show_report "Check: $name" "$CHECK_SH" "${JOB_ARGS[@]}" "${files[@]}" ;;
            merge)   game_merge "${files[@]}" ;;
            group)
                show_preview "Group preview: $name" "$GROUP_SH" -n "${JOB_ARGS[@]}" "${files[@]}"
                confirm "Group" "Move this game's files into its game folder, as previewed?" "Group" || continue
                run_job "Group" group "$GROUP_SH" "${JOB_ARGS[@]}" "${files[@]}"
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
                show_preview "Ungroup preview: $name" "$UNGROUP_SH" -n "${dirs[@]}"
                confirm "Ungroup" "Move this game's files out of its game folder, as previewed?" "Ungroup" || continue
                run_job "Ungroup" ungroup "$UNGROUP_SH" "${dirs[@]}"
                LIB_CHANGED=1; break ;;
            *)  file_menu "${files[choice - 1]}" ;;
        esac
    done
    TUI_BACKTITLE="$bt"
}

game_merge() {
    local -a nsp=()
    local f out
    for f in "$@"; do case "${f,,}" in *.nsp|*.xci) nsp+=("$f") ;; esac; done
    if [ "${#nsp[@]}" -eq 0 ]; then
        tui_msg "Merge" "Merging needs .nsp or .xci files; this game only has compressed ones. Decompress them first (pick a file, then Decompress)."
        return
    fi
    out="$(job_out "$MERGE_OUT" "$(dirname "${nsp[0]}")" merged)"
    job_ready || return
    show_preview "Merge preview" merge_preview_files "$out" "${nsp[@]}"
    confirm "Merge" "Merge ${#nsp[@]} file(s) into one installable NSP, as previewed?

Output:  $(tui_tilde "$out")
Mode:    $(mode_label)$([ "${#nsp[@]}" -lt "$#" ] && echo "

Compressed files (.nsz/.xcz) are left out: decompress them first to include them.")" "Merge" || return
    job_args
    run_job "Merge" merge "$MERGE_SH" -o "$out" "${JOB_ARGS[@]}" "${nsp[@]}"
    LIB_CHANGED=1
}

merge_preview_files() {
    local out="$1"; shift
    job_args
    "$MERGE_SH" --list "${JOB_ARGS[@]}" "$@" 2>&1 | build_report
    printf '\nOutput folder: %s\n' "$out"
}

# file_menu <path> - one file: check, components, and the per-file jobs.
file_menu() {
    local f="$1" choice dir ext tmp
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
        job_args
        case "$choice" in
            check)  show_report "Check: $(basename "$f")" "$CHECK_SH" "${JOB_ARGS[@]}" "$f" ;;
            verify)
                clear; echo "Verifying $(basename "$f") - this reads the whole file..."
                tmp="$(mktemp)"
                "$CHECK_SH" -V "${JOB_ARGS[@]}" "$f" > "$tmp" 2>&1
                tui_textfile "Check + verify: $(basename "$f")" "$tmp"; rm -f "$tmp" ;;
            parts)  components_menu "$f" ;;
            compress)
                job_ready || continue; compress_args 0
                run_job "Compress" compress "$COMPRESS_SH" -o "$dir/compressed" "${JOB_ARGS[@]}" "$f"; LIB_CHANGED=1 ;;
            decompress)
                job_ready || continue; compress_args 1
                run_job "Decompress" decompress "$DECOMPRESS_SH" -o "$dir/decompressed" "${JOB_ARGS[@]}" "$f"; LIB_CHANGED=1 ;;
            decrypt)
                job_ready || continue; crypt_args 0
                run_job "Decrypt" decrypt "$DECRYPT_SH" -o "$dir/decrypted" "${JOB_ARGS[@]}" "$f"; LIB_CHANGED=1 ;;
            encrypt)
                job_ready || continue; crypt_args 1
                run_job "Encrypt" encrypt "$ENCRYPT_SH" -o "$dir/encrypted" "${JOB_ARGS[@]}" "$f"; LIB_CHANGED=1 ;;
            split)
                job_ready || continue
                run_job "Split" split "$SPLIT_SH" -o "$dir/split" "${JOB_ARGS[@]}" "$f"; LIB_CHANGED=1 ;;
        esac
    done
}

components_menu() {
    local f="$1" tmp kind name size desc choice s
    tmp="$(mktemp)"
    job_args
    tui_info "Listing the components of $(basename "$f")..."
    "$CHECK_SH" --components "${JOB_ARGS[@]}" "$f" > "$tmp" 2>/dev/null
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
        show_report "$choice" "$CHECK_SH" -c "$choice" "${JOB_ARGS[@]}" "$f"
    done
}

# ---------------------------------------------------------------- main menu

main() {
    load_settings
    local choice setup_desc quit_label="Back" g
    [ "$STANDALONE" -eq 1 ] && quit_label="Quit"
    while true; do
        run_checks
        g="$(games_dir)"
        if [ "$CHECK_FAILS" -eq 0 ]; then setup_desc="games folder, keys, mode, logs - ready"
        else setup_desc="$CHECK_FAILS problem(s) to fix"; fi
        choice="$(TUI_CANCEL_LABEL="$quit_label" tui_menu "Switch" "Nintendo Switch games: browse and check them, merge or split titles, compress, decrypt, and sort them into a folder per game.
Games folder: $(show_path "$g" "not set yet (Setup)")" \
            "Setup"    "Setup: $setup_desc" \
            "Browse"   "Your games by title: check files, look inside, merge, group..." \
            "Merge"    "Merge base + update + DLC into one NSP per game" \
            "Split"    "Split files holding several titles into one NSP per title" \
            "Compress" "Compress NSP/XCI to NSZ/XCZ" \
            "Decompress" "Decompress NSZ/XCZ back to NSP/XCI" \
            "Decrypt"  "Decrypt NSP/XCI with your keys" \
            "Encrypt"  "Encrypt decrypted NSP/XCI back to the originals" \
            "Group"    "Move game files into a folder per game" \
            "Ungroup"  "Move game files out of their game folders" \
            "Bundle"   "Make each game one executable (game + Eden + keys)")" || break
        case "$choice" in
            Setup)    setup_screen ;;
            Browse)   browse_screen ;;
            Merge)    merge_screen ;;
            Split)    split_screen ;;
            Compress) compress_screen ;;
            Decompress) decompress_screen ;;
            Decrypt)  decrypt_screen ;;
            Encrypt)  encrypt_screen ;;
            Group)    group_screen ;;
            Bundle)   bundle_screen ;;
            Ungroup)  ungroup_screen ;;
        esac
    done
    [ "$STANDALONE" -eq 1 ] && clear
    return 0
}

# Non-interactive entry points for Curator's Games screen.
case "${1:-}" in
    --games-dir)
        load_settings
        games_dir; echo
        exit 0 ;;
    --system-files)
        load_settings
        k="${KEYS_FILE/#\~/$HOME}"
        [ -r "$k" ] && printf 'prod.keys\t%s\n' "$(readlink -f "$k")"
        [ -r "$(dirname "$k")/title.keys" ] && printf 'title.keys\t%s\n' "$(readlink -f "$(dirname "$k")/title.keys")"
        exit 0 ;;
    --playable)
        shift
        dry=(); [ "${1:-}" = -n ] && { dry=(-n); shift; }
        [ $# -ge 2 ] || { echo "usage: tui.sh --playable [-n] <cache dir> <file>..." >&2; exit 1; }
        load_settings
        job_args
        cache="$1"; shift
        exec "$SWITCH_DIR/switch-playable.sh" "${dry[@]}" -c "$cache" "${JOB_ARGS[@]}" "$@" ;;
    --scan)
        shift
        load_settings
        job_args
        # a main ROM folder: just its switch subfolder, if it has one
        dirs=(); for a in "$@"; do if sub="$(system_subdir "$a" switch)"; then dirs+=("$sub"); else dirs+=("$a"); fi; done
        exec "$SCAN_SH" --curator "${JOB_ARGS[@]}" "${dirs[@]}" ;;
    --game)
        shift
        [ $# -ge 4 ] || { echo "usage: tui.sh --game <id> <name> <summary> <file>..." >&2; exit 1; }
        load_settings
        job_args
        [ "$STANDALONE" -eq 0 ] && TUI_BACKTITLE="Curator > Games"
        id="$1"; name="$2"; summary="$3"; shift 3
        # each file's part in the game ("Base v0", "Update ...") for the menu
        declare -A LIB_FSUM=()
        while IFS=$'\t' read -r kind gid path fsum; do
            [ "$kind" = FILE ] && [ "$gid" = "$id" ] && LIB_FSUM[$path]="$fsum"
        done < <("$SCAN_SH" --curator --no-names "${JOB_ARGS[@]}" "$@" 2>/dev/null)
        game_menu "$id" "$name" "$summary" "$@"
        [ "${GAME_PICKED:-0}" -eq 1 ] && exit 20   # one of Curator's items (Play)
        [ "$STANDALONE" -eq 1 ] && clear
        [ "$LIB_CHANGED" -eq 1 ] && exit 10
        exit 0 ;;
esac

main
