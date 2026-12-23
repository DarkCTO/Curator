#!/usr/bin/env bash
# esde-roms.sh - fills ES-DE's ROM folder with one entry per game, made
# from your game folders without changing them.
#
# Usage: esde-roms.sh [-n] [-r <rom dir>] [-H <ES-DE data dir>] [-m merge|base]
#                     [-c <cache dir>] [--from <scan>] [--tool <tui.sh>]
#                     <system>=<folder>...
#        esde-roms.sh [-n] [-r <rom dir>] [-H <ES-DE data dir>] -u <system>...
#
# ES-DE lists every file in <rom dir>/<system>. Your game folder holds
# updates and DLC too, which can't be started on their own, so instead of
# pointing ES-DE at it, <rom dir>/<system> becomes a folder Curator manages,
# with one entry per game (games without a base game aren't listed). The
# games come from a scan by the Curator tool for the system (the tool whose
# tui.sh says "# curator-esde-system: <system>"). Your files and folders are
# only read.
#
#   merge mode (default): each entry is a small launcher script
#     ("<Game> [TITLEID].sh"). Started from ES-DE, it gets one playable file
#     from the game tool (for the Switch: base, update and DLC merged once
#     into <cache dir>/<system>/ and reused until the files change) and
#     starts the emulator on it (esde-launch.sh). ES-DE is told to run these
#     launchers with a <system> entry in <ES-DE data
#     dir>/custom_systems/es_systems.xml (other entries there are kept).
#   base mode: each entry is a link to the game's base file. It starts
#     instantly, without the update or DLC.
#   launchers: a tool whose games start themselves (its tui.sh says
#     "# curator-esde-launchers: yes"; an eXo converter's games, each a
#     script starting it in rust-dos) gets one link per game to its script,
#     and a <system> entry in custom_systems/es_systems.xml that runs it.
#   a system no Curator tool handles yet (e.g. nes, found by the Other
#     systems tool): <rom dir>/<system> becomes a link to its games folder,
#     which ES-DE lists as it is (an empty folder there is replaced; one
#     with other files is left alone).
#
# Running it again updates the entries: new games are added, entries for
# games that are gone are removed, and the rest are rewritten. Files in the
# folder that Curator didn't make are left alone. The ROM folder is saved as
# ES-DE's ROMDirectory setting. Every change is recorded so that
# esde-uninstall.sh can undo it; -u <system> undoes it for one system.
#
#   -n          dry run: say what would happen, change nothing
#   -r <dir>    ROM folder (default: ES-DE's current setting, else ~/ROMs)
#   -H <dir>    ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   -m <mode>   merge (default) or base
#   -c <dir>    cache folder for merged games (default
#               ${XDG_CACHE_HOME:-~/.cache}/curator/es-de)
#   --from <f>  use a saved scan (Curator's --scan format) instead of
#               running the tool
#   --tool <f>  the game tool's tui.sh (default: found by its header)
#   -u          remove Curator's entries for the given systems
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

DRY=0; UNLINK=0; ROM_DIR=""; HOME_DIR="$(esde_home)"; MODE=merge
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/curator/es-de"; FROM=""; TOOL=""
MARKER=".curator-entries"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -r) ROM_DIR="$2"; shift 2 ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        -m) MODE="$2"; shift 2 ;;
        -c) CACHE_DIR="$2"; shift 2 ;;
        --from) FROM="$2"; shift 2 ;;
        --tool) TOOL="$2"; shift 2 ;;
        -u) UNLINK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ "${#ARGS[@]}" -gt 0 ] || { usage >&2; exit 1; }
case "$MODE" in merge|base) ;; *) echo "Mode must be merge or base: $MODE" >&2; exit 1 ;; esac
HOME_DIR="$(esde_expand "$HOME_DIR")"
SETTINGS="$HOME_DIR/settings/es_settings.xml"
CUSTOM="$HOME_DIR/custom_systems/es_systems.xml"
[ -n "$ROM_DIR" ] || ROM_DIR="$(esde_rom_dir "$SETTINGS")"
ROM_DIR="$(esde_expand "$ROM_DIR")"; ROM_DIR="${ROM_DIR%/}"
CACHE_DIR="$(esde_expand "$CACHE_DIR")"; CACHE_DIR="${CACHE_DIR%/}"

