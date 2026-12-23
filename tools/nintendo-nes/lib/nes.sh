#!/usr/bin/env bash
# lib/nes.sh - reading NES ROMs (loose, or inside .zip/.7z), their headers,
# and the No-Intro list (DAT). Sourced by the nes-*.sh scripts.
#
# ROM formats recognised by their first bytes:
#   iNES / NES 2.0   "NES\x1a" + 12 bytes, then (trainer,) PRG, CHR
#   UNIF             "UNIF" + chunks (board name in MAPR)
#   FDS              "FDS\x1a" header (fwNES) or a raw disk ("\x01*NINTENDO-HVC*")
# The No-Intro list has each dump twice: with its iNES header (".nes", the
# whole file) and without it (".unh", the file minus 16 bytes), so a ROM is
# matched by its whole file first, then without its header (a dump whose
# header is wrong or missing still matches that way).

NES_DATA="${NES_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/curator/nintendo-nes}"
# (the tool was called "nes" before: its list moves to the new folder)
if [ -z "${NES_DATA_DIR:-}" ] && [ ! -e "$NES_DATA" ] && [ -d "${XDG_DATA_HOME:-$HOME/.local/share}/curator/nes" ]; then
    mv "${XDG_DATA_HOME:-$HOME/.local/share}/curator/nes" "$NES_DATA" 2>/dev/null
fi
NES_DAT="$NES_DATA/nes.dat"
NES_INDEX="$NES_DATA/nes-index.tsv"
NES_DAT_URL="${NES_DAT_URL:-https://raw.githubusercontent.com/libretro/libretro-database/master/metadat/no-intro/Nintendo%20-%20Nintendo%20Entertainment%20System.dat}"
NES_ROM_EXT="nes unf unif fds"

nes_7z() { command -v 7z || command -v 7zz || command -v 7za; }

# nes_crc <file|-> - CRC32, 8 lowercase hex digits
nes_crc() { cksum -a crc32b "${1:--}" 2>/dev/null | awk '{ printf "%08x\n", $1 }'; }

# nes_entries <file> - the NES ROMs a file holds: "<inner name>US<size>US<crc>"
# lines, US being the unit separator \x1f (inner name empty for a loose
# file; a tab can't separate fields that may be empty: bash's read merges
# runs of whitespace separators). Archives are listed without
# unpacking them (their listing has each file's CRC).
nes_entries() {
    local f="$1" z
    case "${f,,}" in
        *.zip)
            command -v unzip > /dev/null || return 1
            unzip -Z -v "$f" 2>/dev/null | awk '
                /^Central directory entry #/ { if (name != "") out(); name = ""; size = ""; crc = ""; want = 1; next }
                want && /^-+$/ { next }
                want && /^$/ { next }
                want { name = $0; sub(/^  /, "", name); want = 0; next }
                /^  32-bit CRC value \(hex\):/ { crc = tolower($NF) }
                /^  uncompressed size:/ { size = $(NF - 1) }
                function out() { if (name ~ /\.([nN][eE][sS]|[uU][nN][fF]|[uU][nN][iI][fF]|[fF][dD][sS])$/ && size != "") printf "%s\037%s\037%s\n", name, size, crc }
                END { if (name != "") out() }' ;;
        *.7z)
            z="$(nes_7z)" || return 1
            "$z" l -slt "$f" 2>/dev/null | awk -F' = ' '
                /^Path = / { p = $2 } /^Size = / { s = $2 } /^CRC = / { c = tolower($2) }
                /^$/ { if (p ~ /\.([nN][eE][sS]|[uU][nN][fF]|[uU][nN][iI][fF]|[fF][dD][sS])$/ && s != "" && c != "") printf "%s\037%s\037%s\n", p, s, c; p = ""; s = ""; c = "" }'
            ;;
        *.nes|*.unf|*.unif|*.fds)
            printf '\037%s\037%s\n' "$(stat -L -c %s "$f")" "$(nes_crc "$f")" ;;
        *) return 1 ;;
    esac
}

# nes_read <file> <inner name> - the ROM's bytes on stdout
nes_read() {
    local f="$1" inner="$2" z
    if [ -z "$inner" ]; then cat "$f"; return; fi
    case "${f,,}" in
        *.zip) unzip -p "$f" "$(printf '%s' "$inner" | sed 's/[][*?\\]/\\&/g')" ;;
        *.7z)  z="$(nes_7z)" && "$z" e -so "$f" "$inner" 2>/dev/null ;;
    esac
}

