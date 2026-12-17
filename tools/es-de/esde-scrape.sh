#!/usr/bin/env bash
# esde-scrape.sh - scrapes game metadata and media from ScreenScraper for ES-DE.
#
# Usage: esde-scrape.sh [options] <system>...
#        esde-scrape.sh account
#
# For each game in a system's ES-DE folder it finds the game on
# ScreenScraper (screenscraper.fr) and writes what it knows into ES-DE:
# the gamelist (description, rating, release date, developer, publisher,
# genre, players) and the media ES-DE shows (box art, screenshots, logos,
# ...) in ~/ES-DE/downloaded_media/<system>/<type>/.
#
# Finding a game: a Curator entry (esde-roms.sh) is searched by its real
# name (from the Curator scan), keeping only an exact (or very close) match
# on the right system. A plain file is identified by its CRC32/MD5/SHA-1
# and size first (ScreenScraper's preferred way), then by its file name.
# Games it can't match are listed; --id <entry>=<ScreenScraper game id>
# picks the game yourself.
#
# What's found is kept (~/.local/share/curator/es-de-scrape/): each ROM's
# checksums, read once (a file is known again by its path, size and time,
# or after a move by its name, size and time), and the game ScreenScraper
# matched it to. So running it again (for new games, or more media types)
# reads no file twice and asks ScreenScraper only about games it hasn't
# matched yet; --refresh asks again. Media already there are kept, and every
# download is checked against ScreenScraper's MD5. Fields already set in the
# gamelist (by you or an earlier scrape) are kept unless --overwrite; game
# names are kept unless --names.
#
# ScreenScraper's limits (requests per minute and per day, for your
# account level) are read from each answer and kept to: it slows down
# before the per-minute limit and stops at the daily one.
#
#   account  checks the login and shows your limits and today's use.
#
# The login is read from ${XDG_CONFIG_HOME:-~/.config}/curator/screenscraper.conf
# (only readable by you; the TUI's Scrape screen writes it):
#   DEVID, DEVPASSWORD  Curator's developer credentials (from ScreenScraper)
#   SSID, SSPASSWORD    your ScreenScraper account (optional, but without it
#                       the limits are those of anonymous users)
# They're sent to curl through stdin, never on a command line, and never
# written to logs or the cache.
#
# Options:
#   -n            dry run: list the games and what would be asked, without
#                 contacting ScreenScraper or changing anything
#   -r <dir>      ROM folder (default: ES-DE's ROMDirectory setting)
#   -H <dir>      ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   --media <l>   media types to download, comma-separated (default:
#                 covers,backcovers,3dboxes,physicalmedia,marquees,
#                 screenshots,titlescreens,fanart,miximages; also: videos,
#                 manuals; "none" for metadata only)
#   --region <r>  preferred region for names, dates and media (default us)
#   --lang <l>    preferred language for descriptions and genres (default en)
#   --overwrite   replace gamelist fields and media already there
#   --names       also replace game names
#   --refresh     ask ScreenScraper again, even about games already found
#   --only <e>    only this entry (its file name in the system folder);
#                 can be repeated
#   --id <e>=<n>  use ScreenScraper game <n> for entry <e>
#   -f            write the gamelist even though ES-DE seems to be running
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

SS_API="${SS_API:-https://api.screenscraper.fr/api2}"
SS_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/curator/screenscraper.conf"
SS_SOFTNAME="Curator"
SCRAPE_CACHE="${XDG_DATA_HOME:-$HOME/.local/share}/curator/es-de-scrape"
# (kept in the cache folder by earlier versions, where clearing caches lost it)
OLD_SCRAPE_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/curator/es-de-scrape"
SCRAPED_INDEX="${XDG_CONFIG_HOME:-$HOME/.config}/curator/es-de-scraped.tsv"
SYSMAP="$ESDE_TOOL_DIR/screenscraper-systems.tsv"
DEFAULT_MEDIA="covers,backcovers,3dboxes,physicalmedia,marquees,screenshots,titlescreens,fanart,miximages"

