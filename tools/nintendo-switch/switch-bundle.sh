#!/usr/bin/env bash
# switch-bundle.sh - makes each Switch game a single executable for Linux:
# the game, the Eden emulator and your keys in one AppImage.
#
# Usage: switch-bundle.sh [options] <file-or-folder>...
#
# Like nes-bundler does for NES games: one file per game, e.g.
# "Mario Kart 8 Deluxe [0100152000022000][4.0.1][1].AppImage", that starts
# the game full screen when you run it - no emulator to install or set up.
# Inside it (a SquashFS image, written by lib/squashfs.sh, after an AppImage
# runtime):
#   AppRun            the start script
#   eden/             the Eden AppImage, as it is
#   game/<game>.nsp   the game: base, update and DLC merged (switch-merge.sh)
#                     when there's more than its base file
#   keys/             your prod.keys and title.keys
#   <game>.desktop, .DirIcon   for desktop integration
#
# Saves, settings and shader caches go in a folder next to the bundle
# ("<bundle>.data"); move the two together and your progress goes with
# them. The keys are copied there on start.
#
# The bundle holds your console keys and the game: it's for your own use;
# never share it.
#
# Each game found in the inputs (grouped by switch-scan.sh) gets a bundle;
# games with no base game are skipped. Merges are made in the cache folder
# and, unless they were there already (or --keep), deleted afterwards.
# Bundles already made for the same files are left alone.
#
# The AppImage runtime is uruntime (github.com/VHSgunzo/uruntime), built
# with SquashFS support: downloaded once from its latest release, checked
# against the SHA-256 GitHub publishes, and kept in the cache folder. Eden's
# own runtime can't be used: it reads only DwarFS images.
#
# Options:
#   -o <dir>          output folder (default: bundles/ inside the first input
#                     folder)
#   -k <prod.keys>    keys (default ~/.switch/prod.keys); title.keys next to it
#                     is included too
#   -c <dir>          cache folder (default ~/.cache/curator/switch-bundle)
#   --emulator <f>    the Eden AppImage (default: found where ES-DE looks:
#                     ~/Applications/Eden*.AppImage, ~/AppImages, ...)
#   --runtime <f>     an AppImage runtime with SquashFS support (default:
#                     downloaded, see above)
#   --keep            keep the merges made for bundling
#   -n                dry run: say what would be made
#   --pure-bash       as for switch-merge.sh
set -uo pipefail

SWITCH_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SWITCH_DIR/lib/squashfs.sh"
KEYS="$HOME/.switch/prod.keys"; OUT=""; CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/curator/switch-bundle"
EMU=""; RUNTIME=""; KEEP=0; DRY=0
PASS=()
RUNTIME_API="${SWITCH_BUNDLE_RUNTIME_API:-https://api.github.com/repos/VHSgunzo/uruntime/releases/latest}"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
INPUTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -c) CACHE="$2"; shift 2 ;;
        --emulator) EMU="$2"; shift 2 ;;
        --runtime) RUNTIME="$2"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        -n|--dry-run) DRY=1; shift ;;
        --pure|--pure-bash) PASS+=(--pure-bash); shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 1 ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || { usage >&2; exit 1; }
if [ -z "$OUT" ]; then
    if [ -d "${INPUTS[0]}" ]; then OUT="${INPUTS[0]%/}/bundles"; else OUT="$(dirname "${INPUTS[0]}")/bundles"; fi
fi
[ -r "$KEYS" ] || { echo "Keys not found: $KEYS (-k)" >&2; exit 1; }
KEYS="$(readlink -f "$KEYS")"
TITLEKEYS="$(dirname "$KEYS")/title.keys"
TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
rc=0

# ---------------------------------------------------------------- what goes in

