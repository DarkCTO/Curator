#!/usr/bin/env bash
# dats.sh - gets the latest No-Intro, Redump and TOSEC DATs: the lists of
# known good dumps (names, sizes, checksums) that games are verified against.
#
# Usage: dats.sh [-n] list [no-intro | redump | tosec]
#        dats.sh [-n] get <what>... [--force]
#        dats.sh [-n] get --mine [<games folder>]
#        dats.sh [-n] get --all [no-intro | redump | tosec]
#        dats.sh [-n] update
#        dats.sh status
#        dats.sh import <file.dat | file.zip>...
#        dats.sh path <system>
#
#   list     what each source offers (the DAT's name, for Redump its code,
#            for TOSEC its platforms), marking the ones you have. TOSEC is
#            listed only when asked for, or when its pack is here already
#   get      downloads DATs. <what> is an ES-DE system (snes, psx, amiga:
#            see systems.tsv; a system can have DATs from several sources),
#            a No-Intro DAT name ("Nintendo - Game Boy"), a Redump code
#            (psx), or no-intro:<name> / redump:<code> / tosec:<platform>
#            ("tosec:Commodore Amiga": all of the platform's DATs).
#            --mine: the DATs for the system folders in your games folder
#            (named after ES-DE's systems: ROMS/snes, ROMS/psx; default:
#            Curator's games folder). --all: every DAT of one or both
#            sources. A DAT you have is downloaded again only if it changed.
#   update   refreshes every DAT you have (only changed ones are downloaded;
#            ones you imported are kept)
#   status   the DATs you have: version, when fetched, from where
#   import   a DAT you downloaded yourself, or a zip of them, such as
#            DAT-o-MATIC's daily No-Intro pack (datomatic.no-intro.org:
#            No-Intro's own, newest lists); "get <it> --force" replaces one.
#            TOSEC's DAT pack zip is kept as the TOSEC pack to get from.
#   path     the DAT file(s) you have for an ES-DE system (for other tools)
#   -n       dry run: say what would be downloaded
#
# Sources:
#   No-Intro  libretro-database's copy of the No-Intro DATs (GitHub, HTTPS),
#             kept up to date there; each download is checked against the
#             file's git checksum that GitHub lists. No-Intro's own site has
#             no direct links, so its daily pack is imported instead.
#   Redump    redump.info's own DATs (redump.info/datfile/<CODE>, BIOS DATs
#             at /bios/<CODE>), the newest there is; Redump moved there from
#             redump.org. It publishes no checksum: each download is checked
#             to hold a Redump DAT, and its SHA-256 is recorded.
#   TOSEC     tosecdev.org's DAT pack (HTTPS): one zip of every TOSEC DAT
#             (about 100 MB), released a few times a year, with no
#             checksum published. It's downloaded only when a newer release
#             is out, checked to be a whole zip of TOSEC DATs, and kept in
#             ${XDG_CACHE_HOME:-~/.cache}/curator/dats/ so other platforms
#             come from it without downloading again (the older pack is
#             removed). A platform's DATs are those in its TOSEC and
#             TOSEC-ISO folders (TOSEC-PIX, scans of manuals and magazines,
#             is left out).
# Kept in ${XDG_DATA_HOME:-~/.local/share}/curator/dats/ (no-intro/,
# redump/, tosec/<platform>/, and state.tsv), never in Curator's folder.
set -uo pipefail
DATS_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

DATS="${DATS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/curator/dats}"
STATE="$DATS/state.tsv"
MAP="$DATS_TOOL_DIR/systems.tsv"
NOINTRO_API="${DATS_NOINTRO_API:-https://api.github.com/repos/libretro/libretro-database/contents/metadat/no-intro}"
REDUMP="${DATS_REDUMP_URL:-https://redump.info}"
TOSEC="${DATS_TOSEC_URL:-https://www.tosecdev.org}"
PACKS="${DATS_PACK_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/curator/dats}"