say() { if [ "$DRY" -eq 1 ]; then echo "  would: $*"; else echo "  $*"; fi; }
act() { [ "$DRY" -eq 1 ] || "$@"; }
record() { [ "$DRY" -eq 1 ] || manifest_add "$@"; }
valid_system() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; }
rc=0

# ours <file> - an entry Curator made (a link, or a launcher it wrote).
ours() { [ -L "$1" ] || { [ -f "$1" ] && head -n 3 "$1" 2>/dev/null | grep -q '^# curator-entry:'; }; }

# legacy_link <path> - <path> is a whole-folder link an older version of
# this script made (recorded in the manifest).
legacy_link() {
    [ -L "$1" ] && [ -f "$(esde_manifest)" ] && awk -F'\t' -v p="$1" '$1 == "romlink" && $2 == p { f = 1 } END { exit !f }' "$(esde_manifest)"
}

# remove_override <system>
remove_override() {
    if [ "$(esde_override_state "$CUSTOM" "$1")" = curator ]; then
        say "remove Curator's $1 entry from $(esde_tilde "$CUSTOM")"
        if [ "$DRY" -eq 0 ]; then
            esde_override_remove "$CUSTOM" "$1"
            if esde_override_empty "$CUSTOM" && grep -qxF $'customfile\t'"$CUSTOM" "$(esde_manifest)" 2>/dev/null; then
                rm -f "$CUSTOM"; manifest_remove customfile "$CUSTOM"
            fi
            manifest_remove customsys "$CUSTOM:$1"
        fi
    fi
}

# clear_system <dir> - removes the entries Curator made and its marker.
clear_system() {
    local d="$1" f n=0
    while IFS= read -r -d '' f; do
        ours "$f" || continue
        act rm -f "$f"; n=$((n + 1))
    done < <(find "$d" -mindepth 1 -maxdepth 1 \( -type f -o -type l \) -print0)
    act rm -f "$d/$MARKER"
    if [ "$DRY" -eq 0 ] && rmdir "$d" 2>/dev/null; then
        echo "  removed $n entr$([ "$n" -eq 1 ] && echo y || echo ies) and the folder $(esde_tilde "$d")"
    else
        say "remove $n entr$([ "$n" -eq 1 ] && echo y || echo ies) from $(esde_tilde "$d")$([ "$DRY" -eq 0 ] && echo " (folder kept: other files are in it)")"
    fi
}