DRY=0; FORCE=0; ROM_DIR=""; HOME_DIR="$(esde_home)"; MEDIA="$DEFAULT_MEDIA"
REGION=us; LANG_PREF=en; OVERWRITE=0; NAMES=0; REFRESH=0
ONLY=(); ARGS=(); declare -A FORCE_ID=()

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -f|--force) FORCE=1; shift ;;
        -r) ROM_DIR="$2"; shift 2 ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        --media) MEDIA="$2"; shift 2 ;;
        --region) REGION="$2"; shift 2 ;;
        --lang) LANG_PREF="$2"; shift 2 ;;
        --overwrite) OVERWRITE=1; shift ;;
        --names) NAMES=1; shift ;;
        --refresh) REFRESH=1; shift ;;
        --only) ONLY+=("$2"); shift 2 ;;
        --id) [[ "$2" == *=* ]] && [[ "${2##*=}" =~ ^[0-9]+$ ]] || { echo "--id wants <entry>=<number>" >&2; exit 1; }
              FORCE_ID["${2%=*}"]="${2##*=}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ "${#ARGS[@]}" -gt 0 ] || { usage >&2; exit 1; }
[[ "$REGION" =~ ^[a-z]{2,3}$ ]] || { echo "Not a region: $REGION" >&2; exit 1; }
[[ "$LANG_PREF" =~ ^[a-z]{2}$ ]] || { echo "Not a language: $LANG_PREF" >&2; exit 1; }
HOME_DIR="$(esde_expand "$HOME_DIR")"
[ -n "$ROM_DIR" ] || ROM_DIR="$(esde_rom_dir "$HOME_DIR/settings/es_settings.xml")"
ROM_DIR="$(esde_expand "$ROM_DIR")"; ROM_DIR="${ROM_DIR%/}"
command -v jq >/dev/null || { echo "jq is needed." >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is needed." >&2; exit 1; }
TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
rc=0

# ---------------------------------------------------------------- login

# ss_conf <KEY> - a value from the login file (read as text, never run).
ss_conf() {
    [ -r "$SS_CONF" ] || return 0
    awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { printf "%s", v }' "$SS_CONF" | tr -d '\r'
}
uri() { jq -rn --arg v "$1" '$v|@uri'; }

load_login() {
    DEVID="$(ss_conf DEVID)"; DEVPASSWORD="$(ss_conf DEVPASSWORD)"
    SSID="$(ss_conf SSID)"; SSPASSWORD="$(ss_conf SSPASSWORD)"
    if [ -z "$DEVID" ] || [ -z "$DEVPASSWORD" ]; then
        echo "No ScreenScraper developer credentials in $(esde_tilde "$SS_CONF") (DEVID, DEVPASSWORD): set them in the Scrape screen." >&2
        return 1
    fi
    if [ "$(stat -c %a "$SS_CONF")" != 600 ]; then chmod 600 "$SS_CONF" 2>/dev/null || true; fi
    CREDS="devid=$(uri "$DEVID")&devpassword=$(uri "$DEVPASSWORD")&softname=$SS_SOFTNAME"
    [ -z "$SSID" ] || CREDS+="&ssid=$(uri "$SSID")&sspassword=$(uri "$SSPASSWORD")"
}

# strip_creds - removes the login from URLs in text on stdin.
# (softname too: it goes back with the login when a URL is used)
strip_creds() { sed -E ':a; s/([?&])(devid|devpassword|ssid|sspassword|softname)=[^&"]*&?/\1/; ta; s/[?&]"/"/g'; }

# fetch_url <url> <out file> [<curl option>...] - the URL goes to curl
# through stdin (it holds the login); prints the HTTP status.
fetch_url() {
    local url="$1" out="$2"; shift 2
    printf 'url = "%s"\n' "${url//\"/%22}" | curl -s -m 120 -K - -o "$out" -w '%{http_code}' "$@"
}

# ---------------------------------------------------------------- limits

Q_MINUTE=0; Q_DAY=0; Q_TODAY=0; Q_KO=0; Q_KOMAX=0; Q_SPEED=0; CALLS=()
read_quota() {   # read_quota <json file>
    local v
    v="$(jq -r '.response.ssuser // empty | [.maxrequestspermin // .maxrequestsperdmin // 0, .maxrequestsperday // 0,
                .requeststoday // 0, .requestskotoday // 0, .maxrequestskoperday // 0, .maxdownloadspeed // 0] | map(tostring) | join(" ")' "$1" 2>/dev/null)"
    [ -n "$v" ] && read -r Q_MINUTE Q_DAY Q_TODAY Q_KO Q_KOMAX Q_SPEED <<< "$v"
    for v in Q_MINUTE Q_DAY Q_TODAY Q_KO Q_KOMAX Q_SPEED; do [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" 0; done
}
# throttle - waits so the last minute's requests stay under the limit.
throttle() {
    local now limit="${Q_MINUTE:-0}" keep=() t
    [ "$limit" -gt 0 ] || limit=20
    now="$(date +%s)"
    for t in "${CALLS[@]+"${CALLS[@]}"}"; do [ $((now - t)) -lt 60 ] && keep+=("$t"); done
    CALLS=("${keep[@]+"${keep[@]}"}")
    if [ "${#CALLS[@]}" -ge "$limit" ]; then
        t=$((60 - (now - CALLS[0]) + 1))
        echo "    (waiting ${t}s: ScreenScraper allows $limit requests a minute)"
        sleep "$t"
    fi
    CALLS+=("$(date +%s)")
}
STOP=""
# api <endpoint> <query> - one request; the answer in $TMPD/resp, the
# status in API_CODE. Sets STOP when going on is pointless.
api() {
    local tries=0
    if [ "$Q_DAY" -gt 0 ] && [ "$Q_TODAY" -ge "$Q_DAY" ]; then STOP="your daily limit of $Q_DAY requests is used up (it resets at midnight, French time)"; return 1; fi
    if [ "$Q_KOMAX" -gt 0 ] && [ "$Q_KO" -ge "$Q_KOMAX" ]; then STOP="today's limit of $Q_KOMAX unmatched lookups is reached"; return 1; fi
    while :; do
        throttle
        API_CODE="$(fetch_url "$SS_API/$1.php?$CREDS&output=json&$2" "$TMPD/resp")"
        case "$API_CODE" in
            200) read_quota "$TMPD/resp"
                 jq -e . "$TMPD/resp" > /dev/null 2>&1 || { echo "    ScreenScraper's answer wasn't readable." >&2; return 1; }
                 return 0 ;;
            404) Q_KO=$((Q_KO + 1)); return 1 ;;
            401|429)
                tries=$((tries + 1))
                [ "$tries" -le 3 ] || { STOP="ScreenScraper is too busy right now (HTTP $API_CODE): try again later"; return 1; }
                echo "    (ScreenScraper is busy, HTTP $API_CODE: waiting $((tries * 30))s)"
                sleep $((tries * 30)) ;;
            403) if grep -qi utilisateur "$TMPD/resp"; then STOP="ScreenScraper refused your user name or password: check your account in the Scrape screen"
                 else STOP="ScreenScraper refused the developer credentials: check them in the Scrape screen"; fi
                 return 1 ;;
            426) STOP="ScreenScraper has blocked this version of Curator's scraper: update Curator"; return 1 ;;
            430) STOP="your daily scrape quota is used up"; return 1 ;;
            431) STOP="today's limit of unrecognised files is reached"; return 1 ;;
            423) STOP="ScreenScraper's API is closed right now"; return 1 ;;
            000) STOP="couldn't reach ScreenScraper (no connection?)"; return 1 ;;
            *)   echo "    ScreenScraper answered HTTP $API_CODE: $(head -c 120 "$TMPD/resp" | tr -d '\r\n' | strip_creds)" >&2; return 1 ;;
        esac
    done
}

