#!/usr/bin/env bash
# dats.sh - gets the latest No-Intro and Redump DATs: the lists of known
# good dumps (names, sizes, checksums) that games are verified against.
#
# Usage: dats.sh [-n] list [no-intro | redump]
#        dats.sh [-n] get <what>... [--force]
#        dats.sh [-n] get --mine [<games folder>]
#        dats.sh [-n] get --all [no-intro | redump]
#        dats.sh [-n] update
#        dats.sh status
#        dats.sh import <file.dat | file.zip>...
#        dats.sh path <system>
#
#   list     what each source offers (the DAT's name, and for Redump its
#            code), marking the ones you have
#   get      downloads DATs. <what> is an ES-DE system (snes, psx: see
#            systems.tsv), a No-Intro DAT name ("Nintendo - Game Boy"), a
#            Redump code (psx), or no-intro:<name> / redump:<code>.
#            --mine: the DATs for the system folders in your games folder
#            (named after ES-DE's systems: ROMS/snes, ROMS/psx; default:
#            Curator's games folder). --all: every DAT of one or both
#            sources. A DAT you have is downloaded again only if it changed.
#   update   refreshes every DAT you have (only changed ones are downloaded;
#            ones you imported are kept)
#   status   the DATs you have: version, when fetched, from where
#   import   a DAT you downloaded yourself, or a zip of them, such as
#            DAT-o-MATIC's daily No-Intro pack (datomatic.no-intro.org:
#            No-Intro's own, newest lists); "get <it> --force" replaces one
#   path     the DAT file(s) you have for an ES-DE system (for other tools)
#   -n       dry run: say what would be downloaded
#
# Sources:
#   No-Intro  libretro-database's copy of the No-Intro DATs (GitHub, HTTPS),
#             kept up to date there; each download is checked against the
#             file's git checksum that GitHub lists. No-Intro's own site has
#             no direct links, so its daily pack is imported instead.
#   Redump    redump.org's own DATs (redump.org/datfile/<code>/), the newest
#             there is. redump.org serves only plain HTTP and publishes no
#             checksum: each download is checked to be a zip holding a
#             Redump DAT, and its SHA-256 is recorded.
# Kept in ${XDG_DATA_HOME:-~/.local/share}/curator/dats/ (no-intro/ and
# redump/, and state.tsv), never in Curator's folder.
set -uo pipefail
DATS_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

