#!/usr/bin/env bash
# switch-scan.sh - list Nintendo Switch game files (NSP, NSZ, XCI, XCZ)
# grouped by game: each base game with its updates and DLC, whatever
# folders and files they're in.
#
# Usage: switch-scan.sh [-k prod.keys] [--tsv | --curator] [--no-names]
#                       [--shallow] [--pure-bash] [<file-or-dir> ...]
#   --tsv       machine-readable lines instead of the grouped list:
#                 FILE<TAB>path<TAB>format<TAB>size
#                 TITLE<TAB>path<TAB>base_id<TAB>title_id<TAB>type<TAB>version<TAB>name<TAB>display_version
#                 ERROR<TAB>path<TAB>message
#               (type: Application, Patch, AddOnContent, ...; IDs lowercase;
#               name and display_version are empty when the file doesn't
#               hold the title's Control NCA, e.g. DLC)
#   --curator   the grouped list in Curator's scan format (see the
#               README's "Scan scripts" section):
#                 GROUP<TAB>group_id<TAB>name<TAB>summary
#                 FILE<TAB>group_id<TAB>path<TAB>summary
#   --no-names  don't read names from the Control NCAs (faster); groups
#               are then named after their files
#   --shallow   only the files directly inside each folder (the default
#               looks through every subfolder, so grouped libraries work)
#
# Titles are found by reading each file's Meta NCAs (the content meta
# records), never from file names, so renamed or merged files are grouped
# correctly; a merged file is listed with every title it holds, and a file
# holding several games (a multi-game cartridge) appears under each.
#
# Two implementations of the decrypting parts, like the other Switch
# tools: by default bin/smtool (nca-header, nca-read); with --pure-bash
# (alias --pure) lib/ncz.sh. Both give the same output. The engine is
# shared with switch-check.sh (lib/check_ops.sh). With no inputs, scans the
# directory this script lives in.
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/ncz.sh"
source "$SCRIPT_DIR/lib/check_ops.sh"

SMTOOL="$SCRIPT_DIR/bin/smtool"
KEYS="$HOME/.switch/prod.keys"
PURE=0
MODE=human
NAMES=1
SHALLOW=0
INPUTS=()

usage() {
    sed -n '/^# Usage:/,/^#               correctly/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -k) KEYS="$2"; shift 2 ;;
        --tsv) MODE=tsv; shift ;;
        --curator) MODE=curator; shift ;;
        --no-names) NAMES=0; shift ;;
        --shallow) SHALLOW=1; shift ;;
        --pure|--pure-bash) PURE=1; shift ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
command -v xxd >/dev/null || { echo "xxd not found in PATH" >&2; exit 1; }
if [ "$PURE" -eq 1 ]; then
    command -v openssl >/dev/null || { echo "openssl not found in PATH (needed by --pure-bash)" >&2; exit 1; }
elif [ ! -x "$SMTOOL" ] || ! { "$SMTOOL" 2>&1 || true; } | grep -q "nca-read"; then
    echo "$SMTOOL is missing or too old (no nca-read) - build it with 'make -C $SCRIPT_DIR/src/smtool'," >&2
    echo "or pass --pure-bash to use the slower bash implementation." >&2
    exit 1
fi
trap chk_cleanup EXIT

# ---------------------------------------------------------------- collect

FILES=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        depth=(); [ "$SHALLOW" -eq 1 ] && depth=(-maxdepth 1)
        while IFS= read -r -d '' f; do FILES+=("$f"); done < <(find "$input" "${depth[@]}" -type f \
            \( -iname '*.nsp' -o -iname '*.nsz' -o -iname '*.xci' -o -iname '*.xcz' \) -print0 | sort -z)
    elif [ -f "$input" ]; then
        FILES+=("$input")
    else
        echo "Input not found: $input" >&2; exit 1
    fi
done

