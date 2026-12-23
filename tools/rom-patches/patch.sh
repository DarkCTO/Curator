#!/usr/bin/env bash
# patch.sh - applies ROM patches (IPS, UPS, BPS): translations, hacks,
# fixes. Also tells what a patch is for, finds its ROM, and makes patches.
#
# Usage: patch.sh apply [-o <out>] [--unheadered] <rom> <patch>...
#        patch.sh info <patch>
#        patch.sh find <patch> <file-or-folder>...
#        patch.sh create <original> <modified> <out.ips|.ups|.bps>
#
#   apply   patches a copy of the ROM; the ROM itself is never changed.
#           Several patches are applied in the order given (a
#           translation, then its addendum). The copy goes next to the
#           ROM as "<ROM's name> [<patch's name>].<ext>", or to -o <out>;
#           nothing is overwritten. The ROM and the patches can be inside
#           .zip archives (.7z too when 7z is installed): a patch archive
#           holding several patches needs the one named: "pack.zip#Fix.ips".
#           UPS and BPS patches say which ROM they're for (its size and
#           CRC32) and what the result must be: both are checked, and a ROM
#           that isn't the right one is refused. A ROM with a header the
#           patch doesn't expect is patched without it: a copier's 512 bytes
#           (SNES, PC Engine...) stays off, an iNES header (NES) is put back.
#           IPS patches carry no checksums: any ROM is patched, so make sure
#           it's the right one (info/find say which one a UPS/BPS wants).
#           --unheadered: remove a 512-byte copier header before an IPS
#           patch (for patches made for headerless ROMs).
#   info    the patch's format and, for UPS/BPS, the ROM it's for and the
#           result's size and CRC32. With the No-Intro lists the Curator
#           tools installed, the game it's for by name.
#   find    looks for the ROM a UPS/BPS patch is for, by size and CRC32:
#           loose ROMs and ROMs in .zip/.7z archives (read from their
#           listing, without unpacking), also with a header in front.
#   create  makes a patch turning <original> into <modified>; the format
#           is the extension of <out>. BPS is the one to choose: it carries
#           checksums, and any size.
#
# Exit status: 0 done; 1 bad use or a file missing; 2 not the ROM the patch
# is for; 3 a broken patch.
set -uo pipefail
export LC_ALL=C
P_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PATCH_PL="$P_DIR/lib/patch.pl"
PATCH_EXT_RE='\.(ips|ups|bps)$'
ROM_IDX_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/curator"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
die() { echo "$1" >&2; exit "${2:-1}"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

p_crc() { cksum -a crc32b "${1:--}" 2>/dev/null | awk '{ printf "%08x\n", $1 }'; }
p_7z() { command -v 7z || command -v 7zz || command -v 7za; }

# arc_list <archive> - "name<US>size<US>crc" per file inside
arc_list() {
    local z
    case "${1,,}" in
        *.zip) unzip -Z -v "$1" 2>/dev/null | awk '
                /^Central directory entry #/ { if (name != "") out(); name = ""; size = ""; crc = ""; want = 1; next }
                want && /^-+$/ { next }
                want && /^$/ { next }
                want { name = $0; sub(/^  /, "", name); want = 0; next }
                /^  32-bit CRC value \(hex\):/ { crc = tolower($NF) }
                /^  uncompressed size:/ { size = $(NF - 1) }
                function out() { if (name !~ /\/$/ && size != "") printf "%s\037%s\037%s\n", name, size, crc }
                END { if (name != "") out() }' ;;
        *.7z) z="$(p_7z)" || return 1
            "$z" l -slt "$1" 2>/dev/null | awk -F' = ' '
                /^Path = / { p = $2 } /^Size = / { s = $2 } /^CRC = / { c = tolower($2) } /^Attributes = D/ { s = "" }
                /^$/ { if (p != "" && s != "" && c != "") printf "%s\037%s\037%s\n", p, s, c; p = ""; s = ""; c = "" }' ;;
    esac
}
# arc_read <archive> <name> > file
arc_read() {
    local z
    case "${1,,}" in
        *.zip) unzip -p "$1" "$(printf '%s' "$2" | sed 's/[][*?\\]/\\&/g')" ;;
        *.7z) z="$(p_7z)" && "$z" e -so "$1" "$2" 2>/dev/null ;;
    esac
}
is_arc() { case "${1,,}" in *.zip|*.7z) return 0 ;; *) return 1 ;; esac; }

