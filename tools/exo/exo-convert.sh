#!/usr/bin/env bash
# exo-convert.sh - makes an eXo collection (eXoWin3x...) part of your
# games folder: one launcher per game, started with rust-dos, without
# changing or copying the collection.
#
# Usage: exo-convert.sh [-n] <collection> <games folder>
#        exo-convert.sh [-n] --remove <games folder> [<pack>]
#        exo-convert.sh --packs
#
# <collection> is the folder you downloaded (the one with eXo/ and
# Content/ in it). The eXo setup doesn't need to have been run: the game
# configurations are read from its Content/ metadata zip when eXo/<pack>/!...
# isn't there yet. Every collection of a known pack in it (packs.tsv) is
# converted into <games folder>/<system>/ (windows3x for eXoWin3x):
#
#   <Game (year)>.sh      one launcher per game: starts the game in rust-dos
#                         with eXo's own configuration (rust-dos --import),
#                         the game left in its zip in the collection
#   <pack>/               what the launchers need: eXo's configurations and
#                         each game's extras (manuals, alternate launchers),
#                         and links to the collection's game zips; ES-DE
#                         doesn't list it (noload.txt)
#
# The collection is only read. Running it again brings the launchers up to
# date (new games added, gone ones removed); launchers and folders that
# aren't the converter's are never touched. --remove takes out what it made
# (one pack, or all), leaving the collection as it is.
#
# rust-dos: the launchers find it at start (see run.sh's RUSTDOS); eXo
# games need a rust-dos that can --import eXo configurations with the games
# left zipped.
#
#   -n       dry run: say what would be done
#   --packs  the packs this converter knows
set -uo pipefail
export LC_ALL=C
EXO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PACKS="$EXO_DIR/packs.tsv"
MARK=".curator-exo"
DRY=0; REMOVE=0
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
die() { echo "$1" >&2; exit 1; }
say() { if [ "$DRY" -eq 1 ]; then echo "  would: $*"; else echo "  $*"; fi; }

while [ $# -gt 0 ]; do
    case "$1" in
        -n) DRY=1; shift ;;
        --remove) REMOVE=1; shift ;;
        --packs) grep -v '^#' "$PACKS" | cut -f1,3,4; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "Unknown option: $1" ;;
        *) break ;;
    esac
