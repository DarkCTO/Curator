#!/usr/bin/env bash
# cart-check.sh - shows everything about cartridge ROM files: the archive,
# the header (Lynx, Atari 7800, a copier's 512 bytes, the N64 byte order),
# checksums, and the No-Intro match.
#
# Usage: cart-check.sh [--system <system>] <file>...
#
# The system is given with --system or taken from the folder the file is in
# (ROMS/gba). Each ROM in the file (loose, or in a .zip/.7z) gets a report.
# When No-Intro lists a system's ROMs without a header (or in another byte
# order), the checksums of that data are given too. Exit status 1 if a file
# couldn't be read or a ROM isn't a verified No-Intro dump.
set -uo pipefail
export LC_ALL=C
CART_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$CART_DIR/lib/cart.sh"
[ $# -gt 0 ] && [ "$1" != -h ] && [ "$1" != --help ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
cart_args_system "$@" || exit 1
set -- "${CART_ARGS[@]+"${CART_ARGS[@]}"}"
cart_dat_auto   # the newest No-Intro list first
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
HAVE_DAT=0; cart_dat_ready 2>/dev/null && HAVE_DAT=1
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
dat_find() { awk -F'\t' -v c="$1" -v s="$2" '$1 == c && $2 == s' "$CART_INDEX"; }
rc=0

# the data as No-Intro lists it (headerless, big-endian) on stdout
data_of() {
    local f="$1" skip=0 swap=0 k v
    while IFS='=' read -r k v; do case "$k" in SKIP) skip="$v" ;; SWAP) swap="$v" ;; esac; done < <(cart_format "$f")
    if [ "$swap" != 0 ]; then cart_swap "$swap" < "$f"
    elif [ "$skip" != 0 ]; then tail -c +$((skip + 1)) "$f"
    else cat "$f"; fi
}

report() {   # report <file> <inner> <size> <crc>
    local f="$1" inner="$2" size="$3" crc="$4" dcrc dsize hit status k v fmt="" hname="" skip=0
    cart_read "$f" "$inner" > "$TMP/rom" 2>/dev/null
    if [ "$(stat -c %s "$TMP/rom")" -ne "$size" ]; then echo "  Couldn't read ${inner:-the file}."; rc=1; return; fi
    [ -n "$inner" ] && printf '  ROM:        %s\n' "$inner"
    printf '  System:     %s\n' "$CART_LABEL"
    printf '  Size:       %s (%s bytes)\n' "$(human "$size")" "$size"
    while IFS='=' read -r k v; do case "$k" in FORMAT) fmt="$v" ;; NAME) hname="$v" ;; SKIP) skip="$v" ;; esac; done < <(cart_format "$TMP/rom")
    case "$CART_HEADER" in
        lynx|a78|copier512) printf '  Header:     %s\n' "$([ "$fmt" = headered ] && echo "yes, $skip bytes (No-Intro lists the data without it)" || echo none)" ;;
        n64) printf '  Byte order: %s\n' "$fmt$(case "$fmt" in big-endian) echo " (.z64)" ;; byte-swapped) echo " (.v64)" ;; little-endian) echo " (.n64)" ;; esac)" ;;
    esac
    [ -n "$hname" ] && printf '  Name in header: %s\n' "$hname"
    printf '  CRC32:      %s\n' "$crc"
    printf '  MD5:        %s\n' "$(md5sum < "$TMP/rom" | cut -d' ' -f1)"
    printf '  SHA-1:      %s\n' "$(sha1sum < "$TMP/rom" | cut -d' ' -f1)"
    IFS=$'\t' read -r dcrc dsize < <(cart_data_crc "$TMP/rom")
    if [ "$dcrc" != "$crc" ]; then
        printf '  %s:\n' "$([ "$CART_HEADER" = n64 ] && echo "In big-endian order (.z64)" || echo "Without the header")"
        printf '    CRC32:    %s\n' "$dcrc"
        printf '    SHA-1:    %s\n' "$(data_of "$TMP/rom" | sha1sum | cut -d' ' -f1)"
    fi
    if [ "$HAVE_DAT" -eq 0 ]; then
        printf '  No-Intro:   not checked (no list installed: cart-dat.sh --system %s update)\n' "$CART_SYSTEM"; rc=1; return
    fi
    hit="$(dat_find "$crc" "$size" | head -n1)"; status=""
    [ -n "$hit" ] && status="verified: the whole file"
    if [ -z "$hit" ] && [ "$dcrc:$dsize" != "$crc:$size" ]; then
        hit="$(dat_find "$dcrc" "$dsize" | head -n1)"
        if [ -n "$hit" ]; then
            case "$CART_HEADER" in
                n64) status="the game data matches, in another byte order (No-Intro has .z64 and .v64 dumps; most emulators read this one too)" ;;
                *) status="the game data matches; No-Intro lists it without the header (most emulators read both)" ;;
            esac
        fi
    fi
    if [ -n "$hit" ]; then
        local game region rname
        IFS=$'\t' read -r _ _ _ _ game rname region <<< "$hit"
        [[ "$status" == verified* ]] || { local b="${inner:-$f}"; rname="${rname%.*}.${b##*.}"; }
        printf '  No-Intro:   %s\n' "$status"
        printf '  Game:       %s\n' "$game"
        [ -n "$region" ] && printf '  Region:     %s\n' "$region"
        printf '  File name:  %s%s\n' "$rname" "$([ "$rname" = "$(basename "${inner:-$f}")" ] && echo " (as named)")"
        [[ "$status" == verified* ]] || rc=1
    else
        printf '  No-Intro:   not in the list (%s) - a hack, translation, homebrew, bad dump or newer dump\n' "$(cart_dat_version)"
        rc=1
    fi
}

for f in "$@"; do
    echo "== $f"
    [ -f "$f" ] || { echo "  Not found."; rc=1; continue; }
    case "${f,,}" in *.zip|*.7z) printf '  Archive:    %s, %s\n' "${f##*.}" "$(human "$(stat -L -c %s "$f")")" ;; esac
    n=0
    while IFS=$'\x1f' read -r inner size crc; do
        [ -n "$size" ] || continue
        n=$((n + 1)); [ "$n" -gt 1 ] && echo
        report "$f" "$inner" "$size" "$crc"
    done < <(cart_entries "$f" 2>/dev/null)
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.7z) cart_7z > /dev/null && echo "  No $CART_LABEL ROM inside." || echo "  Can't read .7z archives: install 7z (p7zip)." ;;
            *.zip) echo "  No $CART_LABEL ROM inside." ;;
            *) echo "  Not a $CART_LABEL ROM (.${CART_EXT// /, .}, or a .zip/.7z holding one)." ;;
        esac
        rc=1
    fi
done
exit "$rc"