# ---------------------------------------------------------------- account

cmd_account() {
    load_login || return 1
    if [ -z "$SSID" ]; then
        api ssinfraInfos "" || { echo "Check failed: ${STOP:-HTTP $API_CODE}" >&2; return 1; }
        echo "Developer credentials: OK."
        echo "No ScreenScraper account set: scraping runs with the (low) limits of anonymous users."
        return 0
    fi
    api ssuserInfos "" || { echo "Login failed: ${STOP:-HTTP $API_CODE}" >&2; return 1; }
    jq -r '.response.ssuser | "Logged in as \(.id) (level \(.niveau // "?"), contribution \(.contribution // "0")).",
        "Requests today: \(.requeststoday // 0) of \(.maxrequestsperday // "?") (\(.maxrequestspermin // .maxrequestsperdmin // "?") a minute)",
        "Unmatched today: \(.requestskotoday // 0) of \(.maxrequestskoperday // "?")",
        "Threads: \(.maxthreads // "?"); download speed: \(.maxdownloadspeed // "?") KB/s"' "$TMPD/resp"
}

# ---------------------------------------------------------------- matching

norm() {   # norm <name> - lowercase letters and digits only, roman II..X as digits
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/&/ and /g; s/\b(ii)\b/2/g; s/\b(iii)\b/3/g; s/\b(iv)\b/4/g; s/[^a-z0-9]+//g'
}
clean_name() {   # clean_name <file or entry name> - without extension, [tags] and (tags)
    local n="${1%.*}"
    n="$(sed -E 's/\[[^]]*\]//g; s/\([^)]*\)//g; s/_/ /g; s/ +/ /g; s/^ //; s/ $//' <<< "$n")"
    printf '%s' "$n"
}
# words_similar <a> <b> - word overlap (Jaccard) of at least 0.75
words_similar() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        a = tolower(a); b = tolower(b); gsub(/[^a-z0-9 ]/, " ", a); gsub(/[^a-z0-9 ]/, " ", b)
        na = split(a, wa, / +/); nb = split(b, wb, / +/)
        for (i = 1; i <= na; i++) if (wa[i] != "") A[wa[i]] = 1
        for (i = 1; i <= nb; i++) if (wb[i] != "") B[wb[i]] = 1
        for (w in A) { u++; if (w in B) s++ } for (w in B) if (!(w in A)) u++
        exit !(u > 0 && s / u >= 0.75) }'
}

