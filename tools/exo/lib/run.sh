#!/usr/bin/env bash
# run.sh <game folder> [<rust-dos options>...] - starts a game of the eXo
# collection next to this file in rust-dos, with eXo's own configuration:
# rust-dos --import eXo/<pack>/<configs>/<game folder>/dosbox.conf (the
# game stays in its zip in the collection; rust-dos keeps its settings and
# saves in its own folders). The eXo converter (Curator's tools/exo) puts
# this file here and the game launchers call it.
#
# rust-dos is, in this order: $RUSTDOS; RUSTDOS= in
# ${XDG_CONFIG_HOME:-~/.config}/curator/exo.conf; rust-dos on the PATH;
# a rust-dos AppImage in ~/Applications, ~/AppImages, ~/.local/bin or
# ~/bin; ~/.cargo/bin/rust-dos.
set -u
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
fail() {
    command -v notify-send > /dev/null 2>&1 && notify-send -a Curator "Couldn't start the game" "$1" 2> /dev/null
    echo "$1" >&2; exit 1
}
[ $# -ge 1 ] || fail "usage: run.sh <game folder> [<rust-dos options>...]"
pack="$(sed -n 's/^pack=//p' "$here/.curator-exo" 2>/dev/null)"
cfg="$(sed -n 's/^configs=//p' "$here/.curator-exo" 2>/dev/null)"
conf="$here/eXo/$pack/$cfg/$1/dosbox.conf"; shift
[ -f "$conf" ] || fail "The game's configuration is missing: $conf (convert the collection again: Curator > Converters > eXo)."

rd="${RUSTDOS:-}"
[ -n "$rd" ] || rd="$(sed -n 's/^RUSTDOS=//p' "${XDG_CONFIG_HOME:-$HOME/.config}/curator/exo.conf" 2> /dev/null | head -n1)"
rd="${rd/#\~/$HOME}"
[ -n "$rd" ] || rd="$(command -v rust-dos 2> /dev/null)"
if [ -z "$rd" ]; then
    shopt -s nullglob nocaseglob
    for f in ~/Applications/rust-dos*.AppImage ~/AppImages/rust-dos*.AppImage ~/.local/bin/rust-dos*.AppImage ~/bin/rust-dos*.AppImage ~/.cargo/bin/rust-dos; do
        [ -f "$f" ] && [ -x "$f" ] && { rd="$f"; break; }
    done
    shopt -u nullglob nocaseglob
fi
[ -n "$rd" ] && [ -x "$rd" ] || fail "rust-dos isn't installed${rd:+ (not found: $rd)}: put its AppImage in ~/Applications, or set it in Curator > Converters > eXo > Setup."
# for the eXo configurations' relative paths (.\eXoWin3x\...): from eXo/
cd "$here/eXo" || fail "Can't open $here/eXo"
exec "$rd" --import "$conf" "$@"
