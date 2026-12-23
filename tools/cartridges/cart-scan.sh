#!/usr/bin/env bash
# cart-scan.sh - lists a cartridge system's games, verified against the
# No-Intro list.
#
# Usage: cart-scan.sh [--system <system>] [--curator | --tsv] [--shallow] [<file-or-folder>...]
#
# The system is ES-DE's name for it (gb, gba, megadrive, n64...: see
# systems.tsv), given with --system or taken from the folder the files are
# in (ROMS/gba). With --curator or the readable list, a main ROM folder
# can be given instead: each system's subfolder in it (ROMS/gb,
# ROMS/Nintendo/gba...) is scanned as that system.
#
# ROMs are found by the system's extensions, loose or inside .zip archives
# (and .7z ones when 7z is installed), in every subfolder, and matched
# against the No-Intro list (cart-dat.sh; without it, games are still
# listed, unverified):
#   verified           the whole file is No-Intro's dump
#   header differs     the game data is No-Intro's but the file's header
#                      (Lynx, 7800, a copier's 512 bytes) isn't
#   byte order differs N64: the data is No-Intro's, in another byte order
#                      (.v64 byte-swapped, .n64 little-endian)
#   unknown            not in the list: a hack, translation, homebrew, bad
#                      dump or a dump newer than the list
# Copies of the same game data are grouped as one game, whatever their
# names: the game's id is "<system>/" + the CRC32 of its data as No-Intro
# lists it (headerless, big-endian).
#
# Output: a readable list by default;
#   --tsv      one line per ROM (one system):
#              path<TAB>inner name<TAB>size<TAB>crc<TAB>data crc<TAB>format<TAB>
#              header name<TAB>status<TAB>game name<TAB>No-Intro file name
#   --curator  Curator's scan format (README's "Games"):
#              GROUP<TAB>id<TAB>name<TAB>summary[<TAB>title], FILE<TAB>id<TAB>path<TAB>summary,
#              ERROR<TAB>message. <title> (when No-Intro's Parent/Clone list
#              has the game): the game all its versions share
set -uo pipefail
export LC_ALL=C
CART_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$CART_DIR/lib/cart.sh"
source "$CART_DIR/lib/progress.sh"
source "$CART_DIR/lib/scanrun.sh"

OUT=list; DEPTH=(); SYS="${CART_SYSTEM:-}"
INPUTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --tsv) OUT=tsv; shift ;;
        --curator) OUT=curator; shift ;;
        --shallow) DEPTH=(-maxdepth 1); shift ;;
        --system) SYS="${2:-}"; shift 2 ;;
        --system=*) SYS="${1#--system=}"; shift ;;
        -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 1 ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || { echo "usage: cart-scan.sh [--system <system>] [--curator | --tsv] <file-or-folder>..." >&2; exit 1; }

# no system given or found: main ROM folders, each system's subfolder in turn
if [ -z "$SYS" ]; then
    for in in "${INPUTS[@]}"; do SYS="$(cart_system_of "$in")" && break; done
fi
if [ -z "$SYS" ]; then
    [ "$OUT" = tsv ] && { echo "--tsv needs one system: --system <system>, or a folder named after it" >&2; exit 1; }
    found=0
    for in in "${INPUTS[@]}"; do
        [ -d "$in" ] || { [ "$OUT" = curator ] && printf 'ERROR\tNot found: %s\n' "$in" || echo "! Not found: $in"; continue; }
        # the system folders one or two levels down, named after a system we know
        while IFS= read -r d; do
            s="$(basename "$d" | tr 'A-Z' 'a-z')"
            cart_known "$s" || continue
            found=1
            [ "$OUT" = list ] && printf '== %s (%s)\n' "$(grep "^$s	" "$CART_SYSTEMS" | cut -f2)" "$d"
            sub=(--system "$s"); [ "${#DEPTH[@]}" -gt 0 ] && sub+=(--shallow); [ "$OUT" = curator ] && sub+=(--curator)
            CART_SYSTEM= bash "$0" "${sub[@]}" "$d"
        done < <(find -L "$in" -mindepth 1 -maxdepth 2 -type d ! -path '*/.*' 2>/dev/null | LC_ALL=C sort)
    done
    [ "$found" -eq 1 ] || [ "$OUT" = curator ] || echo "(No system folders found: name them after ES-DE's systems, e.g. ROMS/gba, or give --system.)"
    exit 0
fi
cart_use "$SYS" || exit 1

# the No-Intro list, in memory: DAT["crc:size"]="game\trom name\tregion"
cart_dat_auto
if [ "$OUT" = curator ]; then   # and the Parent/Clone list, for the titles
    source "$CART_DIR/lib/romset.sh"; cart_pc_auto 2>/dev/null