DRY=0; FORCE=0
[ "${1:-}" = -n ] && { DRY=1; shift; }
CMD="${1:-}"; [ $# -gt 0 ] && shift
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
rc=0
say() { if [ "$DRY" -eq 1 ]; then echo "  would: $*"; else echo "  $*"; fi; }
need() { command -v "$1" > /dev/null || { echo "$1 is needed." >&2; exit 1; }; }

# ---------------------------------------------------------------- state
# state.tsv: source<TAB>id<TAB>file<TAB>version<TAB>fetched<TAB>origin
#   id: the No-Intro DAT name, the Redump code, or the TOSEC platform (its
#   file is then a folder of DATs); version: the git checksum (No-Intro),
#   the dated file name (Redump), the pack's release date (TOSEC), or the
#   DAT's own version (imported); origin: libretro, redump.info (redump.org before),
#   tosecdev.org or import

state_get() {   # state_get <source> <id> <field number>
    [ -f "$STATE" ] && awk -F'\t' -v s="$1" -v i="$2" -v n="$3" '$1 == s && $2 == i { v = $n } END { print v }' "$STATE"
}
state_set() {   # state_set <source> <id> <file> <version> <origin>
    mkdir -p "$DATS"
    { [ -f "$STATE" ] && awk -F'\t' -v s="$1" -v i="$2" '!($1 == s && $2 == i)' "$STATE"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$(date '+%Y-%m-%d %H:%M')" "$5"; } > "$STATE.part" \
        && mv "$STATE.part" "$STATE"
}

# ---------------------------------------------------------------- catalogs

# ni_catalog - "name<TAB>git sha<TAB>url" for each No-Intro DAT (one request)
ni_catalog() {
    if [ ! -s "$TMP/ni.tsv" ]; then
        need jq
        curl -fsSL -m 60 "$NOINTRO_API" -o "$TMP/ni.json" || { echo "Couldn't read the No-Intro list of DATs ($NOINTRO_API)." >&2; return 1; }
        jq -r '.[] | select(.type == "file" and (.name | endswith(".dat"))) | [(.name | sub("\\.dat$"; "")), .sha, .download_url] | @tsv' \
            "$TMP/ni.json" > "$TMP/ni.tsv" 2>/dev/null
        [ -s "$TMP/ni.tsv" ] || { echo "The No-Intro list of DATs came back empty." >&2; return 1; }
    fi
    cat "$TMP/ni.tsv"
}

# rd_catalog - "code<TAB>system name" for each Redump DAT (its downloads page)
rd_catalog() {
    if [ ! -s "$TMP/rd.tsv" ]; then
        curl -fsSL -m 120 --retry 2 --retry-delay 5 "$REDUMP/downloads" -o "$TMP/rd.html" || { echo "Couldn't read Redump's downloads page ($REDUMP/downloads)." >&2; return 1; }
        # one table row per system: its name, then links to /datfile/<CODE> and
        # maybe /bios/<CODE>; codes are kept lowercase, a BIOS DAT as <code>-bios
        tr -d '\r\n' < "$TMP/rd.html" | sed 's/<tr>/\n<tr>/g' | awk '
            /\/(datfile|bios)\// {
                row = $0; name = row; sub(/^<tr>[^<]*<td[^>]*>/, "", name); sub(/<\/td>.*/, "", name)
                gsub(/<[^>]*>/, "", name); gsub(/&amp;/, "\\&", name); gsub(/&middot;|&#183;/, "-", name)
                sub(/^[ \t]+/, "", name); sub(/[ \t]+$/, "", name)
                while (match(row, /href="\/(datfile|bios)\/[A-Za-z0-9-]+\/?"/)) {
                    link = substr(row, RSTART + 7, RLENGTH - 8); row = substr(row, RSTART + RLENGTH)
                    sub(/\/$/, "", link); n = split(link, part, "/"); code = tolower(part[n])
                    if (part[1] == "bios" && code !~ /-bios$/) code = code "-bios"
                    if (!seen[code]++) printf "%s\t%s%s\n", code, name, (code ~ /-bios$/ ? " (BIOS)" : "")
                }
            }' > "$TMP/rd.tsv"
        [ -s "$TMP/rd.tsv" ] || { echo "Found no DATs on Redump's downloads page." >&2; return 1; }
    fi
    cat "$TMP/rd.tsv"
}

# ---------------------------------------------------------------- getting one

# ni_get <name> - one No-Intro DAT, if changed
ni_get() {
    local name="$1" line sha url file have size got
    line="$(ni_catalog | awk -F'\t' -v n="$name" 'tolower($1) == tolower(n) { print; exit }')"
    [ -n "$line" ] || { echo "  No-Intro has no DAT named \"$name\" (dats.sh list no-intro)" >&2; rc=1; return 1; }
    IFS=$'\t' read -r name sha url <<< "$line"
    file="$DATS/no-intro/$name.dat"
    have="$(state_get no-intro "$name" 4)"
    if [ "$FORCE" -eq 0 ] && [ -f "$file" ]; then
        [ "$(state_get no-intro "$name" 6)" = import ] && { echo "  kept: $name (you imported it; get it with --force to replace it)"; return 0; }
        [ "$have" = "$sha" ] && { echo "  up to date: $name"; return 0; }
    fi
    case "$url" in https://*|file://*) ;; *) echo "  Unexpected address for $name: $url" >&2; rc=1; return 1 ;; esac
    if [ "$DRY" -eq 1 ]; then say "download No-Intro: $name"; return 0; fi
    curl -fsSL -m 300 -o "$TMP/dl" "$url" || { echo "  Download failed: $name" >&2; rc=1; return 1; }
    # git's checksum of the file: sha1 of "blob <size>\0<content>"
    size="$(stat -c %s "$TMP/dl")"
    got="$({ printf 'blob %s\0' "$size"; cat "$TMP/dl"; } | sha1sum | cut -d' ' -f1)"
    [ "$got" = "$sha" ] || { echo "  $name: the download doesn't match GitHub's checksum (got $got, expected $sha): discarded." >&2; rc=1; return 1; }
    head -c 4096 "$TMP/dl" | grep -q '^clrmamepro (\|<?xml\|<datafile' || { echo "  $name: not a DAT file: discarded." >&2; rc=1; return 1; }
    mkdir -p "$DATS/no-intro" && mv -f "$TMP/dl" "$file" || { rc=1; return 1; }
    state_set no-intro "$name" "$file" "$sha" libretro
    echo "  $([ -n "$have" ] && echo updated || echo got): No-Intro $name$(v="$(dat_version "$file")"; [ -n "$v" ] && echo " ($v)")"
}

# rd_url <code> - where redump.info serves a code's DAT (<code>-bios: its BIOS DAT)
rd_url() {
    case "$1" in
        *-bios) printf '%s/bios/%s' "$REDUMP" "$(printf '%s' "${1%-bios}" | tr '[:lower:]' '[:upper:]')" ;;
        *) printf '%s/datfile/%s' "$REDUMP" "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" ;;
    esac
}

