#!/usr/bin/env bash
# snes-scan.sh - lists SNES (Super Nintendo) games, verified against the
# No-Intro list.
#
# Usage: snes-scan.sh [--curator | --tsv] [--shallow] [<file-or-folder>...]
#
# SNES ROMs are found by extension (.sfc .smc .swc .fig .bs), loose or
# inside .zip archives (and .7z ones when 7z is installed), in every
# subfolder. Each one is read and matched against the No-Intro list
# (snes-dat.sh; without it, games are still listed, unverified):
#   verified        the file is No-Intro's dump, byte for byte
#   copier header   the game data is No-Intro's, behind a 512-byte copier
#                   header (emulators skip it; No-Intro's dump has none)
#   unknown         not in the list: a hack, translation, homebrew, bad
#                   dump, overdump, or a dump newer than the list
# Copies of the same game data are grouped as one game, whatever their
# names: the game's id is "snes-" + the CRC32 of its data without a
# copier header.
#
# Output: a readable list by default;
#   --tsv      one line per ROM:
#              path<TAB>inner name<TAB>size<TAB>crc<TAB>data crc<TAB>layout<TAB>
#              chips<TAB>status<TAB>game name<TAB>No-Intro file name
#   --curator  Curator's scan format (README's "Games"):
#              GROUP<TAB>id<TAB>name<TAB>summary[<TAB>title], FILE<TAB>id<TAB>path<TAB>summary,
#              ERROR<TAB>message. <title> (when No-Intro's Parent/Clone list
#              has the game): the game all its versions share, "Adventure
#              Island" for "Takahashi Meijin no Bouken-jima (Japan)", so
#              Curator's Games can list the versions as one game
# With no inputs, scans the folder this script is in.
set -uo pipefail
export LC_ALL=C
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"
source "$SNES_DIR/lib/progress.sh"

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
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SNES_DIR")

# the No-Intro list, in memory: DAT["crc:size"]="game\trom name\tregion"
snes_dat_auto   # the newest No-Intro list first
if [ "$OUT" = curator ]; then   # and the Parent/Clone list, for the titles
    source "$SNES_DIR/lib/romset.sh"; snes_pc_auto 2>/dev/null
fi
declare -A DAT=()
HAVE_DAT=0
if snes_dat_ready 2>/dev/null; then
    while IFS=$'\t' read -r c s _ _ g n r; do DAT["$c:$s"]="$g"$'\t'"$n"$'\t'"$r"; done < "$SNES_INDEX"
    HAVE_DAT=1
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# the files to read
files() {
    local in
    for in in "${INPUTS[@]}"; do
        if [ -f "$in" ]; then printf '%s\0' "$in"
        elif [ -d "$in" ]; then
            find "$in" "${DEPTH[@]}" -type f \( -iname '*.sfc' -o -iname '*.smc' -o -iname '*.swc' -o -iname '*.fig' -o -iname '*.bs' \
                -o -iname '*.zip' -o -iname '*.7z' \) ! -path '*/.*' -print0 2>/dev/null
        else
            printf 'ERROR: Not found: %s\0' "$in"
        fi
    done
}

