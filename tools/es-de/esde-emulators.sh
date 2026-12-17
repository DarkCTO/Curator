#!/usr/bin/env bash
# esde-emulators.sh - finds, downloads and sets up the emulators ES-DE uses.
#
# Usage: esde-emulators.sh [options] status [--tsv] <system>[=<games folder>]...
#        esde-emulators.sh [options] setup [--emulator <NAME>] <system>[=<games folder>]...
#        esde-emulators.sh [options] update
#        esde-emulators.sh [options] controllers [setup]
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
#           published) and saved in the app folder, where ES-DE finds it
#           (a project with no AppImage: its program from the release
#           archive, in the subfolder ES-DE looks in). With no download,
#           the distribution's package emulators.tsv names, else the
#           Flatpak ES-DE's find rules name (from Flathub, for your user).
#           RetroArch (ES-DE's default for many systems) is its AppImage
#           from libretro's buildbot (HTTPS only: no checksum is published;
#           Curator remembers each version's SHA-256), else the system's
#           package (signed; sudo asks for your password). The core ES-DE's
#           command loads (e.g. Mesen for the NES) comes from the buildbot,
#           checked against its listed CRC32, or from the distribution's
#           package when RetroArch is a system package.
#           Then it gets the files it needs from the system's Curator tool
#           (tui.sh --system-files: e.g. the Switch keys), copied where the
#           emulator reads them unless you have your own there already.
#   update  replaces the emulators Curator downloaded with their latest
#           release, if newer. Emulators you installed are left alone.
#   controllers
#           the game controllers connected now, and whether the RetroArch
#           ES-DE runs has a profile mapping each (without one, RetroArch
#           ignores the controller and only the keyboard works). "setup"
#           installs libretro's controller profiles where that RetroArch
#           reads them; setting up RetroArch does this too.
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
        status|setup|update|controllers) [ -z "$CMD" ] && CMD="$1" || ARGS+=("$1"); shift ;;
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

