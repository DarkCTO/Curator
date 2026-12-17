#!/usr/bin/env bash
# nes-dat.sh - gets the No-Intro list of NES dumps, used to verify games
# and give them their proper names.
#
# Usage: nes-dat.sh [update [--auto] | status | import <file.dat> | pc [--auto]]
#
#   update   get the newest list (libretro-database's copy of the No-Intro
#            NES DAT, clrmamepro format) - the default. Only downloaded
#            when it changed (the server's ETag is kept).
#            --auto: what the scan, check and rename scripts run before
#            verifying: at most once every 10 minutes, quiet unless the
#            list changed or can't be checked (then the installed one is
#            used); a list you imported yourself is left alone.
#   status   say which list is installed
#   import   use a DAT you downloaded yourself (e.g. from datomatic.no-intro.org,
#            clrmamepro format)
#   pc       get No-Intro's Parent/Clone list (which dumps are versions of
#            the same game: regions, revisions; used by nes-group.sh) if
#            there's a newer one: only the NES DAT, read out of a public
#            mirror's daily pack of DAT-o-MATIC's lists (see lib/romset.sh)
#
# It's kept in ${XDG_DATA_HOME:-~/.local/share}/curator/nintendo-nes/ (nes.dat and
# an index built from it), never in Curator's folder.
set -uo pipefail
NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/nes.sh"
source "$NES_DIR/lib/romset.sh"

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
        AUTO=0; [ "${2:-}" = --auto ] && AUTO=1
        STAMP="$NES_DATA/.checked"; ETAG="$NES_DATA/.etag"
        if [ "$AUTO" -eq 1 ]; then
            # a list you imported stays; checked at most every 10 minutes
            [ -f "$NES_DATA/.imported" ] && [ -s "$NES_DAT" ] && exit 0
            [ -s "$NES_DAT" ] && [ -n "$(find "$STAMP" -mmin -10 2>/dev/null)" ] && exit 0
        fi
        mkdir -p "$NES_DATA"
        tmp="$(mktemp)"; trap 'rm -f "$tmp" "$tmp.etag"' EXIT
        [ "$AUTO" -eq 1 ] || echo "Checking for a newer No-Intro NES list (libretro-database)..."
        # the ETag of the list we have: an unchanged list isn't downloaded again
        etag=(); [ -s "$NES_DAT" ] && [ -s "$ETAG" ] && etag=(--etag-compare "$ETAG")
        if ! curl -fsSL -m 120 "${etag[@]}" --etag-save "$tmp.etag" -o "$tmp" "$NES_DAT_URL"; then
            if [ -s "$NES_DAT" ]; then
                echo "(couldn't check for a newer No-Intro NES list: using $(nes_dat_version || echo "the installed one"))" >&2
                touch "$STAMP"; exit 0
            fi
            echo "Download failed: $NES_DAT_URL" >&2; exit 1
        fi
        touch "$STAMP"
        if [ ! -s "$tmp" ] && [ -s "$NES_DAT" ]; then   # 304: not changed
            [ "$AUTO" -eq 1 ] || echo "Already up to date: $(nes_dat_version || echo "unknown version")."
            nes_dat_ready; exit 0
        fi
        check_dat "$tmp" || exit 1
        new="$(sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$tmp" | head -n1)"
        if [ -s "$NES_DAT" ] && cmp -s "$tmp" "$NES_DAT"; then
            [ -s "$tmp.etag" ] && cp "$tmp.etag" "$ETAG"
            [ "$AUTO" -eq 1 ] || echo "Already up to date: ${new:-unknown version}."
            nes_dat_ready; exit 0
        fi
        old="$(nes_dat_version)"
        if [ "$AUTO" -eq 1 ]; then
            install_dat "$tmp" > /dev/null || exit 1
            echo "No-Intro NES list updated: ${old:+$old -> }${new:-unknown version}" >&2
        else
            install_dat "$tmp" || exit 1
        fi
        rm -f "$NES_DATA/.imported"
        if [ -s "$tmp.etag" ]; then cp "$tmp.etag" "$ETAG"; else rm -f "$ETAG"; fi ;;
    status)
        if [ -s "$NES_DAT" ]; then
            nes_dat_ready
            echo "No-Intro NES list: $(nes_dat_version || echo "unknown version"), $(wc -l < "$NES_INDEX") ROM entries"
            if romset_pc_ready; then echo "Parent/Clone list: $(romset_pc_version), $(cut -f2 "$RS_PC_TSV" | sort -u | wc -l) games with their versions"
            else echo "Parent/Clone list: not yet (nes-dat.sh pc; fetched by itself before grouping)"; fi
            echo "In: $NES_DATA"
        else
            echo "No NES list installed yet: run nes-dat.sh update."
            exit 1
        fi ;;
    import)
        [ -f "${2:-}" ] || { echo "usage: nes-dat.sh import <file.dat>" >&2; exit 1; }
        check_dat "$2" && install_dat "$2" && touch "$NES_DATA/.imported" && rm -f "$NES_DATA/.etag" \
            && echo "(kept as it is: \"update\" replaces it with libretro-database's list)" ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
    pc) shift; romset_pc_update "$@" ;;
    *) echo "Unknown command: $1 (update, status, import, pc)" >&2; exit 1 ;;
esac
