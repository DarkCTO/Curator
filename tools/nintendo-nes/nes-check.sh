#!/usr/bin/env bash
# nes-check.sh - shows everything about NES ROM files: the archive, the
# header (format, mapper, PRG/CHR sizes, mirroring, battery, TV system),
# checksums, and the No-Intro match.
#
# Usage: nes-check.sh <file>...
#
# Each ROM in the file (a .nes/.unf/.unif/.fds, or a .zip/.7z holding them)
# gets a report. Checksums are given for the whole file and for the game
# data without the 16-byte iNES header (the value No-Intro lists as ".unh"
# and most ROM tools call "headerless"). Exit status 1 if a file couldn't
# be read or a ROM isn't a verified No-Intro dump.
set -uo pipefail
export LC_ALL=C
NES_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$NES_DIR/lib/nes.sh"
[ $# -gt 0 ] || { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
nes_dat_auto   # the newest No-Intro list first
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
HAVE_DAT=0; nes_dat_ready 2>/dev/null && HAVE_DAT=1
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
rc=0

report() {   # report <file> <inner> <size> <crc>
    local f="$1" inner="$2" size="$3" crc="$4" dcrc hit status k v mn
    nes_read "$f" "$inner" > "$TMP/rom" 2>/dev/null
    if [ "$(stat -c %s "$TMP/rom")" -ne "$size" ]; then echo "  Couldn't read ${inner:-the file}."; rc=1; return; fi
    [ -n "$inner" ] && printf '  ROM:        %s\n' "$inner"
    printf '  Size:       %s (%s bytes)\n' "$(human "$size")" "$size"
    local -A H=()
    while IFS='=' read -r k v; do H[$k]="$v"; done < <(nes_header "$TMP/rom")
    printf '  Format:     %s\n' "${H[FORMAT]}"
    case "${H[FORMAT]}" in
        iNES|"NES 2.0")
            mn="$(nes_mapper_name "${H[MAPPER]}")"
            printf '  Mapper:     %s%s%s\n' "${H[MAPPER]}" "$([ "${H[FORMAT]}" = "NES 2.0" ] && echo ".${H[SUBMAPPER]}")" "${mn:+ ($mn)}"
            printf '  PRG ROM:    %s\n' "$(human "${H[PRG]}")"
            printf '  CHR ROM:    %s\n' "$([ "${H[CHR]}" -eq 0 ] && echo "none (CHR RAM)" || human "${H[CHR]}")"
            printf '  Mirroring:  %s\n' "${H[MIRRORING]}"
            printf '  Battery:    %s\n' "$([ "${H[BATTERY]}" = 1 ] && echo "yes (saves)" || echo no)"
            printf '  TV system:  %s\n' "${H[TV]}"
            [ "${H[TRAINER]}" = 1 ] && printf '  Trainer:    yes (512 bytes before the PRG ROM)\n'
            [ "${H[DIRTY]}" = 1 ] && printf '  Note:       header bytes 12-15 aren'"'"'t zero (often a ripper'"'"'s signature, e.g. "DiskDude!"): mapper read from its low bits only\n'
            local want=$(( 16 + ${H[TRAINER]} * 512 + ${H[PRG]} + ${H[CHR]} ))
            [ "$want" -eq "$size" ] || printf '  Note:       the header says %s bytes, the file has %s\n' "$want" "$size"
            dcrc="$(tail -c +17 "$TMP/rom" | nes_crc)" ;;
        UNIF) [ -n "${H[BOARD]:-}" ] && printf '  Board:      %s\n' "${H[BOARD]}"; dcrc="$crc" ;;
        FDS)  [ -n "${H[SIDES]:-}" ] && printf '  Disk sides: %s\n' "${H[SIDES]}"; dcrc="$crc" ;;
        *)    dcrc="$crc" ;;
    esac
    printf '  CRC32:      %s\n' "$crc"
    printf '  MD5:        %s\n' "$(md5sum < "$TMP/rom" | cut -d' ' -f1)"
    printf '  SHA-1:      %s\n' "$(sha1sum < "$TMP/rom" | cut -d' ' -f1)"
    if [ "$dcrc" != "$crc" ]; then
        printf '  Without the header:\n'
        printf '    CRC32:    %s\n' "$dcrc"
        printf '    SHA-1:    %s\n' "$(tail -c +17 "$TMP/rom" | sha1sum | cut -d' ' -f1)"
    fi
    if [ "$HAVE_DAT" -eq 0 ]; then
        printf '  No-Intro:   not checked (no list installed: nes-dat.sh update)\n'; rc=1; return
    fi
    hit="$(nes_dat_find "$crc" "$size" | head -n1)"; status=""
    if [ -n "$hit" ]; then
        case "${H[FORMAT]}" in iNES|"NES 2.0") status="verified: the whole file, header included" ;; *) status="the game data matches (no header: most emulators need one)" ;; esac
    elif [ "$dcrc" != "$crc" ]; then
        hit="$(nes_dat_find "$dcrc" $((size - 16)) | head -n1)"
        [ -n "$hit" ] && status="the game data matches, but the header differs from No-Intro's (it may still run; No-Intro's header is the checked one)"
    fi
    if [ -n "$hit" ]; then
        local game region rname
        IFS=$'\t' read -r _ _ _ _ game rname region <<< "$hit"
        rname="${rname%.unh}"; rname="${rname%.nes}.nes"
        printf '  No-Intro:   %s\n' "$status"
        printf '  Game:       %s\n' "$game"
        [ -n "$region" ] && printf '  Region:     %s\n' "$region"
        printf '  File name:  %s%s\n' "$rname" "$([ "$rname" = "$(basename "${inner:-$f}")" ] && echo " (as named)")"
        [[ "$status" == verified* ]] || rc=1
    else
        printf '  No-Intro:   not in the list (%s) - a hack, translation, homebrew, bad dump or newer dump\n' "$(nes_dat_version)"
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
    done < <(nes_entries "$f" 2>/dev/null)
    if [ "$n" -eq 0 ]; then
        case "${f,,}" in
            *.7z) nes_7z > /dev/null && echo "  No NES ROM inside." || echo "  Can't read .7z archives: install 7z (p7zip)." ;;
            *.zip) echo "  No NES ROM inside." ;;
            *) echo "  Not a NES ROM (.nes, .unf, .unif, .fds, or a .zip/.7z holding one)." ;;
        esac
        rc=1
    fi
done
exit "$rc"