# scan_tsv - the --tsv lines for every file.
scan_tsv() {
    local f i n=0 total="${#FILES[@]}" line tty=0
    [ -t 2 ] && [ "$MODE" != tsv ] && tty=1
    for f in "${FILES[@]+"${FILES[@]}"}"; do
        n=$(( n + 1 ))
        [ "$tty" -eq 0 ] || printf '\rScanning %d/%d...' "$n" "$total" >&2
        if ! chk_open "$f" 2>/dev/null; then
            printf 'ERROR\t%s\t%s\n' "$f" "not a readable NSP/NSZ/XCI/XCZ"; continue
        fi
        printf 'FILE\t%s\t%s\t%s\n' "$f" "$CHK_FMT" "$CHK_SIZE"
        chk_titles "$NAMES" 2>/dev/null
        for (( i = 0; i < ${#T_TID[@]}; i++ )); do
            printf 'TITLE\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$f" "${T_BASE[i],,}" "${T_TID[i],,}" "${T_TYPE[i]}" \
                "${T_VER[i]}" "${T_NAME[i]//	/ }" "${T_DVER[i]//	/ }"
        done
        for line in "${CHK_ERRORS[@]+"${CHK_ERRORS[@]}"}"; do printf 'ERROR\t%s\t%s\n' "$f" "$line"; done
        [ "${#T_TID[@]}" -gt 0 ] || [ "${#CHK_ERRORS[@]}" -gt 0 ] || printf 'ERROR\t%s\t%s\n' "$f" "no titles (no Meta NCA) found"
    done
    [ "$tty" -eq 0 ] || printf '\r%*s\r' 40 '' >&2
}

if [ "$MODE" = tsv ]; then
    scan_tsv
    exit 0
fi

# ---------------------------------------------------------------- group

TSV="$(mktemp)"
trap 'chk_cleanup; rm -f "$TSV"' EXIT
scan_tsv > "$TSV"

declare -A G_NAME=() G_NAMEPRI=() G_FILES=() G_BASEV=() G_UPDV=() G_UPDDV=() G_NUPD=() G_DLC=() FILE_ROLES=() FILE_SIZE=()
declare -A SEEN_DLC=() SEEN_UPD=()
TAB=$'\t'
ERRORS=()

# role_text <type> <title_id> <version> <display_version> - a title's part
# in a file's description.
role_text() {
    case "$1" in
        Application)  echo "Base v$3${4:+ ($4)}" ;;
        Patch)        echo "Update v$3${4:+ ($4)}" ;;
        AddOnContent) echo "DLC ${2^^} v$3" ;;
        *)            echo "$1 $2 v$3" ;;
    esac
}

while IFS=$'\t' read -r kind f a b c d e g; do
    case "$kind" in
        FILE) FILE_SIZE[$f]="$b" ;;
        ERROR) ERRORS+=("$f: $a") ;;
        TITLE)
            base="$a"; tid="$b"; type="$c"; ver="$d"; name="$e"; dver="$g"
            key="$base"$'\t'"$f"
            if [ -z "${FILE_ROLES[$key]+x}" ]; then
                FILE_ROLES[$key]=""
                G_FILES[$base]+="$f"$'\n'
            fi
            FILE_ROLES[$key]+="$(role_text "$type" "$tid" "$ver" "$dver")"$'\n'
            # name: Application beats Patch beats a file-name guess
            pri=0
            if [ -n "$name" ]; then [ "$type" = Application ] && pri=3 || pri=2; fi
            if [ "$pri" -gt "${G_NAMEPRI[$base]:-0}" ]; then G_NAME[$base]="$name"; G_NAMEPRI[$base]="$pri"
            elif [ -z "${G_NAME[$base]:-}" ]; then
                G_NAME[$base]="$(chk_prefix_name "$f")"; G_NAMEPRI[$base]=1
            fi
            case "$type" in
                Application) [ "$ver" -ge "${G_BASEV[$base]:--1}" ] && G_BASEV[$base]="$ver" ;;
                Patch)
                    if [ -z "${SEEN_UPD[$tid:$ver]+x}" ]; then SEEN_UPD[$tid:$ver]=1; G_NUPD[$base]=$(( ${G_NUPD[$base]:-0} + 1 )); fi
                    if [ "$ver" -ge "${G_UPDV[$base]:--1}" ]; then G_UPDV[$base]="$ver"; G_UPDDV[$base]="$dver"; fi ;;
                AddOnContent)
                    if [ -z "${SEEN_DLC[$tid]+x}" ]; then SEEN_DLC[$tid]=1; G_DLC[$base]=$(( ${G_DLC[$base]:-0} + 1 )); fi ;;
            esac
            ;;
    esac