find_eden() {   # where ES-DE's find rules look for Eden
    local f
    for f in ~/Applications/Eden*.AppImage ~/AppImages/Eden*.AppImage ~/.local/share/applications/Eden*.AppImage \
             ~/.local/bin/Eden*.AppImage ~/bin/Eden*.AppImage; do
        [ -f "$f" ] && { readlink -f "$f"; return 0; }
    done
    return 1
}

# elf_size <file> - where an AppImage's runtime ends (its ELF headers: the
# section table is last), i.e. where its filesystem image starts
elf_size() {
    local f="$1"
    r() { od -An -t "u$2" -j "$1" -N "$2" --endian=little "$f" | tr -d ' '; }
    [ "$(head -c 4 "$f" | od -An -tx1 | tr -d ' ')" = 7f454c46 ] || return 1
    echo $(( $(r 40 8) + $(r 58 2) * $(r 60 2) ))
}

# get_runtime - sets RUNTIME (downloads and checks it if needed)
get_runtime() {
    local arch name json url sha have
    if [ -n "$RUNTIME" ]; then
        [ -f "$RUNTIME" ] || { echo "Runtime not found: $RUNTIME" >&2; return 1; }
        return 0
    fi
    arch="$(uname -m)"
    case "$arch" in x86_64|aarch64) ;; *) echo "No AppImage runtime for $arch." >&2; return 1 ;; esac
    name="uruntime-appimage-squashfs-$arch"
    have="$(ls -1t "$CACHE/runtime/"*"-$name" 2>/dev/null | head -n1)"
    if [ "$DRY" -eq 1 ]; then RUNTIME="${have:-(downloaded: $name)}"; return 0; fi
    if json="$(curl -fsSL -m 30 "$RUNTIME_API" 2>/dev/null)"; then
        IFS=$'\t' read -r url sha < <(jq -r --arg n "$name" '.tag_name as $t | .assets[] | select(.name == $n)
            | [.browser_download_url, ((.digest // "") | sub("^sha256:"; ""))] | join("\t")' <<< "$json")
        local tag; tag="$(jq -r '.tag_name // "latest"' <<< "$json")"
        [[ "$tag" =~ ^[A-Za-z0-9._-]+$ ]] || tag=latest
        RUNTIME="$CACHE/runtime/$tag-$name"
        if [ -f "$RUNTIME" ]; then return 0; fi
        [[ "${sha:-}" =~ ^[0-9a-f]{64}$ ]] && [[ "${url:-}" == https://* || "${url:-}" == file://* ]] \
            || { echo "The runtime's release has no checksum to check it against: not downloaded." >&2; RUNTIME="$have"; [ -n "$have" ]; return; }
        mkdir -p "$CACHE/runtime"
        echo "Downloading the AppImage runtime ($tag, $name)..."
        curl -fsSL -m 120 -o "$RUNTIME.part" "$url" || { rm -f "$RUNTIME.part"; echo "Download failed." >&2; return 1; }
        [ "$(sha256sum "$RUNTIME.part" | cut -d' ' -f1)" = "$sha" ] || { rm -f "$RUNTIME.part"; echo "The runtime's SHA-256 doesn't match: discarded." >&2; return 1; }
        mv "$RUNTIME.part" "$RUNTIME"
        return 0
    fi
    [ -n "$have" ] && { RUNTIME="$have"; echo "(offline: using the runtime downloaded before)"; return 0; }
    echo "Couldn't download the AppImage runtime (offline?): pass one with --runtime." >&2
    return 1
}

# ---------------------------------------------------------------- one game

APPRUN='#!/bin/sh
# Made by Curator (switch-bundle.sh): starts the game inside this bundle in
# Eden. Saves, settings and caches go in "<this bundle>.data" next to it.
here="$(dirname "$(readlink -f "$0")")"
self="${APPIMAGE:-$here}"
data="$self.data"
export XDG_DATA_HOME="$data/share" XDG_CONFIG_HOME="$data/config" XDG_CACHE_HOME="$data/cache"
mkdir -p "$XDG_DATA_HOME/eden/keys" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" || exit 1
for k in prod.keys title.keys; do
    [ -f "$here/keys/$k" ] || continue
    cmp -s "$here/keys/$k" "$XDG_DATA_HOME/eden/keys/$k" 2>/dev/null \
        || { cp "$here/keys/$k" "$XDG_DATA_HOME/eden/keys/$k" && chmod 600 "$XDG_DATA_HOME/eden/keys/$k"; }
done
game="$(ls "$here"/game/*.nsp "$here"/game/*.xci 2>/dev/null | head -n 1)"
exec "$here/eden/Eden.AppImage" -f -g "$game" "$@"
'

# bundle_game <name> <files...>
bundle_game() {
    local name="$1"; shift
    local check playable made=0 stem target spec need avail
    check="$("$SWITCH_DIR/switch-playable.sh" -n -c "$CACHE/merged" -k "$KEYS" "$@" 2>"$TMPD/err" | tail -n1)"
    case "$check" in
        ready$'\t'*) playable="${check#ready$'\t'}" ;;
        merge$'\t'*) playable="" ;;
        *) echo "  can't make it playable: $(tail -n1 "$TMPD/err")" >&2; return 1 ;;
    esac
    if [ -n "$playable" ]; then stem="$(basename "${playable%.*}")"; else stem="$name"; fi
    target="$OUT/$stem.AppImage"
    # made before from the same files (and emulator and keys)?
    local sources s f
    sources="$(for f in "$@" "$EMU" "$KEYS"; do stat -L -c "$(readlink -f "$f" | sed 's/%/%%/g') %s %Y" "$f"; done | LC_ALL=C sort)"
    for s in "$OUT"/*.AppImage.sources; do
        [ -f "$s" ] && [ -f "${s%.sources}" ] && [ "$(cat "$s")" = "$sources" ] || continue
        echo "  up to date: ${s%.sources}"
        return 0
    done
    if [ "$DRY" -eq 1 ]; then
        if [ -z "$playable" ]; then echo "  would merge its $# file(s) (about $(numfmt --to=iec --suffix=B "$(cut -f1 <<< "${check#merge$'\t'}")"))"; fi
        if [ -n "$playable" ]; then echo "  would make: $target"; else echo "  would make: $OUT/<the merged game's name>.AppImage"; fi
        return 0
    fi
    if [ -z "$playable" ]; then
        echo "  merging its $# files..."
        playable="$("$SWITCH_DIR/switch-playable.sh" -c "$CACHE/merged" -k "$KEYS" "${PASS[@]+"${PASS[@]}"}" "$@" 2>"$TMPD/err" | tail -n1)"
        [ -f "$playable" ] || { echo "  merge failed: $(tail -n3 "$TMPD/err")" >&2; return 1; }
        made=1
        stem="$(basename "${playable%.*}")"; target="$OUT/$stem.AppImage"
    fi
    # the merge made just for this bundle goes once the bundle's made (or not)
    drop_merge() {
        local d; d="$(dirname "$playable")"
        [ "$made" -eq 1 ] && [ "$KEEP" -eq 0 ] && [ "$(dirname "$d")" = "$CACHE/merged" ] && rm -rf "$d"
        return 0
    }
    need=$(( $(stat -L -c %s "$playable") + $(stat -L -c %s "$EMU") + 64 * 1024 * 1024 ))
    mkdir -p "$OUT"
    avail=$(( $(df --output=avail -B1 "$OUT" | tail -n1) ))
    [ "$avail" -gt "$need" ] || { echo "  not enough space in $OUT: needs $(numfmt --to=iec --suffix=B "$need")" >&2; drop_merge; return 1; }
    # what goes in
    printf '%s' "$APPRUN" > "$TMPD/AppRun"
    cat > "$TMPD/game.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=${stem%% \[*}
Comment=Nintendo Switch game, bundled with Eden by Curator
Exec=AppRun
Icon=game
Categories=Game;
Terminal=false
EOF
    spec="$TMPD/spec"
    {
        printf 'f\tAppRun\t%s\t755\n' "$TMPD/AppRun"
        printf 'f\tgame.desktop\t%s\t644\n' "$TMPD/game.desktop"
        printf 'f\teden/Eden.AppImage\t%s\t755\n' "$EMU"
        printf 'f\tgame/%s\t%s\t644\n' "$(basename "$playable")" "$playable"
        printf 'f\tkeys/prod.keys\t%s\t600\n' "$KEYS"
        [ -r "$TITLEKEYS" ] && printf 'f\tkeys/title.keys\t%s\t600\n' "$TITLEKEYS"
        [ -f "$TMPD/icon.png" ] && printf 'f\tgame.png\t%s\t644\nf\t.DirIcon\t%s\t644\n' "$TMPD/icon.png" "$TMPD/icon.png"
    } > "$spec"
    echo "  writing $(basename "$target") ($(numfmt --to=iec --suffix=B "$need"))..."
    cat "$RUNTIME" > "$target.part" || { rm -f "$target.part"; drop_merge; return 1; }
    SQFS_APPEND=1 squashfs_pack "$target.part" "$spec" "$(date +%s)" || { rm -f "$target.part"; drop_merge; return 1; }
    chmod 755 "$target.part" && mv -f "$target.part" "$target"
    printf '%s\n' "$sources" > "$target.sources"
    echo "  made: $target"
    drop_merge
}

# ---------------------------------------------------------------- main

[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be made."
if [ -z "$EMU" ]; then EMU="$(find_eden)" || { echo "Eden not found (~/Applications/Eden*.AppImage): pass it with --emulator." >&2; exit 1; }; fi
[ -f "$EMU" ] || { echo "Emulator not found: $EMU" >&2; exit 1; }
EMU="$(readlink -f "$EMU")"
elf_size "$EMU" > /dev/null || { echo "Not an AppImage: $EMU" >&2; exit 1; }
command -v jq > /dev/null || { echo "jq is needed." >&2; exit 1; }
get_runtime || exit 1
echo "Emulator: $EMU"
echo "Runtime:  $RUNTIME"
echo "Output:   $OUT"
# Eden's icon, for the desktop entry
if [ "$DRY" -eq 0 ]; then
    ( cd "$TMPD" && timeout 60 "$EMU" --appimage-extract '.DirIcon' > /dev/null 2>&1
      f="$(find -L "$TMPD" -name .DirIcon -type f 2>/dev/null | head -n1)"
      [ -n "$f" ] && [ "$(head -c 4 "$f" | od -An -tx1 | tr -d ' ')" = 89504e47 ] && cp "$f" "$TMPD/icon.png" ) || true
fi

"$SWITCH_DIR/switch-scan.sh" --curator -k "$KEYS" "${PASS[@]+"${PASS[@]}"}" "${INPUTS[@]}" > "$TMPD/scan" 2>"$TMPD/scanerr" \
    || { echo "Scan failed: $(tail -n3 "$TMPD/scanerr")" >&2; exit 1; }
n=0; made=0
while IFS=$'\t' read -r kind id name summary; do
    [ "$kind" = GROUP ] || continue
    n=$((n + 1))
    echo "==> $name"
    case "$summary" in "no base game"*) echo "  skipped: no base game"; continue ;; esac
    mapfile -t files < <(awk -F'\t' -v g="$id" '$1 == "FILE" && $2 == g { print $3 }' "$TMPD/scan")
    if bundle_game "$name" "${files[@]}"; then made=$((made + 1)); else rc=1; fi
done < "$TMPD/scan"
[ "$n" -gt 0 ] || echo "No Switch games found."
echo "$made of $n game(s) bundled$([ "$DRY" -eq 1 ] && echo " (dry run)")."
[ "$DRY" -eq 1 ] || [ "$made" -eq 0 ] || echo "Each bundle holds your keys: keep them to yourself."
exit "$rc"