# system_info <system> - "EXT<TAB><extensions>" and one
# "CMD<TAB><label><TAB><emulator name or -><TAB><RetroArch core file or ->"
# per command, default first.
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
            c = "-"; if (match($0, /%CORE_RETROARCH%\/[^ "<]+/)) c = substr($0, RSTART + 17, RLENGTH - 17)
            n++; lab[n] = l; emu[n] = e; core[n] = c }
        /<\/system>/ { if (name == sys && !done) { print "EXT\t" ext; for (i = 1; i <= n; i++) print "CMD\t" lab[i] "\t" emu[i] "\t" core[i]; done = 1 } ins = 0 }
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

# reg <NAME> - sets R_API R_RE R_CHECK R_FILES R_HOME R_INSTALL R_PKGS from
# emulators.tsv: its line for this machine, else its line for any ("*").
# R_API is empty when there's nothing to download.
reg() {
    local n a l line=""
    while IFS= read -r l; do
        IFS=$'\t' read -r n a _ <<< "$l"
        [ "$n" = "$1" ] || continue
        if [ "$a" = "$ARCH" ]; then line="$l"; break; fi
        [ "$a" = "*" ] && [ -z "$line" ] && line="$l"
    done < <(grep -v '^#' "$REGISTRY")
    R_API=""; R_RE=""; R_CHECK="-"; R_FILES="-"; R_HOME=""; R_INSTALL="-"; R_PKGS="-"
    [ -n "$line" ] || return 1
    IFS=$'\t' read -r n a R_API R_RE R_CHECK R_FILES R_HOME R_INSTALL R_PKGS <<< "$line"
    R_INSTALL="${R_INSTALL:--}"; R_PKGS="${R_PKGS:--}"; R_FILES="${R_FILES:--}"
    [ "$R_API" != "-" ] || R_API=""
    [ "$R_HOME" != "-" ] || R_HOME=""
    return 0
}

# reg_package - R_PKGS's package for this machine's package manager ($PKG)
reg_package() {
    local p
    for p in $R_PKGS; do [[ "$p" == "$PKG="* ]] && { echo "${p#*=}"; return 0; }; done
    for p in $R_PKGS; do [[ "$p" == "*="* ]] && { echo "${p#*=}"; return 0; }; done
    return 1
}

# recorded <kind> <path> [<field>] - a manifest record's field (default:
# the third), if there's such a record
recorded() {
    local m; m="$(esde_manifest)"; [ -f "$m" ] || return 1
    awk -F'\t' -v k="$1" -v p="$2" -v n="${3:-3}" '$1 == k && $2 == p { v = $n; f = 1 } END { if (f) print v; exit !f }' "$m"
}

# ours <NAME> - the emulator file Curator downloaded, if it's still there.
ours() {
    local m f
    m="$(esde_manifest)"; [ -f "$m" ] || return 1
    f="$(awk -F'\t' -v n="$1" '$1 == "emulator" && $3 == n { p = $2 } END { print p }' "$m")"
    [ -n "$f" ] && [ -f "$f" ] && [ ! -L "$f" ] && printf '%s\n' "$f"
}

safe_url() { case "$1" in https://*|file://*) return 0 ;; esac; return 1; }

# latest <NAME> - sets L_TAG L_NAME L_URL L_SIZE L_SHA256 L_SHA1 L_ID.
latest() {
    local json zre zurl z
    reg "$1" || return 1
    safe_url "$R_API" || { echo "    Unexpected release address for $1: $R_API" >&2; return 1; }
    json="$(curl -fsSL "$R_API")" || { echo "    Couldn't read $1's latest release ($R_API)." >&2; return 1; }
    L_TAG="$(jq -r '.tag_name // empty' <<< "$json")"
    local upd
    IFS=$'\t' read -r L_NAME L_URL L_SIZE upd L_SHA256 < <(jq -r --arg re "$R_RE" '
        [.assets[]? | select(.name | test($re))][0] // empty
        | [.name, .browser_download_url, (.size // 0 | tostring), (.updated_at // .created_at // "-"),
           ((.digest // "") | sub("^sha256:"; ""))] | join("\t")' <<< "$json")
    if [ -z "${L_NAME:-}" ] || [ -z "${L_URL:-}" ]; then
        echo "    $1 $L_TAG has no download for $ARCH." >&2; return 1
    fi
    [[ "$L_NAME" == */* || "$L_NAME" == .* ]] && { echo "    Unexpected file name: $L_NAME" >&2; return 1; }
    safe_url "$L_URL" || { echo "    Unexpected download address: $L_URL" >&2; return 1; }
    [[ "$L_SHA256" =~ ^[0-9a-f]{64}$ ]] || L_SHA256=""
    # what tells this download from the next one: its digest, else its name
    # and date (some projects reuse one tag, e.g. "continuous")
    L_ID="${L_SHA256:-$L_TAG/$L_NAME/$upd}"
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

# unpack <archive> <dir> - a .zip, .7z or tar archive (bsdtar and GNU tar
# refuse absolute and ../ paths)
unpack() {
    case "$1" in
        *.7z) ra_unpack "$1" "$2" ;;
        *.zip) if command -v bsdtar > /dev/null; then bsdtar -xf "$1" -C "$2"; else unzip -q -o "$1" -d "$2"; fi ;;
        *) if command -v bsdtar > /dev/null; then bsdtar -xf "$1" -C "$2"; else tar -xf "$1" -C "$2"; fi ;;
    esac
}

# taken <path> <Curator's copy or ""> - something else is there already
taken() { [ -e "$1" ] || [ -L "$1" ] || return 1; [ -z "$2" ] || [ "$(readlink -f "$1")" != "$(readlink -f "$2")" ]; }

# make_dir <dir> <NAME> - creates a folder in the app folder, recorded so
# esde-uninstall.sh removes it once it's empty
make_dir() {
    [ -d "$1" ] && return 0
    mkdir -p "$1" || return 1
    [ "$(readlink -f "$1")" = "$(readlink -f "$APP_DIR")" ] || manifest_add emudir "$1" "$2"
}

# place_file <file> <target> <NAME> - puts a downloaded program in place
place_file() {
    make_dir "$(dirname "$2")" "$3" || return 1
    cp "$1" "$2.part" && chmod +x "$2.part" && mv -f "$2.part" "$2" || { rm -f "$2.part"; return 1; }
}

# place_tree <folder> <target folder> - copies an unpacked release over
# Curator's earlier copy: files it put there and you haven't changed are
# replaced, everything else of yours is kept. Each file is recorded.
place_tree() {
    local src="$1" dst="$2" f d k p v kept=0
    local -A rec=()
    local m; m="$(esde_manifest)"
    if [ -f "$m" ]; then
        while IFS=$'\t' read -r k p v; do [ "$k" = emufile ] && rec[$p]="${v%%$'\t'*}"; done < "$m"
    fi
    while IFS= read -r -d '' f; do
        d="$dst/${f#"$src"/}"
        if [ -e "$d" ] || [ -L "$d" ]; then
            if ! { [ -f "$d" ] && [ ! -L "$d" ] && [ -n "${rec[$d]:-}" ] && [ "$(sha256sum "$d" | cut -d' ' -f1)" = "${rec[$d]}" ]; }; then
                kept=$((kept + 1)); continue
            fi
        fi
        mkdir -p "$(dirname "$d")" && cp -a "$f" "$d.part" && mv -f "$d.part" "$d" || { rm -f "$d.part"; return 1; }
        [ -f "$d" ] && [ ! -L "$d" ] && manifest_add emufile "$d" "$(sha256sum "$d" | cut -d' ' -f1)"
    done < <(find "$src" -mindepth 1 \( -type f -o -type l \) -print0)
    [ "$kept" -eq 0 ] || echo "    Kept $kept file(s) of yours in $(esde_tilde "$dst") (changed since, or not Curator's)." >&2
    return 0
}

# install_how - from R_INSTALL: I_KIND (file, pick or unpack), I_DEST (the
# program, relative to the app folder; "dir/" keeps the picked file's name),
# I_RE (pick: the file in the archive), I_DIR and I_FROM (unpack)
install_how() {
    local _
    I_KIND=file; I_DEST="$L_NAME"; I_RE=""; I_DIR=""; I_FROM=""
    case "$R_INSTALL" in
        -|"") ;;
        name:*) I_DEST="${R_INSTALL#name:}" ;;
        pick:*) I_KIND=pick; IFS=: read -r _ I_DEST I_RE <<< "$R_INSTALL" ;;
        unpack:*) I_KIND=unpack; IFS=: read -r _ I_DIR I_DEST I_FROM <<< "$R_INSTALL"; I_DEST="$I_DIR/$I_DEST" ;;
        */) I_DEST="$R_INSTALL$L_NAME" ;;
        *) echo "    Unexpected install type in emulators.tsv: $R_INSTALL" >&2; return 1 ;;
    esac
    case "/$I_DEST/$I_DIR/" in */../*) echo "    Unexpected destination in emulators.tsv: $R_INSTALL" >&2; return 1 ;; esac
    [[ "$I_DEST" != /* && "$I_DIR" != /* ]] || { echo "    Unexpected destination in emulators.tsv: $R_INSTALL" >&2; return 1; }
}

# fetch <NAME> <Curator's copy or ""> - downloads the latest release,
# checks it and puts the emulator where ES-DE finds it (emulators.tsv's
# INSTALL); prints its path on the last line.
fetch() {
    local name="$1" mine="$2" dl have checks="" target top f
    local -a hits
    install_how || return 1
    target="$APP_DIR/$I_DEST"
    # refuse up front what isn't Curator's (a picked file's name is known later)
    if [ "$I_KIND" = unpack ]; then
        if [ -d "$APP_DIR/$I_DIR" ] && [ -n "$(ls -A "$APP_DIR/$I_DIR" 2>/dev/null)" ] && ! recorded emudir "$APP_DIR/$I_DIR" > /dev/null; then
            echo "    $(esde_tilde "$APP_DIR/$I_DIR") already exists and isn't Curator's: not replaced." >&2; return 1
        fi
    elif [[ "$target" != */ ]] && taken "$target" "$mine"; then
        echo "    $(esde_tilde "$target") already exists and isn't Curator's: not replaced." >&2; return 1
    fi
    if [ "$DRY" -eq 1 ]; then
        say "download $L_URL" >&2
        case "$I_KIND" in
            file)   say "check it and save it as $(esde_tilde "$target")" >&2 ;;
            pick)   say "check it and save the program in it as $(esde_tilde "$target")" >&2 ;;
            unpack) say "check it and unpack it into $(esde_tilde "$APP_DIR/$I_DIR")" >&2 ;;
        esac
        printf '%s\n' "$target"; return 0
    fi
    rm -rf "$TMPD/dl" "$TMPD/u"; mkdir -p "$TMPD/dl" "$TMPD/u"
    dl="$TMPD/dl/$L_NAME"
    echo "==> Downloading $L_URL" >&2
    curl -fL --progress-bar -o "$dl" "$L_URL" >&2 || { echo "    Download failed." >&2; return 1; }
    if [ -n "$L_SHA256" ]; then
        have="$(sha256sum "$dl" | cut -d' ' -f1)"
        [ "$have" = "$L_SHA256" ] || { echo "    SHA-256 mismatch (got $have, expected $L_SHA256): download discarded." >&2; return 1; }
        checks+=" SHA-256"
    fi
    if [ -n "$L_SHA1" ]; then
        have="$(sha1sum "$dl" | cut -d' ' -f1)"
        [ "$have" = "$L_SHA1" ] || { echo "    SHA-1 mismatch (got $have, expected $L_SHA1): download discarded." >&2; return 1; }
        checks+=" SHA-1"
    fi
    if [ "${L_SIZE:-0}" -gt 0 ]; then
        have="$(stat -c %s "$dl")"
        [ "$have" -eq "$L_SIZE" ] || { echo "    Size mismatch (got $have, expected $L_SIZE bytes): download discarded." >&2; return 1; }
        checks+=" size"
    fi
    [ -n "$checks" ] || echo "    (the release publishes no checksum or size to check against)" >&2
    mkdir -p "$APP_DIR" || return 1
    case "$I_KIND" in
        file)
            place_file "$dl" "$target" "$name" || return 1 ;;
        pick)
            unpack "$dl" "$TMPD/u" || { echo "    Couldn't unpack the download." >&2; return 1; }
            mapfile -t hits < <(cd "$TMPD/u" && find . -type f | sed 's|^\./||' | grep -E -- "$I_RE")
            [ "${#hits[@]}" -eq 1 ] || { echo "    Expected one file matching $I_RE in the download, found ${#hits[@]}." >&2; return 1; }
            [[ "$target" == */ ]] && target="$target$(basename "${hits[0]}")"
            taken "$target" "$mine" && { echo "    $(esde_tilde "$target") already exists and isn't Curator's: not replaced." >&2; return 1; }
            place_file "$TMPD/u/${hits[0]}" "$target" "$name" || return 1 ;;
        unpack)
            unpack "$dl" "$TMPD/u" || { echo "    Couldn't unpack the download." >&2; return 1; }
            top="$TMPD/u"
            # one folder holding everything: its contents are what's wanted
            shopt -s nullglob dotglob; hits=("$TMPD/u"/*); shopt -u nullglob dotglob
            [ "${#hits[@]}" -eq 1 ] && [ -d "${hits[0]}" ] && [ ! -L "${hits[0]}" ] && top="${hits[0]}"
            f="${I_DEST#"$I_DIR"/}"
            if [ -n "$I_FROM" ]; then
                [ -f "$top/$I_FROM" ] || { echo "    No $I_FROM in the download." >&2; return 1; }
                mv -f "$top/$I_FROM" "$top/$f"
            fi
            [ -f "$top/$f" ] || { echo "    No $f in the download." >&2; return 1; }
            chmod +x "$top/$f"
            make_dir "$APP_DIR/$I_DIR" "$name" && place_tree "$top" "$APP_DIR/$I_DIR" || return 1 ;;
    esac
    rm -rf "$TMPD/dl" "$TMPD/u"
    echo "    Saved: $(esde_tilde "$target")${checks:+ (checked:$checks)}" >&2
    printf '%s\n' "$target"
}

# install_latest <NAME> - downloads it, or updates Curator's copy.
install_latest() {
    local mine new myid
    mine="$(ours "$1")"
    latest "$1" || return 1
    if [ -n "$mine" ]; then
        myid="$(recorded emulator "$mine" 5)"
        if [ "$myid" = "$L_ID" ] || { [ -z "$myid" ] && [ "$(basename "$mine")" = "$L_NAME" ]; }; then
            echo "    Up to date: $(esde_tilde "$mine") ($L_TAG)"; return 0
        fi
        echo "    $1 $L_TAG is out: replacing $(esde_tilde "$mine")"
    else
        echo "    Latest release: $1 $L_TAG ($L_NAME)"
    fi
    new="$(fetch "$1" "$mine" | tail -n1)"
    [ -n "$new" ] && { [ "$DRY" -eq 1 ] || [ -f "$new" ]; } || return 1
    if [ -n "$mine" ] && [ "$mine" != "$new" ]; then
        say "delete the older $(esde_tilde "$mine")"
        [ "$DRY" -eq 1 ] || { rm -f "$mine"; manifest_remove emulator "$mine"; manifest_remove emufile "$mine"; }
    fi
    [ "$DRY" -eq 1 ] || manifest_add emulator "$new" "$1" "$L_TAG" "$L_ID"
    if [ "$DRY" -eq 0 ] && [ "$(find_emulator "$1")" != "$new" ]; then
        echo "    Note: ES-DE looks for $1 in $(static_dirs "$1" | head -n 5 | tr '\n' ' ')- not in $(esde_tilde "$APP_DIR"), or finds another copy first." >&2
    fi
}

# ---------------------------------------------------------------- Flatpak
#
# Many of ES-DE's find rules name an emulator's Flatpak (its exports/bin
# entry): with flatpak installed and no download or package for it, Curator
# installs that app from Flathub for your user (no password; Flathub signs
# its apps).

FLATPAK="${ESDE_FLATPAK:-flatpak}"
FLATHUB_REPO="${ESDE_FLATHUB_REPO:-https://dl.flathub.org/repo/flathub.flatpakrepo}"

# flatpak_id <NAME> - the Flatpak app ES-DE's find rules look for
flatpak_id() { static_dirs "$1" | sed -n 's|.*/flatpak/exports/bin/\([A-Za-z0-9._-]*\).*|\1|p' | awk 'NR == 1'; }
has_flatpak() { command -v "$FLATPAK" > /dev/null; }

# flatpak_install <app id>
flatpak_install() {
    local id="$1"
    if [ "$DRY" -eq 1 ]; then say "run: flatpak install --user flathub $id (from Flathub, for your user)"; return 0; fi
    # (grep reads it all: with pipefail, an early exit would fail the pipe)
    if ! "$FLATPAK" remotes --user --columns=name 2>/dev/null | grep -x flathub > /dev/null; then
        echo "==> Adding Flathub for your user: flatpak remote-add --user flathub"
        "$FLATPAK" remote-add --user --if-not-exists flathub "$FLATHUB_REPO" || { echo "    Couldn't add Flathub." >&2; return 1; }
        manifest_add flatpakremote flathub
    fi
    echo "==> Installing from Flathub: flatpak install --user flathub $id"
    "$FLATPAK" install --user -y --noninteractive flathub "$id" || { echo "    flatpak failed." >&2; return 1; }
    manifest_add flatpak "$id"
}

# ---------------------------------------------------------------- RetroArch and its cores
#
# RetroArch's AppImage comes from libretro's buildbot (stable/<version>/
# linux/x86_64/RetroArch.7z: the AppImage and its portable .home folder),
# unpacked into the app folder. The buildbot publishes no checksum for it
# and the AppImage carries no update information or signature, so only
# HTTPS vouches for it; Curator remembers the SHA-256 of each version it
# downloads and refuses a later download of the same version that differs.
# Without an AppImage for this machine (only x86_64 has one) or a way to
# unpack .7z (bsdtar or 7z), the system's package manager installs it
# (signed packages). Cores come from the distribution's packages when
# RetroArch is a system package, else from the buildbot, checked against
# the CRC32 it lists for each core (.index-extended).

RA_STABLE="${ESDE_RETROARCH_URL:-https://buildbot.libretro.com/stable}"
RA_LIST="${ESDE_RETROARCH_LIST:-$RA_STABLE/}"
RA_NAME="RetroArch-Linux-$ARCH.AppImage"

ra_unpacker() { command -v bsdtar || command -v 7z || command -v 7zz || command -v 7za; }
ra_unpack() {   # ra_unpack <archive> <dir> - a .7z
    local u; u="$(ra_unpacker)" || return 1
    case "$(basename "$u")" in
        bsdtar) bsdtar -xf "$1" -C "$2" ;;
        *) "$u" x -y -o"$2" "$1" > /dev/null ;;
    esac
}
# ra_latest - sets RA_VER and RA_URL: the newest stable version with an
# AppImage for this machine
ra_latest() {
    local v
    RA_VER=""; RA_URL=""
    [ "$ARCH" = x86_64 ] || return 1
    safe_url "$RA_STABLE/" || return 1
    for v in $(curl -fsSL -m 30 "$RA_LIST" 2>/dev/null | grep -oE '(/stable/|href=")[0-9]+\.[0-9]+(\.[0-9]+)?/' \
               | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | sort -uVr | head -n 3); do
        if curl -fsIL -m 30 -o /dev/null "$RA_STABLE/$v/linux/$ARCH/RetroArch.7z" 2>/dev/null; then
            RA_VER="$v"; RA_URL="$RA_STABLE/$v/linux/$ARCH/RetroArch.7z"; return 0
        fi
    done
    return 1
}
# ra_appimage - downloads or updates Curator's RetroArch AppImage; fails
# (so the package manager is tried) when there's none for this machine
ra_appimage() {
    local mine tag x app home seen sum
    mine="$(ours RETROARCH)"
    ra_unpacker > /dev/null || { echo "    (RetroArch's AppImage comes in a .7z: install bsdtar (libarchive) or 7z to use it)"; return 1; }
    ra_latest || { echo "    (no RetroArch AppImage for $ARCH on libretro's buildbot)"; return 1; }
    if [ -n "$mine" ]; then
        tag="$(awk -F'\t' -v f="$mine" '$1 == "emulator" && $2 == f { print $4 }' "$(esde_manifest)")"
        [ "$tag" = "v$RA_VER" ] && { echo "    Up to date: $(esde_tilde "$mine") (v$RA_VER)"; return 0; }
        echo "    RetroArch $RA_VER is out: replacing $(esde_tilde "$mine") ($tag)"
    else
        echo "    Latest release: RetroArch $RA_VER (AppImage, from libretro's buildbot)"
        if [ -e "$APP_DIR/$RA_NAME" ]; then echo "    $(esde_tilde "$APP_DIR/$RA_NAME") already exists and isn't Curator's: not replaced." >&2; return 2; fi
    fi
    if [ "$DRY" -eq 1 ]; then
        say "download $RA_URL (HTTPS only: the buildbot publishes no checksum)"
        say "unpack $RA_NAME and its portable .home folder into $(esde_tilde "$APP_DIR")"
        return 0
    fi
    echo "==> Downloading $RA_URL"
    curl -fL --progress-bar -m 1800 -o "$TMPD/ra.7z" "$RA_URL" || { echo "    Download failed." >&2; return 2; }
    sum="$(sha256sum "$TMPD/ra.7z" | cut -d' ' -f1)"
    seen="$(awk -F'\t' -v k="RetroArch.7z:$RA_VER:$ARCH" '$1 == "seen" && $2 == k { print $3 }' "$(esde_manifest)" 2>/dev/null)"
    if [ -n "$seen" ] && [ "$seen" != "$sum" ]; then
        echo "    RetroArch $RA_VER's download differs from the one Curator got before (SHA-256 $sum, was $seen): refused." >&2; return 2
    fi
    mkdir -p "$TMPD/ra" && ra_unpack "$TMPD/ra.7z" "$TMPD/ra" || { echo "    Couldn't unpack the download." >&2; return 2; }
    rm -f "$TMPD/ra.7z"
    app="$(find "$TMPD/ra" -maxdepth 3 -type f -name "$RA_NAME" | head -n1)"
    [ -n "$app" ] && [ "$(head -c 4 "$app" | od -An -tx1 | tr -d ' ')" = 7f454c46 ] || { echo "    No $RA_NAME in the download." >&2; return 2; }
    mkdir -p "$APP_DIR"
    chmod +x "$app" && mv -f "$app" "$APP_DIR/$RA_NAME" || return 2
    home="$app.home"
    if [ -d "$home" ]; then
        # the portable home: new files only, so your settings and saves stay
        if [ -d "$APP_DIR/$RA_NAME.home" ]; then cp -rn "$home/." "$APP_DIR/$RA_NAME.home/"
        else mv "$home" "$APP_DIR/$RA_NAME.home"; fi
    fi
    rm -rf "$TMPD/ra"
    manifest_add emulator "$APP_DIR/$RA_NAME" RETROARCH "v$RA_VER"
    manifest_add seen "RetroArch.7z:$RA_VER:$ARCH" "$sum"
    echo "    Saved: $(esde_tilde "$APP_DIR/$RA_NAME") (SHA-256 $sum, remembered for this version)"
}