fi
declare -A DAT=()
HAVE_DAT=0
if cart_dat_ready 2>/dev/null; then
    while IFS=$'\t' read -r c s _ _ g n r; do DAT["$c:$s"]="$g"$'\t'"$n"$'\t'"$r"; done < "$CART_INDEX"
    HAVE_DAT=1
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# the files to read: the system's extensions, zips and 7z archives
files() {
    local in e
    local -a pat=()
    for e in $CART_EXT zip 7z; do pat+=(${pat[0]+-o} -iname "*.$e"); done
    for in in "${INPUTS[@]}"; do
        if [ -f "$in" ]; then printf '%s\0' "$in"
        elif [ -d "$in" ]; then find "$in" "${DEPTH[@]}" -type f \( "${pat[@]}" \) ! -path '*/.*' -print0 2>/dev/null
        else printf 'ERROR: Not found: %s\0' "$in"; fi
    done
}

# what a file holds (lib/scanrun.sh runs this for each file, several at
# once, and keeps it for files that don't change): for each ROM,
# R<US>inner<US>size<US>crc<US>data crc<US>data size<US>format<US>header name
scan_file() {
    local f="$1" n=0 inner size crc rom="$TMP/rom.${SCAN_W:-0}" fmt hname dcrc dsize k v
    while IFS=$'\x1f' read -r inner size crc; do
        [ -n "$size" ] || continue
        n=$((n + 1))
        fmt=plain; hname=""; dcrc="$crc"; dsize="$size"
        if cart_needs_read; then
            if [ -z "$inner" ]; then rom="$f"
            else
                rom="$TMP/rom.${SCAN_W:-0}"
                cart_read "$f" "$inner" > "$rom" 2>/dev/null
                [ "$(stat -c %s "$rom")" -eq "$size" ] || { printf 'E\037%s\n' "Couldn't read $inner in $f"; continue; }
            fi
            while IFS='=' read -r k v; do case "$k" in FORMAT) fmt="$v" ;; NAME) hname="$v" ;; esac; done < <(cart_format "$rom")
            IFS=$'\t' read -r dcrc dsize < <(cart_data_crc "$rom")
        fi
        printf 'R\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$inner" "$size" "$crc" "$dcrc" "$dsize" "$fmt" "$hname"
    done < <(cart_entries "$f" 2>/dev/null)
    rm -f "$TMP/rom.${SCAN_W:-0}"
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.7z) cart_7z > /dev/null || printf 'E\037%s\n' "Can't read $f: install 7z (p7zip) to read .7z archives" ;;
            *.zip) ;;   # a zip with no ROM of this system
            *) printf 'E\037%s\n' "Can't read $f" ;;
        esac
    fi
}
SCAN_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/curator/cartridges/$CART_SYSTEM.scan.cache"
SCAN_TAG="cart 1 $CART_HEADER $(cat "$CART_DIR/cart-scan.sh" "$CART_DIR/lib/cart.sh" "$CART_DIR/lib/scanrun.sh" | cksum)"
mkdir -p "$(dirname "$SCAN_CACHE")"

# each ROM matched against the No-Intro list -> a ROW line (same fields as --tsv)
mapfile -d '' -t ALL < <(files)
FILES=()
for f in "${ALL[@]+"${ALL[@]}"}"; do
    if [[ "$f" == "ERROR: "* ]]; then printf 'ERR\037%s\n' "${f#ERROR: }"; else FILES+=("$f"); fi
done > "$TMP/rows"
scan_read "$TMP/raw" "${FILES[@]+"${FILES[@]}"}"
progress "${#FILES[@]}" "${#FILES[@]}" "matching with No-Intro, grouping"
while IFS=$'\x1f' read -r f kind inner size crc dcrc dsize fmt hname; do
    [ "$kind" = E ] && { printf 'ERR\037%s\n' "$inner"; continue; }
    status=unknown; game=""; rname=""; hit=""
    if [ -n "${DAT[$crc:$size]:-}" ]; then
        hit="${DAT[$crc:$size]}"; status=verified
    elif [ "$dcrc:$dsize" != "$crc:$size" ] && [ -n "${DAT[$dcrc:$dsize]:-}" ]; then
        hit="${DAT[$dcrc:$dsize]}"
        case "$CART_HEADER" in n64) status="byte order differs" ;; *) status="header differs" ;; esac
    fi
    if [ -n "$hit" ]; then
        game="${hit%%$'\t'*}"; rname="${hit#*$'\t'}"; rname="${rname%%$'\t'*}"
        # not the list's own file: No-Intro's name with this file's extension
        if [ "$status" != verified ]; then base="${inner:-$f}"; base="${base##*/}"; rname="${rname%.*}.${base##*.}"; fi
    fi
    printf 'ROW\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$f" "$inner" "$size" "$crc" "$dcrc" "$fmt" "$hname" "$status" "$game" "$rname"