# nes_header <file with the ROM's first bytes> - KEY=VALUE lines:
#   FORMAT (iNES, NES 2.0, UNIF, FDS, unknown), and for iNES/NES 2.0:
#   MAPPER SUBMAPPER PRG (bytes) CHR (bytes) MIRRORING BATTERY TRAINER TV
#   DIRTY (iNES 1.0 bytes 12-15 not zero: the mapper's high bits are junk)
nes_header() {
    local h b
    h="$(head -c 16 "$1" | od -An -v -tx1 | tr -d ' \n')"
    case "$h" in
        4e45531a*)
            local -a B=()
            for ((b = 0; b < 16; b++)); do B[b]=$((16#${h:b*2:2})); done
            local f6=${B[6]} f7=${B[7]} nes2=0 mapper sub=0 prg chr tv mir dirty=0
            [ $(( f7 & 0x0C )) -eq 8 ] && nes2=1
            if [ "$nes2" -eq 1 ]; then
                mapper=$(( (f6 >> 4) | (f7 & 0xF0) | ((B[8] & 0x0F) << 8) ))
                sub=$(( B[8] >> 4 ))
                prg=$(( (B[4] | ((B[9] & 0x0F) << 8)) * 16384 ))
                chr=$(( (B[5] | ((B[9] & 0xF0) << 4)) * 8192 ))
                case $(( B[12] & 3 )) in 0) tv=NTSC ;; 1) tv=PAL ;; 2) tv="NTSC and PAL" ;; 3) tv=Dendy ;; esac
                echo "FORMAT=NES 2.0"
            else
                if [ $(( B[12] | B[13] | B[14] | B[15] )) -ne 0 ]; then dirty=1; mapper=$(( f6 >> 4 ))
                else mapper=$(( (f6 >> 4) | (f7 & 0xF0) )); fi
                prg=$(( B[4] * 16384 )); chr=$(( B[5] * 8192 ))
                [ $(( B[9] & 1 )) -eq 1 ] && tv=PAL || tv=NTSC
                echo "FORMAT=iNES"
            fi
            if [ $(( f6 & 8 )) -ne 0 ]; then mir="four-screen"; elif [ $(( f6 & 1 )) -ne 0 ]; then mir=vertical; else mir=horizontal; fi
            echo "MAPPER=$mapper"; echo "SUBMAPPER=$sub"; echo "PRG=$prg"; echo "CHR=$chr"
            echo "MIRRORING=$mir"; echo "BATTERY=$(( (f6 >> 1) & 1 ))"; echo "TRAINER=$(( (f6 >> 2) & 1 ))"
            echo "TV=$tv"; echo "DIRTY=$dirty" ;;
        554e4946*) echo "FORMAT=UNIF"
            local board
            board="$(LC_ALL=C grep -a -o 'MAPR....[ -~]*' "$1" 2>/dev/null | head -n1 | cut -c9-)"
            [ -n "$board" ] && echo "BOARD=$board" ;;
        4644531a*) echo "FORMAT=FDS"; echo "SIDES=$((16#${h:8:2}))" ;;
        012a4e494e54454e444f2d4856432a*) echo "FORMAT=FDS" ;;
        *) echo "FORMAT=unknown" ;;
    esac
}

# nes_mapper_name <number> - the board family for common mappers
nes_mapper_name() {
    case "$1" in
        0) echo NROM ;; 1) echo "MMC1 (SxROM)" ;; 2) echo "UxROM" ;; 3) echo CNROM ;; 4) echo "MMC3 (TxROM)" ;;
        5) echo "MMC5 (ExROM)" ;; 7) echo "AxROM" ;; 9) echo "MMC2 (PxROM)" ;; 10) echo "MMC4 (FxROM)" ;;
        11) echo "Color Dreams" ;; 13) echo CPROM ;; 16) echo "Bandai FCG" ;; 19) echo "Namco 163" ;;
        21|22|23|25) echo "Konami VRC2/VRC4" ;; 24|26) echo "Konami VRC6" ;; 34) echo "BNROM / NINA-001" ;;
        66) echo GxROM ;; 69) echo "Sunsoft FME-7" ;; 71) echo "Camerica" ;; 85) echo "Konami VRC7" ;;
        206) echo "Namco 118 / DxROM" ;; *) echo "" ;;
    esac
}

# ---------------------------------------------------------------- the No-Intro list

# nes_dat_index - (re)builds the index from the DAT: one line per ROM,
#   crc<TAB>size<TAB>sha1<TAB>md5<TAB>game name<TAB>rom name<TAB>region
# The game name is the rom name without its extension: No-Intro's full
# name, the one its Parent/Clone list uses. The DAT's own game name
# (libretro's copy) often drops tags: "2A03 Puritans (World)" for
# "2A03 Puritans (World) (Aftermarket) (Unl)", which hid them from Filter.
# NES_INDEX.format holds the index format; an older index is rebuilt.
NES_INDEX_FORMAT=2
nes_dat_index() {
    [ -s "$NES_DAT" ] || return 1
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
        }' "$NES_DAT" | LC_ALL=C sort -u > "$NES_INDEX.part" && mv "$NES_INDEX.part" "$NES_INDEX" \
        && echo "$NES_INDEX_FORMAT" > "$NES_INDEX.format"
}

nes_dat_ready() { { [ -s "$NES_INDEX" ] && [ "$(cat "$NES_INDEX.format" 2>/dev/null)" = "$NES_INDEX_FORMAT" ]; } || { [ -s "$NES_DAT" ] && nes_dat_index; }; }

# nes_dat_auto - gets the newest list before verifying (nes-dat.sh
# update --auto: at most every 10 minutes, only downloaded when it changed;
# messages on stderr). NES_DAT_AUTO=0 turns it off.
nes_dat_auto() {
    [ "${NES_DAT_AUTO:-1}" = 1 ] || return 0
    bash "$(dirname "${BASH_SOURCE[0]}")/../nes-dat.sh" update --auto >&2 || true
}

# nes_dat_version - the DAT's version line, empty without one
nes_dat_version() { [ -s "$NES_DAT" ] && sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$NES_DAT" | head -n1; }

# nes_dat_find <crc> <size> - the matching index lines
nes_dat_find() {
    [ -s "$NES_INDEX" ] || return 1
    awk -F'\t' -v c="$1" -v s="$2" '$1 == c && $2 == s' "$NES_INDEX"
}

# ---------------------------------------------------------------- zips, Parent/Clone (lib/romset.sh)
RS_NAME=NES
RS_SCAN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/nes-scan.sh"
RS_DATA="$NES_DATA"
RS_PREFIX=nes
RS_PC_NAME="Nintendo - Nintendo Entertainment System (Headered) (Parent-Clone)"
RS_INDEX="$NES_INDEX"
# nes_pc_auto - the newest Parent/Clone list before grouping (like nes_dat_auto)
nes_pc_auto() {
    [ "${NES_DAT_AUTO:-1}" = 1 ] || return 0
    romset_pc_update --auto || true
    romset_retool_update --auto || true
}
