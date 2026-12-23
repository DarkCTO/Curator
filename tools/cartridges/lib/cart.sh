#!/usr/bin/env bash
# lib/cart.sh - one cartridge system's ROMs (loose, or inside .zip/.7z),
# their headers, and its No-Intro list (DAT). Sourced by the cart-*.sh
# scripts after CART_SYSTEM is set to an ES-DE system name from
# systems.tsv (gb, gba, megadrive, n64...): cart_use <system> loads it.
#
# A ROM is matched against No-Intro by its whole file first, then by its
# data the way No-Intro lists it:
#   lynx       a 64-byte "LYNX" header (.lnx) in front of the data
#   a78        a 128-byte "ATARI7800" header (.a78) in front of the data
#   copier512  a 512-byte header a copier added (size = 8 KiB blocks + 512)
#   n64        the byte order: No-Intro lists big-endian (.z64) and
#              byte-swapped (.v64) dumps; a little-endian one (.n64) is
#              matched by its data put in big-endian order
# so a dump whose header is missing, different or in another byte order
# is still recognised.

CART_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CART_TOOL="$(cd "$CART_LIB/.." && pwd)"
CART_SYSTEMS="$CART_TOOL/systems.tsv"
CART_DATA_ROOT="${CART_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/curator/cartridges}"
CART_DAT_BASE="${CART_DAT_BASE:-https://raw.githubusercontent.com/libretro/libretro-database/master/metadat/no-intro}"

cart_7z() { command -v 7z || command -v 7zz || command -v 7za; }

# cart_crc <file|-> - CRC32, 8 lowercase hex digits
cart_crc() { cksum -a crc32b "${1:--}" 2>/dev/null | awk '{ printf "%08x\n", $1 }'; }

# cart_systems - the systems: "system<TAB>label" lines
cart_systems() { grep -v '^#' "$CART_SYSTEMS" | cut -f1,2; }

# cart_known <system> - is it one of ours?
cart_known() { grep -q "^$1	" "$CART_SYSTEMS" 2>/dev/null; }

# cart_use <system> - loads the system's profile: CART_SYSTEM CART_LABEL
# CART_DATNAME CART_PCNAME CART_EXT CART_HEADER, its data files, and the
# settings lib/romset.sh needs (RS_*)
cart_use() {
    local line
    line="$(grep "^$1	" "$CART_SYSTEMS" 2>/dev/null | head -n1)"
    [ -n "$line" ] || { echo "Unknown system: $1 (see systems.tsv)" >&2; return 1; }
    IFS=$'\t' read -r CART_SYSTEM CART_LABEL CART_DATNAME CART_PCNAME CART_EXT CART_HEADER <<< "$line"
    export CART_SYSTEM
    # systems sharing a DAT (megadrive and genesis) share its files
    CART_KEY="$(printf '%s' "$CART_DATNAME" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//')"
    CART_DATA="$CART_DATA_ROOT/$CART_KEY"
    CART_DAT="$CART_DATA/$CART_KEY.dat"
    CART_INDEX="$CART_DATA/$CART_KEY-index.tsv"
    CART_DAT_URL="$CART_DAT_BASE/$(printf '%s' "$CART_DATNAME" | sed 's/ /%20/g').dat"
    # the extensions as an awk/grep pattern: \.(gb|sgb)$, any case
    CART_EXT_RE="\\.($(printf '%s' "$CART_EXT" | tr ' ' '|'))\$"
    RS_NAME="$CART_LABEL"
    RS_SCAN="$CART_TOOL/cart-scan.sh"
    RS_DATA="$CART_DATA"
    RS_PREFIX="$CART_KEY"
    RS_PC_NAME="$CART_PCNAME"; [ "$RS_PC_NAME" = - ] && RS_PC_NAME=""
    RS_INDEX="$CART_INDEX"
    RS_DAT_NAME="$CART_DATNAME"
    return 0
}

# cart_system_of <path> - the system a file or folder belongs to: the
# nearest folder (itself or a parent) named after one of our systems
cart_system_of() {
    local p d name
    p="$(readlink -f -- "$1" 2>/dev/null || printf '%s' "$1")"
    [ -d "$p" ] && d="$p" || d="$(dirname -- "$p")"
    while [ -n "$d" ] && [ "$d" != / ]; do
        name="$(basename -- "$d" | tr 'A-Z' 'a-z')"
        cart_known "$name" && { printf '%s' "$name"; return 0; }
        d="$(dirname -- "$d")"
    done
    return 1
}

