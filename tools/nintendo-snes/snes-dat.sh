#!/usr/bin/env bash
# snes-dat.sh - gets the No-Intro list of SNES (Super Nintendo) dumps, used to verify games
# and give them their proper names.
#
# Usage: snes-dat.sh [update | status | import <file.dat>]
#
#   update   download the newest list (libretro-database's copy of the
#            No-Intro SNES DAT, clrmamepro format) - the default
#   status   say which list is installed
#   import   use a DAT you downloaded yourself (e.g. from datomatic.no-intro.org,
#            clrmamepro format)
#
# It's kept in ${XDG_DATA_HOME:-~/.local/share}/curator/nintendo-snes/ (snes.dat and
# an index built from it), never in Curator's folder.
set -uo pipefail
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"

check_dat() {   # check_dat <file> - a clrmamepro DAT with SNES ROMs in it?
    head -c 4096 "$1" | grep -q '^clrmamepro (' || { echo "Not a clrmamepro DAT: $1" >&2; return 1; }
    grep -q 'Super Nintendo\|Super Famicom' <(head -c 4096 "$1") \
        || echo "(warning: the DAT's name doesn't mention the Super Nintendo)" >&2
    [ "$(grep -c '^[[:space:]]*rom (' "$1")" -gt 100 ] || { echo "Too few ROMs in $1 to be the SNES list." >&2; return 1; }
}

install_dat() {   # install_dat <file>
    mkdir -p "$SNES_DATA"
    cp "$1" "$SNES_DAT.part" && mv -f "$SNES_DAT.part" "$SNES_DAT" || return 1
    snes_dat_index || { echo "Couldn't index the DAT." >&2; return 1; }
    echo "Installed: $(snes_dat_version || echo "unknown version"), $(wc -l < "$SNES_INDEX") ROM entries."
    echo "In: $SNES_DATA"
}

case "${1:-update}" in
    update)
        tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
        echo "Downloading the No-Intro SNES list (libretro-database)..."
        curl -fsSL -m 120 -o "$tmp" "$SNES_DAT_URL" || { echo "Download failed: $SNES_DAT_URL" >&2; exit 1; }
        check_dat "$tmp" || exit 1
        new="$(sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$tmp" | head -n1)"
        if [ -s "$SNES_DAT" ] && cmp -s "$tmp" "$SNES_DAT"; then
            echo "Already up to date: ${new:-unknown version}."
            snes_dat_ready
            exit 0
        fi
        install_dat "$tmp" ;;
    status)
        if [ -s "$SNES_DAT" ]; then
            snes_dat_ready
            echo "No-Intro SNES list: $(snes_dat_version || echo "unknown version"), $(wc -l < "$SNES_INDEX") ROM entries"
            echo "In: $SNES_DATA"
        else
            echo "No SNES list installed yet: run snes-dat.sh update."
            exit 1
        fi ;;
    import)
        [ -f "${2:-}" ] || { echo "usage: snes-dat.sh import <file.dat>" >&2; exit 1; }
        check_dat "$2" && install_dat "$2" ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
    *) echo "Unknown command: $1 (update, status, import)" >&2; exit 1 ;;
esac