# link_system <system> <games folder> <ROM folder's system folder> - for a
# system no Curator tool handles: ES-DE gets the games folder as it is, as
# a link (ES-DE lists its files itself).
link_system() {
    local sys="$1" src="$2" d="$3" n
    n="$(find -L "$src" -mindepth 1 -type f ! -name '.*' 2>/dev/null | wc -l)"
    if [ -L "$d" ]; then
        if [ "$(readlink -f "$d")" = "$src" ] && legacy_link "$d"; then
            echo "  link $sys -> $(esde_tilde "$src"): already there ($n file(s))"
            remove_override "$sys"; return 0
        fi
        legacy_link "$d" || { echo "  $(esde_tilde "$d") is a link Curator didn't make: left alone" >&2; return 1; }
        say "point the link $sys to $(esde_tilde "$src") (was $(esde_tilde "$(readlink "$d")"))"
        act rm -f "$d"; [ "$DRY" -eq 1 ] || manifest_remove romlink "$d"
    elif [ -d "$d" ] && [ -f "$d/$MARKER" ]; then
        say "replace Curator's entries in $(esde_tilde "$d") with a link"
        clear_system "$d"; [ "$DRY" -eq 1 ] || manifest_remove romsys "$d"
        [ "$DRY" -eq 1 ] || [ ! -e "$d" ] || { echo "  $(esde_tilde "$d") still holds other files: left alone" >&2; return 1; }
    elif [ -d "$d" ] && [ -z "$(find "$d" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        say "replace the empty folder $(esde_tilde "$d") with a link"
        act rmdir "$d"
    elif [ -e "$d" ]; then
        echo "  $(esde_tilde "$d") already has files that aren't Curator's: left alone" >&2
        echo "  (move them into $(esde_tilde "$src"), or point ES-DE at another ROM folder)" >&2
        return 1
    fi
    say "link $sys -> $(esde_tilde "$src") ($n file(s); no Curator tool for $sys yet, so ES-DE lists the folder as it is)"
    if [ "$DRY" -eq 0 ]; then
        ln -s "$src" "$d" && manifest_add romlink "$d" "$src" || return 1
    fi
    remove_override "$sys"
}

[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be changed."
echo "==> ROM folder: $(esde_tilde "$ROM_DIR")"

if [ "$UNLINK" -eq 1 ]; then
    for sys in "${ARGS[@]}"; do
        valid_system "$sys" || { echo "  Not a system name: $sys" >&2; rc=1; continue; }
        d="$ROM_DIR/$sys"
        if legacy_link "$d"; then
            say "remove link $sys -> $(esde_tilde "$(readlink "$d")")"
            act rm -f "$d"; [ "$DRY" -eq 1 ] || manifest_remove romlink "$d"
        elif [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/$MARKER" ]; then
            clear_system "$d"; [ "$DRY" -eq 1 ] || manifest_remove romsys "$d"
        elif [ -e "$d" ]; then
            echo "  $sys: $(esde_tilde "$d") isn't Curator's: left alone" >&2; rc=1
        else
            echo "  $sys: nothing to remove"
        fi
        remove_override "$sys"
    done
    exit "$rc"
fi

if [ ! -d "$ROM_DIR" ]; then
    say "create $(esde_tilde "$ROM_DIR")"; act mkdir -p "$ROM_DIR"
    record romdir "$ROM_DIR"
fi

for arg in "${ARGS[@]}"; do
    sys="${arg%%=*}"; src="${arg#*=}"
    if [ "$sys" = "$arg" ] || ! valid_system "$sys"; then
        echo "  Expected <system>=<folder>, got: $arg" >&2; rc=1; continue
    fi
    src="$(esde_expand "$src")"
    [ -d "$src" ] || { echo "  $sys: folder not found: $src" >&2; rc=1; continue; }
    src="$(cd "$src" && pwd -P)"
    d="$ROM_DIR/$sys"
    echo "==> $sys: games from $(esde_tilde "$src")"
    case "$src/" in "$(readlink -f "$ROM_DIR")/$sys/"*)
        echo "  $(esde_tilde "$src") is inside the ROM folder's $sys folder: choose your games folder instead" >&2; rc=1; continue ;;
    esac
    # the game tool and its scan
    tool="$TOOL"
    [ -n "$tool" ] || tool="$(esde_find_tool "$sys")" || tool=""
    scan="$(mktemp)"
    if [ -n "$FROM" ]; then cp "$FROM" "$scan"
    elif [ -n "$tool" ]; then
        bash "$tool" --scan "$src" > "$scan" || { echo "  The scan failed." >&2; rm -f "$scan"; rc=1; continue; }
    else
        rm -f "$scan"
        link_system "$sys" "$src" "$d" || rc=1
        continue
    fi
    mode="$MODE"
    # a tool whose games are launchers (eXo games): one link to each, and
    # ES-DE told to run them
    launchers=0
    if [ -n "$tool" ] && grep -q '^# curator-esde-launchers: *yes' "$tool" 2>/dev/null; then
        launchers=1; mode=base
        if [ "$(esde_override_state "$CUSTOM" "$sys")" = other ]; then
            echo "  $(esde_tilde "$CUSTOM") already has your own $sys entry: ES-DE will start the games with it, not Curator's launchers" >&2
            launchers=0
        fi
    fi
    if [ "$mode" = merge ] && ! esde_override "$sys" >/dev/null; then
        echo "  $sys games are one file each: one link per game"; mode=base
    fi
    if [ "$mode" = merge ] && [ "$(esde_override_state "$CUSTOM" "$sys")" = other ]; then
        echo "  $(esde_tilde "$CUSTOM") already has your own $sys entry, so ES-DE couldn't run Curator's launchers: using base mode" >&2
        mode=base
    fi

    if [ "$mode" = merge ] && [ -z "$tool" ]; then
        echo "  No Curator tool for $sys to merge with: using base mode"; mode=base
    fi
    tool="$(readlink -f "$tool" 2>/dev/null || true)"

    # the system folder: Curator's own, never your files
    if legacy_link "$d"; then
        say "replace the old link $sys -> $(esde_tilde "$(readlink "$d")") with a folder of entries"
        act rm -f "$d"; [ "$DRY" -eq 1 ] || manifest_remove romlink "$d"
    elif [ -L "$d" ]; then
        echo "  $(esde_tilde "$d") is a link Curator didn't make: left alone" >&2; rm -f "$scan"; rc=1; continue
    elif [ -d "$d" ] && [ ! -f "$d/$MARKER" ] \
        && [ -n "$(find "$d" -mindepth 1 -maxdepth 1 ! -name systeminfo.txt -print -quit)" ]; then
        echo "  $(esde_tilde "$d") already has files that aren't Curator's: left alone" >&2
        echo "  (move them into your games folder, or point ES-DE at another ROM folder)" >&2
        rm -f "$scan"; rc=1; continue
    fi
    [ -d "$d" ] && [ ! -L "$d" ] || say "create $(esde_tilde "$d")"
    act mkdir -p "$d"
    record romsys "$d"

    # the games: one entry each
    declare -A NAME=() FILES=() FSUM=() WANT=() TAKEN=() FILTERED=()
    ORDER=()
    while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
            GROUP) ORDER+=("$a"); NAME[$a]="$(sed -E 's/ \[[0-9A-Fa-f]{16}\]$//' <<< "$b")" ;;
            FILE)  esde_filtered "$b" "$src" && { FILTERED[$a]=1; continue; }   # filtered out: not for front ends
                   FILES[$a]+="$b"$'\n'; FSUM[$b]="$c" ;;
        esac
    done < "$scan"
    rm -f "$scan"
    index="$(mktemp)"
    added=0; updated=0; nobase=0; nfilt=0
    for id in "${ORDER[@]}"; do
        [ -z "${FILES[$id]:-}" ] && [ -n "${FILTERED[$id]:-}" ] && { nfilt=$((nfilt + 1)); continue; }
        mapfile -t files < <(printf '%s' "${FILES[$id]}")
        bases=(); prim=""
        for f in "${files[@]}"; do esde_is_base "${FSUM[$f]}" && bases+=("$f"); done
        if [ "${#bases[@]}" -eq 0 ]; then nobase=$((nobase + 1)); continue; fi
        for f in "${bases[@]}"; do [[ "${FSUM[$f]}" == *Update* ]] && { prim="$f"; break; }; done
        if [ -z "$prim" ]; then
            if [[ "${FSUM[${bases[0]}]}" == Base\ v* ]]; then
                prim="$(for f in "${bases[@]}"; do v="${FSUM[$f]#Base v}"; printf '%s\t%s\n' "${v%%[ +]*}" "$f"; done \
                        | sort -t$'\t' -k1,1nr | head -n1 | cut -f2)"
            else
                prim="${bases[0]}"   # the tool lists a game's best file first
            fi
        fi
        # "<name> [TITLEID]" for the Switch; just the name otherwise (as ES-DE
        # and scrapers expect), " (2)" etc. when two games share it
        if esde_is_titleid "$id"; then base="$(esde_safe_name "${NAME[$id]}") [${id^^}]"
        else
            base="$(esde_safe_name "${NAME[$id]}")"
            local_n=2; b0="$base"
            while [ -n "${TAKEN[$base]:-}" ]; do base="$b0 ($local_n)"; local_n=$((local_n + 1)); done
        fi
        TAKEN[$base]=1
        if [ "$mode" = base ]; then
            ext="${prim##*.}"; entry="$base.${ext,,}"
        else
            entry="$base.sh"
        fi
        WANT[$entry]=1
        printf '%s\t%s\t%s\n' "$entry" "$id" "${NAME[$id]}" >> "$index"
        target="$d/$entry"
        if [ -e "$target" ] || [ -L "$target" ]; then
            ours "$target" || { echo "  $entry exists and isn't Curator's: left alone" >&2; rc=1; continue; }
            updated=$((updated + 1))
        else
            added=$((added + 1))
            [ "$DRY" -eq 1 ] && echo "  would add: $entry"
        fi
        [ "$DRY" -eq 1 ] && continue
        if [ "$mode" = base ]; then
            ln -sfn "$prim" "$target"
        else
            {
                printf '#!/usr/bin/env bash\n'
                printf '# curator-entry: %s\t%s\n' "$id" "${NAME[$id]}"
                printf '# Made by Curator (tools/es-de/esde-roms.sh) for ES-DE: starts %s with\n' "${NAME[$id]}"
                printf '# its base game, update and DLC merged. Curator rewrites this file; edits are lost.\n'
                printf '# Usage: %s [eden|ryujinx] | --prepare\n' "$entry"
                printf 'prep=(); [ "${1:-}" = --prepare ] && { prep=(--prepare); shift; }\n'
                printf 'exec bash %q "${prep[@]}" %q "${1:-eden}" %q %q' \
                    "$ESDE_TOOL_DIR/esde-launch.sh" "$sys" "$tool" "$CACHE_DIR/$sys"
                for f in "${files[@]}"; do printf ' %q' "$f"; done
                printf '\n'
            } > "$target.tmp" && chmod +x "$target.tmp" && mv -f "$target.tmp" "$target"
        fi
    done

    # entries for games that are gone (or from the other mode)
    removed=0
    while IFS= read -r -d '' f; do
        b="$(basename "$f")"
        [ -n "${WANT[$b]:-}" ] && continue
        ours "$f" || continue
        say "remove: $b"; act rm -f "$f"; removed=$((removed + 1))
    done < <(find "$d" -mindepth 1 -maxdepth 1 \( -type f -o -type l \) ! -name "$MARKER" -print0 2>/dev/null)
    if [ "$DRY" -eq 0 ]; then
        { printf '# Curator ES-DE entries: system=%s mode=%s source=%s\n' "$sys" "$mode" "$src"; cat "$index"; } > "$d/$MARKER"
    fi
    rm -f "$index"
    unset NAME FILES FSUM WANT TAKEN

    # how ES-DE starts them
    if [ "$launchers" -eq 1 ]; then
        if [ "$(esde_override_state "$CUSTOM" "$sys")" != curator ]; then
            say "add a $sys entry to $(esde_tilde "$CUSTOM") so ES-DE runs the game launchers"
        fi
        if [ "$DRY" -eq 0 ]; then
            [ -f "$CUSTOM" ] || manifest_add customfile "$CUSTOM"
            esde_override_write "$CUSTOM" "$sys" "$(esde_launcher_override "$sys")"
            manifest_add customsys "$CUSTOM:$sys"
        fi
    elif [ "$mode" = merge ]; then
        if [ "$(esde_override_state "$CUSTOM" "$sys")" != curator ]; then
            say "add a $sys entry to $(esde_tilde "$CUSTOM") so ES-DE runs the launchers"
        fi
        if [ "$DRY" -eq 0 ]; then
            [ -f "$CUSTOM" ] || manifest_add customfile "$CUSTOM"
            esde_override_write "$CUSTOM" "$sys"
            manifest_add customsys "$CUSTOM:$sys"
            manifest_add cache "$CACHE_DIR/$sys"
        fi
    else
        remove_override "$sys"
    fi
    echo "  $([ "$launchers" -eq 1 ] && echo "launchers" || echo "$mode mode"): ${#ORDER[@]} game(s): $added added, $updated updated, $removed removed$([ "$nobase" -eq 0 ] || echo ", $nobase without a base game not listed")$([ "$nfilt" -eq 0 ] || echo ", $nfilt filtered out")"
done

current="$(esde_setting_get "$SETTINGS" ROMDirectory 2>/dev/null || true)"
if [ -z "$current" ] || [ "$(esde_expand "$current")" != "$ROM_DIR" ]; then
    say "set ES-DE's ROMDirectory to $(esde_tilde "$ROM_DIR") in $(esde_tilde "$SETTINGS")"
    record setting "$SETTINGS" ROMDirectory "${current:--}"
    act esde_setting_set "$SETTINGS" string ROMDirectory "$(esde_tilde "$ROM_DIR")"
fi
exit "$rc"
