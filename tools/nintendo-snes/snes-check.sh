#!/usr/bin/env bash
# snes-check.sh - shows everything about SNES ROM files: the archive, a
# copier header, the cartridge's own header (title, LoROM/HiROM, speed,
# chips, ROM and save RAM sizes, region, version, checksum), checksums,
# and the No-Intro match.
#
# Usage: snes-check.sh <file>...
#
# Each ROM in the file (a .sfc/.smc/.swc/.fig/.bs, or a .zip/.7z holding
# them) gets a report. The cartridge's checksum is worked out from the game
# data and compared with the one its header holds (a mismatch means a bad
# dump, a hack, or a ROM that was patched). Exit status 1 if a file
# couldn't be read or a ROM isn't a verified No-Intro dump.
set -uo pipefail
export LC_ALL=C
SNES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SNES_DIR/lib/snes.sh"
[ $# -gt 0 ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
snes_dat_auto   # the newest No-Intro list first
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
HAVE_DAT=0; snes_dat_ready 2>/dev/null && HAVE_DAT=1
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
rc=0

report() {   # report <file> <inner> <size> <crc>
    local f="$1" inner="$2" size="$3" crc="$4" data="$TMP/rom" dcrc dsize copier hit status k v sum
    snes_read "$f" "$inner" > "$TMP/rom" 2>/dev/null
    if [ "$(stat -c %s "$TMP/rom")" -ne "$size" ]; then echo "  Couldn't read ${inner:-the file}."; rc=1; return; fi
    [ -n "$inner" ] && printf '  ROM:         %s\n' "$inner"
    printf '  Size:        %s (%s bytes)\n' "$(human "$size")" "$size"
    copier="$(snes_copier "$size")"; dcrc="$crc"; dsize="$size"
    if [ "$copier" -eq 1 ]; then
        tail -c +513 "$TMP/rom" > "$TMP/data"; data="$TMP/data"; dsize=$((size - 512)); dcrc="$(snes_crc "$data")"
        printf '  Copier:      a 512-byte copier header (Super Magicom / Super Wild Card style) in front of the game data\n'
    elif [ $(( size % 1024 )) -ne 0 ]; then
        printf '  Note:        the size isn'"'"'t a whole number of KiB, nor 512 bytes past one: truncated or padded?\n'
    fi
    local -A H=()
    while IFS='=' read -r k v; do H[$k]="$v"; done < <(snes_header "$data")
    if [ "${H[FOUND]}" = 1 ]; then
        printf '  Title:       %s\n' "${H[TITLE]}"
        printf '  Layout:      %s, %s (map mode $%s; header at $%X)\n' "${H[LAYOUT]}" "${H[SPEED]}" "${H[MAPMODE]}" "${H[AT]}"
        printf '  Cartridge:   %s\n' "${H[CHIP]}"
        printf '  ROM size:    %s by the header%s\n' "$([ "${H[ROMKB]}" -gt 0 ] && human $(( H[ROMKB] * 1024 )) || echo "?")" \
            "$([ "${H[ROMKB]}" -gt 0 ] && [ $(( H[ROMKB] * 1024 )) -ne "$dsize" ] && echo " (the data is $(human "$dsize"))")"
        printf '  Save RAM:    %s\n' "$([ "${H[RAMKB]}" -gt 0 ] && human $(( H[RAMKB] * 1024 )) || echo none)"
        printf '  Region:      %s (%s)\n' "${H[REGION]}" "${H[TV]}"
        printf '  Version:     %s\n' "${H[VERSION]}"
        sum="$(snes_checksum "$data")"
        if [ "$sum" = "${H[CHECKSUM]}" ]; then printf '  Checksum:    %s, matches the header\n' "$sum"
        else printf '  Checksum:    %s, the header says %s (a bad or patched dump; some prototypes and hacks never had it fixed)\n' "$sum" "${H[CHECKSUM]}"; fi
    else
        printf '  Header:      no cartridge header found (not a SNES ROM, or a damaged one)\n'
    fi
    printf '  CRC32:       %s\n' "$crc"
    printf '  MD5:         %s\n' "$(md5sum < "$TMP/rom" | cut -d' ' -f1)"
    printf '  SHA-1:       %s\n' "$(sha1sum < "$TMP/rom" | cut -d' ' -f1)"
    if [ "$copier" -eq 1 ]; then
        printf '  Without the copier header:\n'
        printf '    CRC32:     %s\n' "$dcrc"
        printf '    SHA-1:     %s\n' "$(sha1sum < "$data" | cut -d' ' -f1)"
    fi
    if [ "$HAVE_DAT" -eq 0 ]; then
        printf '  No-Intro:    not checked (no list installed: snes-dat.sh update)\n'; rc=1; return
    fi
    hit="$(snes_dat_find "$crc" "$size" | head -n1)"; status=""
    if [ -n "$hit" ]; then
        status="verified: the file is No-Intro's dump"
    elif [ "$copier" -eq 1 ]; then
        hit="$(snes_dat_find "$dcrc" "$dsize" | head -n1)"
        [ -n "$hit" ] && status="the game data matches, behind a copier header (emulators skip it; No-Intro's dump has none)"
    fi
    if [ -n "$hit" ]; then
        local game region rname
        IFS=$'\t' read -r _ _ _ _ game rname region <<< "$hit"
        printf '  No-Intro:    %s\n' "$status"
        printf '  Game:        %s\n' "$game"
        [ -n "$region" ] && printf '  Region:      %s (No-Intro)\n' "$region"
        printf '  File name:   %s%s\n' "$rname" "$([ "$rname" = "$(basename "${inner:-$f}")" ] && echo " (as named)")"
        [[ "$status" == verified* ]] || rc=1
    else
        printf '  No-Intro:    not in the list (%s) - a hack, translation, homebrew, bad dump or newer dump\n' "$(snes_dat_version)"
        rc=1
    fi
}

for f in "$@"; do
    echo "== $f"
    [ -f "$f" ] || { echo "  Not found."; rc=1; continue; }
    case "${f,,}" in *.zip|*.7z) printf '  Archive:     %s, %s\n' "${f##*.}" "$(human "$(stat -L -c %s "$f")")" ;; esac
    n=0
    while IFS=$'\x1f' read -r inner size crc; do
        [ -n "$size" ] || continue
        n=$((n + 1)); [ "$n" -gt 1 ] && echo
        report "$f" "$inner" "$size" "$crc"
    done < <(snes_entries "$f" 2>/dev/null)
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.7z) snes_7z > /dev/null && echo "  No SNES ROM inside." || echo "  Can't read .7z archives: install 7z (p7zip)." ;;
            *.zip) echo "  No SNES ROM inside." ;;
            *) echo "  Not a SNES ROM (.sfc, .smc, .swc, .fig, .bs, or a .zip/.7z holding one)." ;;
        esac
        rc=1
    fi
done
exit "$rc"
