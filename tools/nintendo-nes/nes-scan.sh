#!/usr/bin/env bash
# nes-scan.sh - lists NES games, verified against the No-Intro list.
#
# Usage: nes-scan.sh [--curator | --tsv] [--shallow] [<file-or-folder>...]
#
# NES ROMs are found by extension (.nes .unf .unif .fds), loose or inside
# .zip archives (and .7z ones when 7z is installed), in every subfolder.
# Each one is read (they're small) and matched against the No-Intro list
# (nes-dat.sh; without it, games are still listed, unverified):
#   verified        the whole file is No-Intro's dump, header included
#   header differs  the game data is No-Intro's but the 16-byte iNES header
#                   isn't (an old or hand-made header; the game may still run)
#   no header       the game data is No-Intro's, without a header (most
#                   emulators need one)
#   unknown         not in the list: a hack, translation, homebrew, bad dump
#                   or a dump newer than the list
# Copies of the same game data are grouped as one game, whatever their
# names: the game's id is "nes-" + the CRC32 of its data without the header.
#
# Output: a readable list by default;
#   --tsv      one line per ROM:
#              path<TAB>inner name<TAB>size<TAB>crc<TAB>data crc<TAB>format<TAB>
#              mapper<TAB>status<TAB>game name<TAB>No-Intro file name
#   --curator  Curator's scan format (README's "Games"):
#              GROUP<TAB>id<TAB>name<TAB>summary[<TAB>title], FILE<TAB>id<TAB>path<TAB>summary,
#              ERROR<TAB>message. <title> (when No-Intro's Parent/Clone list
#              has the game): the game all its versions share, "Adventure
#              Island" for "Takahashi Meijin no Bouken-jima (Japan)", so
#              Curator's Games can list the versions as one game
# With no inputs, scans the folder this script is in.
set -uo pipefail
export LC_ALL=C
NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/nes.sh"
source "$NES_DIR/lib/progress.sh"

OUT=list; DEPTH=()
INPUTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --tsv) OUT=tsv; shift ;;
        --curator) OUT=curator; shift ;;
        --shallow) DEPTH=(-maxdepth 1); shift ;;
        -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 1 ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$NES_DIR")

# the No-Intro list, in memory: DAT["crc:size"]="game\trom name\tregion"
nes_dat_auto   # the newest No-Intro list first
if [ "$OUT" = curator ]; then   # and the Parent/Clone list, for the titles
    source "$NES_DIR/lib/romset.sh"; nes_pc_auto 2>/dev/null
fi
declare -A DAT=()
HAVE_DAT=0
if nes_dat_ready 2>/dev/null; then
    while IFS=$'\t' read -r c s _ _ g n r; do DAT["$c:$s"]="$g"$'\t'"$n"$'\t'"$r"; done < "$NES_INDEX"
    HAVE_DAT=1
fi

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# the files to read
files() {
    local in
    for in in "${INPUTS[@]}"; do
        if [ -f "$in" ]; then printf '%s\0' "$in"
        elif [ -d "$in" ]; then
            find "$in" "${DEPTH[@]}" -type f \( -iname '*.nes' -o -iname '*.unf' -o -iname '*.unif' -o -iname '*.fds' \
                -o -iname '*.zip' -o -iname '*.7z' \) ! -path '*/.*' -print0 2>/dev/null
        else
            printf 'ERROR: Not found: %s\0' "$in"
        fi
    done
}

# one ROM -> a ROW line (same fields as --tsv)
rom_row() {   # rom_row <path> <inner> <size> <crc>
    local f="$1" inner="$2" size="$3" crc="$4" fmt mapper="" dcrc status game="" rname="" hit
    nes_read "$f" "$inner" > "$TMP/rom" 2>/dev/null
    [ "$(stat -c %s "$TMP/rom")" -eq "$size" ] || { printf 'ERR\037%s\n' "Couldn't read ${inner:-the file} in $f"; return; }
    local -A H=()
    while IFS='=' read -r k v; do H[$k]="$v"; done < <(nes_header "$TMP/rom")
    fmt="${H[FORMAT]}"
    case "$fmt" in
        iNES|"NES 2.0") mapper="${H[MAPPER]}"; dcrc="$(tail -c +17 "$TMP/rom" | nes_crc)" ;;
        *) dcrc="$crc" ;;
    esac
    status=unknown
    if [ -n "${DAT[$crc:$size]:-}" ]; then
        hit="${DAT[$crc:$size]}"
        case "$fmt" in iNES|"NES 2.0") status=verified ;; *) status="no header" ;; esac
    elif [ "$dcrc" != "$crc" ] && [ -n "${DAT[$dcrc:$((size - 16))]:-}" ]; then
        hit="${DAT[$dcrc:$((size - 16))]}"; status="header differs"
    else
        hit=""
    fi
    if [ -n "$hit" ]; then
        IFS=$'\t' read -r game rname _ <<< "$hit"
        rname="${rname%.unh}"; rname="${rname%.nes}.nes"
    fi
    printf 'ROW\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$f" "$inner" "$size" "$crc" "$dcrc" "$fmt" "$mapper" "$status" "$game" "$rname"
}

