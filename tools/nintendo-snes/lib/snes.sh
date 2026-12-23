#!/usr/bin/env bash
# lib/snes.sh - reading SNES ROMs (loose, or inside .zip/.7z), their
# internal header, and the No-Intro list (DAT). Sourced by the snes-*.sh
# scripts.
#
# No-Intro lists the cartridge's data as is (.sfc). Many dumps carry a
# 512-byte copier header in front of it (from Super Magicom, Super Wild
# Card and similar copiers: .smc, .swc, .fig files): a file whose size is
# 512 bytes past a multiple of 1 KiB has one, and is matched without it.
#
# The cartridge's own header (64 bytes at $7FC0 for LoROM, $FFC0 for
# HiROM, $40FFC0 for ExHiROM) names the game and says its map mode, chips,
# sizes, region and version, with a checksum of the whole ROM.

SNES_DATA="${SNES_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/curator/nintendo-snes}"
SNES_DAT="$SNES_DATA/snes.dat"
SNES_INDEX="$SNES_DATA/snes-index.tsv"
SNES_DAT_URL="${SNES_DAT_URL:-https://raw.githubusercontent.com/libretro/libretro-database/master/metadat/no-intro/Nintendo%20-%20Super%20Nintendo%20Entertainment%20System.dat}"
# extensions of SNES ROMs (and an awk pattern for them)
SNES_ROM_EXT="sfc smc swc fig bs"
SNES_ROM_RE='[.]([sS][fF][cC]|[sS][mM][cC]|[sS][wW][cC]|[fF][iI][gG]|[bB][sS])$'

snes_7z() { command -v 7z || command -v 7zz || command -v 7za; }

# snes_crc <file|-> - CRC32, 8 lowercase hex digits
snes_crc() { cksum -a crc32b "${1:--}" 2>/dev/null | awk '{ printf "%08x\n", $1 }'; }

# snes_copier <size> - 1 when a file of that size has a 512-byte copier header
snes_copier() { [ $(( $1 % 1024 )) -eq 512 ] && echo 1 || echo 0; }

# snes_entries <file> - the SNES ROMs a file holds: "<inner name>US<size>US<crc>"
# lines, US being the unit separator \x1f (inner name empty for a loose
# file; fields may be empty, which bash's read would merge with tabs).
# Archives are listed without unpacking them (their listing has each CRC).
snes_entries() {
    local f="$1" z
    case "${f,,}" in
        *.zip)
            command -v unzip > /dev/null || return 1
            unzip -Z -v "$f" 2>/dev/null | awk -v re="$SNES_ROM_RE" '
                /^Central directory entry #/ { if (name != "") out(); name = ""; size = ""; crc = ""; want = 1; next }
                want && /^-+$/ { next }
                want && /^$/ { next }
                want { name = $0; sub(/^  /, "", name); want = 0; next }
                /^  32-bit CRC value \(hex\):/ { crc = tolower($NF) }
                /^  uncompressed size:/ { size = $(NF - 1) }
                function out() { if (name ~ re && size != "") printf "%s\037%s\037%s\n", name, size, crc }
                END { if (name != "") out() }' ;;
        *.7z)
            z="$(snes_7z)" || return 1
            "$z" l -slt "$f" 2>/dev/null | awk -F' = ' -v re="$SNES_ROM_RE" '
                /^Path = / { p = $2 } /^Size = / { s = $2 } /^CRC = / { c = tolower($2) }
                /^$/ { if (p ~ re && s != "" && c != "") printf "%s\037%s\037%s\n", p, s, c; p = ""; s = ""; c = "" }' ;;
        *.sfc|*.smc|*.swc|*.fig|*.bs)
            printf '\037%s\037%s\n' "$(stat -L -c %s "$f")" "$(snes_crc "$f")" ;;
        *) return 1 ;;
    esac
}

# snes_read <file> <inner name> - the ROM's bytes on stdout
snes_read() {
    local f="$1" inner="$2" z
    if [ -z "$inner" ]; then cat "$f"; return; fi
    case "${f,,}" in
        *.zip) unzip -p "$f" "$(printf '%s' "$inner" | sed 's/[][*?\\]/\\&/g')" ;;
        *.7z)  z="$(snes_7z)" && "$z" e -so "$f" "$inner" 2>/dev/null ;;
    esac
}

