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
source "$NES_DIR/lib/scanrun.sh"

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

# what a file holds (lib/scanrun.sh runs this for each file, several at
# once, and keeps it for files that don't change): for each ROM,
# R<US>inner<US>size<US>crc<US>data crc<US>format<US>mapper
scan_file() {
    local f="$1" n=0 inner size crc rom="$TMP/rom.${SCAN_W:-0}" fmt mapper dcrc k v
    while IFS=$'\x1f' read -r inner size crc; do
        [ -n "$size" ] || continue
        n=$((n + 1))
        nes_read "$f" "$inner" > "$rom" 2>/dev/null
        [ "$(stat -c %s "$rom")" -eq "$size" ] || { printf 'E\037%s\n' "Couldn't read ${inner:-the file} in $f"; continue; }
        local -A H=()
        while IFS='=' read -r k v; do H[$k]="$v"; done < <(nes_header "$rom")
        fmt="${H[FORMAT]}"; mapper=""; dcrc="$crc"
        case "$fmt" in iNES|"NES 2.0") mapper="${H[MAPPER]}"; dcrc="$(tail -c +17 "$rom" | nes_crc)" ;; esac
        printf 'R\037%s\037%s\037%s\037%s\037%s\037%s\n' "$inner" "$size" "$crc" "$dcrc" "$fmt" "$mapper"
    done < <(nes_entries "$f" 2>/dev/null)
    rm -f "$rom"
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.zip|*.7z) [ "${f,,}" = "${f%.7z}" ] || nes_7z > /dev/null || printf 'E\037%s\n' "Can't read $f: install 7z (p7zip) to read .7z archives" ;;
            *) printf 'E\037%s\n' "Can't read $f" ;;
        esac
    fi
}
SCAN_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/curator/nintendo-nes/scan.cache"
SCAN_TAG="nes 1 $(cat "$NES_DIR/nes-scan.sh" "$NES_DIR/lib/nes.sh" "$NES_DIR/lib/scanrun.sh" | cksum)"

# each ROM matched against the No-Intro list -> a ROW line (same fields as --tsv)
mapfile -d '' -t ALL < <(files)
FILES=()
for f in "${ALL[@]+"${ALL[@]}"}"; do
    if [[ "$f" == "ERROR: "* ]]; then printf 'ERR\037%s\n' "${f#ERROR: }"; else FILES+=("$f"); fi
done > "$TMP/rows"
scan_read "$TMP/raw" "${FILES[@]+"${FILES[@]}"}"
progress "${#FILES[@]}" "${#FILES[@]}" "matching with No-Intro, grouping"
while IFS=$'\x1f' read -r f kind inner size crc dcrc fmt mapper; do
    [ "$kind" = E ] && { printf 'ERR\037%s\n' "$inner"; continue; }
    status=unknown; game=""; rname=""; hit=""
    if [ -n "${DAT[$crc:$size]:-}" ]; then
        hit="${DAT[$crc:$size]}"
        case "$fmt" in iNES|"NES 2.0") status=verified ;; *) status="no header" ;; esac
    elif [ "$dcrc" != "$crc" ] && [ -n "${DAT[$dcrc:$((size - 16))]:-}" ]; then
        hit="${DAT[$dcrc:$((size - 16))]}"; status="header differs"
    fi
    if [ -n "$hit" ]; then
        game="${hit%%$'\t'*}"; rname="${hit#*$'\t'}"; rname="${rname%%$'\t'*}"
        rname="${rname%.unh}"; rname="${rname%.nes}.nes"
    fi
    printf 'ROW\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$f" "$inner" "$size" "$crc" "$dcrc" "$fmt" "$mapper" "$status" "$game" "$rname"
done < "$TMP/raw" >> "$TMP/rows"

if [ "$OUT" = tsv ]; then
    awk -F'\037' '$1 == "ROW" { sub(/^ROW\037/, ""); gsub(/\037/, "\t"); print } $1 == "ERR" { print "ERROR\t" $2 }' "$TMP/rows"
    progress_done; exit 0
fi