CORE_URL="${ESDE_CORE_URL:-https://buildbot.libretro.com/nightly/linux/$ARCH/latest}"

# pkg_detect - sets PKG: pacman, apt-get, dnf or zypper (or "custom": the
# test stand-in $ESDE_PKG_TOOL, called as "<tool> available|installed|install <pkg>...")
pkg_detect() {
    if [ -n "${ESDE_PKG_TOOL:-}" ]; then PKG=custom; return 0; fi
    for PKG in pacman apt-get dnf zypper; do command -v "$PKG" > /dev/null && return 0; done
    PKG=""; return 1
}
pkg_available() {
    case "$PKG" in
        custom)  "$ESDE_PKG_TOOL" available "$1" ;;
        pacman)  pacman -Si "$1" > /dev/null 2>&1 ;;
        apt-get) apt-cache show "$1" > /dev/null 2>&1 ;;
        dnf)     dnf -q info "$1" > /dev/null 2>&1 ;;
        zypper)  zypper -q info "$1" 2>/dev/null | grep -q '^Name' ;;
        *) return 1 ;;
    esac
}
pkg_installed() {
    case "$PKG" in
        custom)  "$ESDE_PKG_TOOL" installed "$1" ;;
        pacman)  pacman -Q "$1" > /dev/null 2>&1 ;;
        apt-get) dpkg -s "$1" 2>/dev/null | grep -q '^Status: install ok installed' ;;
        dnf|zypper) rpm -q "$1" > /dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}