# get_patch <arg> <out> - the patch file (out of an archive when it's in
# one); prints its name
get_patch() {
    local a="$1" out="$2" arc inner n
    if [[ "$a" == *.zip#* || "$a" == *.7z#* || "$a" == *.ZIP#* || "$a" == *.7Z#* ]]; then arc="${a%%#*}"; inner="${a#*#}"
    elif is_arc "$a"; then arc="$a"; inner=""
    else
        [ -f "$a" ] || die "Not found: $a"
        cp -- "$a" "$out"; printf '%s' "$(basename "$a")"; return 0
    fi
    [ -f "$arc" ] || die "Not found: $arc"
    if [ -z "$inner" ]; then
        mapfile -t n < <(arc_list "$arc" | cut -d$'\x1f' -f1 | grep -iE "$PATCH_EXT_RE")
        [ "${#n[@]}" -gt 0 ] || die "No .ips, .ups or .bps patch in $arc"
        [ "${#n[@]}" -eq 1 ] || die "$(printf '%s holds %s patches: name the one to use, e.g. "%s#%s". In it:\n' "$arc" "${#n[@]}" "$arc" "${n[0]}"; printf '  %s\n' "${n[@]}")"
        inner="${n[0]}"
    fi
    arc_read "$arc" "$inner" > "$out" 2>/dev/null
    [ -s "$out" ] || die "Couldn't read $inner in $arc"
    printf '%s' "$(basename "$inner")"
}

# get_rom <arg> <out> - the ROM (out of an archive holding one); prints its name
get_rom() {
    local a="$1" out="$2" arc inner
    local -a n=()
    if [[ "$a" == *.zip#* || "$a" == *.7z#* || "$a" == *.ZIP#* || "$a" == *.7Z#* ]]; then arc="${a%%#*}"; inner="${a#*#}"
    elif is_arc "$a"; then arc="$a"; inner=""
    else
        [ -f "$a" ] || die "Not found: $a"
        cp -- "$a" "$out"; printf '%s' "$(basename "$a")"; return 0
    fi
    [ -f "$arc" ] || die "Not found: $arc"
    if [ -z "$inner" ]; then
        mapfile -t n < <(arc_list "$arc" | cut -d$'\x1f' -f1 | grep -viE '\.(txt|nfo|diz|htm|html|md|pdf|jpg|png)$')
        [ "${#n[@]}" -eq 1 ] || die "$arc holds ${#n[@]} files: name the ROM, e.g. \"$arc#${n[0]:-rom}\""
        inner="${n[0]}"
    fi
    arc_read "$arc" "$inner" > "$out" 2>/dev/null
    [ -s "$out" ] || die "Couldn't read $inner in $arc"
    printf '%s' "$(basename "$inner")"
}

# info_of <patch file> - loads the patch's KEY=VALUE info into PI[...]
declare -A PI=()
info_of() {
    local k v
    PI=()
    while IFS='=' read -r k v; do PI[$k]="$v"; done < <(perl "$PATCH_PL" info "$1" 2>"$TMP/info.err")
    [ -n "${PI[FORMAT]:-}" ] || die "$(cat "$TMP/info.err")" 3
}

# known_as <crc> <size> - the No-Intro name of a ROM, from the lists the
# Curator tools installed (their index files)
known_as() {
    local f
    for f in "$ROM_IDX_ROOT"/*/*-index.tsv "$ROM_IDX_ROOT"/*/*/*-index.tsv; do
        [ -f "$f" ] || continue
        awk -F'\t' -v c="$1" -v s="$2" '$1 == c && $2 == s { print $5; found = 1; exit } END { exit !found }' "$f" && return 0
    done
    return 1
}

# ---------------------------------------------------------------- commands

cmd_info() {
    [ $# -eq 1 ] || die "usage: patch.sh info <patch>"
    local name g
    name="$(get_patch "$1" "$TMP/p")" || exit $?
    info_of "$TMP/p"
    echo "Patch:   $name"
    case "${PI[FORMAT]}" in
        ips)
            echo "Format:  IPS (no checksums: it can't tell which ROM it's for)"
            echo "Records: ${PI[RECORDS]}; writes up to byte ${PI[MAX_END]}"
            [ -n "${PI[TRUNCATE]:-}" ] && echo "Cuts the ROM to ${PI[TRUNCATE]} bytes" ;;
        ups|bps)
            echo "Format:  ${PI[FORMAT]^^}"
            g="$(known_as "${PI[SOURCE_CRC]}" "${PI[SOURCE_SIZE]}")" || g=""
            echo "For:     ${PI[SOURCE_SIZE]} bytes, CRC32 ${PI[SOURCE_CRC]}${g:+ - $g (No-Intro)}"
            echo "Makes:   ${PI[TARGET_SIZE]} bytes, CRC32 ${PI[TARGET_CRC]}"
            [ "${PI[PATCH_OK]}" = 1 ] || echo "Warning: the patch's own checksum is wrong: it's damaged."
            [ -n "${PI[METADATA]:-}" ] && echo "Notes:   ${PI[METADATA]}"
            [ -z "$g" ] && echo "(Not in the No-Intro lists installed here: another system's, a newer dump, or an already-patched ROM.)" ;;
    esac
    return 0
}

cmd_find() {
    [ $# -ge 2 ] || die "usage: patch.sh find <patch> <file-or-folder>..."
    local name ss sc f inner size crc n=0 h
    name="$(get_patch "$1" "$TMP/p")" || exit $?; shift
    info_of "$TMP/p"
    [ "${PI[FORMAT]}" != ips ] || die "$name is an IPS patch: it has no checksums, so its ROM can't be found by them. Its readme usually names the ROM (and whether it's headered)."
    ss="${PI[SOURCE_SIZE]}"; sc="${PI[SOURCE_CRC]}"
    echo "Looking for ${ss} bytes, CRC32 ${sc}$(g="$(known_as "$sc" "$ss")" && echo " ($g)")..."
    # candidates: the size, or the size behind a header
    for src in "$@"; do
        [ -e "$src" ] || { echo "! Not found: $src"; continue; }
        while IFS= read -r -d '' f; do
            if is_arc "$f"; then
                while IFS=$'\x1f' read -r inner size crc; do
                    if [ "$size" = "$ss" ] && [ "$crc" = "$sc" ]; then echo "  found: $f#$inner"; n=$((n + 1))
                    elif [ "$size" = $((ss + 512)) ] || [ "$size" = $((ss + 16)) ]; then
                        h=$((size - ss))
                        [ "$(arc_read "$f" "$inner" | tail -c +$((h + 1)) | p_crc)" = "$sc" ] && { echo "  found: $f#$inner (with a $h-byte header, patched without it)"; n=$((n + 1)); }
                    fi
                done < <(arc_list "$f")
            else
                size="$(stat -L -c %s "$f")"
                if [ "$size" = "$ss" ] && [ "$(p_crc "$f")" = "$sc" ]; then echo "  found: $f"; n=$((n + 1))
                elif [ "$size" = $((ss + 512)) ] || [ "$size" = $((ss + 16)) ]; then
                    h=$((size - ss))
                    [ "$(tail -c +$((h + 1)) "$f" | p_crc)" = "$sc" ] && { echo "  found: $f (with a $h-byte header, patched without it)"; n=$((n + 1)); }
                fi
            fi
        done < <(if [ -d "$src" ]; then find -L "$src" -type f ! -path '*/.*' \( -size "${ss}c" -o -size "$((ss + 512))c" -o -size "$((ss + 16))c" -o -iname '*.zip' -o -iname '*.7z' \) -print0 2>/dev/null; else printf '%s\0' "$src"; fi)
    done
    echo "$n found."
    [ "$n" -gt 0 ]
}

cmd_apply() {
    local out="" unh=0 rom rname pname rc ext stem tags="" h hdr="" what
    while [ $# -gt 0 ]; do
        case "$1" in
            -o) out="${2:-}"; shift 2 ;;
            --unheadered) unh=1; shift ;;
            -*) die "Unknown option: $1" ;;
            *) break ;;
        esac
    done
    [ $# -ge 2 ] || die "usage: patch.sh apply [-o <out>] [--unheadered] <rom> <patch>..."
    rom="$1"; shift
    rname="$(get_rom "$rom" "$TMP/cur")" || exit $?
    echo "ROM:     $rname ($(stat -c %s "$TMP/cur") bytes, CRC32 $(p_crc "$TMP/cur"))"
    local i=0
    for p in "$@"; do
        i=$((i + 1))
        pname="$(get_patch "$p" "$TMP/p$i")" || exit $?
        info_of "$TMP/p$i"
        tags+="${tags:+ + }${pname%.*}"
        h=0
        if [ "${PI[FORMAT]}" = ips ]; then
            if [ "$unh" -eq 1 ] && [ "$i" -eq 1 ] && [ $(( $(stat -c %s "$TMP/cur") % 1024 )) -eq 512 ]; then
                tail -c +513 "$TMP/cur" > "$TMP/cur.x" && mv "$TMP/cur.x" "$TMP/cur"; echo "  removed the 512-byte copier header first"
            fi
        else
            # the patch's ROM behind a header: patch the data
            local size; size="$(stat -c %s "$TMP/cur")"
            if [ "$size" != "${PI[SOURCE_SIZE]}" ] || [ "$(p_crc "$TMP/cur")" != "${PI[SOURCE_CRC]}" ]; then
                for h in 512 16; do
                    [ "$size" -eq $(( ${PI[SOURCE_SIZE]} + h )) ] && [ "$(tail -c +$((h + 1)) "$TMP/cur" | p_crc)" = "${PI[SOURCE_CRC]}" ] && break
                    h=0
                done
                if [ "$h" -gt 0 ]; then
                    head -c "$h" "$TMP/cur" > "$TMP/hdr.$i"; tail -c +$((h + 1)) "$TMP/cur" > "$TMP/cur.x" && mv "$TMP/cur.x" "$TMP/cur"
                    if [ "$h" -eq 16 ] && [ "$(head -c 4 "$TMP/hdr.$i" | od -An -tx1 | tr -d ' \n')" = 4e45531a ]; then hdr="$TMP/hdr.$i"; what="its iNES header put back after"
                    else what="the header left off"; fi
                    echo "  the patch is for the ROM without its $h-byte header: patched without it ($what)"
                fi
            fi
        fi
        perl "$PATCH_PL" apply "$TMP/cur" "$TMP/p$i" "$TMP/new" > "$TMP/applied" 2> "$TMP/err"; rc=$?
        if [ "$rc" -ne 0 ]; then
            echo "  $pname: $(cat "$TMP/err")" >&2
            [ "$rc" -eq 2 ] && g="$(known_as "${PI[SOURCE_CRC]}" "${PI[SOURCE_SIZE]}")" && echo "  It's for: $g" >&2
            exit "$rc"
        fi
        if [ -n "$hdr" ] && [ "$h" -eq 16 ]; then cat "$hdr" "$TMP/new" > "$TMP/cur"; else mv "$TMP/new" "$TMP/cur"; fi
        case "$(cat "$TMP/applied")" in
            "APPLIED ips") echo "  applied $pname (IPS: no checksums to check against)" ;;
            *reverse) echo "  undid $pname (UPS: the ROM was its result; the original is back, checksum checked)" ;;
            *) echo "  applied $pname (${PI[FORMAT]^^}: the ROM and the result checked against the patch's checksums)" ;;
        esac
    done
    if [ -z "$out" ]; then
        ext="${rname##*.}"; stem="${rname%.*}"; [ "$ext" = "$rname" ] && ext="" && stem="$rname"
        out="$(dirname "${rom%%#*}")/$stem [${tags//\//-}]${ext:+.$ext}"
    fi
    [ -e "$out" ] && die "\"$out\" already exists: not overwritten (give another name with -o)."
    mkdir -p "$(dirname "$out")"
    cp -- "$TMP/cur" "$out.curator-tmp" && mv -n -- "$out.curator-tmp" "$out" && [ ! -e "$out.curator-tmp" ] || { rm -f "$out.curator-tmp"; die "Couldn't write $out"; }
    echo "Made:    $out ($(stat -c %s "$out") bytes, CRC32 $(p_crc "$out"))"
}