# cart_args_system "$@" - for the scripts: picks the system from --system
# <s> (CART_ARGS gets the other arguments) or else from the first path
# given, then loads it. Fails with a message when it can't tell.
cart_args_system() {
    local s="${CART_SYSTEM:-}" a
    CART_ARGS=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --system) s="${2:-}"; shift 2 ;;
            --system=*) s="${1#--system=}"; shift ;;
            *) CART_ARGS+=("$1"); shift ;;
        esac
    done
    if [ -z "$s" ]; then
        for a in "${CART_ARGS[@]+"${CART_ARGS[@]}"}"; do
            [[ "$a" == -* ]] && continue
            [ -e "$a" ] || continue
            s="$(cart_system_of "$a")" && break
        done
    fi
    [ -n "$s" ] || { echo "Which system? Give --system <name> (see systems.tsv) or a folder named after it (ROMS/gba)." >&2; return 1; }
    cart_use "$s"
}

# cart_entries <file> - the ROMs a file holds: "<inner name>US<size>US<crc>"
# lines (US = \x1f; inner name empty for a loose file). Archives are listed
# without unpacking them (their listing has each file's CRC).
cart_entries() {
    local f="$1" z
    case "${f,,}" in
        *.zip)
            command -v unzip > /dev/null || return 1
            unzip -Z -v "$f" 2>/dev/null | awk -v re="$CART_EXT_RE" '
                /^Central directory entry #/ { if (name != "") out(); name = ""; size = ""; crc = ""; want = 1; next }
                want && /^-+$/ { next }
                want && /^$/ { next }
                want { name = $0; sub(/^  /, "", name); want = 0; next }
                /^  32-bit CRC value \(hex\):/ { crc = tolower($NF) }
                /^  uncompressed size:/ { size = $(NF - 1) }
                function out() { if (tolower(name) ~ re && size != "") printf "%s\037%s\037%s\n", name, size, crc }
                END { if (name != "") out() }' ;;
        *.7z)
            z="$(cart_7z)" || return 1
            "$z" l -slt "$f" 2>/dev/null | awk -F' = ' -v re="$CART_EXT_RE" '
                /^Path = / { p = $2 } /^Size = / { s = $2 } /^CRC = / { c = tolower($2) }
                /^$/ { if (tolower(p) ~ re && s != "" && c != "") printf "%s\037%s\037%s\n", p, s, c; p = ""; s = ""; c = "" }' ;;
        *)
            printf '%s' "${f,,}" | grep -Eq "$CART_EXT_RE" || return 1
            printf '\037%s\037%s\n' "$(stat -L -c %s "$f")" "$(cart_crc "$f")" ;;
    esac
}

# cart_read <file> <inner name> - the ROM's bytes on stdout
cart_read() {
    local f="$1" inner="$2" z
    if [ -z "$inner" ]; then cat "$f"; return; fi
    case "${f,,}" in
        *.zip) unzip -p "$f" "$(printf '%s' "$inner" | sed 's/[][*?\\]/\\&/g')" ;;
        *.7z)  z="$(cart_7z)" && "$z" e -so "$f" "$inner" 2>/dev/null ;;
    esac
}

# cart_needs_read - whether the system's header rule needs the ROM's bytes
# (without one, the archive listing's CRC is all a scan needs)
cart_needs_read() { [ "$CART_HEADER" != none ]; }

# cart_format <rom file> - what the ROM's first bytes say: KEY=VALUE lines
#   FORMAT  headered (a header the rule knows), plain, or for n64 the byte
#           order (big-endian, byte-swapped, little-endian, unknown)
#   SKIP    bytes of header before the data No-Intro lists headerless
#   SWAP    n64: how to put it in big-endian order (2: swap byte pairs,
#           4: reverse each 4 bytes), 0 when it is already
#   NAME    the name in the header, when it has one (Lynx, 7800)
cart_format() {
    local f="$1" h size
    case "$CART_HEADER" in
        lynx)
            h="$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')"
            if [ "$h" = 4c594e58 ]; then
                echo "FORMAT=headered"; echo "SKIP=64"
                echo "NAME=$(head -c 42 "$f" | tail -c +11 | tr -d '\000' | tr -cd '[:print:]')"
            else echo "FORMAT=plain"; echo "SKIP=0"; fi ;;
        a78)
            if [ "$(head -c 10 "$f" | tail -c 9)" = ATARI7800 ]; then
                echo "FORMAT=headered"; echo "SKIP=128"
                echo "NAME=$(head -c 49 "$f" | tail -c +18 | tr -d '\000' | tr -cd '[:print:]')"
            else echo "FORMAT=plain"; echo "SKIP=0"; fi ;;
        copier512)
            size="$(stat -L -c %s "$f")"
            if [ $(( size % 8192 )) -eq 512 ]; then echo "FORMAT=headered"; echo "SKIP=512"
            else echo "FORMAT=plain"; echo "SKIP=0"; fi ;;
        n64)
            h="$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')"
            case "$h" in
                80371240) echo "FORMAT=big-endian"; echo "SWAP=0" ;;
                37804012) echo "FORMAT=byte-swapped"; echo "SWAP=2" ;;
                40123780) echo "FORMAT=little-endian"; echo "SWAP=4" ;;
                *) echo "FORMAT=unknown"; echo "SWAP=0" ;;
            esac
            echo "SKIP=0" ;;
        *) echo "FORMAT=plain"; echo "SKIP=0" ;;
    esac
}