pkg_command() {   # pkg_command - the install command, as words
    case "$PKG" in
        custom)  PKG_CMD=("$ESDE_PKG_TOOL" install) ;;
        pacman)  PKG_CMD=(sudo pacman -S --needed) ;;
        apt-get) PKG_CMD=(sudo apt-get install) ;;
        dnf)     PKG_CMD=(sudo dnf install) ;;
        zypper)  PKG_CMD=(sudo zypper install) ;;
    esac
}
# pkg_install <package>... - installs them (sudo asks for your password);
# records the ones that weren't installed before
pkg_install() {
    local p
    local -a new=()
    pkg_command
    for p in "$@"; do pkg_installed "$p" || new+=("$p"); done
    [ "${#new[@]}" -gt 0 ] || return 0
    if [ "$DRY" -eq 1 ]; then say "run: ${PKG_CMD[*]} ${new[*]}"; return 0; fi
    if [ "$PKG" != custom ] && [ ! -t 0 ]; then
        echo "    Installing ${new[*]} needs your password: run this, then set up again:" >&2
        echo "      ${PKG_CMD[*]} ${new[*]}" >&2
        return 1
    fi
    echo "==> Installing with $PKG: ${PKG_CMD[*]} ${new[*]}"
    [ "$PKG" = custom ] || echo "    (sudo asks for your password; the packages are signed by your distribution)"
    "${PKG_CMD[@]}" "${new[@]}" || { echo "    The package manager failed." >&2; return 1; }
    for p in "${new[@]}"; do pkg_installed "$p" && manifest_add package "$p" "$PKG"; done
    return 0
}