# filtered <path> - in a folder named "filtered" below the folder scanned
# (moved there by a filter: front ends leave it out; Curator lists it)
filtered() {
    local in r
    for in in "${INPUTS[@]}"; do
        in="${in%/}"
        case "$1" in "$in"/*) r="${1#"$in"/}"; [[ "/$r" == */filtered/* ]]; return ;; esac
    done
    [[ "$1" == */filtered/* ]]
}

# by game: the data crc
declare -A GFILT=() GNAME=() GFILES=() GBEST=() GMAP=() GFMT=() GN=()
declare -a ORDER=()
declare -A MNAME=()
while IFS=$'\x1f' read -r kind f inner size crc dcrc fmt mapper status game rname; do
    if [ "$kind" = ERR ]; then
        if [ "$OUT" = curator ]; then printf 'ERROR\t%s\n' "$f"; else echo "! $f"; fi
        continue
    fi
    id="nes-$dcrc"
    if [ -z "${GN[$id]:-}" ]; then
        ORDER+=("$id"); GN[$id]=0; GBEST[$id]=0
        stem="${inner:-$f}"; stem="${stem##*/}"; GNAME[$id]="${stem%.*}"
    fi
    GN[$id]=$(( GN[$id] + 1 ))
    [ -n "$game" ] && GNAME[$id]="$game"
    case "$status" in verified) r=4 ;; "header differs") r=3 ;; "no header") r=2 ;; *) r=1 ;; esac
    [ "$r" -gt "${GBEST[$id]}" ] && GBEST[$id]="$r"
    filt=0; filtered "$f" && { filt=1; GFILT[$id]=$(( ${GFILT[$id]:-0} + 1 )); r=0; }   # listed after the others
    [ -n "$mapper" ] && GMAP[$id]="$mapper"
    GFMT[$id]="$fmt"
    what="$status"
    [ -n "$rname" ] && base="${inner:-$f}" && [ "$rname" != "${base##*/}" ] && what+=" (No-Intro name: $rname)"
    [ "$status" = unknown ] && [ "$HAVE_DAT" -eq 0 ] && what="not verified (no No-Intro list: nes-dat.sh update)"
    detail="$fmt"; [ -n "$mapper" ] && detail+=", mapper $mapper"
    [ "$filt" -eq 1 ] && what="filtered out; $what"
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
    if [ -n "$m" ]; then
        [ -n "${MNAME[$m]+x}" ] || MNAME[$m]="$(nes_mapper_name "$m")"
        mn="${MNAME[$m]}"; s+=", mapper $m${mn:+ ($mn)}"
    fi
    [ -z "$m" ] && s+=", ${GFMT[$id]}"
    [ "${GN[$id]}" -gt 1 ] && s+=", ${GN[$id]} copies"
    [ "${GFILT[$id]:-0}" -eq "${GN[$id]}" ] && s+=", filtered out"
    if [ "$OUT" = curator ]; then
        printf 'GROUP\t%s\t%s\t%s%s\n' "$id" "${GNAME[$id]}" "$s" "${GTITLE[${GNAME[$id]}]:+$'\t'${GTITLE[${GNAME[$id]}]}}"
        if [ "${GN[$id]}" -gt 1 ]; then   # best copy first
            while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
        else
            l="${GFILES[$id]%$'\n'}"; l="${l#*$'\t'}"; f="${l%%$'\t'*}"; fs="${l#*$'\t'}"; printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "$fs"
        fi
    else
        printf '%s  [%s]\n' "${GNAME[$id]}" "$s"
        if [ "${GN[$id]}" -gt 1 ]; then   # best copy first
            while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf '    %s  (%s)\n' "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
        else
            l="${GFILES[$id]%$'\n'}"; l="${l#*$'\t'}"; f="${l%%$'\t'*}"; fs="${l#*$'\t'}"; printf '    %s  (%s)\n' "$f" "$fs"
        fi
    fi
done
[ "$HAVE_DAT" -eq 1 ] || [ "$OUT" = curator ] || echo "(No No-Intro list installed: run nes-dat.sh update to verify games.)"
progress_done
exit 0