# cart_swap <2|4> - stdin to stdout with each 2 (or 4) bytes reversed
cart_swap() {
    perl -e 'binmode STDIN; binmode STDOUT; my $n = shift; local $/ = \1048576;
        while (my $b = <STDIN>) { $b .= "\0" x (($n - length($b) % $n) % $n);
            print $n == 2 ? pack("v*", unpack("n*", $b)) : pack("V*", unpack("N*", $b)) }' "$1"
}

# cart_data_crc <rom file> - the CRC32 of the data as No-Intro lists it
# headerless / big-endian, and its size: "crc<TAB>size"
cart_data_crc() {
    local f="$1" skip=0 swap=0 k v size
    while IFS='=' read -r k v; do case "$k" in SKIP) skip="$v" ;; SWAP) swap="$v" ;; esac; done < <(cart_format "$f")
    size="$(stat -L -c %s "$f")"
    if [ "$swap" != 0 ]; then printf '%s\t%s\n' "$(cart_swap "$swap" < "$f" | cart_crc)" "$size"
    elif [ "$skip" != 0 ]; then printf '%s\t%s\n' "$(tail -c +$((skip + 1)) "$f" | cart_crc)" "$((size - skip))"
    else printf '%s\t%s\n' "$(cart_crc "$f")" "$size"; fi
}

# ---------------------------------------------------------------- the No-Intro list

# cart_dat_index - (re)builds the index from the DAT: one line per ROM,
#   crc<TAB>size<TAB>sha1<TAB>md5<TAB>game name<TAB>rom name<TAB>region
# The game name is the rom name without its extension: No-Intro's full
# name, the one its Parent/Clone list uses.
CART_INDEX_FORMAT=1
cart_dat_index() {
    [ -s "$CART_DAT" ] || return 1
    awk '
        /^game \(/ { r = "" }
        /^\tregion "/ { r = $0; sub(/^\tregion "/, "", r); sub(/"$/, "", r) }
        /^\trom \(/ {
            n = $0; sub(/.*rom \( name "/, "", n); sub(/" size .*/, "", n)
            s = $0; sub(/.* size /, "", s); sub(/ .*/, "", s)
            c = $0; sub(/.* crc /, "", c); sub(/ .*/, "", c)
            m = $0; if (sub(/.* md5 /, "", m)) sub(/ .*/, "", m); else m = ""
            h = $0; if (sub(/.* sha1 /, "", h)) sub(/ .*/, "", h); else h = ""
            g = n; sub(/\.[^.]*$/, "", g)
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", tolower(c), s, tolower(h), tolower(m), g, n, r
        }' "$CART_DAT" | LC_ALL=C sort -u > "$CART_INDEX.part" && mv "$CART_INDEX.part" "$CART_INDEX" \
        && echo "$CART_INDEX_FORMAT" > "$CART_INDEX.format"
}

cart_dat_ready() { { [ -s "$CART_INDEX" ] && [ "$(cat "$CART_INDEX.format" 2>/dev/null)" = "$CART_INDEX_FORMAT" ]; } || { [ -s "$CART_DAT" ] && cart_dat_index; }; }

# cart_dat_auto - gets the newest list before verifying (cart-dat.sh
# update --auto: at most every 10 minutes, only downloaded when it changed;
# messages on stderr). CART_DAT_AUTO=0 turns it off.
cart_dat_auto() {
    [ "${CART_DAT_AUTO:-1}" = 1 ] || return 0
    bash "$CART_TOOL/cart-dat.sh" --system "$CART_SYSTEM" update --auto >&2 || true
}

# cart_pc_auto - the newest Parent/Clone list (before grouping, filtering)
cart_pc_auto() {
    [ "${CART_DAT_AUTO:-1}" = 1 ] || return 0
    romset_retool_update --auto || true
    [ -n "$RS_PC_NAME" ] || return 0
    romset_pc_update --auto || true
}

# cart_dat_version - the DAT's version line, empty without one
cart_dat_version() { [ -s "$CART_DAT" ] && sed -n 's/^[[:space:]]*version "\(.*\)"/\1/p' "$CART_DAT" | head -n1; }
