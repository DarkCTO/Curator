#!/usr/bin/env bash
# nes-dat.sh - gets the No-Intro list of NES dumps, used to verify games
# and give them their proper names.
#
# Usage: nes-dat.sh [update | status | import <file.dat>]
#
#   update   download the newest list (libretro-database's copy of the
#            No-Intro NES DAT, clrmamepro format) - the default
#   status   say which list is installed
#   import   use a DAT you downloaded yourself (e.g. from datomatic.no-intro.org,
#            clrmamepro format)
#
# It's kept in ${XDG_DATA_HOME:-~/.local/share}/curator/nintendo-nes/ (nes.dat and
# an index built from it), never in Curator's folder.
set -uo pipefail
NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/nes.sh"

check_dat() {   # check_dat <file> - a clrmamepro DAT with NES ROMs in it?
    head -c 4096 "$1" | grep -q '^clrmamepro (' || { echo "Not a clrmamepro DAT: $1" >&2; return 1; }
    grep -q 'Nintendo Entertainment System\|Famicom' <(head -c 4096 "$1") \
        || echo "(warning: the DAT's name doesn't mention the NES)" >&2
    [ "$(grep -c '^[[:space:]]*rom (' "$1")" -gt 100 ] || { echo "Too few ROMs in $1 to be the NES list." >&2; return 1; }
}

install_dat() {   # install_dat <file>
    mkdir -p "$NES_DATA"
    cp "$1" "$NES_DAT.part" && mv -f "$NES_DAT.part" "$NES_DAT" || return 1
    nes_dat_index || { echo "Couldn't index the DAT." >&2; return 1; }
    echo "Installed: $(nes_dat_version || echo "unknown version"), $(wc -l < "$NES_INDEX") ROM entries."
    echo "In: $NES_DATA"
}

case "${1:-update}" in
    update)
        tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
        echo "Downloading the No-Intro NES list (libretro-database)..."
        curl -fsSL -m 120 -o "$tmp" "$NES_DAT_URL" || { echo "Download failed: $NES_DAT_URL" >&2; exit 1; }
        check_dat "$tmp" || exit 1
        new="$(sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$tmp" | head -n1)"
        if [ -s "$NES_DAT" ] && cmp -s "$tmp" "$NES_DAT"; then
            echo "Already up to date: ${new:-unknown version}."
            nes_dat_ready
            exit 0
        fi
        install_dat "$tmp" ;;
    status)
        if [ -s "$NES_DAT" ]; then
            nes_dat_ready
            echo "No-Intro NES list: $(nes_dat_version || echo "unknown version"), $(wc -l < "$NES_INDEX") ROM entries"
            echo "In: $NES_DATA"
        else
            echo "No NES list installed yet: run nes-dat.sh update."
            exit 1
        fi ;;
    import)
        [ -f "${2:-}" ] || { echo "usage: nes-dat.sh import <file.dat>" >&2; exit 1; }
        check_dat "$2" && install_dat "$2" ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
    *) echo "Unknown command: $1 (update, status, import)" >&2; exit 1 ;;
esac