# snes_header <file of game data, without a copier header> - KEY=VALUE lines:
#   FOUND (0/1), and when found: LAYOUT (LoROM, HiROM, ExHiROM), AT (offset),
#   TITLE, SPEED (SlowROM/FastROM), MAPMODE (hex), CHIP, ROMKB, RAMKB,
#   REGION, TV, VERSION, CHECKSUM, COMPLEMENT (hex, as stored)
snes_header() {
    local f="$1" size at best="" bestscore=-1 score h mm cs cc lay
    size="$(stat -c %s "$f")"
    for at in 32704 65472 4259776; do            # $7FC0 $FFC0 $40FFC0
        [ $(( at + 64 )) -le "$size" ] || continue
        h="$(tail -c +$(( at + 1 )) "$f" | head -c 64 | od -An -v -tx1 | tr -d ' \n')"
        [ "${#h}" -eq 128 ] || continue
        mm=$((16#${h:42:2}))
        cc=$(( 16#${h:56:2} | (16#${h:58:2} << 8) )); cs=$(( 16#${h:60:2} | (16#${h:62:2} << 8) ))
        score=0
        [ $(( cs + cc )) -eq 65535 ] && score=$((score + 4))
        case "$at:$(( mm & 0x0F ))" in 32704:0|32704:2|32704:3|65472:1|65472:10|4259776:5) score=$((score + 2)) ;; esac
        # a title of printable characters
        [ "$(tail -c +$(( at + 1 )) "$f" | head -c 21 | LC_ALL=C tr -d ' -~' | wc -c)" -eq 0 ] && score=$((score + 1))
        [ "$score" -gt "$bestscore" ] && { bestscore="$score"; best="$at:$h"; }
    done
    if [ "$bestscore" -lt 3 ]; then echo "FOUND=0"; return; fi
    at="${best%%:*}"; h="${best#*:}"
    case "$at" in 32704) lay=LoROM ;; 65472) lay=HiROM ;; *) lay=ExHiROM ;; esac
    local mmb=$((16#${h:42:2})) type=$((16#${h:44:2})) romb=$((16#${h:46:2})) ramb=$((16#${h:48:2}))
    local country=$((16#${h:50:2})) ver=$((16#${h:54:2})) chip region tv
    echo "FOUND=1"; echo "LAYOUT=$lay"; echo "AT=$at"
    echo "TITLE=$(tail -c +$(( at + 1 )) "$f" | head -c 21 | LC_ALL=C tr -c ' -~' '?' | sed 's/ *$//')"
    echo "SPEED=$([ $(( mmb & 0x10 )) -ne 0 ] && echo FastROM || echo SlowROM)"
    echo "MAPMODE=$(printf '%02X' "$mmb")"
    # the cartridge's chips: ROM type byte, and map mode for the special ones
    case $(( type >> 4 )):$(( type & 0x0F )) in
        0:0) chip="ROM" ;; 0:1) chip="ROM + RAM" ;; 0:2) chip="ROM + RAM + battery" ;;
        *) local co
           case $(( type >> 4 )) in
               0) co="DSP" ;; 1) co="Super FX" ;; 2) co="OBC1" ;; 3) co="SA-1" ;; 4) co="S-DD1" ;; 5) co="S-RTC" ;;
               14) co="other (Super Game Boy / Satellaview)" ;; 15) co="custom (SPC7110 / ST010 / ST018 / Cx4)" ;; *) co="unknown" ;;
           esac
           [ $(( mmb & 0x0F )) -eq 10 ] && co="SPC7110"
           case $(( type & 0x0F )) in 3) chip="ROM + $co" ;; 4) chip="ROM + $co + RAM" ;; 5) chip="ROM + $co + RAM + battery" ;; 6) chip="ROM + $co + battery" ;; *) chip="ROM + $co" ;; esac ;;
    esac
    echo "CHIP=$chip"
    echo "ROMKB=$([ "$romb" -gt 0 ] && [ "$romb" -lt 16 ] && echo $(( 1 << romb )) || echo 0)"
    echo "RAMKB=$([ "$ramb" -gt 0 ] && [ "$ramb" -lt 16 ] && echo $(( 1 << ramb )) || echo 0)"
    case "$country" in
        0) region=Japan ;; 1) region="USA" ;; 2) region="Europe" ;; 3) region="Sweden / Scandinavia" ;; 4) region=Finland ;;
        5) region=Denmark ;; 6) region=France ;; 7) region=Netherlands ;; 8) region=Spain ;; 9) region=Germany ;;
        10) region=Italy ;; 11) region=China ;; 12) region=Indonesia ;; 13) region=Korea ;; 14) region="International" ;;
        15) region=Canada ;; 16) region=Brazil ;; 17) region=Australia ;; *) region="unknown ($country)" ;;
    esac
    case "$country" in 0|1|13|15|16) tv=NTSC ;; 2|3|4|5|6|7|8|9|10|11|12|17) tv=PAL ;; *) tv="?" ;; esac
    echo "REGION=$region"; echo "TV=$tv"; echo "VERSION=1.$ver"
    echo "COMPLEMENT=$(printf '%04X' $(( 16#${h:56:2} | (16#${h:58:2} << 8) )))"
    echo "CHECKSUM=$(printf '%04X' $(( 16#${h:60:2} | (16#${h:62:2} << 8) )))"
}