# core_dirs - where ES-DE looks for RetroArch cores (its find rules)
core_dirs() {
    local f
    for f in "$HOME_DIR/custom_systems/es_find_rules.xml" "$RES/es_find_rules.xml"; do
        [ -f "$f" ] || continue
        awk '/<core name="RETROARCH">/ { c = 1 } c && match($0, /<entry>[^<]*<\/entry>/) { print substr($0, RSTART + 7, RLENGTH - 15) } /<\/core>/ { c = 0 }' "$f"
    done | while IFS= read -r d; do d="$(xml_unescape "$d")"; printf '%s\n' "${d/#\~/$HOME}"; done
}
find_core() {   # find_core <file> - the core's path, if ES-DE would find it
    local d
    while IFS= read -r d; do [ -f "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }; done < <(core_dirs)
    return 1
}
# core_package <file> - the distribution's package for a core, if any
core_package() {
    local n="${1%_libretro.so}" p
    for p in "libretro-$n" "libretro-${n//_/-}"; do pkg_available "$p" && { echo "$p"; return 0; }; done
    return 1
}
# fetch_core <file> <dir> - from libretro's buildbot, CRC32-checked
fetch_core() {
    local core="$1" dir="$2" line crc have
    if [ "$DRY" -eq 1 ]; then say "download $core from $CORE_URL (checked against its listed CRC32) into $(esde_tilde "$dir")"; return 0; fi
    safe_url "$CORE_URL/" || { echo "    Unexpected core address: $CORE_URL" >&2; return 1; }
    line="$(curl -fsSL -m 60 "$CORE_URL/.index-extended" | awk -v z="$core.zip" '$3 == z && !f { print; f = 1 }')"
    crc="$(awk '{ print tolower($2) }' <<< "$line")"
    [[ "$crc" =~ ^[0-9a-f]{8}$ ]] || { echo "    The buildbot doesn't list $core (or its CRC32) for $ARCH: not downloaded." >&2; return 1; }
    echo "==> Downloading $CORE_URL/$core.zip"
    curl -fsSL -m 300 -o "$TMPD/core.zip" "$CORE_URL/$core.zip" || { echo "    Download failed." >&2; return 1; }
    rm -rf "$TMPD/core"; mkdir -p "$TMPD/core"
    unzip -q -o "$TMPD/core.zip" "$core" -d "$TMPD/core" 2>/dev/null && [ -f "$TMPD/core/$core" ] \
        || { echo "    $core isn't in the download." >&2; return 1; }
    have="$(cksum -a crc32b "$TMPD/core/$core" | awk '{ printf "%08x", $1 }')"
    [ "$have" = "$crc" ] || { echo "    CRC32 mismatch (got $have, the buildbot lists $crc): discarded." >&2; return 1; }
    [ ! -e "$dir/$core" ] || { echo "    $(esde_tilde "$dir/$core") already exists: kept." >&2; return 0; }
    mkdir -p "$dir" && cp "$TMPD/core/$core" "$dir/$core" || return 1
    manifest_add emufile "$dir/$core" "$(sha256sum "$dir/$core" | cut -d' ' -f1)"
    echo "    Saved: $(esde_tilde "$dir/$core") (checked: CRC32)"
}

# setup_retroarch <core file or -> - RetroArch, then the core ES-DE's command loads
setup_retroarch() {
    local core="$1" found c cp dir
    local -a plan=()
    found="$(find_emulator RETROARCH)"
    pkg_detect || true
    local mine r
    mine="$(ours RETROARCH)"
    if [ -n "$found" ] && [ "$found" != "$mine" ]; then
        echo "    Found RETROARCH: $(esde_tilde "$found") (yours: used as it is)"
    else
        ra_appimage; r=$?
        if [ "$r" -eq 0 ]; then
            found="$APP_DIR/$RA_NAME"
        elif [ "$r" -eq 2 ]; then
            rc=1; return 1        # a download that went wrong: no silent fallback
        elif [ -n "$found" ]; then
            :                     # Curator's AppImage, no newer one to be had
        elif [ -n "$PKG" ] && pkg_available retroarch; then
            echo "    Using the system's package instead."
            plan+=(retroarch); found="/usr/bin/retroarch"
        else
            echo "    RETROARCH isn't installed, and $([ -n "$PKG" ] && echo "$PKG has no retroarch package" || echo "no known package manager was found"). Install it yourself: the Flatpak (org.libretro.RetroArch), or the AppImage from retroarch.com in ~/Applications." >&2
            rc=1; return 1
        fi
    fi
    if [ -n "$core" ] && [ "$core" != "-" ]; then
        if c="$(find_core "$core")"; then
            echo "    Core $core: $(esde_tilde "$c")"; core=""
        elif [[ "$found" == /usr/* ]] && [ -n "$PKG" ] && cp="$(core_package "$core")"; then
            plan+=("$cp"); core=""
        fi
    else
        core=""
    fi
    if [ "${#plan[@]}" -gt 0 ]; then pkg_install "${plan[@]}" || { rc=1; return 1; }; fi
    if [ -n "$core" ]; then
        case "$found" in
            *org.libretro.RetroArch*) dir="$HOME/.var/app/org.libretro.RetroArch/config/retroarch/cores" ;;
            *) dir="$HOME/.config/retroarch/cores" ;;   # ES-DE's rule names this path as it is
        esac
        # an AppImage with its portable home: its own cores folder, when ES-DE looks there
        if [ -d "$found.home" ] || { [ "$DRY" -eq 1 ] && [ "$found" = "$APP_DIR/$RA_NAME" ]; }; then
            # (grep reads it all: with pipefail, grep -q's early exit would fail the pipe)
            core_dirs | grep -xF "$found.home/.config/retroarch/cores" > /dev/null && dir="$found.home/.config/retroarch/cores"
        fi
        fetch_core "$core" "$dir" || { rc=1; return 1; }
    fi
    # its controller profiles (once per run: several systems share RetroArch)
    if [ -z "${PADS_DONE:-}" ]; then
        PADS_DONE=1
        pad_setup "$found" || rc=1
    fi
    if [ "$DRY" -eq 0 ]; then
        [ -n "$(find_emulator RETROARCH)" ] || { echo "    ES-DE still wouldn't find RetroArch." >&2; rc=1; }
        [ -z "$1" ] || [ "$1" = "-" ] || find_core "$1" > /dev/null || { echo "    ES-DE still wouldn't find the core $1." >&2; rc=1; }
    fi
}

# ---------------------------------------------------------------- controllers
#
# RetroArch maps a controller only when one of its controller profiles
# (autoconfig .cfg files: buttons and axes, per input driver) matches the
# controller's name or USB ids; without one, a connected pad does nothing
# and only the keyboard works. Distribution packages often ship none, so
# Curator installs libretro's set (the same file RetroArch's Online Updater
# fetches: "Update Controller Profiles"; HTTPS only, no checksum is
# published; text files, each checked to hold only input settings) into the
# folder the RetroArch ES-DE runs reads them from. Only Linux's drivers
# (udev, sdl2, sdl3, linuxraw) are kept. Profiles you have are kept.

AUTOCONFIG_URL="${ESDE_AUTOCONFIG_URL:-https://buildbot.libretro.com/assets/frontend/autoconfig.zip}"
INPUT_DEVICES="${ESDE_INPUT_DEVICES:-/proc/bus/input/devices}"
PAD_DRIVERS="udev sdl2 sdl3 linuxraw"

# controllers - the game controllers connected now, one per line:
# "<name><TAB><vendor id><TAB><product id>" (decimal, as RetroArch writes them)
controllers() {
    [ -r "$INPUT_DEVICES" ] || return 0
    awk '
        /^I:/ { v = p = ""; for (i = 2; i <= NF; i++) { if ($i ~ /^Vendor=/) v = substr($i, 8); if ($i ~ /^Product=/) p = substr($i, 9) } }
        /^N: Name=/ { n = substr($0, 10); gsub(/^"|"$/, "", n) }
        /^H: Handlers=/ { js = ($0 ~ /[ =]js[0-9]+/) }
        /^$/ { if (js) printf "%s\t%d\t%d\n", n, strtonum("0x" v), strtonum("0x" p); js = 0 }
        END { if (js) printf "%s\t%d\t%d\n", n, strtonum("0x" v), strtonum("0x" p) }' "$INPUT_DEVICES"
}

# ra_cfg_get <retroarch.cfg> <key> - a setting's value, if set
ra_cfg_get() { [ -f "$1" ] && sed -n "s/^$2 *= *\"\\(.*\\)\"\$/\\1/p" "$1" | tail -n1; }

# ra_dirs <RetroArch path> - sets RA_CFG (its retroarch.cfg), RA_AUTOCONF
# (where it reads controller profiles) and RA_PADDRV (its joypad driver)
ra_dirs() {
    local home="$HOME" dir v
    case "$1" in
        *org.libretro.RetroArch*) dir="$HOME/.var/app/org.libretro.RetroArch/config/retroarch" ;;
        *) if [ -d "$1.home" ] || [ "$1" = "$APP_DIR/$RA_NAME" ]; then
               home="$1.home"; dir="$home/.config/retroarch"   # the AppImage's portable home
           else dir="${XDG_CONFIG_HOME:-$HOME/.config}/retroarch"; fi ;;
    esac
    RA_CFG="$dir/retroarch.cfg"
    v="$(ra_cfg_get "$RA_CFG" joypad_autoconfig_dir)"
    case "$v" in
        "~/"*) RA_AUTOCONF="$home/${v#\~/}" ;;
        /*)    RA_AUTOCONF="$v" ;;
        *)     RA_AUTOCONF="$dir/autoconfig" ;;   # unset, "default" or relative to RetroArch's own folder
    esac
    RA_PADDRV="$(ra_cfg_get "$RA_CFG" input_joypad_driver)"; RA_PADDRV="${RA_PADDRV:-udev}"
}

# pad_profile <autoconfig dir> <driver> <name> <vendor> <product> - the
# profile RetroArch would pick (USB ids first, then the name)
pad_profile() {
    local d="$1/$2" f
    [ -d "$d" ] || return 1
    f="$(grep -lsE "^input_vendor_id *= *\"$4\"" "$d"/*.cfg | xargs -r -d '\n' grep -lsE "^input_product_id *= *\"$5\"" | head -n1)"
    [ -n "$f" ] || f="$(grep -lsF "input_device = \"$3\"" "$d"/*.cfg | head -n1)"
    [ -n "$f" ] && printf '%s\n' "$f"
}

# pad_report <autoconfig dir> <driver> - each connected controller, and
# whether RetroArch has a profile for it; 1 when one hasn't
pad_report() {
    local name v p f label miss=0 n=0
    while IFS=$'\t' read -r name v p; do
        [ -n "$name" ] || continue
        n=$((n + 1))
        if f="$(pad_profile "$1" "$2" "$name" "$v" "$p")"; then
            label="$(ra_cfg_get "$f" input_device_display_name)"
            echo "    Controller: $name - mapped ($2/$(basename "$f")${label:+: $label})"
        else
            miss=1
            echo "    Controller: $name (USB $(printf '%04x:%04x' "$v" "$p")) - no profile for RetroArch's $2 driver: map it once in RetroArch (Settings > Input > RetroPad Binds > Port 1 Controls > Set All Controls, then Save Controller Profile)"
        fi
    done < <(controllers)
    [ "$n" -gt 0 ] || echo "    No game controller connected right now (plug it in and run this again to check it)."
    return "$miss"
}

# pad_settings - RetroArch settings that would keep controllers from working
pad_settings() {
    [ "$(ra_cfg_get "$RA_CFG" input_autodetect_enable)" != false ] \
        || echo "    Note: controller autoconfiguration is off in $(esde_tilde "$RA_CFG"): turn on Settings > Input > Auto-Configure (or set input_autodetect_enable = \"true\" while RetroArch is closed)." >&2
    case "$RA_PADDRV" in
        null|"") echo "    Note: RetroArch's joypad driver is \"$RA_PADDRV\": choose udev in Settings > Drivers > Controller." >&2 ;;
        udev|sdl2|sdl3|linuxraw) ;;
        *) echo "    Note: RetroArch's joypad driver is \"$RA_PADDRV\"; Curator installs profiles for udev, sdl2, sdl3 and linuxraw." >&2 ;;
    esac
}

# pad_setup <RetroArch path> - installs or refreshes the controller
# profiles where that RetroArch reads them, then reports the controllers
pad_setup() {
    local f bad=0 n
    ra_dirs "$1"
    echo "    Controller profiles: $(esde_tilde "$RA_AUTOCONF") (RetroArch's $RA_PADDRV driver)"
    if [ "$DRY" -eq 1 ]; then
        say "download $AUTOCONFIG_URL (libretro's controller profiles) and add the Linux ones to $(esde_tilde "$RA_AUTOCONF")"
    else
        safe_url "$AUTOCONFIG_URL" || { echo "    Unexpected address: $AUTOCONFIG_URL" >&2; return 1; }
        rm -rf "$TMPD/ac" "$TMPD/ac.zip"; mkdir -p "$TMPD/ac"
        curl -fsSL -m 300 --max-filesize 50000000 -o "$TMPD/ac.zip" "$AUTOCONFIG_URL" || { echo "    Couldn't download the controller profiles ($AUTOCONFIG_URL)." >&2; return 1; }
        # (unzip's patterns: only the Linux drivers' .cfg files)
        local -a pats=(); for f in $PAD_DRIVERS; do pats+=("$f/*.cfg"); done
        unzip -q -o "$TMPD/ac.zip" "${pats[@]}" -d "$TMPD/ac" 2>/dev/null
        rm -f "$TMPD/ac.zip"
        # each must be a plain profile: comments, input_* settings (quoted
        # or a bare word, maybe a trailing comment), and SDL's controller
        # database lines (GUID,name,mapping...)
        local ok='^[[:space:]]*(#.*|input_[A-Za-z0-9_]+[[:space:]]*=[[:space:]]*("[^"]*"|[A-Za-z0-9_.+~-]+)[[:space:]]*(#.*)?|([0-9a-fA-F]{32}|xinput),[^"`$;|&<>]*)?'$'\r''?$'
        while IFS= read -r -d '' f; do
            if [ -L "$f" ] || grep -qvE "$ok" "$f"; then
                rm -f "$f"; bad=$((bad + 1))
            fi
        done < <(find "$TMPD/ac" -type f -print0)
        find "$TMPD/ac" ! -type d ! -name '*.cfg' -delete
        n="$(find "$TMPD/ac" -type f | wc -l)"
        [ "$n" -gt 0 ] || { echo "    The download held no controller profiles for Linux." >&2; return 1; }
        [ "$bad" -eq 0 ] || echo "    Skipped $bad file(s) that aren't plain controller profiles." >&2
        make_dir "$RA_AUTOCONF" RETROARCH && place_tree "$TMPD/ac" "$RA_AUTOCONF" || { echo "    Couldn't write to $(esde_tilde "$RA_AUTOCONF")." >&2; return 1; }
        rm -rf "$TMPD/ac"
        echo "    Installed $n controller profiles (RetroArch picks one by itself when a controller is plugged in)."
    fi
    pad_settings
    if [ "$DRY" -eq 1 ]; then return 0; fi
    pad_report "$RA_AUTOCONF" "$RA_PADDRV" || true
    pgrep -x retroarch > /dev/null 2>&1 && echo "    RetroArch is running: restart it (or unplug and plug in the controller) to pick up the profiles."
    return 0
}

# controllers_cmd [setup] - the controllers connected now and whether the
# RetroArch ES-DE runs maps them; "setup" installs the profiles first
controllers_cmd() {
    local ra
    ra="$(find_emulator RETROARCH)" || { echo "RetroArch isn't installed (set up a system that uses it first)."; ra=""; }
    if [ "${ARGS[0]:-}" = setup ]; then
        [ -n "$ra" ] || { rc=1; return; }
        echo "==> RetroArch controllers ($(esde_tilde "$ra"))"
        pad_setup "$ra" || rc=1
        return
    fi
    if [ -z "$ra" ]; then
        controllers | while IFS=$'\t' read -r n v p; do echo "    Controller: $n"; done
        return
    fi
    ra_dirs "$ra"
    echo "RetroArch: $(esde_tilde "$ra"); controller profiles in $(esde_tilde "$RA_AUTOCONF") ($RA_PADDRV driver)"
    pad_settings
    pad_report "$RA_AUTOCONF" "$RA_PADDRV" || echo "  (esde-emulators.sh controllers setup installs libretro's controller profiles)"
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

# how_to_get <NAME> - sets HOW: how Curator would install a missing
# emulator (download, package, flatpak, or "" when it can't); HOW_WHAT
# names the package or Flatpak app. Not for RetroArch.
how_to_get() {
    local p id
    HOW=""; HOW_WHAT=""
    reg "$1"
    if [ -n "$R_API" ]; then HOW=download; return 0; fi
    pkg_detect || true
    if [ -n "$PKG" ] && p="$(reg_package)" && pkg_available "$p"; then HOW=package; HOW_WHAT="$p"; return 0; fi
    id="$(flatpak_id "$1")"
    if [ -n "$id" ] && has_flatpak; then HOW=flatpak; HOW_WHAT="$id"; return 0; fi
    return 1
}

# setup_emulator <NAME> <system> [<RetroArch core file>] - an emulator
# you have is used as it is; else Curator gets it: the download in
# emulators.tsv, else the distribution's package it names, else the
# Flatpak ES-DE's find rules name.
setup_emulator() {
    local found mine id
    if [ "$1" = RETROARCH ]; then setup_retroarch "${3:--}"; return; fi
    found="$(find_emulator "$1")"; mine="$(ours "$1")"
    if [ -n "$found" ] && [ "$found" != "$mine" ]; then
        echo "    Found $1: $(esde_tilde "$found") (yours: used as it is)"
    elif [ -n "$mine" ] || { how_to_get "$1" && [ "$HOW" = download ]; }; then
        install_latest "$1" || { rc=1; return 1; }
    elif [ "$HOW" = package ]; then
        echo "    $1 isn't installed: using the system's package ($HOW_WHAT)."
        pkg_install "$HOW_WHAT" || { rc=1; return 1; }
    elif [ "$HOW" = flatpak ]; then
        echo "    $1 isn't installed: using its Flatpak ($HOW_WHAT)."
        flatpak_install "$HOW_WHAT" || { rc=1; return 1; }
    else
        reg "$1"; id="$(flatpak_id "$1")"
        echo "    $1 isn't installed, and Curator has no download or package for it: install it yourself$([ -n "$R_HOME" ] && echo " ($R_HOME)")$([ -n "$id" ] && echo ", or install flatpak so Curator can get $id from Flathub"). ES-DE looks for it in: $(static_dirs "$1" | grep -v flatpak | head -n 3 | tr '\n' ' ')" >&2
        rc=1; return 1
    fi
    if [ "$DRY" -eq 0 ] && [ -z "$(find_emulator "$1")" ]; then echo "    ES-DE still wouldn't find $1." >&2; rc=1; fi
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
        path="$(find_emulator "$name")"
        if [ -n "$path" ] && [ "$path" = "$(ours "$name")" ]; then state=curator
        elif [ -n "$path" ]; then state=found
        else state=missing; fi
        # how Curator would get it (asked only when it's missing)
        HOW=""; HOW_WHAT=""
        if [ "$state" != missing ]; then
            reg "$name" && [ -n "$R_API" ] && HOW=download
        elif [ "$name" = RETROARCH ]; then
            if [ "$ARCH" = x86_64 ] && ra_unpacker > /dev/null; then HOW=appimage
            elif pkg_detect && pkg_available retroarch; then HOW=package; HOW_WHAT=retroarch; fi
        else
            how_to_get "$name"
        fi
        known=no; [ -n "$HOW" ] && known=yes
        reg "$name" || true
        if [ "$TSV" -eq 1 ]; then
            printf 'EMU\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sys" "$name" "$label" "$state" "${path:--}" "$known" "$([ "$name" = "$def" ] && echo yes || echo no)" "${HOW:--}${HOW_WHAT:+:$HOW_WHAT}"
        else
            printf '  %s %-9s %s\n' "$([ "$name" = "$def" ] && echo '*' || echo ' ')" "$name" "$(case "$state" in
                curator) echo "installed by Curator: $(esde_tilde "$path")" ;;
                found)   echo "installed: $(esde_tilde "$path")" ;;
                missing) case "$HOW" in
                             download) echo "not installed (Curator can download it)" ;;
                             appimage) echo "not installed (Curator can install it: AppImage, or the system's package)" ;;
                             package)  echo "not installed (Curator can install the $PKG package $HOW_WHAT)" ;;
                             flatpak)  echo "not installed (Curator can install its Flatpak, $HOW_WHAT)" ;;
                             *)        echo "not installed (install it yourself${R_HOME:+: $R_HOME})" ;;
                         esac ;;
            esac)"
        fi
    done < <(emus_of "$info")
}

setup_one() {
    local sys="$1" folder="$2" info="$3" emu games label core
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
    core="$(awk -F'\t' -v e="$emu" '$1 == "CMD" && $3 == e { print $4; exit }' <<< "$info")"
    echo "==> $sys: $label$([ -z "$WANT" ] && echo " (ES-DE's default)")"
    setup_emulator "$emu" "$sys" "$core"
}

# ---------------------------------------------------------------- main

[ "$DRY" -eq 1 ] && [ "$CMD" != status ] && echo "Dry run: nothing will be changed."
command -v jq >/dev/null || { echo "jq is needed." >&2; exit 1; }
esde_resources || exit 1
[ "$TSV" -eq 1 ] || [ "$CMD" = update ] || [ "$CMD" = controllers ] || echo "ES-DE's system list: $RES_FROM"
case "$CMD" in
    status|setup)
        [ "${#ARGS[@]}" -gt 0 ] || { echo "Name at least one system, e.g. switch=~/Games/Switch." >&2; exit 1; }
        if [ "$CMD" = status ]; then for_systems status_one
        else command -v curl >/dev/null || { echo "curl is needed." >&2; exit 1; }; for_systems setup_one; fi ;;
    controllers) controllers_cmd ;;
    update)
        m="$(esde_manifest)"
        names="$( [ -f "$m" ] && awk -F'\t' '$1 == "emulator" && !s[$3]++ { print $3 }' "$m")"
        [ -n "$names" ] || { echo "No emulators downloaded by Curator."; exit 0; }
        for n in $names; do
            echo "==> $n"
            if [ -z "$(ours "$n")" ]; then echo "    Curator's copy is gone (setup downloads it again): skipped"; continue; fi
            if [ "$n" = RETROARCH ]; then ra_appimage || rc=1; continue; fi
            install_latest "$n" || rc=1
        done ;;
esac
[ "$CMD" = status ] || { [ "$CMD" = controllers ] && [ "${ARGS[0]:-}" != setup ]; } || { [ "$rc" -eq 0 ] && echo "Done$([ "$DRY" -eq 1 ] && echo " (dry run)")." || echo "Finished with problems (see above)."; }
exit "$rc"