# pick_result <name> <ssid> - from a jeuRecherche answer, the game whose
# name matches; prints its JSON.
pick_result() {
    local want; want="$(norm "$1")"
    local i n id names nm best=""
    n="$(jq -r '.response.jeux | length' "$TMPD/resp" 2>/dev/null)"; [[ "$n" =~ ^[0-9]+$ ]] || return 1
    for ((i = 0; i < n; i++)); do
        id="$(jq -r --argjson i "$i" '.response.jeux[$i].systeme.id // ""' "$TMPD/resp")"
        [ "$id" = "$2" ] || continue
        names="$(jq -r --argjson i "$i" '.response.jeux[$i].noms[]?.text' "$TMPD/resp")"
        while IFS= read -r nm; do
            [ -n "$nm" ] || continue
            if [ "$(norm "$nm")" = "$want" ]; then jq -c --argjson i "$i" '.response.jeux[$i]' "$TMPD/resp"; return 0; fi
            [ -z "$best" ] && words_similar "$nm" "$1" && best="$i"
        done <<< "$names"
    done
    [ -n "$best" ] && { jq -c --argjson i "$best" '.response.jeux[$i]' "$TMPD/resp"; return 0; }
    return 1
}

# file_hashes <file> - sets H_CRC H_MD5 H_SHA1 H_SIZE (cached by path,
# size and time).
file_hashes() {
    local f="$1" key line
    f="$(readlink -f "$f")"
    key="$f"$'\t'"$(stat -c '%s'$'\t''%Y' "$f")"
    mkdir -p "$SCRAPE_CACHE"
    line="$(awk -F'\t' -v k="$key" '($1 "\t" $2 "\t" $3) == k { l = $0 } END { print l }' "$SCRAPE_CACHE/hashes.tsv" 2>/dev/null)"
    if [ -z "$line" ]; then
        # moved or renamed folder: the same file name, size and time
        local tail="/${f##*/}"$'\t'"$(stat -c '%s'$'\t''%Y' "$f")"
        line="$(awk -F'\t' -v t="$tail" '{ n = split($1, p, "/"); if (("/" p[n] "\t" $2 "\t" $3) == t) l = $0 } END { print l }' "$SCRAPE_CACHE/hashes.tsv" 2>/dev/null)"
        if [ -n "$line" ]; then
            line="$key"$'\t'"$(cut -f4- <<< "$line")"
            printf '%s\n' "$line" >> "$SCRAPE_CACHE/hashes.tsv"
        fi
    fi
    if [ -z "$line" ]; then
        echo "    (reading the file to identify it: $(numfmt --to=iec --suffix=B "$(stat -c %s "$f")"))"
        local crc
        crc="$(tee >(md5sum | cut -d' ' -f1 > "$TMPD/md5") >(sha1sum | cut -d' ' -f1 > "$TMPD/sha1") < "$f" | cksum -a crc32b | cut -d' ' -f1)"
        wait
        sleep 0.2
        line="$key"$'\t'"$(printf '%08x' "$crc")"$'\t'"$(cat "$TMPD/md5")"$'\t'"$(cat "$TMPD/sha1")"
        printf '%s\n' "$line" >> "$SCRAPE_CACHE/hashes.tsv"
    fi
    IFS=$'\t' read -r _ H_SIZE _ H_CRC H_MD5 H_SHA1 <<< "$line"
}

