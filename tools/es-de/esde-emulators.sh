#!/usr/bin/env bash
# esde-emulators.sh - finds, downloads and sets up the emulators ES-DE uses.
#
# Usage: esde-emulators.sh [options] status [--tsv] <system>[=<games folder>]...
#        esde-emulators.sh [options] setup [--emulator <NAME>] <system>[=<games folder>]...
#        esde-emulators.sh [options] update
#
# Each ES-DE system has a default emulator: the first command for it in
# ES-DE's es_systems.xml (read from the installed ES-DE, so it matches the
# version you run; e.g. Eden for the Nintendo Switch). The others are
# alternatives (e.g. Ryujinx).
#
#   status  for each system: how many games its folder holds, ES-DE's
#           default emulator and its alternatives, and whether each is
#           installed (found the way ES-DE finds it: es_find_rules.xml),
#           installed by Curator, or missing and downloadable.
#   setup   for each system with games (a system given without a folder
#           counts as wanted): its default emulator, or --emulator <NAME>
#           (one of its alternatives, e.g. RYUJINX). An emulator you have
#           already is used as it is. A missing one is downloaded: the
#           latest release's AppImage from the emulator's own site
#           (emulators.tsv), checked (SHA-256 / SHA-1 / size, as
#           published) and saved in the app folder, where ES-DE finds it.
#           Then it gets the files it needs from the system's Curator tool
#           (tui.sh --system-files: e.g. the Switch keys), copied where the
#           emulator reads them unless you have your own there already.
#   update  replaces the emulators Curator downloaded with their latest
#           release, if newer. Emulators you installed are left alone.
#
# Everything it adds is recorded so esde-uninstall.sh can remove it again.
#
# Options:
#   -n            dry run: say what would happen, change nothing
#   -d <dir>      app folder (default ~/Applications)
#   -H <dir>      ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   --esde <file> the ES-DE AppImage to read es_systems.xml from (default:
#                 ES-DE*.AppImage in the app folder; else ES-DE's sources
#                 for its latest release are downloaded)
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

REGISTRY="${ESDE_EMULATORS_FILE:-$ESDE_TOOL_DIR/emulators.tsv}"
RELEASE_URL="${ESDE_RELEASE_URL:-https://gitlab.com/es-de/emulationstation-de/-/raw/master/latest_release.json}"
SOURCES_URL="https://gitlab.com/es-de/emulationstation-de/-/raw"
RES_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/curator/es-de-resources"
APP_DIR="$HOME/Applications"; HOME_DIR="$(esde_home)"; ESDE_APP=""
DRY=0; TSV=0; WANT=""; CMD=""
ARGS=()

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -d) APP_DIR="$2"; shift 2 ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        --esde) ESDE_APP="$2"; shift 2 ;;
        --tsv) TSV=1; shift ;;
        --emulator) WANT="${2^^}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        status|setup|update) [ -z "$CMD" ] && CMD="$1" || ARGS+=("$1"); shift ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ -n "$CMD" ] || { usage >&2; exit 1; }
APP_DIR="$(esde_expand "$APP_DIR")"; HOME_DIR="$(esde_expand "$HOME_DIR")"
ARCH="$(uname -m)"
rc=0
TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT

say() { if [ "$DRY" -eq 1 ]; then echo "  would: $*"; else echo "  $*"; fi; }

# ---------------------------------------------------------------- ES-DE's own files