done
[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be changed."

# launcher_of <file> - "pack<TAB>game folder" when it's one of our launchers
launcher_of() { head -n 3 "$1" 2>/dev/null | sed -n 's/^# curator-launcher: exo\t//p' | head -n1; }

# remove_pack <system folder> <pack>
remove_pack() {
    local d="$1" pack="$2" f n=0 l
    for f in "$d"/*.sh; do
        [ -f "$f" ] || continue
        l="$(launcher_of "$f")"; [ "${l%%$'\t'*}" = "$pack" ] || continue
        [ "$DRY" -eq 1 ] || rm -f -- "$f"; n=$((n + 1))
    done
    if [ -f "$d/$pack/$MARK" ]; then
        [ "$DRY" -eq 1 ] || rm -rf -- "${d:?}/$pack"
        say "removed $n launcher(s) and $d/$pack"
    elif [ "$n" -gt 0 ]; then say "removed $n launcher(s)"; fi
}

if [ "$REMOVE" -eq 1 ]; then
    [ $# -ge 1 ] || die "usage: exo-convert.sh --remove <games folder> [<pack>]"
    G="${1%/}"; only="${2:-}"
    while IFS=$'\t' read -r pack _ sys _; do
        [ -z "$only" ] || [ "$only" = "$pack" ] || continue
        [ -d "$G/$sys" ] || continue
        echo "$pack ($G/$sys):"
        remove_pack "$G/$sys" "$pack"
    done < <(grep -v '^#' "$PACKS")
    exit 0
fi

[ $# -eq 2 ] || { usage >&2; exit 1; }
COLL="$(readlink -f "$1")"; G="$(readlink -f "$2" 2>/dev/null || printf '%s' "$2")"
[ -d "$COLL/eXo" ] || die "Not an eXo collection: $1 (no eXo/ folder in it)"
command -v unzip > /dev/null || die "unzip is needed (it reads the collection's metadata zip)."

# the zip in Content/ holding a pack's configurations
meta_zip() {   # meta_zip <pack> <configs>
    local z
    for z in "$COLL"/Content/*.zip "$COLL"/Content/*.ZIP; do
        [ -f "$z" ] || continue
        # (not grep -q: with pipefail, unzip cut off early would count as failing)
        [ -n "$(unzip -Z1 "$z" "eXo/$1/$2/*" 2>/dev/null | head -n1)" ] && { printf '%s' "$z"; return 0; }
    done
    return 1
}

rc=0; found=0
while IFS=$'\t' read -r pack cfg sys label; do
    [ -d "$COLL/eXo/$pack" ] || continue
    found=1
    echo "$label: $COLL/eXo/$pack -> $G/$sys"
    D="$G/$sys"; S="$D/$pack"
    if [ -e "$S" ] && [ ! -f "$S/$MARK" ]; then
        echo "  $S is there and isn't the converter's: left alone, $pack not converted" >&2; rc=1; continue
    fi
    # the configurations: the set-up collection's, else its metadata zip's
    src=""; zip=""
    if [ -d "$COLL/eXo/$pack/$cfg" ]; then src="$COLL/eXo/$pack/$cfg"
    elif zip="$(meta_zip "$pack" "$cfg")"; then :
    else echo "  No configurations for $pack: neither eXo/$pack/$cfg nor a Content/ zip holding it" >&2; rc=1; continue; fi
    say "$([ -d "$S" ] && echo "refresh" || echo "make") $S (configurations from $(basename "${zip:-$src}"))"
    if [ "$DRY" -eq 0 ]; then
        mkdir -p "$S" || { rc=1; continue; }
        printf 'pack=%s\ncollection=%s\nconfigs=%s\n' "$pack" "$COLL" "$cfg" > "$S/$MARK"
        printf 'Curator: eXo configurations and links to the collection, for the launchers next to this folder.\n' > "$S/noload.txt"
        rm -rf -- "$S/eXo/$pack/$cfg.new"; mkdir -p "$S/eXo/$pack"
        if [ -n "$zip" ]; then
            mkdir -p "$S/.unpack" && unzip -q -o "$zip" "eXo/$pack/$cfg/*" -d "$S/.unpack" \
                && mv -- "$S/.unpack/eXo/$pack/$cfg" "$S/eXo/$pack/$cfg.new"; rm -rf -- "$S/.unpack"
        else
            cp -r -- "$src" "$S/eXo/$pack/$cfg.new"
        fi
        [ -d "$S/eXo/$pack/$cfg.new" ] || { echo "  Couldn't read the configurations." >&2; rc=1; continue; }
        rm -rf -- "$S/eXo/$pack/$cfg" && mv -- "$S/eXo/$pack/$cfg.new" "$S/eXo/$pack/$cfg"
        cp -- "$EXO_DIR/lib/run.sh" "$S/run.sh"
    fi
    # each game: its launcher .bat names the game and its zip
    cdir="$([ "$DRY" -eq 1 ] && [ -n "$zip" ] && echo "" || echo "$S/eXo/$pack/$cfg")"
    declare -A WANT=() LINK=() ZIPS=()
    # the game zips, by name in any case (a launcher may spell it differently)
    while IFS= read -r -d '' f; do f="${f##*/}"; ZIPS[${f,,}]="$f"; done \
        < <(find "$COLL/eXo/$pack" -maxdepth 1 \( -type f -o -type l \) -iname '*.zip' -print0)
    games=0; nozip=0; added=0; updated=0
    while IFS=$'\t' read -r gdir stem; do
        [ -n "$stem" ] || continue
        gz="${ZIPS[${stem,,}.zip]:-}"
        if [ -z "$gz" ]; then
            echo "  no game zip for $gdir (\"$stem.zip\"): skipped" >&2; nozip=$((nozip + 1)); continue
        fi
        games=$((games + 1))
        LINK["$stem.zip"]=1
        l="$D/$stem.sh"; WANT["$stem.sh"]=1
        if [ -e "$l" ]; then
            [ -n "$(launcher_of "$l")" ] || { echo "  $l is there and isn't the converter's: left alone" >&2; rc=1; continue; }
            updated=$((updated + 1))
        else added=$((added + 1)); fi
        [ "$DRY" -eq 1 ] && continue
        # the link has the launcher's spelling: the name the configuration uses
        ln -sfn -- "$COLL/eXo/$pack/$gz" "$S/eXo/$pack/$stem.zip"
        {
            printf '#!/usr/bin/env bash\n'
            printf '# curator-launcher: exo\t%s\t%s\n' "$pack" "$gdir"
            printf '# %s: from the %s collection, started with rust-dos.\n' "$stem" "$pack"
            printf "# Made by Curator's eXo converter (tools/exo); converting again rewrites this file.\n"
            printf 'here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"\n'
            printf 'exec bash "$here/%s/run.sh" %q "$@"\n' "$pack" "$gdir"
        } > "$l.tmp" && chmod +x "$l.tmp" && mv -f -- "$l.tmp" "$l"
    done < <(
        if [ -n "$cdir" ]; then
            for d in "$cdir"/*/; do
                d="${d%/}"; b="$(find "$d" -maxdepth 1 -type f -iname '*.bat' ! -iname 'install.bat' -printf '%f\n' | LC_ALL=C sort | head -n1)"
                [ -n "$b" ] && printf '%s\t%s\n' "$(basename "$d")" "${b%.*}"
            done
        else   # dry run from the zip: its listing
            unzip -Z1 "$zip" "eXo/$pack/$cfg/*" 2>/dev/null \
                | awk -F/ 'NF == 5 && tolower($5) ~ /\.bat$/ && tolower($5) != "install.bat" { print $4 "\t" $5 }' | LC_ALL=C sort \
                | awk -F'\t' '!seen[$1]++ { s = $2; sub(/\.[^.]*$/, "", s); print $1 "\t" s }'
        fi)
    # launchers and links for games that are gone
    removed=0
    for f in "$D"/*.sh; do
        [ -f "$f" ] || continue
        [ -n "${WANT[$(basename "$f")]:-}" ] && continue
        l="$(launcher_of "$f")"; [ "${l%%$'\t'*}" = "$pack" ] || continue
        say "remove: $(basename "$f")"; [ "$DRY" -eq 1 ] || rm -f -- "$f"; removed=$((removed + 1))
    done
    if [ "$DRY" -eq 0 ]; then
        for f in "$S/eXo/$pack"/*.zip; do
            [ -L "$f" ] && [ -z "${LINK[$(basename "$f")]:-}" ] && rm -f -- "$f"
        done
    fi
    echo "  $games game(s): $added $([ "$DRY" -eq 1 ] && echo "to add" || echo added), $updated updated, $removed removed$([ "$nozip" -eq 0 ] || echo ", $nozip without a game zip skipped")"
    unset WANT LINK ZIPS
done < <(grep -v '^#' "$PACKS")
[ "$found" -eq 1 ] || die "No eXo collection this converter knows in $COLL/eXo/ (known: $(grep -v '^#' "$PACKS" | cut -f1 | paste -sd, | sed 's/,/, /g'))."
exit "$rc"