# find_game <system id> <entry> <name> <file or ""> - the game's JSON in
# $TMPD/game; fails when there's no match.
find_game() {
    local sid="$1" entry="$2" name="$3" file="$4" q
    if [ -n "${FORCE_ID[$entry]:-}" ]; then
        api jeuInfos "systemeid=$sid&gameid=${FORCE_ID[$entry]}" || return 1
        jq -c '.response.jeu' "$TMPD/resp" > "$TMPD/game"; return 0
    fi
    if [ -n "$file" ] && [ -f "$file" ]; then
        file_hashes "$file"
        q="systemeid=$sid&romtype=rom&romnom=$(uri "$(basename "$file")")&romtaille=$H_SIZE&crc=$H_CRC&md5=$H_MD5&sha1=$H_SHA1"
        if api jeuInfos "$q"; then jq -c '.response.jeu' "$TMPD/resp" > "$TMPD/game"; return 0; fi
        [ -z "$STOP" ] || return 1
    fi
    [ -n "$name" ] || return 1
    api jeuRecherche "systemeid=$sid&recherche=$(uri "$name")" || return 1
    pick_result "$name" "$sid" > "$TMPD/game"
}

# ---------------------------------------------------------------- writing

# media_types <ES-DE folder> - ScreenScraper media types for it, best first
media_types() {
    case "$1" in
        covers) echo box-2D ;;          backcovers) echo box-2D-back ;;
        3dboxes) echo box-3D ;;         physicalmedia) echo support-2D ;;
        marquees) echo wheel-hd wheel ;; screenshots) echo ss ;;
        titlescreens) echo sstitle ;;   fanart) echo fanart ;;
        miximages) echo mixrbv2 mixrbv1 ;; videos) echo video-normalized video ;;
        manuals) echo manuel ;;
        *) return 1 ;;
    esac
}