# resources - sets RES to a folder holding ES-DE's es_systems.xml and
# es_find_rules.xml for Linux, from the installed ES-DE if there is one.
resources() {
    local app key dir f version rel=usr/share/es-de/resources/systems/linux
    if [ -n "${ESDE_RESOURCES_DIR:-}" ]; then RES="$ESDE_RESOURCES_DIR"; RES_FROM="$RES"; return 0; fi
    app="$ESDE_APP"
    if [ -z "$app" ]; then
        for f in "$APP_DIR"/ES-DE*.AppImage; do [ -f "$f" ] && { app="$f"; break; }; done
    fi
    if [ -n "$app" ] && [ -f "$app" ]; then
        app="$(readlink -f "$app")"
        key="$(stat -c '%s-%Y' "$app")"
        dir="$RES_ROOT/$key"; [ "$DRY" -eq 1 ] && dir="$TMPD/res"
        if [ ! -s "$dir/es_systems.xml" ] || [ ! -s "$dir/es_find_rules.xml" ]; then
            mkdir -p "$TMPD/x" "$dir"
            ( cd "$TMPD/x" && for f in es_systems.xml es_find_rules.xml; do
                  timeout 120 "$app" --appimage-extract "$rel/$f" > /dev/null 2>&1
              done )
            for f in es_systems.xml es_find_rules.xml; do
                find "$TMPD/x" -name "$f" -type f -exec cp {} "$dir/$f" \; -quit
            done
            rm -rf "$TMPD/x"
        fi
        if [ -s "$dir/es_systems.xml" ] && [ -s "$dir/es_find_rules.xml" ]; then
            RES="$dir"; RES_FROM="$(esde_tilde "$app")"
            [ "$DRY" -eq 1 ] || manifest_add resources "$RES_ROOT"
            return 0
        fi
        echo "Couldn't read ES-DE's system list from $(esde_tilde "$app"): using ES-DE's sources instead." >&2
    fi
    if [ -d "/$rel" ] && [ -s "/$rel/es_systems.xml" ]; then RES="/$rel"; RES_FROM="/$rel"; return 0; fi
    command -v curl >/dev/null && command -v jq >/dev/null || { echo "curl and jq are needed to read ES-DE's system list." >&2; return 1; }
    version="$(curl -fsSL "$RELEASE_URL" | jq -r '.stable.version // empty')"
    [[ "$version" =~ ^[0-9][0-9A-Za-z.-]*$ ]] || { echo "Couldn't find ES-DE's latest version ($RELEASE_URL)." >&2; return 1; }
    dir="$RES_ROOT/v$version"; [ "$DRY" -eq 1 ] && dir="$TMPD/res"
    mkdir -p "$dir"
    for f in es_systems.xml es_find_rules.xml; do
        [ -s "$dir/$f" ] && continue
        curl -fsSL -o "$dir/$f.part" "$SOURCES_URL/v$version/resources/systems/linux/$f" && mv "$dir/$f.part" "$dir/$f" \
            || { rm -f "$dir/$f.part"; echo "Couldn't download ES-DE's $f." >&2; return 1; }
    done
    RES="$dir"; RES_FROM="ES-DE $version's sources"
    [ "$DRY" -eq 1 ] || manifest_add resources "$RES_ROOT"
}

# system_info <system> - "EXT<TAB><extensions>" and one
# "CMD<TAB><label><TAB><emulator name or ->" per command, default first.
# A system of your own in custom_systems/es_systems.xml wins, like in ES-DE.
system_info() {
    local file="$RES/es_systems.xml" custom="$HOME_DIR/custom_systems/es_systems.xml"
    [ "$(esde_override_state "$custom" "$1")" = other ] && file="$custom"
    awk -v sys="$1" '
        /<system>/ { ins = 1; name = ""; n = 0; ext = "" }
        ins && match($0, /<name>[^<]*<\/name>/) { name = substr($0, RSTART + 6, RLENGTH - 13) }
        ins && match($0, /<extension>[^<]*<\/extension>/) { ext = substr($0, RSTART + 11, RLENGTH - 23) }
        ins && /<command/ {
            l = ""; if (match($0, /label="[^"]*"/)) l = substr($0, RSTART + 7, RLENGTH - 8)
            e = "-"; if (match($0, /%EMULATOR_[A-Za-z0-9_-]+%/)) e = substr($0, RSTART + 10, RLENGTH - 11)
            if (e == "OS-SHELL") e = "-"
            n++; lab[n] = l; emu[n] = e }
        /<\/system>/ { if (name == sys && !done) { print "EXT\t" ext; for (i = 1; i <= n; i++) print "CMD\t" lab[i] "\t" emu[i]; done = 1 } ins = 0 }
    ' "$file"
}

# find_emulator <NAME> - where ES-DE would find the emulator (its find
# rules: your custom_systems/es_find_rules.xml first, then ES-DE's).
find_emulator() {
    local type entry f
    local -a hits
    while IFS=$'\t' read -r type entry; do
        entry="$(xml_unescape "$entry")"
        case "$entry" in *%*) continue ;; esac
        case "$type" in
            systempath) command -v "$entry" 2>/dev/null && return 0 ;;
            staticpath)
                entry="${entry/#\~/$HOME}"
                shopt -s nullglob; hits=($entry); shopt -u nullglob
                for f in "${hits[@]}"; do [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }; done ;;
        esac
    done < <(for f in "$HOME_DIR/custom_systems/es_find_rules.xml" "$RES/es_find_rules.xml"; do
                 [ -f "$f" ] || continue
                 awk -v n="$1" '
                     match($0, /<emulator name="[^"]*"/) { cur = substr($0, RSTART + 16, RLENGTH - 17) }
                     cur == n && match($0, /<rule type="[^"]*"/) { t = substr($0, RSTART + 12, RLENGTH - 13) }
                     cur == n && match($0, /<entry>[^<]*<\/entry>/) { print t "\t" substr($0, RSTART + 7, RLENGTH - 15) }
                     /<\/emulator>/ { cur = "" }' "$f"
             done)
    return 1
}

