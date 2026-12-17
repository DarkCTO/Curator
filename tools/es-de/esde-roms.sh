#!/usr/bin/env bash
# esde-roms.sh - builds ES-DE's ROM folder out of links to your own game
# folders, so your files never move.
#
# Usage: esde-roms.sh [-n] [-r <rom dir>] [-H <ES-DE data dir>]
#                     <system>=<folder>... | -u <system>...
#
# ES-DE expects one ROM folder with a subfolder per system (switch, snes,
# ...). For each <system>=<folder>, <rom dir>/<system> becomes a symlink to
# <folder>. The ROM folder is saved as ES-DE's ROMDirectory setting in
# <ES-DE data dir>/settings/es_settings.xml (other settings are kept).
#
# An existing <system> link is repointed. An existing real folder is only
# replaced when it holds nothing but ES-DE's own systeminfo.txt (what
# "Create system directories" makes); anything else is left alone.
# Every change is recorded so esde-uninstall.sh can undo it.
#
#   -n         dry run: say what would happen, change nothing
#   -r <dir>   ROM folder (default: ES-DE's current setting, else ~/ROMs)
#   -H <dir>   ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   -u         remove the links for the given systems instead
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

DRY=0; UNLINK=0; ROM_DIR=""; HOME_DIR="$(esde_home)"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -r) ROM_DIR="$2"; shift 2 ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        -u) UNLINK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ "${#ARGS[@]}" -gt 0 ] || { usage >&2; exit 1; }
HOME_DIR="$(esde_expand "$HOME_DIR")"
SETTINGS="$HOME_DIR/settings/es_settings.xml"
[ -n "$ROM_DIR" ] || ROM_DIR="$(esde_rom_dir "$SETTINGS")"
ROM_DIR="$(esde_expand "$ROM_DIR")"
ROM_DIR="${ROM_DIR%/}"

say() { if [ "$DRY" -eq 1 ]; then echo "  would: $*"; else echo "  $*"; fi; }
act() { [ "$DRY" -eq 1 ] || "$@"; }

valid_system() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; }

# only_systeminfo <dir> - the folder is empty or holds only systeminfo.txt.
only_systeminfo() {
    [ -z "$(find "$1" -mindepth 1 -maxdepth 1 ! -name systeminfo.txt -print -quit 2>/dev/null)" ]
}

rc=0; changed=0
[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be changed."
echo "==> ROM folder: $(esde_tilde "$ROM_DIR")"

if [ "$UNLINK" -eq 1 ]; then
    for sys in "${ARGS[@]}"; do
        valid_system "$sys" || { echo "  Not a system name: $sys" >&2; rc=1; continue; }
        link="$ROM_DIR/$sys"
        if [ -L "$link" ]; then
            say "remove link $sys -> $(esde_tilde "$(readlink "$link")")"
            act rm -f "$link"; changed=$((changed + 1))
            [ "$DRY" -eq 1 ] || manifest_remove romlink "$link"
        elif [ -e "$link" ]; then
            echo "  $sys is a real folder, not a link: left alone" >&2; rc=1
        else
            echo "  $sys: no link"
        fi
    done
    echo "$changed link(s) $([ "$DRY" -eq 1 ] && echo "would be removed" || echo removed)."
    exit "$rc"
fi

if [ ! -d "$ROM_DIR" ]; then
    say "create $(esde_tilde "$ROM_DIR")"; act mkdir -p "$ROM_DIR"
    [ "$DRY" -eq 1 ] || manifest_add romdir "$ROM_DIR"
fi
for arg in "${ARGS[@]}"; do
    sys="${arg%%=*}"; dir="${arg#*=}"
    if [ "$sys" = "$arg" ] || ! valid_system "$sys"; then
        echo "  Expected <system>=<folder>, got: $arg" >&2; rc=1; continue
    fi
    dir="$(esde_expand "$dir")"
    if [ ! -d "$dir" ]; then echo "  $sys: folder not found: $dir" >&2; rc=1; continue; fi
    dir="$(cd "$dir" && pwd)"
    link="$ROM_DIR/$sys"
    case "$dir/" in "$ROM_DIR/$sys/"*)
        echo "  $sys: $(esde_tilde "$dir") is inside the ROM folder's $sys already: nothing to link"; continue ;;
    esac
    if [ -L "$link" ]; then
        if [ "$(readlink -f "$link")" = "$dir" ]; then
            echo "  $sys -> $(esde_tilde "$dir") (already linked)"; continue
        fi
        say "repoint $sys -> $(esde_tilde "$dir") (was $(esde_tilde "$(readlink "$link")"))"
        act ln -sfn "$dir" "$link"; changed=$((changed + 1))
        [ "$DRY" -eq 1 ] || manifest_add romlink "$link" "$dir"
    elif [ -d "$link" ]; then
        if only_systeminfo "$link"; then
            say "replace ES-DE's empty $sys folder with a link -> $(esde_tilde "$dir")"
            if [ "$DRY" -eq 0 ]; then
                rm -f "$link/systeminfo.txt" && rmdir "$link" && ln -s "$dir" "$link" \
                    || { echo "  $sys: couldn't replace the folder" >&2; rc=1; continue; }
                manifest_add romlink "$link" "$dir"
            fi
            changed=$((changed + 1))
        else
            echo "  $sys: $(esde_tilde "$link") is a real folder with files in it: left alone" >&2
            echo "        (move its files into $(esde_tilde "$dir") and remove it, then run this again)" >&2
            rc=1
        fi
    elif [ -e "$link" ]; then
        echo "  $sys: $(esde_tilde "$link") exists and isn't a folder: left alone" >&2; rc=1
    else
        say "link $sys -> $(esde_tilde "$dir")"
        act ln -s "$dir" "$link"; changed=$((changed + 1))
        [ "$DRY" -eq 1 ] || manifest_add romlink "$link" "$dir"
    fi
done

current="$(esde_setting_get "$SETTINGS" ROMDirectory 2>/dev/null || true)"
if [ "$(esde_expand "${current:-~/ROMs}")" != "$ROM_DIR" ] || [ -z "$current" ]; then
    say "set ES-DE's ROMDirectory to $(esde_tilde "$ROM_DIR") in $(esde_tilde "$SETTINGS")"
    [ "$DRY" -eq 1 ] || manifest_add setting "$SETTINGS" ROMDirectory "${current:--}"
    act esde_setting_set "$SETTINGS" string ROMDirectory "$(esde_tilde "$ROM_DIR")"
fi
echo "$changed link(s) $([ "$DRY" -eq 1 ] && echo "would change" || echo changed)."
exit "$rc"