# snes_checksum <file of game data> - the checksum the cartridge header
# should hold: the sum of every byte (16 bits), a ROM whose size isn't a
# power of two having its last part repeated up to the next one
snes_checksum() {
    local size base=1 rem
    size="$(stat -c %s "$1")"
    while [ $(( base * 2 )) -le "$size" ]; do base=$(( base * 2 )); done
    rem=$(( size - base ))
    od -An -v -tu1 -w65536 "$1" | awk -v base="$base" -v rem="$rem" '
        { for (i = 1; i <= NF; i++) { if (n < base) a += $i; else b += $i; n++ } }
        END { s = a; if (rem > 0) s += b * int(base / rem); printf "%04X\n", s % 65536 }'
}

# ---------------------------------------------------------------- the No-Intro list

# snes_dat_index - (re)builds the index from the DAT: one line per ROM,
#   crc<TAB>size<TAB>sha1<TAB>md5<TAB>game name<TAB>rom name<TAB>region
# The game name is the rom name without its extension: No-Intro's full
# name, the one its Parent/Clone list uses. The DAT's own game name
# (libretro's copy) often drops tags: "2A03 Puritans (World)" for
# "2A03 Puritans (World) (Aftermarket) (Unl)", which hid them from Filter.
# SNES_INDEX.format holds the index format; an older index is rebuilt.
SNES_INDEX_FORMAT=2
snes_dat_index() {
    [ -s "$SNES_DAT" ] || return 1
    awk '
        /^game \(/ { g = ""; r = "" }
        /^\tregion "/ { r = $0; sub(/^\tregion "/, "", r); sub(/"$/, "", r) }
        /^\trom \(/ {
            n = $0; sub(/.*rom \( name "/, "", n); sub(/" size .*/, "", n)
            s = $0; sub(/.* size /, "", s); sub(/ .*/, "", s)
            c = $0; sub(/.* crc /, "", c); sub(/ .*/, "", c)
            m = $0; if (sub(/.* md5 /, "", m)) sub(/ .*/, "", m); else m = ""
            h = $0; if (sub(/.* sha1 /, "", h)) sub(/ .*/, "", h); else h = ""
            g = n; sub(/\.[^.]*$/, "", g)
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", tolower(c), s, tolower(h), tolower(m), g, n, r
        }' "$SNES_DAT" | LC_ALL=C sort -u > "$SNES_INDEX.part" && mv "$SNES_INDEX.part" "$SNES_INDEX" \
        && echo "$SNES_INDEX_FORMAT" > "$SNES_INDEX.format"
}

snes_dat_ready() { { [ -s "$SNES_INDEX" ] && [ "$(cat "$SNES_INDEX.format" 2>/dev/null)" = "$SNES_INDEX_FORMAT" ]; } || { [ -s "$SNES_DAT" ] && snes_dat_index; }; }

# snes_dat_auto - gets the newest list before verifying (snes-dat.sh
# update --auto: at most every 10 minutes, only downloaded when it changed;
# messages on stderr). SNES_DAT_AUTO=0 turns it off.
snes_dat_auto() {
    [ "${SNES_DAT_AUTO:-1}" = 1 ] || return 0
    bash "$(dirname "${BASH_SOURCE[0]}")/../snes-dat.sh" update --auto >&2 || true
}

# snes_dat_version - the DAT's version line, empty without one
snes_dat_version() { [ -s "$SNES_DAT" ] && sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$SNES_DAT" | head -n1; }

# snes_dat_find <crc> <size> - the matching index lines
snes_dat_find() {
    [ -s "$SNES_INDEX" ] || return 1
    awk -F'\t' -v c="$1" -v s="$2" '$1 == c && $2 == s' "$SNES_INDEX"
}

# ---------------------------------------------------------------- zips, Parent/Clone (lib/romset.sh)
RS_NAME=SNES
RS_SCAN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/snes-scan.sh"
RS_DATA="$SNES_DATA"
RS_PREFIX=snes
RS_PC_NAME="Nintendo - Super Nintendo Entertainment System (Parent-Clone)"
RS_INDEX="$SNES_INDEX"
# snes_pc_auto - the newest Parent/Clone list before grouping (like snes_dat_auto)
snes_pc_auto() {
    [ "${SNES_DAT_AUTO:-1}" = 1 ] || return 0
    romset_pc_update --auto || true
    romset_retool_update --auto || true
}