# static_dirs <NAME> - the folders ES-DE's find rules look in for it.
static_dirs() {
    awk -v n="$1" '
        match($0, /<emulator name="[^"]*"/) { cur = substr($0, RSTART + 16, RLENGTH - 17) }
        cur == n && /<rule type="staticpath"/ { st = 1 } /<\/rule>/ { st = 0 }
        cur == n && st && match($0, /<entry>[^<]*<\/entry>/) { print substr($0, RSTART + 7, RLENGTH - 15) }
        /<\/emulator>/ { cur = "" }' "$RES/es_find_rules.xml"
}

# ---------------------------------------------------------------- the registry

# reg <NAME> - sets R_API R_RE R_CHECK R_FILES R_HOME from emulators.tsv.
reg() {
    local n a
    R_API=""
    while IFS=$'\t' read -r n a R_API R_RE R_CHECK R_FILES R_HOME; do
        [ "$n" = "$1" ] && [ "$a" = "$ARCH" ] && return 0
    done < <(grep -v '^#' "$REGISTRY")
    R_API=""; return 1
}

# ours <NAME> - the emulator file Curator downloaded, if it's still there.
ours() {
    local m f
    m="$(esde_manifest)"; [ -f "$m" ] || return 1
    f="$(awk -F'\t' -v n="$1" '$1 == "emulator" && $3 == n { p = $2 } END { print p }' "$m")"
    [ -n "$f" ] && [ -f "$f" ] && [ ! -L "$f" ] && printf '%s\n' "$f"
}