# rd_get <code> - one Redump DAT, if changed (its dated file name says)
rd_get() {
    local code="${1,,}" fname name have file inner url stamp
    [[ "$code" =~ ^[a-z0-9-]+$ ]] || { echo "  Not a Redump code: $code" >&2; rc=1; return 1; }
    url="$(rd_url "$code")"
    fname="$(curl -sSIL -m 120 --retry 2 --retry-delay 5 "$url" 2>/dev/null | tr -d '\r' \
        | sed -n 's/^[Cc]ontent-[Dd]isposition:.*filename="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | tail -n1)"
    [ -n "$fname" ] || { echo "  Redump has no DAT for \"$code\", or didn't answer (dats.sh list redump; for one that needs a Redump login, download it on redump.info and import it)" >&2; rc=1; return 1; }
    [[ "$fname" == */* || "$fname" == .* ]] && { echo "  Unexpected file name from Redump: $fname" >&2; rc=1; return 1; }
    stamp="${fname%.zip}"; stamp="${stamp%.dat}"
    name="$(printf '%s' "$stamp" | sed 's/ - Datfile (.*$//; s/ Datfile (.*$//; s/ (Datfile.*$//; s/ - BIOS Images (.*$/ - BIOS/')"
    have="$(state_get redump "$code" 4)"; file="$(state_get redump "$code" 3)"
    if [ "$FORCE" -eq 0 ] && [ -n "$file" ] && [ -f "$file" ]; then
        [ "$(state_get redump "$code" 6)" = import ] && { echo "  kept: $name (you imported it; get it with --force to replace it)"; return 0; }
        [ "$have" = "$stamp" ] && { echo "  up to date: $name"; return 0; }
    fi
    if [ "$DRY" -eq 1 ]; then say "download Redump: $name ($fname)"; return 0; fi
    curl -fsSL -m 600 --retry 2 --retry-delay 5 -o "$TMP/dl.zip" "$url" || { echo "  Download failed: $code" >&2; rc=1; return 1; }
    rm -rf "$TMP/x"; mkdir -p "$TMP/x"
    if [ "$(head -c 2 "$TMP/dl.zip")" = PK ]; then
        unzip -q -o "$TMP/dl.zip" -d "$TMP/x" 2>/dev/null
    else                                    # BIOS DATs come unzipped
        mv -f "$TMP/dl.zip" "$TMP/x/dl.dat"
    fi
    inner="$(find "$TMP/x" -type f -iname '*.dat' | head -n1)"
    [ -n "$inner" ] && head -c 4096 "$inner" | grep -qi 'redump' || { echo "  $code: the download isn't a zip holding a Redump DAT: discarded." >&2; rc=1; return 1; }
    file="$DATS/redump/$name.dat"
    mkdir -p "$DATS/redump" && mv -f "$inner" "$file" || { rc=1; return 1; }
    state_set redump "$code" "$file" "$stamp" redump.info
    echo "  $([ -n "$have" ] && echo updated || echo got): Redump $name ($(printf '%s' "$fname" | grep -o '([0-9][0-9 -]*)' | tail -n1 | tr -d '()'); SHA-256 $(sha256sum "$file" | cut -c1-16)...)"
}

# ---------------------------------------------------------------- TOSEC

# tosec_latest - "date<TAB>url" of TOSEC's newest DAT pack (its downloads
# page: one category per release, named by date)
tosec_latest() {
    if [ ! -s "$TMP/tl" ]; then
        local cat href
        curl -fsSL -m 60 --retry 2 "$TOSEC/downloads" -o "$TMP/tosec.html" || { echo "Couldn't read TOSEC's downloads page ($TOSEC/downloads)." >&2; return 1; }
        cat="$(grep -o 'href="/downloads/category/[0-9]*-[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]"' "$TMP/tosec.html" \
            | sed 's|.*/category/\([0-9]*-\(.*\)\)"|\2 \1|' | sort | tail -n1 | cut -d' ' -f2)"
        [ -n "$cat" ] || { echo "Found no release on TOSEC's downloads page." >&2; return 1; }
        curl -fsSL -m 60 --retry 2 "$TOSEC/downloads/category/$cat" -o "$TMP/tosec-rel.html" || { echo "Couldn't read TOSEC's release page." >&2; return 1; }
        href="$(grep -o 'href="[^"]*download=[^"]*dat-pack-complete[^"]*"' "$TMP/tosec-rel.html" | head -n1 | sed 's/^href="//; s/"$//; s/&amp;/\&/g')"
        [[ "$href" == /downloads/* ]] || { echo "Found no DAT pack on TOSEC's release page ($cat)." >&2; return 1; }
        printf '%s\t%s\n' "${cat#*-}" "$TOSEC$href" > "$TMP/tl"
    fi
    cat "$TMP/tl"
}

# tosec_check <zip> - a whole zip holding TOSEC DATs
tosec_check() {
    # unzip's status 1 is warnings only (TOSEC's pack has a file name in two encodings)
    unzip -tq "$1" > /dev/null 2>&1; [ $? -le 1 ] || return 1
    # (grep -c reads it all: with pipefail, grep -q stopping early fails unzip)
    [ "$(unzip -Z1 "$1" 2>/dev/null | grep -c '^TOSEC/.*(TOSEC-v.*\.dat$')" -gt 0 ]
}

# tosec_pack - sets PACK (the zip) and PACK_DATE: the newest release, which
# is downloaded if it isn't here yet; offline, the one that is here
PACK=""; PACK_DATE=""; PACK_FAILED=0
tosec_pack() {
    [ "$PACK_FAILED" -eq 1 ] && return 1   # tried once already this run
    [ -n "$PACK" ] && return 0
    local line date url have fname
    have="$(ls -1 "$PACKS"/TOSEC-*.zip 2>/dev/null | sort | tail -n1)"
    if ! line="$(tosec_latest)"; then
        [ -n "$have" ] || return 1
        PACK="$have"; PACK_DATE="$(basename "$have" .zip)"; PACK_DATE="${PACK_DATE#TOSEC-}"
        echo "  Using the TOSEC pack here ($PACK_DATE): couldn't check for a newer one." >&2
        return 0
    fi
    IFS=$'\t' read -r date url <<< "$line"
    [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "Unexpected TOSEC release name: $date" >&2; return 1; }
    [ -f "$PACKS/TOSEC-$date.zip" ] && { PACK="$PACKS/TOSEC-$date.zip"; PACK_DATE="$date"; return 0; }
    tosec_download "$date" "$url" && { PACK="$PACKS/TOSEC-$date.zip"; PACK_DATE="$date"; return 0; }
    [ "$DRY" -eq 1 ] && { PACK="$PACKS/TOSEC-$date.zip"; PACK_DATE="$date"; return 0; }
    PACK_FAILED=1
    # the pack that's here, if any, until the new one downloads
    [ -n "$have" ] || return 1
    PACK="$have"; PACK_DATE="$(basename "$have" .zip)"; PACK_DATE="${PACK_DATE#TOSEC-}"; PACK_FAILED=0
    echo "  Using the TOSEC pack here ($PACK_DATE) until the $date one downloads." >&2
}

# tosec_download <date> <url> - the pack, checked, into the pack folder
tosec_download() {
    local date="$1" url="$2" fname dest="$PACKS/TOSEC-$1.zip"
    local -a prog=(-sS); [ -t 2 ] && prog=(-#)
    if [ "$DRY" -eq 1 ]; then say "download the TOSEC DAT pack of $date (about 100 MB, once)"; return 1; fi
    echo "  Downloading the TOSEC DAT pack of $date (about 100 MB, once)..."
    mkdir -p "$PACKS"
    curl -fL -m 1800 --retry 2 "${prog[@]}" -D "$TMP/tosec.hdr" -o "$dest.part" "$url" || { rm -f "$dest.part"; echo "  Download failed: the TOSEC DAT pack" >&2; return 1; }
    fname="$(tr -d '\r' < "$TMP/tosec.hdr" | sed -n 's/^[Cc]ontent-[Dd]isposition:.*filename="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | tail -n1)"
    if [ -n "$fname" ] && [[ "$fname" != *"$date"* ]]; then
        rm -f "$dest.part"; echo "  The TOSEC download is \"$fname\", not the $date pack: discarded." >&2; return 1
    fi
    tosec_check "$dest.part" || { rm -f "$dest.part"; echo "  The TOSEC download isn't a whole zip of TOSEC DATs: discarded." >&2; return 1; }
    mv -f "$dest.part" "$dest"
    echo "  TOSEC pack $date: SHA-256 $(sha256sum "$dest" | cut -c1-16)..."
    find "$PACKS" -maxdepth 1 -name 'TOSEC-*.zip' ! -name "TOSEC-$date.zip" -delete
}

# tosec_platforms - "platform<TAB>number of DATs" in the pack (TOSEC and
# TOSEC-ISO; a DAT is "<platform> - <what> (TOSEC-v<date>).dat")
tosec_platforms() {
    [ -n "$PACK" ] && [ -f "$PACK" ] || return 1
    unzip -Z1 "$PACK" | sed -n 's#^TOSEC\(-ISO\)\{0,1\}/\([^/]* - [^/]*\)\.dat$#\2#p' | awk -F' - ' '{ n[$1]++ } END { for (p in n) print p "\t" n[p] }' | sort
}

# tosec_dir <platform> - where its DATs go
tosec_dir() { printf '%s/tosec/%s' "$DATS" "${1//\//-}"; }

# tosec_get <platform> - its DATs from the newest pack, if changed
tosec_get() {
    local plat="$1" line dir have n tmpd
    if [ "$FORCE" -eq 0 ] && [ "$(state_get tosec "$plat" 6)" = import ] && [ -d "$(state_get tosec "$plat" 3)" ]; then
        echo "  kept: TOSEC $plat (you imported it; get it with --force to replace it)"; return 0
    fi
    tosec_pack || { rc=1; return 1; }
    if [ ! -f "$PACK" ]; then
        [ "$DRY" -eq 1 ] && { say "get TOSEC: $plat (from the pack of $PACK_DATE)"; return 0; }
        rc=1; return 1
    fi
    line="$(tosec_platforms | awk -F'\t' -v p="$plat" 'tolower($1) == tolower(p) { print; exit }')"
    [ -n "$line" ] || { echo "  TOSEC has no platform named \"$plat\" (dats.sh list tosec)" >&2; rc=1; return 1; }
    IFS=$'\t' read -r plat n <<< "$line"
    dir="$(tosec_dir "$plat")"; have="$(state_get tosec "$plat" 4)"
    if [ "$FORCE" -eq 0 ] && [ -d "$dir" ] && [ "$have" = "$PACK_DATE" ]; then echo "  up to date: TOSEC $plat"; return 0; fi
    if [ "$DRY" -eq 1 ]; then say "get TOSEC: $plat ($n DATs, $PACK_DATE)"; return 0; fi
    tmpd="$(mktemp -d "$DATS/.tosec.XXXXXX" 2>/dev/null)" || { mkdir -p "$DATS"; tmpd="$(mktemp -d "$DATS/.tosec.XXXXXX")"; }
    unzip -q -j -o "$PACK" "TOSEC/$plat - *.dat" "TOSEC-ISO/$plat - *.dat" -d "$tmpd" 2>/dev/null
    # names without the version: "<platform> - <what>.dat"
    find "$tmpd" -maxdepth 1 -name '* (TOSEC-v*).dat' -print0 | while IFS= read -r -d '' f; do
        mv -f "$f" "$(sed 's/ (TOSEC-v[^)]*)\.dat$/.dat/' <<< "$f")"
    done
    [ "$(find "$tmpd" -maxdepth 1 -name '*.dat' | wc -l)" -gt 0 ] || { rm -rf "$tmpd"; echo "  No DATs for TOSEC $plat in the pack." >&2; rc=1; return 1; }
    mkdir -p "$DATS/tosec" && rm -rf "$dir" && mv "$tmpd" "$dir" || { rm -rf "$tmpd"; rc=1; return 1; }
    state_set tosec "$plat" "$dir" "$PACK_DATE" tosecdev.org
    echo "  $([ -n "$have" ] && echo updated || echo got): TOSEC $plat ($(find "$dir" -name '*.dat' | wc -l) DATs, $PACK_DATE)"
}

# dat_version <file> - the version in a DAT's header
dat_version() {
    head -c 8192 "$1" 2>/dev/null | sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p; s/.*<version>\([^<]*\)<\/version>.*/\1/p' | head -n1
}

# resolve <what> - "source<TAB>id" lines
resolve() {
    local w="$1" hit
    case "$w" in
        no-intro:*) printf 'no-intro\t%s\n' "${w#no-intro:}"; return 0 ;;
        redump:*)   printf 'redump\t%s\n' "${w#redump:}"; return 0 ;;
        tosec:*)    printf 'tosec\t%s\n' "${w#tosec:}"; return 0 ;;
    esac
    hit="$(awk -F'\t' -v s="${w,,}" '!/^#/ && $1 == s { print $2 "\t" $3 }' "$MAP")"
    [ -n "$hit" ] && { printf '%s\n' "$hit"; return 0; }
    if [[ "$w" =~ ^[a-z0-9-]+$ ]] && rd_catalog 2>/dev/null | cut -f1 | grep -qx -- "$w"; then printf 'redump\t%s\n' "$w"; return 0; fi
    hit="$(ni_catalog 2>/dev/null | awk -F'\t' -v n="${w%.dat}" 'tolower($1) == tolower(n) { print $1; exit }')"
    [ -n "$hit" ] && { printf 'no-intro\t%s\n' "$hit"; return 0; }
    # a TOSEC platform, when its pack is here already
    PACK="$(ls -1 "$PACKS"/TOSEC-*.zip 2>/dev/null | sort | tail -n1)"
    hit="$(tosec_platforms 2>/dev/null | awk -F'\t' -v n="$w" 'tolower($1) == tolower(n) { print $1; exit }')"
    PACK=""
    [ -n "$hit" ] && { printf 'tosec\t%s\n' "$hit"; return 0; }
    return 1
}

get_one() {   # get_one <source> <id>
    case "$1" in no-intro) ni_get "$2" ;; redump) rd_get "$2" ;; tosec) tosec_get "$2" ;; esac
}

