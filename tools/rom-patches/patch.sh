#!/usr/bin/env bash
# patch.sh - applies ROM patches (IPS, UPS, BPS): translations, hacks,
# fixes. Also tells what a patch is for, finds its ROM, and makes patches.
#
# Usage: patch.sh apply [-o <out>] [--unheadered] <rom> <patch>...
#        patch.sh info <patch>
#        patch.sh find <patch> <file-or-folder>...
#        patch.sh create <original> <modified> <out.ips|.ups|.bps>
#        patch.sh batch [-n] [--roms <folder>]... [--out-dir <folder>] <patch-or-folder>...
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
#   batch   applies a whole folder of patches (as downloaded: loose, or
#           the zips from romhacking.net and the like), each to the ROM it's
#           for, found in --roms (default: Curator's games folder). The ROM
#           a patch is for comes from:
#             UPS, BPS   the patch itself (the ROM's size and CRC32)
#             IPS        its readme: the "ROM / ISO Information" romhacking.net
#                        asked for (File/ROM CRC32, SHA-1, MD5, "Database
#                        match: <No-Intro name>"), or any CRC32/SHA-1/MD5
#                        it gives; a name or hash the installed No-Intro
#                        lists know also gives the ROM's size
#           Each patched copy goes next to its ROM (or into --out-dir),
#           named as apply names it; one that's there already is skipped, so
#           batch can run again as patches are added. Not applied, and
#           said why: a patch whose ROM isn't there, an IPS whose readme
#           names no ROM, an archive of several IPS variants sharing one
#           readme (pick one with apply). Patches meant to go on top of
#           another (addenda) need apply, in order. -n: say what it would do.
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


# ---------------------------------------------------------------- batch

# readme_wants - the ROM a readme (stdin) names: "crc|sha1|md5|name<TAB>value"
readme_wants() {
    perl -ne '
        s/\r//g;
        if (/Database match:\s*(.+?)\s*$/i) { print "name\t$1\n"; }
        while (/\bCRC(?:-?32)?\b[^\n]*?\b([0-9A-Fa-f]{8})\b/ig) { print "crc\t\L$1\n"; }
        while (/\b([0-9A-Fa-f]{40})\b/g) { print "sha1\t\L$1\n"; }
        if (/\bMD5\b/i) { while (/\b([0-9A-Fa-f]{32})\b/g) { print "md5\t\L$1\n"; } }
    ' | LC_ALL=C sort -u
}