done < "$TMP/raw" >> "$TMP/rows"

if [ "$OUT" = tsv ]; then
    awk -F'\037' '$1 == "ROW" { sub(/^ROW\037/, ""); gsub(/\037/, "\t"); print } $1 == "ERR" { print "ERROR\t" $2 }' "$TMP/rows"
    progress_done; exit 0
fi

# filtered <path> - in a folder named "filtered" below the folder scanned
filtered() {
    local in r
    for in in "${INPUTS[@]}"; do
        in="${in%/}"
        case "$1" in "$in"/*) r="${1#"$in"/}"; [[ "/$r" == */filtered/* ]]; return ;; esac
    done
    [[ "$1" == */filtered/* ]]
}

# by game: the data crc
declare -A GFILT=() GNAME=() GFILES=() GBEST=() GFMT=() GN=()
declare -a ORDER=()
while IFS=$'\x1f' read -r kind f inner size crc dcrc fmt hname status game rname; do
    if [ "$kind" = ERR ]; then
        if [ "$OUT" = curator ]; then printf 'ERROR\t%s\n' "$f"; else echo "! $f"; fi
        continue
    fi
    id="$CART_SYSTEM/$dcrc"
    if [ -z "${GN[$id]:-}" ]; then
        ORDER+=("$id"); GN[$id]=0; GBEST[$id]=0
        stem="${inner:-$f}"; stem="${stem##*/}"; GNAME[$id]="${stem%.*}"
    fi
    GN[$id]=$(( GN[$id] + 1 ))
    [ -n "$game" ] && GNAME[$id]="$game"
    case "$status" in verified) r=4 ;; "header differs"|"byte order differs") r=3 ;; *) r=1 ;; esac
    [ "$r" -gt "${GBEST[$id]}" ] && GBEST[$id]="$r"
    filt=0; filtered "$f" && { filt=1; GFILT[$id]=$(( ${GFILT[$id]:-0} + 1 )); r=0; }
    [ "$status" = "byte order differs" ] && GFMT[$id]="$fmt"
    what="$status"
    [ -n "$rname" ] && base="${inner:-$f}" && [ "$rname" != "${base##*/}" ] && what+=" (No-Intro name: $rname)"
    [ "$status" = unknown ] && [ "$HAVE_DAT" -eq 0 ] && what="not verified (no No-Intro list: cart-dat.sh --system $CART_SYSTEM update)"
    detail=""; [ "$fmt" != plain ] && detail="; $fmt"; [ -n "$hname" ] && detail+=", header name \"$hname\""
    [ "$filt" -eq 1 ] && what="filtered out; $what"
    GFILES[$id]+="$r"$'\t'"$f"$'\t'"$what$detail${inner:+; in the archive: $inner}"$'\n'
done < "$TMP/rows"

declare -A GTITLE=()
if [ "$OUT" = curator ] && [ -s "${RS_PC_TSV:-}" ] && [ "${#ORDER[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r n t; do GTITLE[$n]="$t"; done < <(
        for id in "${ORDER[@]}"; do printf '%s\n' "${GNAME[$id]}"; done | awk -F'\t' 'NR == FNR { w[$0] = 1; next } ($1 in w)' - "$RS_PC_TSV")
fi

for id in "${ORDER[@]+"${ORDER[@]}"}"; do
    case "${GBEST[$id]}" in
        4) s="No-Intro verified" ;;
        3) [ "$CART_HEADER" = n64 ] && s="No-Intro dump, ${GFMT[$id]:-other} byte order" || s="No-Intro dump, header differs" ;;
        *) s="unknown dump" ;;
    esac
    [ "$HAVE_DAT" -eq 0 ] && s="not verified"
    s="$CART_LABEL, $s"
    [ "${GN[$id]}" -gt 1 ] && s+=", ${GN[$id]} copies"
    [ "${GFILT[$id]:-0}" -eq "${GN[$id]}" ] && s+=", filtered out"
    if [ "$OUT" = curator ]; then
        printf 'GROUP\t%s\t%s\t%s%s\n' "$id" "${GNAME[$id]}" "$s" "${GTITLE[${GNAME[$id]}]:+$'\t'${GTITLE[${GNAME[$id]}]}}"
        while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
    else
        printf '%s  [%s]\n' "${GNAME[$id]}" "$s"
        while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf '    %s  (%s)\n' "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
    fi
done
[ "$HAVE_DAT" -eq 1 ] || [ "$OUT" = curator ] || echo "(No No-Intro $CART_LABEL list installed: run cart-dat.sh --system $CART_SYSTEM update to verify games.)"
progress_done
exit 0