# games_dir - the folder --mine looks in by default
games_dir() {
    local d="${CURATOR_GAMES_DIR:-}" conf="${XDG_CONFIG_HOME:-$HOME/.config}/curator/curator.conf"
    [ -n "$d" ] || { [ -f "$conf" ] && d="$(sed -n 's/^GAMES_DIR=//p' "$conf" | tail -n1)"; }
    printf '%s' "${d/#\~/$HOME}"
}

# mine <folder> - "source<TAB>id" for each system folder in it (depth 1-2)
mine() {
    local d
    find -L "$1" -mindepth 1 -maxdepth 2 -type d ! -path '*/.*' 2>/dev/null | while IFS= read -r d; do
        d="$(basename "$d")"; d="${d,,}"
        awk -F'\t' -v s="$d" '!/^#/ && $1 == s { print $2 "\t" $3 "\t" s }' "$MAP"
    done | sort -u -t$'\t' -k1,2
}

# ---------------------------------------------------------------- import

# import_one <file.dat> - by its header: Redump or No-Intro, and its name
import_one() {
    local f="$1" head src name ver id dest
    head="$(head -c 8192 "$f")"
    grep -q '^clrmamepro (\|<?xml\|<datafile' <<< "$head" || { echo "  not a DAT: $(basename "$f")" >&2; rc=1; return; }
    name="$(sed -n 's/.*<name>\([^<]*\)<\/name>.*/\1/p; s/^[[:space:]]*name "\(.*\)"/\1/p' <<< "$head" | head -n1)"
    [ -n "$name" ] || name="$(basename "${f%.*}")"
    name="$(printf '%s' "$name" | sed 's/&amp;/\&/g; s/ ([0-9]\{8\}-[0-9]\{6\})$//; s/ - Datfile (.*$//; s/ Datfile (.*$//; s#/#-#g')"
    ver="$(dat_version "$f")"
    if grep -qi '<category>TOSEC</category>\|(TOSEC-v' <<< "$head"; then
        # into its platform's folder, which is then yours (update keeps it)
        local plat="${name%% - *}" d
        d="$(tosec_dir "$plat")"
        if [ "$DRY" -eq 1 ]; then say "import TOSEC: $name${ver:+ ($ver)}"; return; fi
        mkdir -p "$d" && cp "$f" "$d/${name//\//-}.dat" || { rc=1; return; }
        state_set tosec "$plat" "$d" "${ver:-imported}" import
        echo "  imported: TOSEC $name${ver:+ ($ver)}"
        return
    elif grep -qi 'redump' <<< "$head"; then
        src=redump
        # its code, when it's a system Redump lists
        id="$(rd_catalog 2>/dev/null | awk -F'\t' -v n="$name" 'tolower(n) ~ tolower($2) || index(tolower(n), tolower($2)) { print $1; exit }')"
        [ -n "$id" ] || id="$name"
    else
        src=no-intro; id="$name"
    fi
    dest="$DATS/$src/$name.dat"
    if [ "$DRY" -eq 1 ]; then say "import $src: $name${ver:+ ($ver)}"; return; fi
    mkdir -p "$DATS/$src" && cp "$f" "$dest.part" && mv -f "$dest.part" "$dest" || { rc=1; return; }
    state_set "$src" "$id" "$dest" "${ver:-imported}" import
    echo "  imported: $src $name${ver:+ ($ver)}"
}