# one ROM -> a ROW line (same fields as --tsv)
rom_row() {   # rom_row <path> <inner> <size> <crc>
    local f="$1" inner="$2" size="$3" crc="$4" data="$TMP/rom" dcrc dsize status game="" rname="" hit="" layout="" chip=""
    snes_read "$f" "$inner" > "$TMP/rom" 2>/dev/null
    [ "$(stat -c %s "$TMP/rom")" -eq "$size" ] || { printf 'ERR\037%s\n' "Couldn't read ${inner:-the file} in $f"; return; }
    dcrc="$crc"; dsize="$size"
    if [ "$(snes_copier "$size")" -eq 1 ]; then
        tail -c +513 "$TMP/rom" > "$TMP/data"; data="$TMP/data"
        dcrc="$(snes_crc "$data")"; dsize=$(( size - 512 ))
    fi
    local -A H=()
    while IFS='=' read -r k v; do H[$k]="$v"; done < <(snes_header "$data")
    if [ "${H[FOUND]}" = 1 ]; then
        layout="${H[LAYOUT]}"
        case "${H[CHIP]}" in "ROM"|"ROM + RAM"|"ROM + RAM + battery") ;; *) chip="${H[CHIP]#ROM + }" ;; esac
    fi
    status=unknown
    if [ -n "${DAT[$crc:$size]:-}" ]; then
        hit="${DAT[$crc:$size]}"; status=verified
    elif [ "$dsize" -ne "$size" ] && [ -n "${DAT[$dcrc:$dsize]:-}" ]; then
        hit="${DAT[$dcrc:$dsize]}"; status="copier header"
    fi
    [ -n "$hit" ] && IFS=$'\t' read -r game rname _ <<< "$hit"
    printf 'ROW\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$f" "$inner" "$size" "$crc" "$dcrc" "$layout" "$chip" "$status" "$game" "$rname"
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
    done < <(snes_entries "$f" 2>/dev/null)
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.7z) snes_7z > /dev/null || printf 'ERR\037%s\n' "Can't read $f: install 7z (p7zip) to read .7z archives" ;;
            *.zip) ;;   # an archive of something else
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
declare -A GNAME=() GFILES=() GBEST=() GLAY=() GCHIP=() GN=()
declare -a ORDER=()
rank() { case "$1" in verified) echo 3 ;; "copier header") echo 2 ;; *) echo 1 ;; esac; }
while IFS=$'\x1f' read -r kind f inner size crc dcrc layout chip status game rname; do
    if [ "$kind" = ERR ]; then
        if [ "$OUT" = curator ]; then printf 'ERROR\t%s\n' "$f"; else echo "! $f"; fi
        continue
    fi
    id="snes-$dcrc"
    if [ -z "${GN[$id]:-}" ]; then
        ORDER+=("$id"); GN[$id]=0; GBEST[$id]=0
        stem="$(basename "${inner:-$f}")"; GNAME[$id]="${stem%.*}"
    fi
    GN[$id]=$(( GN[$id] + 1 ))
    [ -n "$game" ] && GNAME[$id]="$game"
    r="$(rank "$status")"
    [ "$r" -gt "${GBEST[$id]}" ] && GBEST[$id]="$r"
    [ -n "$layout" ] && GLAY[$id]="$layout"
    [ -n "$chip" ] && GCHIP[$id]="$chip"
    what="$status"
    [ -n "$rname" ] && [ "${rname%.*}" != "$(basename "${inner:-$f}" | sed 's/\.[^.]*$//')" ] && what+=" (No-Intro name: $rname)"
    [ "$status" = unknown ] && [ "$HAVE_DAT" -eq 0 ] && what="not verified (no No-Intro list: snes-dat.sh update)"
    detail="${layout:-no cartridge header found}${chip:+, $chip}"
    GFILES[$id]+="$r"$'\t'"$f"$'\t'"$what; $detail${inner:+; in the archive: $inner}"$'\n'
done < "$TMP/rows"

# each game's title, from the Parent/Clone list (game<TAB>title)
declare -A GTITLE=()
if [ "$OUT" = curator ] && [ -s "${RS_PC_TSV:-}" ] && [ "${#ORDER[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r n t; do GTITLE[$n]="$t"; done < <(
        for id in "${ORDER[@]}"; do printf '%s\n' "${GNAME[$id]}"; done | awk -F'\t' 'NR == FNR { w[$0] = 1; next } ($1 in w)' - "$RS_PC_TSV")
fi

for id in "${ORDER[@]+"${ORDER[@]}"}"; do
    case "${GBEST[$id]}" in 3) s="No-Intro verified" ;; 2) s="No-Intro dump, copier header" ;; *) s="unknown dump" ;; esac
    [ "$HAVE_DAT" -eq 0 ] && s="not verified"
    [ -n "${GLAY[$id]:-}" ] && s+=", ${GLAY[$id]}"
    [ -n "${GCHIP[$id]:-}" ] && s+=", ${GCHIP[$id]}"
    [ "${GN[$id]}" -gt 1 ] && s+=", ${GN[$id]} copies"
    if [ "$OUT" = curator ]; then
        printf 'GROUP\t%s\t%s\t%s%s\n' "$id" "${GNAME[$id]}" "$s" "${GTITLE[${GNAME[$id]}]:+$'\t'${GTITLE[${GNAME[$id]}]}}"
        while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf 'FILE\t%s\t%s\t%s\n' "$id" "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
    else
        printf '%s  [%s]\n' "${GNAME[$id]}" "$s"
        while IFS=$'\t' read -r _ f fs; do [ -n "$f" ] && printf '    %s  (%s)\n' "$f" "$fs"; done < <(printf '%s' "${GFILES[$id]}" | sort -t$'\t' -k1,1nr -s)
    fi
done
[ "$HAVE_DAT" -eq 1 ] || [ "$OUT" = curator ] || echo "(No No-Intro list installed: run snes-dat.sh update to verify games.)"
exit 0
