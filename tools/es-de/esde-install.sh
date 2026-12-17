#!/usr/bin/env bash
# esde-install.sh - installs or updates ES-DE (EmulationStation Desktop
# Edition) and puts emulator AppImages where ES-DE finds them.
#
# Usage: esde-install.sh [-n] [-d <app dir>] [--release <url>] [--no-esde]
#                        [--emulator <AppImage>]... [--move]
#
# ES-DE: reads ES-DE's own latest_release.json, downloads the Linux AppImage
# for this machine (x86-64 or aarch64) into the app folder (default
# ~/Applications, where ES-DE's emulator search also looks), checks its MD5
# and makes it executable. An up-to-date copy (same MD5) is left alone.
#
# Emulators: each --emulator AppImage is linked into the app folder (or
# moved there with --move) and made executable, so ES-DE's find rules see
# it, e.g. ~/Applications/Eden*.AppImage for the Nintendo Switch.
#
# Everything it adds is recorded so esde-uninstall.sh can remove it again.
#
#   -n           dry run: say what would happen, change nothing
#   -d <dir>     app folder (default ~/Applications)
#   --release    release info URL (default ES-DE's latest_release.json)
#   --no-esde    don't install ES-DE, only handle --emulator files
#   --emulator   an emulator AppImage to link into the app folder
#   --move       move emulator AppImages instead of linking them
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

RELEASE_URL="https://gitlab.com/es-de/emulationstation-de/-/raw/master/latest_release.json"
APP_DIR="$HOME/Applications"
DRY=0; ESDE=1; MOVE=0
EMULATORS=()

usage() {
    sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -d) APP_DIR="$2"; shift 2 ;;
        --release) RELEASE_URL="$2"; shift 2 ;;
        --no-esde) ESDE=0; shift ;;
        --emulator) EMULATORS+=("$2"); shift 2 ;;
        --move) MOVE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done
APP_DIR="$(esde_expand "$APP_DIR")"
rc=0

do_run() {   # do_run <description> <command...>
    if [ "$DRY" -eq 1 ]; then echo "  would: $1"; return 0; fi
    shift
    "$@"
}

install_esde() {
    local json pkg url file md5 version target have tmp
    case "$(uname -m)" in
        x86_64)  pkg=LinuxAppImage ;;
        aarch64) pkg=LinuxAArch64AppImage ;;
        *) echo "ES-DE has no AppImage for $(uname -m)." >&2; return 1 ;;
    esac
    command -v curl >/dev/null || { echo "curl is needed to download ES-DE." >&2; return 1; }
    command -v jq >/dev/null || { echo "jq is needed to read ES-DE's release information." >&2; return 1; }
    echo "==> Checking the latest ES-DE release"
    json="$(curl -fsSL "$RELEASE_URL")" || { echo "Couldn't download $RELEASE_URL" >&2; return 1; }
    version="$(jq -r '.stable.version // empty' <<< "$json")"
    read -r file url md5 < <(jq -r --arg p "$pkg" \
        '.stable.packages[] | select(.name == $p) | "\(.filename) \(.url) \(.md5)"' <<< "$json")
    if [ -z "${url:-}" ] || [ -z "${file:-}" ]; then
        echo "No $pkg package in the release information." >&2; return 1
    fi
    [[ "$file" == */* || "$file" == .* ]] && { echo "Unexpected file name in the release information: $file" >&2; return 1; }
    target="$APP_DIR/$file"
    echo "    ES-DE $version: $file"
    if [ -f "$target" ]; then
        have="$(md5sum "$target" | cut -d' ' -f1)"
        if [ "$have" = "$md5" ]; then
            echo "    Already installed and up to date: $(esde_tilde "$target")"
            return 0
        fi
        echo "    Installed copy differs from $version: it will be replaced"
    fi
    if [ "$DRY" -eq 1 ]; then
        echo "  would: download $url"
        echo "  would: check MD5 $md5 and install to $(esde_tilde "$target")"
        return 0
    fi
    mkdir -p "$APP_DIR"
    tmp="$target.part"
    echo "==> Downloading $url"
    curl -fL --progress-bar -o "$tmp" "$url" || { rm -f "$tmp"; echo "Download failed." >&2; return 1; }
    have="$(md5sum "$tmp" | cut -d' ' -f1)"
    if [ "$have" != "$md5" ]; then
        rm -f "$tmp"
        echo "MD5 mismatch (got $have, expected $md5): download discarded." >&2
        return 1
    fi
    chmod +x "$tmp" && mv -f "$tmp" "$target"
    manifest_add appimage "$target"
    echo "    Installed: $(esde_tilde "$target") (MD5 OK)"
}

link_emulator() {
    local src="$1" target
    src="$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")"
    if [ ! -f "$src" ]; then echo "    Not found: $1" >&2; return 1; fi
    case "${src,,}" in *.appimage) ;; *) echo "    Not an AppImage: $src" >&2; return 1 ;; esac
    target="$APP_DIR/$(basename "$src")"
    if [ "$(readlink -f "$target" 2>/dev/null)" = "$src" ]; then
        echo "    Already in place: $(esde_tilde "$target")"
        [ -x "$src" ] || do_run "make $(basename "$src") executable" chmod +x "$src"
        return 0
    fi
    if [ -e "$target" ] || [ -L "$target" ]; then
        echo "    Skipped: $(esde_tilde "$target") already exists (a different file)" >&2
        return 1
    fi
    [ "$DRY" -eq 1 ] || mkdir -p "$APP_DIR"
    if [ "$MOVE" -eq 1 ]; then
        do_run "move $(esde_tilde "$src") to $(esde_tilde "$target")" mv -n "$src" "$target" || return 1
        do_run "make it executable" chmod +x "$target"
        [ "$DRY" -eq 1 ] || manifest_add moved "$target" "$src"
    else
        do_run "link $(esde_tilde "$target") -> $(esde_tilde "$src")" ln -s "$src" "$target" || return 1
        [ -x "$src" ] || do_run "make $(basename "$src") executable" chmod +x "$src"
        [ "$DRY" -eq 1 ] || manifest_add link "$target" "$src"
    fi
    [ "$DRY" -eq 1 ] || echo "    $([ "$MOVE" -eq 1 ] && echo Moved || echo Linked): $(esde_tilde "$target")"
}

[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be changed."
if [ "$ESDE" -eq 1 ]; then install_esde || rc=1; fi
if [ "${#EMULATORS[@]}" -gt 0 ]; then
    echo "==> Emulators"
    for e in "${EMULATORS[@]}"; do link_emulator "$e" || rc=1; done
fi
if [ "$rc" -eq 0 ]; then echo "Done$([ "$DRY" -eq 1 ] && echo " (dry run)")."
else echo "Finished with problems (see above)."; fi
exit "$rc"