# ---------------------------------------------------------------- commands

case "$CMD" in
    list)
        want="${1:-}"
        if [ "$want" = --tsv ]; then   # for the menu: source, id, label, have (0/1)
            case "${2:-}" in
                no-intro) ni_catalog | while IFS=$'\t' read -r n _ _; do
                              f="$(state_get no-intro "$n" 3)"; printf 'no-intro\t%s\t%s\t%s\n' "$n" "$n" "$([ -n "$f" ] && [ -f "$f" ] && echo 1 || echo 0)"; done ;;
                redump)   rd_catalog | while IFS=$'\t' read -r c n; do
                              f="$(state_get redump "$c" 3)"; printf 'redump\t%s\t%s\t%s\n' "$c" "$n" "$([ -n "$f" ] && [ -f "$f" ] && echo 1 || echo 0)"; done ;;
                tosec)    tosec_pack > /dev/null || exit 1
                          tosec_platforms | while IFS=$'\t' read -r p n; do
                              f="$(state_get tosec "$p" 3)"; printf 'tosec\t%s\t%s DATs\t%s\n' "$p" "$n" "$([ -n "$f" ] && [ -d "$f" ] && echo 1 || echo 0)"; done ;;
                *) echo "usage: dats.sh list --tsv no-intro|redump|tosec" >&2; exit 1 ;;
            esac
            exit 0
        fi
        if [ -z "$want" ] || [ "$want" = no-intro ]; then
            echo "No-Intro (libretro-database):"
            ni_catalog | while IFS=$'\t' read -r n s _; do
                st=""; f="$(state_get no-intro "$n" 3)"
                if [ -n "$f" ] && [ -f "$f" ]; then
                    if [ "$(state_get no-intro "$n" 6)" = import ]; then st="  [imported]"
                    elif [ "$(state_get no-intro "$n" 4)" = "$s" ]; then st="  [have, up to date]"; else st="  [have, newer one out]"; fi
                fi
                echo "  $n$st"
            done || rc=1
        fi
        if [ -z "$want" ] || [ "$want" = redump ]; then
            echo "Redump (redump.info):"
            rd_catalog | while IFS=$'\t' read -r c n; do
                f="$(state_get redump "$c" 3)"
                printf '  %-12s %s%s\n' "$c" "$n" "$([ -n "$f" ] && [ -f "$f" ] && echo "  [have]")"
            done || rc=1
        fi
        if [ "$want" = tosec ] || { [ -z "$want" ] && ls "$PACKS"/TOSEC-*.zip > /dev/null 2>&1; }; then
            if [ "$want" != tosec ]; then   # just the pack that's here, no download
                PACK="$(ls -1 "$PACKS"/TOSEC-*.zip | sort | tail -n1)"; PACK_DATE="$(basename "$PACK" .zip)"; PACK_DATE="${PACK_DATE#TOSEC-}"
            fi
            if tosec_pack && [ -f "$PACK" ]; then
                echo "TOSEC (tosecdev.org, pack of $PACK_DATE): platforms, with their number of DATs"
                tosec_platforms | while IFS=$'\t' read -r p n; do
                    f="$(state_get tosec "$p" 3)"
                    printf '  %s  (%s)%s\n' "$p" "$n" "$([ -n "$f" ] && [ -d "$f" ] && echo "  [have]")"
                done
            else rc=1; fi
        elif [ -z "$want" ]; then
            echo "TOSEC: dats.sh list tosec (downloads TOSEC's DAT pack, about 100 MB, once)"
        fi ;;
    get)
        targets=(); MODE=""; DIR=""; SRC=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --force) FORCE=1 ;;
                --mine) MODE=mine; [ -n "${2:-}" ] && [ "${2#-}" = "$2" ] && { DIR="$2"; shift; } ;;
                --all) MODE=all; case "${2:-}" in no-intro|redump|tosec) SRC="$2"; shift ;; esac ;;
                -*) echo "Unknown option: $1" >&2; exit 1 ;;
                *) targets+=("$1") ;;
            esac
            shift
        done
        [ "$DRY" -eq 1 ] && echo "Dry run: nothing will be downloaded."
        : > "$TMP/want"
        case "$MODE" in
            mine)
                DIR="${DIR:-$(games_dir)}"
                [ -n "$DIR" ] && [ -d "$DIR" ] || { echo "No games folder (give one, or set it in Curator's Setup)." >&2; exit 1; }
                echo "==> DATs for the systems in $DIR"
                mine "$DIR" > "$TMP/m"
                [ -s "$TMP/m" ] || { echo "  No system folder there that a No-Intro or Redump DAT covers (folders named after ES-DE's systems: snes, psx, ...)."; exit 0; }
                while IFS=$'\t' read -r s i sys; do echo "  $sys: $s $i"; printf '%s\t%s\n' "$s" "$i" >> "$TMP/want"; done < "$TMP/m" ;;
            all)
                echo "==> Every ${SRC:+$SRC }DAT"
                if [ -z "$SRC" ] || [ "$SRC" = no-intro ]; then ni_catalog | awk -F'\t' '{ print "no-intro\t" $1 }' >> "$TMP/want" || rc=1; fi
                if [ -z "$SRC" ] || [ "$SRC" = redump ]; then rd_catalog | awk -F'\t' '{ print "redump\t" $1 }' >> "$TMP/want" || rc=1; fi
                if [ -z "$SRC" ] || [ "$SRC" = tosec ]; then
                    if tosec_pack && [ -f "$PACK" ]; then tosec_platforms | awk -F'\t' '{ print "tosec\t" $1 }' >> "$TMP/want"
                    elif [ "$DRY" -eq 1 ]; then say "get every TOSEC platform from it"; else rc=1; fi
                fi ;;
            *)
                [ "${#targets[@]}" -gt 0 ] || { echo "Name what to get (a system, a DAT name, a Redump code), or --mine / --all." >&2; exit 1; }
                for w in "${targets[@]}"; do
                    resolve "$w" >> "$TMP/want" || { echo "  Don't know \"$w\": not an ES-DE system in systems.tsv, a No-Intro DAT name or a Redump code (dats.sh list)." >&2; rc=1; }
                done ;;
        esac
        sort -u "$TMP/want" > "$TMP/want.s"
        while IFS=$'\t' read -r s i; do get_one "$s" "$i"; done < "$TMP/want.s" ;;
    update)
        [ -s "$STATE" ] || { echo "No DATs yet: dats.sh get <system> | --mine | --all"; exit 0; }
        [ "$DRY" -eq 1 ] && echo "Dry run: nothing will be downloaded."
        echo "==> Refreshing the DATs you have"
        cut -f1,2 "$STATE" > "$TMP/have"
        while IFS=$'\t' read -r s i; do get_one "$s" "$i" || rc=1; done < "$TMP/have" ;;
    status)
        [ -s "$STATE" ] || { echo "No DATs yet (in $DATS): dats.sh get <system> | --mine | --all"; exit 0; }
        echo "DATs in $DATS:"
        sort -t$'\t' -k1,1 -k3,3 "$STATE" | while IFS=$'\t' read -r s i f v d o; do
            [ -e "$f" ] || { echo "  $s  $(basename "$f" .dat)  (file missing)"; continue; }
            if [ -d "$f" ]; then
                printf '  %-8s  %s  (%s DATs; pack of %s; fetched %s from %s)\n' "$s" "$i" "$(find "$f" -name '*.dat' | wc -l)" "$v" "$d" "$o"
                continue
            fi
            dv="$(dat_version "$f")"
            printf '  %-8s  %s  (%s; fetched %s from %s)\n' "$s" "$(basename "$f" .dat)" "${dv:-$v}" "$d" "$o"
        done ;;
    import)
        [ $# -gt 0 ] || { echo "usage: dats.sh import <file.dat | file.zip>..." >&2; exit 1; }
        for f in "$@"; do
            [ -f "$f" ] || { echo "Not found: $f" >&2; rc=1; continue; }
            case "${f,,}" in
                *.zip)
                    if tosec_check "$f"; then   # TOSEC's DAT pack: kept as the pack to get from
                        d="$(basename "$f" | grep -o '[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]' | tail -n1)"
                        [ -n "$d" ] || d="$(date -r "$f" +%F)"
                        if [ "$DRY" -eq 1 ]; then say "keep as the TOSEC pack of $d"; continue; fi
                        mkdir -p "$PACKS" && cp "$f" "$PACKS/TOSEC-$d.zip.part" && mv -f "$PACKS/TOSEC-$d.zip.part" "$PACKS/TOSEC-$d.zip" || { rc=1; continue; }
                        echo "  The TOSEC pack of $d is ready: dats.sh get tosec:<platform> (dats.sh list tosec)"
                        continue
                    fi
                    rm -rf "$TMP/imp"; mkdir -p "$TMP/imp"
                    unzip -q -o "$f" -d "$TMP/imp" 2>/dev/null; [ $? -le 1 ] || { echo "Can't unpack $f" >&2; rc=1; continue; }
                    n=0
                    while IFS= read -r -d '' d; do import_one "$d"; n=$((n + 1)); done < <(find "$TMP/imp" -type f -iname '*.dat' -print0)
                    [ "$n" -gt 0 ] || { echo "No DAT in $f" >&2; rc=1; } ;;
                *) import_one "$f" ;;
            esac
        done ;;
    path)
        [ -n "${1:-}" ] || { echo "usage: dats.sh path <system>" >&2; exit 1; }
        hit=0
        while IFS=$'\t' read -r s i; do
            f="$(state_get "$s" "$i" 3)"
            if [ -n "$f" ] && [ -f "$f" ]; then printf '%s\n' "$f"; hit=1
            elif [ -n "$f" ] && [ -d "$f" ]; then find "$f" -name '*.dat' | sort; hit=1; fi
        done < <(awk -F'\t' -v s="${1,,}" '!/^#/ && $1 == s { print $2 "\t" $3 }' "$MAP")
        [ "$hit" -eq 1 ] || exit 1 ;;
    -h|--help|"") usage; [ -n "$CMD" ] ;;
    *) echo "Unknown command: $CMD" >&2; usage >&2; exit 1 ;;
esac
exit "$rc"