mapfile -d '' -t ALL < <(files)
NALL=${#ALL[@]}; I=0
for f in "${ALL[@]+"${ALL[@]}"}"; do
    I=$((I + 1)); progress "$I" "$NALL" "reading" "$(basename "$f")"
    if [[ "$f" == "ERROR: "* ]]; then printf 'ERR\037%s\n' "${f#ERROR: }"; continue; fi
    n=0
    while IFS=$'\x1f' read -r inner size crc; do
        [ -n "$size" ] || continue
        n=$((n + 1))
        rom_row "$f" "$inner" "$size" "$crc"
    done < <(nes_entries "$f" 2>/dev/null)
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.zip|*.7z) [ "${f,,}" = "${f%.7z}" ] || nes_7z > /dev/null || printf 'ERR\037%s\n' "Can't read $f: install 7z (p7zip) to read .7z archives" ;;
            *) printf 'ERR\037%s\n' "Can't read $f" ;;
        esac
    fi
done > "$TMP/rows"
progress_done

if [ "$OUT" = tsv ]; then
    awk -F'\037' '$1 == "ROW" { sub(/^ROW\037/, ""); gsub(/\037/, "\t"); print } $1 == "ERR" { print "ERROR\t" $2 }' "$TMP/rows"
    exit 0
fi

# by game: the data crc
declare -A GNAME=() GFILES=() GBEST=() GMAP=() GFMT=() GN=()
declare -a ORDER=()
rank() { case "$1" in verified) echo 4 ;; "header differs") echo 3 ;; "no header") echo 2 ;; *) echo 1 ;; esac; }
while IFS=$'\x1f' read -r kind f inner size crc dcrc fmt mapper status game rname; do
    if [ "$kind" = ERR ]; then
        if [ "$OUT" = curator ]; then printf 'ERROR\t%s\n' "$f"; else echo "! $f"; fi
        continue
    fi
    id="nes-$dcrc"
    if [ -z "${GN[$id]:-}" ]; then
        ORDER+=("$id"); GN[$id]=0; GBEST[$id]=0
        stem="$(basename "${inner:-$f}")"; GNAME[$id]="${stem%.*}"
    fi
    GN[$id]=$(( GN[$id] + 1 ))
    [ -n "$game" ] && GNAME[$id]="$game"
    r="$(rank "$status")"
    [ "$r" -gt "${GBEST[$id]}" ] && GBEST[$id]="$r"
    [ -n "$mapper" ] && GMAP[$id]="$mapper"
    GFMT[$id]="$fmt"
    what="$status"
    [ -n "$rname" ] && [ "$rname" != "$(basename "${inner:-$f}")" ] && what+=" (No-Intro name: $rname)"
    [ "$status" = unknown ] && [ "$HAVE_DAT" -eq 0 ] && what="not verified (no No-Intro list: nes-dat.sh update)"
    detail="$fmt"; [ -n "$mapper" ] && detail+=", mapper $mapper"
    GFILES[$id]+="$r"$'\t'"$f"$'\t'"$what; $detail${inner:+; in the archive: $inner}"$'\n'
done < "$TMP/rows"

# each game's title, from the Parent/Clone list (game<TAB>title)
declare -A GTITLE=()
if [ "$OUT" = curator ] && [ -s "${RS_PC_TSV:-}" ] && [ "${#ORDER[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r n t; do GTITLE[$n]="$t"; done < <(
        for id in "${ORDER[@]}"; do printf '%s\n' "${GNAME[$id]}"; done | awk -F'\t' 'NR == FNR { w[$0] = 1; next } ($1 in w)' - "$RS_PC_TSV")
fi

for id in "${ORDER[@]+"${ORDER[@]}"}"; do
    case "${GBEST[$id]}" in 4) s="No-Intro verified" ;; 3) s="No-Intro dump, header differs" ;; 2) s="No-Intro dump, no header" ;; *) s="unknown dump" ;; esac
    [ "$HAVE_DAT" -eq 0 ] && s="not verified"
    m="${GMAP[$id]:-}"
    [ -n "$m" ] && { mn="$(nes_mapper_name "$m")"; s+=", mapper $m${mn:+ ($mn)}"; }
    [ -z "$m" ] && s+=", ${GFMT[$id]}"
    [ "${GN[$id]}" -gt 1 ] && s+=", ${GN[$id]} copies"
    if [ "$OUT" = curator ]; then
        printf 'GROUP\t%s\t%s\t%s%s\n' "$id" "${GNAME[$id]}" "$s" "${GTITLE[${GNAME[$id]}]:+$'\t'${GTITLE[${GNAME[$id]}]}}"
        while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
    else
        printf '%s  [%s]\n' "${GNAME[$id]}" "$s"
        while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf '    %s  (%s)\n' "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
    fi
done
[ "$HAVE_DAT" -eq 1 ] || [ "$OUT" = curator ] || echo "(No No-Intro list installed: run nes-dat.sh update to verify games.)"
exit 0