# idx_find <kind> <value> - "crc<TAB>size<TAB>game" from the installed No-Intro lists
idx_find() {
    local f col
    case "$1" in crc) col=1 ;; sha1) col=3 ;; md5) col=4 ;; name) col=5 ;; *) return 1 ;; esac
    for f in "$ROM_IDX_ROOT"/*/*-index.tsv "$ROM_IDX_ROOT"/*/*/*-index.tsv; do
        [ -f "$f" ] || continue
        awk -F'\t' -v c="$col" -v v="$2" '(c == 5 ? ($5 == v || $6 == v) : $c == v) { print $1 "\t" $2 "\t" $5 }' "$f"
    done | LC_ALL=C sort -u
}

cmd_batch() {
    local dry=0 outdir="" f inner n
    local -a roms=() srcs=() conts=()
    while [ $# -gt 0 ]; do
        case "$1" in
            -n) dry=1; shift ;;
            --roms) roms+=("${2:-}"); shift 2 ;;
            --out-dir) outdir="${2:-}"; shift 2 ;;
            -*) die "Unknown option: $1" ;;
            *) srcs+=("$1"); shift ;;
        esac
    done
    [ "${#srcs[@]}" -gt 0 ] || die "usage: patch.sh batch [-n] [--roms <folder>]... [--out-dir <folder>] <patch-or-folder>..."
    [ "${#roms[@]}" -gt 0 ] || { [ -n "${CURATOR_GAMES_DIR:-}" ] && roms=("$CURATOR_GAMES_DIR"); }
    [ "${#roms[@]}" -gt 0 ] || die "Where are the ROMs? Give --roms <folder>."
    for f in "${roms[@]}"; do [ -d "$f" ] || die "Not a folder: $f"; done
    [ "$dry" -eq 1 ] && echo "Dry run: nothing will be made."

    # the patches: loose ones, and archives holding some
    while IFS= read -r -d '' f; do conts+=("$f"); done < <(
        for f in "${srcs[@]}"; do
            if [ -d "$f" ]; then find -L "$f" -type f \( -iname '*.ips' -o -iname '*.ups' -o -iname '*.bps' -o -iname '*.zip' -o -iname '*.7z' \) ! -path '*/.*' -print0
            elif [ -f "$f" ]; then printf '%s\0' "$f"
            else echo "! Not found: $f" >&2; fi
        done | LC_ALL=C sort -z)

    # the jobs: one per patch; J_* by job number
    local -a J_REF=() J_FMT=() J_TAG=() J_WANT=() J_WHY=()
    local j=0 c names readme pref tag fmt w k v size crc nIPS
    for c in "${conts[@]}"; do
        if is_arc "$c"; then
            mapfile -t names < <(arc_list "$c" | cut -d$'\x1f' -f1 | grep -iE "$PATCH_EXT_RE")
            [ "${#names[@]}" -gt 0 ] || continue
            readme="$(arc_list "$c" | cut -d$'\x1f' -f1 | grep -iE '\.(txt|nfo|diz|md|1st|me)$|readme' | while IFS= read -r n; do arc_read "$c" "$n"; echo; done)"
            nIPS="$(printf '%s\n' "${names[@]}" | grep -ciE '\.ips$')"
        else
            names=("")
            f="${c%.*}"
            readme="$(for n in "$f".txt "$f".TXT "$f".nfo; do [ -f "$n" ] && cat -- "$n"; done)"
            if [ -z "$readme" ] && [ "$(find "$(dirname "$c")" -maxdepth 1 -type f \( -iname '*.ips' -o -iname '*.ups' -o -iname '*.bps' \) | wc -l)" -eq 1 ]; then
                readme="$(find "$(dirname "$c")" -maxdepth 1 -type f \( -iname '*.txt' -o -iname '*.nfo' -o -iname 'readme*' \) -exec cat -- {} + 2>/dev/null)"
            fi
            nIPS=1
        fi
        for inner in "${names[@]}"; do
            if [ -n "$inner" ]; then
                pref="$c#$inner"
                if [ "${#names[@]}" -eq 1 ]; then tag="$(basename "${c%.*}")"; else tag="$(basename "${inner%.*}")"; fi
            else pref="$c"; tag="$(basename "${c%.*}")"; fi
            j=$((j + 1)); J_REF[j]="$pref"; J_TAG[j]="$tag"; J_WANT[j]=""; J_WHY[j]=""
            get_patch "$pref" "$TMP/bp" > /dev/null 2> "$TMP/bp.err" || { J_FMT[j]=bad; J_WHY[j]="$(head -n1 "$TMP/bp.err")"; continue; }
            PI=(); while IFS='=' read -r k v; do PI[$k]="$v"; done < <(perl "$PATCH_PL" info "$TMP/bp" 2>/dev/null)
            fmt="${PI[FORMAT]:-bad}"; J_FMT[j]="$fmt"
            case "$fmt" in
                ups|bps) J_WANT[j]="crc"$'\t'"${PI[SOURCE_CRC]}"$'\t'"${PI[SOURCE_SIZE]}" ;;
                ips)
                    if [ "$nIPS" -gt 1 ]; then J_WHY[j]="one of $nIPS IPS patches in $(basename "$c") sharing one readme: pick one with apply"; continue; fi
                    w=""
                    while IFS=$'\t' read -r k v; do
                        [ -n "$v" ] || continue
                        if [ "$k" = crc ]; then
                            size="$(idx_find crc "$v" | head -n1 | cut -f2)"; w+="crc"$'\t'"$v"$'\t'"${size:--}"$'\n'
                        else
                            w+="$k"$'\t'"$v"$'\t'"-"$'\n'
                            # a name or hash No-Intro knows: its CRC32 and size too
                            while IFS=$'\t' read -r crc size _; do w+="crc"$'\t'"$crc"$'\t'"$size"$'\n'; done < <(idx_find "$k" "$v")
                        fi
                    done < <(printf '%s' "$readme" | readme_wants)
                    [ -n "$w" ] || J_WHY[j]="IPS with no ROM named in a readme (no CRC32, SHA-1, MD5 or Database match)"
                    J_WANT[j]="$w" ;;
                *) J_WHY[j]="not an IPS, UPS or BPS patch" ;;
            esac
        done
    done
    [ "$j" -gt 0 ] || { echo "No patches found."; return 0; }

    # the ROMs: first what zips say of their files (CRC32 and size, nothing
    # unpacked) and the loose ROMs of a wanted size; then, for the patches
    # still without a ROM, the zipped ROMs of their sizes unpacked (to try
    # them without a header, and by SHA-1/MD5)
    local i
    want_sizes() {   # want_sizes [--known] <job>... - "--sizes a,b", or "--all" when a
                     # job has no size to go on (--known: never, just the sizes known)
        local only=0; [ "$1" = --known ] && { only=1; shift; }
        local i k v size known hashes all=0 sz=""
        for i in "$@"; do
            known=0; hashes=0
            while IFS=$'\t' read -r k v size; do
                [ -n "$k" ] || continue
                if [ "$size" != - ]; then sz+="$size,"; known=1; elif [ "$k" != name ]; then hashes=1; fi
            done <<< "${J_WANT[i]}"
            [ "$known" -eq 0 ] && [ "$hashes" -eq 1 ] && all=1
        done
        if [ "$all" -eq 1 ] && [ "$only" -eq 0 ]; then echo --all --max 268435456; else echo --sizes "${sz%,}"; fi
    }
    match_job() {   # match_job <job> - "header<TAB>path<TAB>inner" of its ROM
        local k v size
        while IFS=$'\t' read -r k v size; do
            [ -n "$k" ] || continue
            awk -F'\t' -v k="$k" -v v="$v" -v s="$size" '
                (k == "crc" && $5 == v && (s == "-" || $4 == s)) || (k == "sha1" && $6 == v) || (k == "md5" && $7 == v) { print $3 "\t" $1 "\t" $2 }' "$TMP/inv.tsv"
        done <<< "${J_WANT[$1]}" | LC_ALL=C sort -t$'\t' -k1,1n -s | head -n1
    }
    local -a todo=() rest=()
    local -A HIT=()
    for ((i = 1; i <= j; i++)); do [ -z "${J_WHY[i]}" ] && todo+=("$i"); done
    echo "Reading the ROMs in ${roms[*]}..."
    if [ "${#todo[@]}" -gt 0 ]; then
        for f in "${roms[@]}"; do find -L "$f" -type f ! -path '*/.*' ! -path '*/filtered/*' -print0; done > "$TMP/roms.lst"
        # shellcheck disable=SC2046
        perl "$P_DIR/lib/romhash.pl" --cheap $(want_sizes --known "${todo[@]}") < "$TMP/roms.lst" > "$TMP/inv.tsv"
        for i in "${todo[@]}"; do HIT[$i]="$(match_job "$i")"; [ -n "${HIT[$i]}" ] || rest+=("$i"); done
        if [ "${#rest[@]}" -gt 0 ]; then
            local how; how="$(want_sizes "${rest[@]}")"
            [[ "$how" == --all* ]] && echo "  (reading every ROM: a readme gives a checksum without the ROM's size)"
            # shellcheck disable=SC2086
            perl "$P_DIR/lib/romhash.pl" $how < "$TMP/roms.lst" >> "$TMP/inv.tsv"
            for i in "${rest[@]}"; do HIT[$i]="$(match_job "$i")"; done
        fi
    fi

    local applied=0 done_=0 missing=0 skipped=0 failed=0 hit rpath rinner hdr ext stem rname out rc
    local -a args
    for ((i = 1; i <= j; i++)); do
        p="${J_REF[i]}"
        if [ -n "${J_WHY[i]}" ]; then echo "  skip: $p: ${J_WHY[i]}"; skipped=$((skipped + 1)); continue; fi
        hit="${HIT[$i]:-}"   # the first ROM matching what the patch wants, a headerless match last
        if [ -z "$hit" ]; then
            local what; what="$(awk -F'\t' '$1 == "name" { print $2; exit }' <<< "${J_WANT[i]}")"
            [ -n "$what" ] || what="$(awk -F'\t' 'NF { print $1 " " $2; exit }' <<< "${J_WANT[i]}")"
            echo "  no ROM: $p (wants $what)"; missing=$((missing + 1)); continue
        fi
        IFS=$'\t' read -r hdr rpath rinner <<< "$hit"
        args=()
        if [ "${J_FMT[i]}" = ips ] && [ "$hdr" -eq 16 ]; then
            echo "  skip: $p: it's for the ROM without its iNES header (apply it by hand to a headerless copy)"; skipped=$((skipped + 1)); continue
        fi
        [ "${J_FMT[i]}" = ips ] && [ "$hdr" -eq 512 ] && args+=(--unheadered)
        rname="$rpath"; [ "$rinner" != - ] && rname="$rinner"; rname="${rname##*/}"
        ext="${rname##*.}"; stem="${rname%.*}"; [ "$ext" = "$rname" ] && { ext=""; stem="$rname"; }
        out="${outdir:-$(dirname "$rpath")}/$stem [${J_TAG[i]//\//-}]${ext:+.$ext}"
        if [ -e "$out" ]; then echo "  there already: $(basename "$out")"; done_=$((done_ + 1)); continue; fi
        local rom="$rpath"; [ "$rinner" != - ] && rom="$rpath#$rinner"
        if [ "$dry" -eq 1 ]; then
            echo "  would apply: $(basename "$p") -> $rom$([ "$hdr" -ne 0 ] && echo " (without its $hdr-byte header)")"
            echo "               makes $out"; applied=$((applied + 1)); continue
        fi
        local rc
        if bash "$0" apply "${args[@]}" -o "$out" "$rom" "$p" > "$TMP/one" 2>&1; then
            echo "  applied: $(basename "$p") -> $(basename "$out")"; applied=$((applied + 1))
        else
            rc=$?
            echo "  failed: $p on $rom:"; sed 's/^/    /' "$TMP/one"; failed=$((failed + 1))
        fi
    done
    echo "$applied $([ "$dry" -eq 1 ] && echo "to apply" || echo applied), $done_ there already, $missing without their ROM, $skipped skipped$([ "$failed" -eq 0 ] || echo ", $failed failed")."
    [ "$failed" -eq 0 ]
}

case "${1:-}" in
    batch) shift; cmd_batch "$@" ;;
    apply) shift; cmd_apply "$@" ;;
    info) shift; cmd_info "$@" ;;
    find) shift; cmd_find "$@" ;;
    create) shift; cmd_create "$@" ;;
    -h|--help|"") usage; [ -n "${1:-}" ] ;;
    *) die "Unknown command: $1 (apply, info, find, create, batch)" ;;
esac