cmd_create() {
    [ $# -eq 3 ] || die "usage: patch.sh create <original> <modified> <out.ips|.ups|.bps>"
    [ -f "$1" ] && [ -f "$2" ] || die "Not found: $([ -f "$1" ] && echo "$2" || echo "$1")"
    [[ "${3,,}" =~ $PATCH_EXT_RE ]] || die "The patch's name says its format: .ips, .ups or .bps (BPS recommended)."
    [ -e "$3" ] && die "\"$3\" already exists: not overwritten."
    perl "$PATCH_PL" create "$1" "$2" "$3.curator-tmp.${3##*.}" || { rm -f "$3.curator-tmp.${3##*.}"; exit 1; }
    perl "$PATCH_PL" apply "$1" "$3.curator-tmp.${3##*.}" "$TMP/check" > /dev/null 2>&1 && cmp -s "$TMP/check" "$2" \
        || { rm -f "$3.curator-tmp.${3##*.}"; die "The new patch doesn't give the modified file back: not kept."; }
    mv -n -- "$3.curator-tmp.${3##*.}" "$3"
    echo "Made:    $3 ($(stat -c %s "$3") bytes; checked: it turns $(basename "$1") into $(basename "$2"))"
}

case "${1:-}" in
    apply) shift; cmd_apply "$@" ;;
    info) shift; cmd_info "$@" ;;
    find) shift; cmd_find "$@" ;;
    create) shift; cmd_create "$@" ;;
    -h|--help|"") usage; [ -n "${1:-}" ] ;;
    *) die "Unknown command: $1 (apply, info, find, create)" ;;
esac