done < "$TSV"

group_summary() {
    local b="$1" parts=() nf
    if [ -n "${G_BASEV[$b]:-}" ]; then parts+=("base v${G_BASEV[$b]}"); else parts+=("no base game"); fi
    if [ -n "${G_UPDV[$b]:-}" ]; then
        if [ "${G_NUPD[$b]}" -gt 1 ]; then parts+=("${G_NUPD[$b]} updates (newest v${G_UPDV[$b]}${G_UPDDV[$b]:+, ${G_UPDDV[$b]}})")
        else parts+=("update v${G_UPDV[$b]}${G_UPDDV[$b]:+ (${G_UPDDV[$b]})}"); fi
    fi
    [ -z "${G_DLC[$b]:-}" ] || parts+=("${G_DLC[$b]} DLC")
    nf="$(printf '%s' "${G_FILES[$b]}" | grep -c .)"
    parts+=("$nf file$([ "$nf" -eq 1 ] || echo s)")
    local out="" p
    for p in "${parts[@]}"; do out+="${out:+, }$p"; done
    echo "$out"
}

file_summary() {
    local roles="$1" n dlc=0 out=() line
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in DLC*) dlc=$(( dlc + 1 )) ;; *) out+=("$line") ;; esac
    done <<< "$roles"
    n="${#out[@]}"
    if [ "$dlc" -eq 1 ] && [ "$n" -eq 0 ]; then out+=("$(grep '^DLC' <<< "$roles")")
    elif [ "$dlc" -gt 0 ]; then out+=("$dlc DLC"); fi
    local s="" p
    for p in "${out[@]}"; do s+="${s:+ + }$p"; done
    echo "$s"
}

# groups sorted by name
mapfile -t ORDER < <(for b in "${!G_FILES[@]}"; do printf '%s\t%s\n' "${G_NAME[$b],,}" "$b"; done | sort -f | cut -f2)

if [ "$MODE" = curator ]; then
    for b in "${ORDER[@]+"${ORDER[@]}"}"; do
        printf 'GROUP\t%s\t%s [%s]\t%s\n' "$b" "${G_NAME[$b]}" "${b^^}" "$(group_summary "$b")"
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            printf 'FILE\t%s\t%s\t%s\n' "$b" "$f" "$(file_summary "${FILE_ROLES[$b$TAB$f]}")"
        done <<< "${G_FILES[$b]}"
    done
    for e in "${ERRORS[@]+"${ERRORS[@]}"}"; do printf 'ERROR\t%s\n' "$e"; done
    exit 0
fi

# human: paths shown relative to the folder scanned, when there's one
ROOT=""
if [ "${#INPUTS[@]}" -eq 1 ] && [ -d "${INPUTS[0]}" ]; then ROOT="${INPUTS[0]%/}/"; fi
for b in "${ORDER[@]+"${ORDER[@]}"}"; do
    echo "${G_NAME[$b]} [${b^^}]  ($(group_summary "$b"))"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        printf '  %-34s %s\n' "$(file_summary "${FILE_ROLES[$b$TAB$f]}")" "${f#"$ROOT"}"
    done <<< "${G_FILES[$b]}"
    echo
done
if [ "${#ERRORS[@]}" -gt 0 ]; then
    echo "Problems"
    printf '  %s\n' "${ERRORS[@]}"
    echo
fi
echo "${#ORDER[@]} game(s) in ${#FILES[@]} file(s)"