# pick_media <game json file> <types...> - "url<TAB>format<TAB>md5" of the
# best one for the preferred region.
pick_media() {
    local g="$1"; shift
    jq -r --arg r "$REGION" '
        [$ARGS.positional[] as $t | .medias[]? | select(.type == $t)] as $m
        | ($ARGS.positional | to_entries | map({(.value): .key}) | add) as $tp
        | [$r, "wor", "us", "eu", "ss", "jp"] as $order
        | $m | sort_by([$tp[.type], ((.region // "wor") as $x | ($order | index($x)) // 99)])
        | first // empty | [.url, .format, (.md5 // "")] | join("\t")' --args "$@" < "$g"
}

record_media() {   # remembers a file we downloaded, for uninstalling
    [ -f "$SCRAPED_INDEX" ] || { mkdir -p "$(dirname "$SCRAPED_INDEX")"; : > "$SCRAPED_INDEX"; manifest_add scraped "$SCRAPED_INDEX"; }
    printf '%s\t%s\n' "$1" "$2" >> "$SCRAPED_INDEX"
}

# get_media <game json file> <stem> - downloads the wanted media.
get_media() {
    local g="$1" stem="$2" folder url fmt md5 dest have code got=0 rate=()
    [ "$Q_SPEED" -gt 0 ] && rate=(--limit-rate "${Q_SPEED}K")
    for folder in ${MEDIA//,/ }; do
        [ "$folder" = none ] && continue
        IFS=$'\t' read -r url fmt md5 < <(pick_media "$g" $(media_types "$folder")) || continue
        [ -n "$url" ] || continue
        [[ "$fmt" =~ ^[a-z0-9]{2,4}$ ]] || fmt=png
        dest="$HOME_DIR/downloaded_media/$SYS/$folder/$stem.$fmt"
        have="$(compgen -G "$HOME_DIR/downloaded_media/$SYS/$folder/$(printf '%s' "$stem" | sed 's/[][*?\\]/\\&/g').*" | head -n1)"
        if [ -n "$have" ] && [ "$OVERWRITE" -eq 0 ]; then continue; fi
        if [ -n "$have" ] && [ -n "$md5" ] && [ "$(md5sum < "$have" | cut -d' ' -f1)" = "$md5" ]; then continue; fi
        mkdir -p "$(dirname "$dest")"
        case "$url" in *\?*) url+="&$CREDS" ;; *) url+="?$CREDS" ;; esac
        code="$(fetch_url "$url" "$dest.part" "${rate[@]+"${rate[@]}"}")"
        if [ "$code" != 200 ] || [ ! -s "$dest.part" ]; then
            rm -f "$dest.part"; echo "    $folder: download failed (HTTP $code)"; continue
        fi
        if [ -n "$md5" ] && [ "$(md5sum < "$dest.part" | cut -d' ' -f1)" != "$md5" ]; then
            rm -f "$dest.part"; echo "    $folder: download damaged (MD5 mismatch), skipped"; continue
        fi
        [ -n "$have" ] && [ "$have" != "$dest" ] && rm -f "$have"
        mv -f "$dest.part" "$dest"
        record_media "$dest" "$(md5sum < "$dest" | cut -d' ' -f1)"
        got=$((got + 1))
    done
    [ "$got" -eq 0 ] || echo "    media: $got file(s)"
}

# game_ops <game json file> <path> - gamelist operations for the game
game_ops() {
    local g="$1" p="$2" op=INITE nop=INITE
    [ "$OVERWRITE" -eq 1 ] && op=SETE
    [ "$NAMES" -eq 1 ] && nop=SETE
    jq -r --arg p "$p" --arg r "$REGION" --arg l "$LANG_PREF" --arg op "$op" --arg nop "$nop" '
        def esc: gsub("\\\\"; "\\\\") | gsub("\r"; "") | gsub("\n"; "\\n") | gsub("\t"; "\\t");
        def byregion: (map(select(.region == $r)) + map(select(.region == "wor")) + map(select(.region == "us"))
                       + map(select(.region == "eu")) + map(select(.region == "ss")) + .) | first | .text // empty;
        def bylang: (map(select(.langue == $l)) + map(select(.langue == "en")) + .) | first | .text // empty;
        def out($o; $tag; $v): if ($v // "") != "" then [$o, "game", $p, $tag, ($v | tostring | esc)] | join("\t") else empty end;
        out($nop; "name"; (.noms // [] | byregion)),
        out($op; "desc"; (.synopsis // [] | bylang)),
        out($op; "rating"; (.note.text // "" | tonumber? // empty | . / 20 | . * 100 | round / 100 | tostring)),
        out($op; "releasedate"; (.dates // [] | byregion | capture("^(?<y>[0-9]{4})(-(?<m>[0-9]{2}))?(-(?<d>[0-9]{2}))?")
                                 | "\(.y)\(.m // "01")\(.d // "01")T000000")),
        out($op; "developer"; .developpeur.text),
        out($op; "publisher"; .editeur.text),
        out($op; "genre"; (.genres // [] | sort_by(.principale != "1") | first | .noms // [] | bylang)),
        out($op; "players"; .joueurs.text)' "$g"
}

# ---------------------------------------------------------------- a system

# entries - "<entry><TAB><name><TAB><key><TAB><file to identify>" for each
# game in the system folder.
entries() {
    local d="$SYS_DIR" e tid name f ext
    if [ -f "$d/.curator-entries" ]; then
        while IFS=$'\t' read -r e tid name; do
            [ -n "$e" ] && [ -e "$d/$e" ] || continue
            f=""; [ -L "$d/$e" ] && f="$(readlink -f "$d/$e")"
            printf '%s\t%s\t%s\t%s\n' "$e" "$name" "$tid" "$f"
        done < <(grep -v '^#' "$d/.curator-entries")
        return
    fi
    local -a expr=()
    for ext in $EXTS; do [ "${#expr[@]}" -eq 0 ] || expr+=(-o); expr+=(-iname "*$ext"); done
    [ "${#expr[@]}" -gt 0 ] || return 0
    while IFS= read -r f; do
        e="${f#"$d"/}"
        printf '%s\t%s\t%s\t%s\n' "$e" "$(clean_name "$(basename "$e")")" "f$(printf '%s' "$e" | md5sum | cut -c1-16)" "$f"
    done < <(find -L "$d" -mindepth 1 -type f \( "${expr[@]}" \) -not -path '*/.*' 2>/dev/null | sort)
}

scrape_system() {
    local platform sid info e name key file stem cache ops n=0 found=0 missed=0 cached=0
    local -a missing=()
    SYS_DIR="$ROM_DIR/$SYS"
    [ -d "$SYS_DIR" ] || { echo "$SYS: no folder $(esde_tilde "$SYS_DIR")" >&2; rc=1; return; }
    info="$(awk -v sys="$SYS" '
        /<system>/ { ins = 1; name = ""; ext = ""; pf = "" }
        ins && match($0, /<name>[^<]*<\/name>/) { name = substr($0, RSTART + 6, RLENGTH - 13) }
        ins && match($0, /<extension>[^<]*<\/extension>/) { ext = substr($0, RSTART + 11, RLENGTH - 23) }
        ins && match($0, /<platform>[^<]*<\/platform>/) { pf = substr($0, RSTART + 10, RLENGTH - 21) }
        /<\/system>/ { if (name == sys) { print pf "\t" ext; exit } ins = 0 }' "$RES/es_systems.xml")"
    platform="${info%%$'\t'*}"; platform="${platform%%,*}"; platform="${platform// /}"
    EXTS="${info#*$'\t'}"
    sid="$(awk -F'\t' -v p="$platform" '$1 == p { print $2; exit }' "$SYSMAP")"
    [ -n "$sid" ] || { echo "$SYS: ScreenScraper has no system for ES-DE's platform \"${platform:-?}\"" >&2; rc=1; return; }
    echo "==> $SYS (ScreenScraper system $sid)"
    mkdir -p "$SCRAPE_CACHE/$SYS"
    ops="$TMPD/ops"; : > "$ops"
    while IFS=$'\t' read -r e name key file; do
        [ -n "$e" ] || continue
        if [ "${#ONLY[@]}" -gt 0 ]; then
            local o hit=0; for o in "${ONLY[@]}"; do [ "$o" = "$e" ] && hit=1; done
            [ "$hit" -eq 1 ] || continue
        fi
        n=$((n + 1))
        stem="$(basename "${e%.*}")"
        cache="$SCRAPE_CACHE/$SYS/$key.json"
        [ -n "${FORCE_ID[$e]:-}" ] && rm -f "$cache"
        if [ -s "$cache" ] && [ "$REFRESH" -eq 0 ]; then
            cached=$((cached + 1))
            [ "$DRY" -eq 1 ] && { echo "  $e: found before ($(jq -r '.noms[0].text // "?"' "$cache"))"; continue; }
        elif [ "$DRY" -eq 1 ]; then
            echo "  $e: would look up \"$name\"$([ -n "$file" ] && echo " (and identify $(basename "$file"))")"; continue
        else
            [ -z "$STOP" ] || { missing+=("$e"); continue; }
            echo "  $e"
            if find_game "$sid" "$e" "$name" "$file" && [ -s "$TMPD/game" ]; then
                mkdir -p "$SCRAPE_CACHE/$SYS" && strip_creds < "$TMPD/game" > "$cache" && [ -s "$cache" ] \
                    || { echo "    couldn't save what ScreenScraper said to $(esde_tilde "$cache")" >&2; rc=1; continue; }
                echo "    found: $(jq -r '.noms[0].text // "?"' "$cache") (ScreenScraper game $(jq -r '.id' "$cache"))"
                found=$((found + 1))
            else
                rm -f "$cache"; missed=$((missed + 1)); missing+=("$e")
                [ -n "$STOP" ] && echo "    stopped: $STOP" || echo "    no match on ScreenScraper"
                continue
            fi
        fi
        game_ops "$cache" "./$e" >> "$ops"
        get_media "$cache" "$stem"
    done < <(entries)
    if [ "$DRY" -eq 1 ]; then echo "$n game(s): $cached found before, $((n - cached)) to look up (dry run: nothing asked, nothing changed)"; return; fi
    echo "$n game(s): $found found now, $cached found before, ${#missing[@]} not matched"
    for e in "${missing[@]+"${missing[@]}"}"; do echo "  not matched: $e"; done
    [ "${#missing[@]}" -eq 0 ] || { echo "  (pick a game yourself: --id \"<entry>=<ScreenScraper game id>\")"; rc=1; }
    if [ -s "$ops" ]; then
        local gl=("$ESDE_TOOL_DIR/esde-gamelist.sh" -r "$ROM_DIR" -H "$HOME_DIR")
        [ "$FORCE" -eq 1 ] && gl+=(-f)
        "${gl[@]}" apply "$SYS" "$ops" || rc=1
    fi
}

# ---------------------------------------------------------------- main

if [ "${ARGS[0]}" = account ]; then cmd_account; exit; fi
[ "$DRY" -eq 1 ] || load_login || exit 1
[ "$DRY" -eq 1 ] || [ "$FORCE" -eq 1 ] || ! esde_running || { echo "ES-DE is running: quit it first (it rewrites gamelists when it exits), or pass -f." >&2; exit 1; }
# what earlier versions kept in the cache folder moves to the data folder
if [ -d "$OLD_SCRAPE_CACHE" ] && [ "$OLD_SCRAPE_CACHE" != "$SCRAPE_CACHE" ]; then
    if [ "$DRY" -eq 1 ]; then
        [ -d "$SCRAPE_CACHE" ] || SCRAPE_CACHE="$OLD_SCRAPE_CACHE"
    elif [ ! -e "$SCRAPE_CACHE" ]; then
        mkdir -p "$(dirname "$SCRAPE_CACHE")" && mv "$OLD_SCRAPE_CACHE" "$SCRAPE_CACHE"
    else
        [ -f "$OLD_SCRAPE_CACHE/hashes.tsv" ] && cat "$OLD_SCRAPE_CACHE/hashes.tsv" >> "$SCRAPE_CACHE/hashes.tsv"
        cp -rn "$OLD_SCRAPE_CACHE/." "$SCRAPE_CACHE/" && rm -rf "$OLD_SCRAPE_CACHE"
    fi
fi
for m in ${MEDIA//,/ }; do [ "$m" = none ] || media_types "$m" > /dev/null || { echo "Unknown media type: $m" >&2; exit 1; }; done
esde_resources > /dev/null || exit 1
for SYS in "${ARGS[@]}"; do
    [[ "$SYS" =~ ^[a-z0-9_-]+$ ]] || { echo "Not a system name: $SYS" >&2; rc=1; continue; }
    scrape_system
    [ -z "$STOP" ] || { echo "Stopped: $STOP."; break; }
done
[ "$DRY" -eq 1 ] || [ "$Q_DAY" -eq 0 ] || echo "ScreenScraper requests today: $Q_TODAY of $Q_DAY."
exit "$rc"