DATS="${DATS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/curator/dats}"
STATE="$DATS/state.tsv"
MAP="$DATS_TOOL_DIR/systems.tsv"
NOINTRO_API="${DATS_NOINTRO_API:-https://api.github.com/repos/libretro/libretro-database/contents/metadat/no-intro}"
REDUMP="${DATS_REDUMP_URL:-http://redump.org}"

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
#   id: the No-Intro DAT name, or the Redump code; version: the git
#   checksum (No-Intro), the dated file name (Redump), or the DAT's own
#   version (imported); origin: libretro, redump.org or import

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
        curl -fsSL -m 120 --retry 2 --retry-delay 5 "$REDUMP/downloads/" -o "$TMP/rd.html" || { echo "Couldn't read Redump's downloads page ($REDUMP/downloads/)." >&2; return 1; }
        # one table row per system: its name, then links to /datfile/<code>/
        tr -d '\r\n' < "$TMP/rd.html" | sed 's/<tr>/\n<tr>/g' | awk '
            /\/datfile\// {
                row = $0; name = row; sub(/^<tr>[^<]*<td[^>]*>/, "", name); sub(/<\/td>.*/, "", name)
                gsub(/<[^>]*>/, "", name); gsub(/&amp;/, "\\&", name); gsub(/&middot;|&#183;/, "-", name)
                while (match(row, /href="\/datfile\/[a-z0-9-]+\/"/)) {
                    code = substr(row, RSTART + 15, RLENGTH - 17); row = substr(row, RSTART + RLENGTH)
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

# rd_get <code> - one Redump DAT, if changed (its dated file name says)
rd_get() {
    local code="$1" fname name have file inner
    [[ "$code" =~ ^[a-z0-9-]+$ ]] || { echo "  Not a Redump code: $code" >&2; rc=1; return 1; }
    fname="$(curl -sSIL -m 120 --retry 2 --retry-delay 5 "$REDUMP/datfile/$code/" 2>/dev/null | tr -d '\r' \
        | sed -n 's/^[Cc]ontent-[Dd]isposition:.*filename="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | tail -n1)"
    [ -n "$fname" ] || { echo "  Redump has no DAT for \"$code\", or didn't answer (dats.sh list redump; some need a Redump login: download it on redump.org and import it)" >&2; rc=1; return 1; }
    [[ "$fname" == */* || "$fname" == .* ]] && { echo "  Unexpected file name from Redump: $fname" >&2; rc=1; return 1; }
    name="$(printf '%s' "${fname%.zip}" | sed 's/ - Datfile (.*$//; s/ Datfile (.*$//; s/ (Datfile.*$//')"
    have="$(state_get redump "$code" 4)"; file="$(state_get redump "$code" 3)"
    if [ "$FORCE" -eq 0 ] && [ -n "$file" ] && [ -f "$file" ]; then
        [ "$(state_get redump "$code" 6)" = import ] && { echo "  kept: $name (you imported it; get it with --force to replace it)"; return 0; }
        [ "$have" = "${fname%.zip}" ] && { echo "  up to date: $name"; return 0; }
    fi
    if [ "$DRY" -eq 1 ]; then say "download Redump: $name ($fname)"; return 0; fi
    curl -fsSL -m 600 --retry 2 --retry-delay 5 -o "$TMP/dl.zip" "$REDUMP/datfile/$code/" || { echo "  Download failed: $code" >&2; rc=1; return 1; }
    rm -rf "$TMP/x"; mkdir -p "$TMP/x"
    unzip -q -o "$TMP/dl.zip" -d "$TMP/x" 2>/dev/null
    inner="$(find "$TMP/x" -type f -iname '*.dat' | head -n1)"
    [ -n "$inner" ] && head -c 4096 "$inner" | grep -qi 'redump' || { echo "  $code: the download isn't a zip holding a Redump DAT: discarded." >&2; rc=1; return 1; }
    file="$DATS/redump/$name.dat"
    mkdir -p "$DATS/redump" && mv -f "$inner" "$file" || { rc=1; return 1; }
    state_set redump "$code" "$file" "${fname%.zip}" redump.org
    echo "  $([ -n "$have" ] && echo updated || echo got): Redump $name ($(printf '%s' "$fname" | grep -o '([0-9-]* [0-9-]*)' | tail -n1 | tr -d '()'); SHA-256 $(sha256sum "$file" | cut -c1-16)...)"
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
    esac
    hit="$(awk -F'\t' -v s="${w,,}" '!/^#/ && $1 == s { print $2 "\t" $3 }' "$MAP")"
    [ -n "$hit" ] && { printf '%s\n' "$hit"; return 0; }
    if [[ "$w" =~ ^[a-z0-9-]+$ ]] && rd_catalog 2>/dev/null | cut -f1 | grep -qx -- "$w"; then printf 'redump\t%s\n' "$w"; return 0; fi
    hit="$(ni_catalog 2>/dev/null | awk -F'\t' -v n="${w%.dat}" 'tolower($1) == tolower(n) { print $1; exit }')"
    [ -n "$hit" ] && { printf 'no-intro\t%s\n' "$hit"; return 0; }
    return 1
}

get_one() {   # get_one <source> <id>
    case "$1" in no-intro) ni_get "$2" ;; redump) rd_get "$2" ;; esac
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
    if grep -qi 'redump' <<< "$head"; then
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
                *) echo "usage: dats.sh list --tsv no-intro|redump" >&2; exit 1 ;;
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
            echo "Redump (redump.org):"
            rd_catalog | while IFS=$'\t' read -r c n; do
                f="$(state_get redump "$c" 3)"
                printf '  %-12s %s%s\n' "$c" "$n" "$([ -n "$f" ] && [ -f "$f" ] && echo "  [have]")"
            done || rc=1
        fi ;;
    get)
        targets=(); MODE=""; DIR=""; SRC=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --force) FORCE=1 ;;
                --mine) MODE=mine; [ -n "${2:-}" ] && [ "${2#-}" = "$2" ] && { DIR="$2"; shift; } ;;
                --all) MODE=all; case "${2:-}" in no-intro|redump) SRC="$2"; shift ;; esac ;;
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
                if [ -z "$SRC" ] || [ "$SRC" = redump ]; then rd_catalog | awk -F'\t' '{ print "redump\t" $1 }' >> "$TMP/want" || rc=1; fi ;;
            *)
                [ "${#targets[@]}" -gt 0 ] || { echo "Name what to get (a system, a DAT name, a Redump code), or --mine / --all." >&2; exit 1; }
                for w in "${targets[@]}"; do
                    resolve "$w" >> "$TMP/want" || { echo "  Don't know \"$w\": not an ES-DE system in systems.tsv, a No-Intro DAT name or a Redump code (dats.sh list)." >&2; rc=1; }
                done ;;
        esac
        sort -u "$TMP/want" | while IFS=$'\t' read -r s i; do get_one "$s" "$i"; done
        [ "${PIPESTATUS[1]:-0}" -eq 0 ] || rc=1 ;;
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
            [ -f "$f" ] || { echo "  $s  $(basename "$f" .dat)  (file missing)"; continue; }
            dv="$(dat_version "$f")"
            printf '  %-8s  %s  (%s; fetched %s from %s)\n' "$s" "$(basename "$f" .dat)" "${dv:-$v}" "$d" "$o"
        done ;;
    import)
        [ $# -gt 0 ] || { echo "usage: dats.sh import <file.dat | file.zip>..." >&2; exit 1; }
        for f in "$@"; do
            [ -f "$f" ] || { echo "Not found: $f" >&2; rc=1; continue; }
            case "${f,,}" in
                *.zip)
                    rm -rf "$TMP/imp"; mkdir -p "$TMP/imp"
                    unzip -q -o "$f" -d "$TMP/imp" 2>/dev/null || { echo "Can't unpack $f" >&2; rc=1; continue; }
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
            f="$(state_get "$s" "$i" 3)"; [ -n "$f" ] && [ -f "$f" ] && { printf '%s\n' "$f"; hit=1; }
        done < <(awk -F'\t' -v s="${1,,}" '!/^#/ && $1 == s { print $2 "\t" $3 }' "$MAP")
        [ "$hit" -eq 1 ] || exit 1 ;;
    -h|--help|"") usage; [ -n "$CMD" ] ;;
    *) echo "Unknown command: $CMD" >&2; usage >&2; exit 1 ;;
esac
exit "$rc"
