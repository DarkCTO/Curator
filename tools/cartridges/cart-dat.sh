#!/usr/bin/env bash
# cart-dat.sh - gets a system's No-Intro list of dumps, used to verify
# games and give them their proper names.
#
# Usage: cart-dat.sh --system <system> [update [--auto] | status | import <file.dat> | pc [--auto]]
#        cart-dat.sh systems
#        cart-dat.sh status --all
#
#   update   get the newest list (libretro-database's copy of the No-Intro
#            DAT, clrmamepro format) - the default. Only downloaded when it
#            changed (the server's ETag is kept).
#            --auto: what the scan, check and rename scripts run before
#            verifying: at most once every 10 minutes, quiet unless the
#            list changed or can't be checked (then the installed one is
#            used); a list you imported yourself is left alone.
#   status   say which list is installed (--all: for every system)
#   import   use a DAT you downloaded yourself (e.g. from datomatic.no-intro.org,
#            clrmamepro format)
#   pc       get No-Intro's Parent/Clone list (which dumps are versions of
#            the same game) if there's a newer one (see lib/romset.sh)
#   systems  the systems this tool knows: "system<TAB>name"
#
# <system> is ES-DE's name for it (gb, gba, megadrive, n64...; systems.tsv).
# Lists are kept in ${XDG_DATA_HOME:-~/.local/share}/curator/cartridges/<DAT>/,
# never in Curator's folder.
set -uo pipefail
CART_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$CART_DIR/lib/cart.sh"

case "${1:-}" in
    systems) cart_systems; exit 0 ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
esac
if [ "${1:-}" = status ] && [ "${2:-}" = --all ]; then
    while IFS=$'\t' read -r s label; do
        cart_use "$s"
        if cart_dat_ready 2>/dev/null; then printf '%-16s %-22s %s, %s ROM entries\n' "$s" "$label" "$(cart_dat_version || echo "unknown version")" "$(wc -l < "$CART_INDEX")"
        else printf '%-16s %-22s %s\n' "$s" "$label" "not installed"; fi
    done < <(cart_systems)
    exit 0
fi
cart_args_system "$@" || exit 1
set -- "${CART_ARGS[@]+"${CART_ARGS[@]}"}"
source "$CART_DIR/lib/romset.sh"

check_dat() {   # check_dat <file> - a clrmamepro DAT with enough ROMs in it?
    head -c 4096 "$1" | grep -q '^clrmamepro (' || { echo "Not a clrmamepro DAT: $1" >&2; return 1; }
    grep -qF "$CART_DATNAME" <(head -c 4096 "$1") \
        || echo "(warning: the DAT's name isn't \"$CART_DATNAME\")" >&2
    [ "$(grep -c '^[[:space:]]*rom (' "$1")" -gt 0 ] || { echo "No ROMs in $1." >&2; return 1; }
}

install_dat() {   # install_dat <file>
    mkdir -p "$CART_DATA"
    cp "$1" "$CART_DAT.part" && mv -f "$CART_DAT.part" "$CART_DAT" || return 1
    cart_dat_index || { echo "Couldn't index the DAT." >&2; return 1; }
    echo "Installed: $(cart_dat_version || echo "unknown version"), $(wc -l < "$CART_INDEX") ROM entries."
    echo "In: $CART_DATA"
}

case "${1:-update}" in
    update)
        AUTO=0; [ "${2:-}" = --auto ] && AUTO=1
        STAMP="$CART_DATA/.checked"; ETAG="$CART_DATA/.etag"
        if [ "$AUTO" -eq 1 ]; then
            [ -f "$CART_DATA/.imported" ] && [ -s "$CART_DAT" ] && exit 0
            [ -s "$CART_DAT" ] && [ -n "$(find "$STAMP" -mmin -10 2>/dev/null)" ] && exit 0
        fi
        mkdir -p "$CART_DATA"
        tmp="$(mktemp)"; trap 'rm -f "$tmp" "$tmp.etag"' EXIT
        [ "$AUTO" -eq 1 ] || echo "Checking for a newer No-Intro $CART_LABEL list (libretro-database)..."
        etag=(); [ -s "$CART_DAT" ] && [ -s "$ETAG" ] && etag=(--etag-compare "$ETAG")
        if ! curl -fsSL -m 300 "${etag[@]}" --etag-save "$tmp.etag" -o "$tmp" "$CART_DAT_URL"; then
            if [ -s "$CART_DAT" ]; then
                echo "(couldn't check for a newer No-Intro $CART_LABEL list: using $(cart_dat_version || echo "the installed one"))" >&2
                touch "$STAMP"; exit 0
            fi
            echo "Download failed: $CART_DAT_URL" >&2; exit 1
        fi
        touch "$STAMP"
        if [ ! -s "$tmp" ] && [ -s "$CART_DAT" ]; then   # 304: not changed
            [ "$AUTO" -eq 1 ] || echo "Already up to date: $(cart_dat_version || echo "unknown version")."
            cart_dat_ready; exit 0
        fi
        check_dat "$tmp" || exit 1
        new="$(sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$tmp" | head -n1)"
        if [ -s "$CART_DAT" ] && cmp -s "$tmp" "$CART_DAT"; then
            [ -s "$tmp.etag" ] && cp "$tmp.etag" "$ETAG"
            [ "$AUTO" -eq 1 ] || echo "Already up to date: ${new:-unknown version}."
            cart_dat_ready; exit 0
        fi
        old="$(cart_dat_version)"
        if [ "$AUTO" -eq 1 ]; then
            install_dat "$tmp" > /dev/null || exit 1
            echo "No-Intro $CART_LABEL list updated: ${old:+$old -> }${new:-unknown version}" >&2
        else
            install_dat "$tmp" || exit 1
        fi
        rm -f "$CART_DATA/.imported"
        if [ -s "$tmp.etag" ]; then cp "$tmp.etag" "$ETAG"; else rm -f "$ETAG"; fi ;;
    status)
        if [ -s "$CART_DAT" ]; then
            cart_dat_ready
            echo "No-Intro $CART_LABEL list: $(cart_dat_version || echo "unknown version"), $(wc -l < "$CART_INDEX") ROM entries"
            if [ -z "$RS_PC_NAME" ]; then echo "Parent/Clone list: none for this system"
            elif romset_pc_ready; then echo "Parent/Clone list: $(romset_pc_version), $(cut -f2 "$RS_PC_TSV" | sort -u | wc -l) games with their versions"
            else echo "Parent/Clone list: not yet (cart-dat.sh --system $CART_SYSTEM pc; fetched by itself before grouping)"; fi
            echo "In: $CART_DATA"
        else
            echo "No $CART_LABEL list installed yet: run cart-dat.sh --system $CART_SYSTEM update."
            exit 1
        fi ;;
    import)
        [ -f "${2:-}" ] || { echo "usage: cart-dat.sh --system <system> import <file.dat>" >&2; exit 1; }
        check_dat "$2" && install_dat "$2" && touch "$CART_DATA/.imported" && rm -f "$CART_DATA/.etag" \
            && echo "(kept as it is: \"update\" replaces it with libretro-database's list)" ;;
    pc)
        shift
        [ -n "$RS_PC_NAME" ] || { echo "No-Intro has no Parent/Clone list for $CART_LABEL." >&2; exit 1; }
        romset_pc_update "$@" ;;
    *) echo "Unknown command: $1 (update, status, import, pc, systems)" >&2; exit 1 ;;
esac