safe_url() { case "$1" in https://*|file://*) return 0 ;; esac; return 1; }

# latest <NAME> - sets L_TAG L_NAME L_URL L_SIZE L_SHA256 L_SHA1.
latest() {
    local json zre zurl z
    reg "$1" || return 1
    safe_url "$R_API" || { echo "    Unexpected release address for $1: $R_API" >&2; return 1; }
    json="$(curl -fsSL "$R_API")" || { echo "    Couldn't read $1's latest release ($R_API)." >&2; return 1; }
    L_TAG="$(jq -r '.tag_name // empty' <<< "$json")"
    IFS=$'\t' read -r L_NAME L_URL L_SIZE L_SHA256 < <(jq -r --arg re "$R_RE" '
        [.assets[]? | select(.name | test($re))][0] // empty
        | [.name, .browser_download_url, (.size // 0 | tostring), ((.digest // "") | sub("^sha256:"; ""))] | join("\t")' <<< "$json")
    if [ -z "${L_NAME:-}" ] || [ -z "${L_URL:-}" ]; then
        echo "    $1 $L_TAG has no AppImage for $ARCH." >&2; return 1
    fi
    [[ "$L_NAME" == */* || "$L_NAME" == .* ]] && { echo "    Unexpected file name: $L_NAME" >&2; return 1; }
    safe_url "$L_URL" || { echo "    Unexpected download address: $L_URL" >&2; return 1; }
    [[ "$L_SHA256" =~ ^[0-9a-f]{64}$ ]] || L_SHA256=""
    L_SHA1=""
    case "$R_CHECK" in
        zsync:*)
            zre="${R_CHECK#zsync:}"
            zurl="$(jq -r --arg re "$zre" '[.assets[]? | select(.name | test($re))][0].browser_download_url // empty' <<< "$json")"
            # the .zsync file's text header: Filename, Length, SHA-1
            if [ -n "$zurl" ] && safe_url "$zurl" && curl -fsSL --max-filesize 20000000 -o "$TMPD/z" "$zurl"; then
                z="$(head -c 4096 "$TMPD/z" | tr -d '\0' | sed -n '1,/^$/p')"
                if [ "$(sed -n 's/^Filename: //p' <<< "$z")" = "$L_NAME" ]; then
                    L_SHA1="$(sed -n 's/^SHA-1: \([0-9a-f]\{40\}\)$/\1/p' <<< "$z")"
                    [ "${L_SIZE:-0}" -gt 0 ] || L_SIZE="$(sed -n 's/^Length: \([0-9]\{1,\}\)$/\1/p' <<< "$z")"
                fi
            fi
            [ -n "$L_SHA1" ] || { echo "    Couldn't get the SHA-1 of $L_NAME from its .zsync file, so it can't be checked: not downloaded." >&2; return 1; } ;;
    esac
}

# fetch <NAME> - downloads the latest release into the app folder; prints
# the new file's path on the last line.
fetch() {
    local target tmp have checks=""
    target="$APP_DIR/$L_NAME"
    if [ "$DRY" -eq 1 ]; then
        say "download $L_URL" >&2
        say "check it and save it as $(esde_tilde "$target")" >&2
        printf '%s\n' "$target"; return 0
    fi
    mkdir -p "$APP_DIR"
    tmp="$target.part"
    echo "==> Downloading $L_URL" >&2
    curl -fL --progress-bar -o "$tmp" "$L_URL" >&2 || { rm -f "$tmp"; echo "    Download failed." >&2; return 1; }
    if [ -n "$L_SHA256" ]; then
        have="$(sha256sum "$tmp" | cut -d' ' -f1)"
        [ "$have" = "$L_SHA256" ] || { rm -f "$tmp"; echo "    SHA-256 mismatch (got $have, expected $L_SHA256): download discarded." >&2; return 1; }
        checks+=" SHA-256"
    fi
    if [ -n "$L_SHA1" ]; then
        have="$(sha1sum "$tmp" | cut -d' ' -f1)"
        [ "$have" = "$L_SHA1" ] || { rm -f "$tmp"; echo "    SHA-1 mismatch (got $have, expected $L_SHA1): download discarded." >&2; return 1; }
        checks+=" SHA-1"
    fi
    if [ "${L_SIZE:-0}" -gt 0 ]; then
        have="$(stat -c %s "$tmp")"
        [ "$have" -eq "$L_SIZE" ] || { rm -f "$tmp"; echo "    Size mismatch (got $have, expected $L_SIZE bytes): download discarded." >&2; return 1; }
        checks+=" size"
    fi
    [ -n "$checks" ] || echo "    (the release publishes no checksum or size to check against)" >&2
    chmod +x "$tmp" && mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
    echo "    Saved: $(esde_tilde "$target")${checks:+ (checked:$checks)}" >&2
    printf '%s\n' "$target"
}

# install_latest <NAME> - downloads it, or updates Curator's copy.
install_latest() {
    local mine new
    mine="$(ours "$1")"
    latest "$1" || return 1
    if [ -n "$mine" ] && [ "$(basename "$mine")" = "$L_NAME" ]; then
        echo "    Up to date: $(esde_tilde "$mine") ($L_TAG)"; return 0
    fi
    if [ -n "$mine" ]; then echo "    $1 $L_TAG is out: replacing $(esde_tilde "$mine")"
    else echo "    Latest release: $1 $L_TAG ($L_NAME)"; fi
    if [ -e "$APP_DIR/$L_NAME" ] && [ "$(readlink -f "$APP_DIR/$L_NAME")" != "$(readlink -f "$mine" 2>/dev/null)" ]; then
        echo "    $(esde_tilde "$APP_DIR/$L_NAME") already exists and isn't Curator's: not replaced." >&2; return 1
    fi
    new="$(fetch "$1" | tail -n1)"
    [ -n "$new" ] && { [ "$DRY" -eq 1 ] || [ -f "$new" ]; } || return 1
    if [ -n "$mine" ] && [ "$mine" != "$new" ]; then
        say "delete the older $(esde_tilde "$mine")"
        [ "$DRY" -eq 1 ] || { rm -f "$mine"; manifest_remove emulator "$mine"; }
    fi
    [ "$DRY" -eq 1 ] || manifest_add emulator "$new" "$1" "$L_TAG"
    if [ "$DRY" -eq 0 ] && [ "$(find_emulator "$1")" != "$new" ]; then
        echo "    Note: ES-DE looks for $1 in $(static_dirs "$1" | head -n 5 | tr '\n' ' ')- not in $(esde_tilde "$APP_DIR"), or finds another copy first." >&2
    fi
}

# ---------------------------------------------------------------- setting it up

expand_dest() {
    local d="$1"
    d="${d//@DATA@/${XDG_DATA_HOME:-$HOME/.local/share}}"
    d="${d//@CONFIG@/${XDG_CONFIG_HOME:-$HOME/.config}}"
    printf '%s' "$d"
}

# configure <NAME> <system> - copies the files it needs from the system's
# Curator tool.
configure() {
    local tool kind dest src pair
    reg "$1" || return 0
    [ "$R_FILES" != "-" ] && [ -n "$R_FILES" ] || return 0
    declare -A have=()
    if tool="$(esde_find_tool "$2")"; then
        while IFS=$'\t' read -r kind src; do [ -n "$kind" ] && have[$kind]="$src"; done < <(bash "$tool" --system-files 2>/dev/null)
    fi
    for pair in $R_FILES; do
        kind="${pair%%=*}"; dest="$(expand_dest "${pair#*=}")"; src="${have[$kind]:-}"
        if [ -z "$src" ] || [ ! -r "$src" ]; then
            [ "$kind" = title.keys ] && continue    # optional
            echo "    $1 needs $kind: none set in the $2 tool's Setup (it can't start games without it)." >&2; rc=1; continue
        fi
        if [ -e "$dest" ]; then
            if cmp -s "$src" "$dest"; then echo "    $kind: already in place ($(esde_tilde "$dest"))"
            else echo "    $kind: kept your own $(esde_tilde "$dest") (it differs from $(esde_tilde "$src"))"; fi
            continue
        fi
        say "copy $kind to $(esde_tilde "$dest")"
        if [ "$DRY" -eq 0 ]; then
            mkdir -p "$(dirname "$dest")" && cp "$src" "$dest" && chmod 600 "$dest" \
                && manifest_add emufile "$dest" "$(sha256sum "$dest" | cut -d' ' -f1)" \
                || { echo "    Couldn't copy $kind to $dest" >&2; rc=1; }
        fi
    done
}

# setup_emulator <NAME> <system>
setup_emulator() {
    local found mine
    found="$(find_emulator "$1")"; mine="$(ours "$1")"
    if [ -n "$found" ] && [ "$found" != "$mine" ]; then
        echo "    Found $1: $(esde_tilde "$found") (yours: used as it is)"
    elif ! reg "$1"; then
        echo "    $1 isn't installed, and Curator doesn't know where to download it yet: install it yourself. ES-DE looks for it in: $(static_dirs "$1" | head -n 5 | tr '\n' ' ')" >&2
        rc=1; return 1
    else
        install_latest "$1" || { rc=1; return 1; }
    fi
    [ -z "$2" ] || configure "$1" "$2"
}

# count_games <folder> <extensions> - files ES-DE would list (stops at 1000).
count_games() {
    local -a expr=()
    local e
    for e in $2; do [ "${#expr[@]}" -eq 0 ] || expr+=(-o); expr+=(-iname "*$e"); done
    [ -d "$1" ] && [ "${#expr[@]}" -gt 0 ] || { echo 0; return; }
    find -L "$1" -type f \( "${expr[@]}" \) 2>/dev/null | head -n 1000 | wc -l
}

# for_systems <function> - runs <function> <system> <folder or ""> <info>.
for_systems() {
    local a sys folder info
    for a in "${ARGS[@]}"; do
        sys="${a%%=*}"; folder=""; [ "$a" = "$sys" ] || folder="$(esde_expand "${a#*=}")"
        [[ "$sys" =~ ^[a-z0-9_-]+$ ]] || { echo "Not a system name: $sys" >&2; rc=1; continue; }
        info="$(system_info "$sys")"
        if [ -z "$info" ]; then echo "$sys: ES-DE has no such system." >&2; rc=1; continue; fi
        "$1" "$sys" "$folder" "$info"
    done
}

emus_of() { awk -F'\t' '$1 == "CMD" && $3 != "-" && !seen[$3]++ { print $3 "\t" $2 }' <<< "$1"; }

status_one() {
    local sys="$1" folder="$2" info="$3" games=-1 def deflabel name label state path known
    def="$(awk -F'\t' '$1 == "CMD" { print $3; exit }' <<< "$info")"
    deflabel="$(xml_unescape "$(awk -F'\t' '$1 == "CMD" { print $2; exit }' <<< "$info")")"
    [ -z "$folder" ] || games="$(count_games "$folder" "$(awk -F'\t' '$1 == "EXT" { print $2 }' <<< "$info")")"
    if [ "$TSV" -eq 1 ]; then printf 'SYSTEM\t%s\t%s\t%s\t%s\n' "$sys" "$games" "$def" "$deflabel"
    else echo "$sys: $([ "$games" -ge 0 ] && echo "$([ "$games" -ge 1000 ] && echo "1000+" || echo "$games") game file(s) in $(esde_tilde "$folder"); ")ES-DE's default: $deflabel"; fi
    while IFS=$'\t' read -r name label; do
        [ -n "$name" ] || continue
        label="$(xml_unescape "$label")"
        path="$(find_emulator "$name")"; known=no; reg "$name" && known=yes
        if [ -n "$path" ] && [ "$path" = "$(ours "$name")" ]; then state=curator
        elif [ -n "$path" ]; then state=found
        else state=missing; fi
        if [ "$TSV" -eq 1 ]; then
            printf 'EMU\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sys" "$name" "$label" "$state" "${path:--}" "$known" "$([ "$name" = "$def" ] && echo yes || echo no)"
        else
            printf '  %s %-9s %s\n' "$([ "$name" = "$def" ] && echo '*' || echo ' ')" "$name" "$(case "$state" in
                curator) echo "installed by Curator: $(esde_tilde "$path")" ;;
                found)   echo "installed: $(esde_tilde "$path")" ;;
                missing) [ "$known" = yes ] && echo "not installed (Curator can download it)" || echo "not installed (install it yourself)" ;;
            esac)"
        fi
    done < <(emus_of "$info")
}

setup_one() {
    local sys="$1" folder="$2" info="$3" emu games label
    emu="$WANT"
    if [ -z "$emu" ]; then
        emu="$(awk -F'\t' '$1 == "CMD" { print $3; exit }' <<< "$info")"
    elif ! emus_of "$info" | cut -f1 | grep -qx "$emu"; then
        echo "$sys: ES-DE doesn't run $emu for this system (it runs: $(emus_of "$info" | cut -f1 | tr '\n' ' '))" >&2; rc=1; return
    fi
    label="$(xml_unescape "$(emus_of "$info" | awk -F'\t' -v e="$emu" '$1 == e { print $2; exit }')")"
    if [ -n "$folder" ]; then
        games="$(count_games "$folder" "$(awk -F'\t' '$1 == "EXT" { print $2 }' <<< "$info")")"
        if [ "$games" -eq 0 ]; then echo "==> $sys: no games in $(esde_tilde "$folder"), skipped"; return; fi
    fi
    if [ "$emu" = "-" ] || [ -z "$emu" ]; then
        echo "==> $sys: ES-DE's default isn't an emulator Curator can set up ($label)"; return
    fi
    echo "==> $sys: $label$([ -z "$WANT" ] && echo " (ES-DE's default)")"
    setup_emulator "$emu" "$sys"
}

# ---------------------------------------------------------------- main

[ "$DRY" -eq 1 ] && [ "$CMD" != status ] && echo "Dry run: nothing will be changed."
command -v jq >/dev/null || { echo "jq is needed." >&2; exit 1; }
resources || exit 1
[ "$TSV" -eq 1 ] || [ "$CMD" = update ] || echo "ES-DE's system list: $RES_FROM"
case "$CMD" in
    status|setup)
        [ "${#ARGS[@]}" -gt 0 ] || { echo "Name at least one system, e.g. switch=~/Games/Switch." >&2; exit 1; }
        if [ "$CMD" = status ]; then for_systems status_one
        else command -v curl >/dev/null || { echo "curl is needed." >&2; exit 1; }; for_systems setup_one; fi ;;
    update)
        m="$(esde_manifest)"
        names="$( [ -f "$m" ] && awk -F'\t' '$1 == "emulator" && !s[$3]++ { print $3 }' "$m")"
        [ -n "$names" ] || { echo "No emulators downloaded by Curator."; exit 0; }
        for n in $names; do
            echo "==> $n"
            if [ -z "$(ours "$n")" ]; then echo "    Curator's copy is gone (setup downloads it again): skipped"; continue; fi
            install_latest "$n" || rc=1
        done ;;
esac
[ "$CMD" = status ] || { [ "$rc" -eq 0 ] && echo "Done$([ "$DRY" -eq 1 ] && echo " (dry run)")." || echo "Finished with problems (see above)."; }
exit "$rc"
