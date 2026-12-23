#!/usr/bin/env bash
# lib/romset.sh - compress/decompress and group/ungroup for cartridge ROM
# sets verified against No-Intro. Kept identical in every tool that uses
# it (nintendo-nes, nintendo-snes, cartridges); the tool sets, before
# sourcing it:
#   RS_NAME     the system, for messages ("NES")
#   RS_SCAN     its scan script (<scan> --tsv <file-or-folder>...: file,
#               ROM inside, size, CRC32, data CRC32, format, extra, status,
#               No-Intro game, No-Intro file name)
#   RS_DATA     its data folder (the Parent/Clone list goes there too)
#   RS_PREFIX   file name prefix there ("nes")
#   RS_PC_NAME  the No-Intro Parent/Clone DAT's name
#   RS_INDEX    its No-Intro index (crc, size, sha1, ...: to check the
#               Parent/Clone list against)
#   RS_DAT_NAME (optional) the No-Intro DAT's name, to find retool's clone
#               list by when the Parent/Clone name doesn't
#
# Zips: romzip.pl (next to this file) writes them. TorrentZip is the
# format No-Intro sets come in: the same ROM always gives the same zip, so
# a ROM matching the No-Intro DAT gives the zip everyone else has.
#
# Parent/Clone: No-Intro's own lists (DAT-o-MATIC's "Parent/Clone XML")
# say which dumps are the same game (regions, revisions): each clone names
# its parent. libretro's copy of the lists leaves that out, so the daily
# Parent/Clone pack is read from a public mirror on GitHub (dantob/auto-
# datfile-generator, rebuilt from DAT-o-MATIC every day). The pack is about
# 100 MB for all systems: only this system's DAT is read out of it (HTTP
# range requests), and only when the mirror's list says its version
# changed. It's checked to be this system's list and to agree with the
# No-Intro list in use.
#
# 1G1R (Filter's --one) uses retool's hand-made data when it can get it
# (github.com/unexpectedpanda/retool-clonelists-metadata, BSD-3): this
# system's clone list says which titles are one game (Tetris and Tengen's
# Tetris aren't), with a priority among them, and internal-config.json
# lists the editions to put last (Virtual Console, collections, budget...).
# lib/retool.pl reads them. Without them the Parent/Clone list groups.
ROMSET_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROMZIP="$ROMSET_DIR/romzip.pl"
source "$ROMSET_DIR/progress.sh"
RS_PC_LIST_URL="${CURATOR_PC_LIST_URL:-https://github.com/dantob/auto-datfile-generator/releases/latest/download/no-intro_parent-clone.xml}"
RS_PC_ZIP_URL="${CURATOR_PC_ZIP_URL:-https://github.com/dantob/auto-datfile-generator/releases/latest/download/no-intro_parent-clone.zip}"
RS_PC_DAT="$RS_DATA/$RS_PREFIX-pc.dat"
RS_PC_TSV="$RS_DATA/$RS_PREFIX-pc.tsv"        # game<TAB>title (the group's folder name)
RS_PC_VERSION="$RS_DATA/$RS_PREFIX-pc.version"
RS_RETOOL_URL="${CURATOR_RETOOL_URL:-https://raw.githubusercontent.com/unexpectedpanda/retool-clonelists-metadata/main}"
RS_RETOOL_DIR="$RS_DATA/retool"
RS_RETOOL_CL="$RS_RETOOL_DIR/$RS_PREFIX-clonelist.json"
RS_RETOOL_CONF="$RS_RETOOL_DIR/internal-config.json"

rs_crc() { cksum -a crc32b "${1:--}" 2>/dev/null | awk '{ printf "%08x\n", $1 }'; }
rs_need_perl() {
    perl -MCompress::Raw::Zlib -e 1 2>/dev/null || { echo "Perl with its Compress::Raw::Zlib module is needed (it comes with Perl)." >&2; return 1; }
}

# ---------------------------------------------------------------- zips

rs_style_label() {   # rs_style_label <style>
    case "$1" in torrentzip) echo "TorrentZip" ;; *) echo "zip, deflate level ${1#zip }" ;; esac
}

# rs_dat_match <rom file> [<name>] - checks a ROM against the No-Intro list
# by all its checksums. Prints "match<TAB>SHA-1" when its size, CRC32, MD5
# and SHA-1 are one dump's in the list (and, given a name, that dump's file
# name is it); else "mismatch<TAB>why" or "unknown".
rs_dat_match() {
    local f="$1" want="${2:-}" size crc md5 sha line
    [ -s "$RS_INDEX" ] || { printf 'unknown\tno No-Intro list\n'; return; }
    size="$(stat -c %s "$f")"; crc="$(rs_crc "$f")"
    sha="$(sha1sum < "$f" | cut -d' ' -f1)"; md5="$(md5sum < "$f" | cut -d' ' -f1)"
    line="$(awk -F'\t' -v h="$sha" '$3 == h { print; exit }' "$RS_INDEX")"
    if [ -z "$line" ]; then
        if awk -F'\t' -v c="$crc" -v s="$size" '$1 == c && $2 == s { f = 1 } END { exit !f }' "$RS_INDEX"; then
            printf 'mismatch\tits CRC32 is in the list but its SHA-1 isn'"'"'t\n'
        else printf 'unknown\n'; fi
        return
    fi
    awk -F'\t' -v c="$crc" -v s="$size" -v m="$md5" -v n="$want" '{
        if ($1 != c) { print "mismatch\tCRC32 differs from the list"; exit }
        if ($2 != s) { print "mismatch\tsize differs from the list"; exit }
        if ($4 != "" && $4 != m) { print "mismatch\tMD5 differs from the list"; exit }
        if (n != "" && $6 != n) { print "mismatch\tNo-Intro names it \"" $6 "\""; exit }
        print "match\t" $3 }' <<< "$line"
}

# rs_parallel <what> <rows> <function> <counter>... - runs <function> <row>
# for each "key<US>row" line of <rows>, several at once (curator_jobs). Rows
# sharing a key run in the same worker, one after the other: rows that
# could write the same file share a key, so two workers never race for a
# name. The named counters, which <function> adds to, are added up from
# every worker afterwards. Output comes as the rows finish.
rs_parallel() {
    local _what="$1" _rows="$2" _fn="$3"; shift 3
    local -a _pids=() _vals=()
    local -A _slot=()
    local _d _j _t _i=0 _w _l _k _v
    _t=$(wc -l < "$_rows"); [ "$_t" -gt 0 ] || return 0
    _j=$(curator_jobs); [ "$_j" -gt "$_t" ] && _j=$_t
    _d=$(mktemp -d)
    while IFS= read -r _l; do
        _k="${_l%%$'\x1f'*}"
        [ -n "${_slot[$_k]+x}" ] || { _slot[$_k]=$(( _i % _j )); _i=$((_i + 1)); }
        printf '%s\n' "${_l#*$'\x1f'}" >> "$_d/in.${_slot[$_k]}"
    done < "$_rows"
    for ((_w = 0; _w < _j; _w++)); do
        [ -f "$_d/in.$_w" ] || continue
        (
            for _v; do printf -v "$_v" 0; done
            _c=0
            while IFS= read -r _l <&3; do
                "$_fn" "$_l"
                _c=$((_c + 1)); _k="${_l%%$'\x1f'*}"; printf '%s\t%s\n' "$_c" "${_k##*/}" > "$_d/n.$_w"
            done 3< "$_d/in.$_w"
            for _v; do printf '%s\n' "${!_v}"; done > "$_d/s.$_w"
        ) < /dev/null &
        _pids+=($!)
    done
    progress_wait "$_d" "$_t" "$_what" "${_pids[@]}"
    progress_done
    for _w in "$_d"/s.*; do
        [ -f "$_w" ] || continue
        mapfile -t _vals < "$_w"
        _i=0
        for _v; do printf -v "$_v" '%s' $(( ${!_v} + ${_vals[_i]:-0} )); _i=$((_i + 1)); done
    done
    rm -rf "$_d"
}

# rs_compress_one <row> - Compress for one ROM (romset_compress's settings)
rs_compress_one() {
    local f inner size crc dcrc fmt x status game rname dir src name zip why tmp got extra
    IFS=$'\x1f' read -r f inner size crc dcrc fmt x status game rname <<< "$1"
    [ "$f" = ERROR ] && { echo "! $inner"; rc=1; return; }
    dir="$(dirname "$f")"
    # the ROM's name in the zip: No-Intro's for a verified dump
    if [ "$status" = verified ] && [ -n "$rname" ]; then name="${rname//\//-}"
    elif [ -n "$inner" ]; then name="$(basename "$inner")"; else name="$(basename "$f")"; fi
    why=""
    if [ -n "$inner" ]; then
        case "${f,,}" in *.zip) ;; *) echo "  skip (only zips): $(basename "$f")"; skipped=$((skipped + 1)); return ;; esac
        [ "${count[$f]}" -eq 1 ] || { echo "  skip (holds ${count[$f]} ROMs): $(basename "$f")"; skipped=$((skipped + 1)); return; }
        extra="$(unzip -Z1 "$f" 2>/dev/null | grep -v '/$' | grep -vxF -- "$inner" | paste -sd, | sed 's/,/, /g')"
        [ "$(perl "$ROMZIP" info "$f" 2>/dev/null)" = "$style" ] || why="not a $(rs_style_label "$style")"
        [ -n "$extra" ] && why="${why:+$why; }holds $extra"
        [ "$inner" = "$name" ] || why="${why:+$why; }the ROM inside is \"$inner\""
        if [ -z "$why" ]; then same=$((same + 1)); return; fi
    fi
    zip="$dir/${name%.*}.zip"
    if [ -n "$inner" ] && [ "$zip" != "$f" ] && [ -e "$zip" ]; then zip="$f"; fi   # keep its name if the new one is taken
    if [ -z "$inner" ] && [ -e "$zip" ]; then echo "  skip (\"$(basename "$zip")\" exists): $(basename "$f")"; skipped=$((skipped + 1)); return; fi
    if [ "$dry" -eq 1 ]; then
        if [ -n "$inner" ]; then echo "  would rezip: $(basename "$f")$([ "$zip" != "$f" ] && echo " -> $(basename "$zip")") ($why)"
        else echo "  would zip: $(basename "$f") -> $(basename "$zip") ($(rs_style_label "$style"))"; fi
        n=$((n + 1)); return
    fi
    tmp="$(mktemp -d "$dir/.curator-zip.XXXXXX")" || { rc=1; return; }
    if [ -n "$inner" ]; then
        unzip -q -o "$f" -d "$tmp/x" 2>/dev/null
        src="$tmp/x/$inner"
        [ -f "$src" ] && [ "$(rs_crc "$src")" = "$crc" ] || { echo "  $(basename "$f"): the ROM didn't unpack right: left alone" >&2; rm -rf "$tmp"; rc=1; return; }
        mv -- "$src" "$tmp/$name"
    else
        cp -p -- "$f" "$tmp/$name" || { rm -rf "$tmp"; rc=1; return; }
    fi
    if [ "$style" = torrentzip ]; then perl "$ROMZIP" torrentzip "$tmp/new.zip" "$tmp/$name"
    else perl "$ROMZIP" zip "${style#zip }" "$tmp/new.zip" "$tmp/$name"; fi || { echo "  couldn't zip $(basename "$f")" >&2; rm -rf "$tmp"; rc=1; return; }
    unzip -p "$tmp/new.zip" > "$tmp/back" 2>/dev/null
    got="$(rs_crc "$tmp/back")"
    [ "$got" = "$crc" ] || { echo "  $(basename "$f"): the new zip doesn't read back the same: left alone" >&2; rm -rf "$tmp"; rc=1; return; }
    # a No-Intro dump: the ROM in the zip must be the list's, every checksum and its name
    local dm="" dmwhy=""
    if [ "$status" = verified ]; then
        IFS=$'\t' read -r dm dmwhy <<< "$(rs_dat_match "$tmp/back" "$name")"
        [ "$dm" = match ] || { echo "  $(basename "$f"): the ROM in the new zip doesn't match No-Intro (${dmwhy:-$dm}): left alone" >&2; rm -rf "$tmp"; rc=1; return; }
    fi
    touch -r "$f" "$tmp/new.zip"
    if [ "$zip" = "$f" ]; then mv -f -- "$tmp/new.zip" "$zip"
    else   # the old file goes only once the new zip is in place (mv -n doesn't overwrite; then it stays here)
        mv -n -- "$tmp/new.zip" "$zip" && [ ! -e "$tmp/new.zip" ] || { echo "  \"$(basename "$zip")\" appeared meanwhile: left $(basename "$f") alone" >&2; rm -rf "$tmp"; rc=1; return; }
        rm -f -- "$f"
    fi
    rm -rf "$tmp"
    local note=""; [ "$dm" = match ] && note="; the ROM matches No-Intro: SHA-1 ${dmwhy:0:12}..."
    if [ -n "$inner" ]; then echo "  rezipped: $(basename "$f")$([ "$zip" != "$f" ] && echo " -> $(basename "$zip")") (was: $why$note)"
    else echo "  zipped: $(basename "$f") -> $(basename "$zip") ($(rs_style_label "$style")$note)"; fi
    n=$((n + 1))
}

# romset_compress [-n] [--level <1-9>] <file-or-folder>...
# Makes each ROM's zip the one No-Intro sets have: a TorrentZip holding just
# the ROM, named as No-Intro names it (for a verified dump; others keep
# their name). A TorrentZip of a dump is the same, byte for byte, for
# everyone, so the zip itself matches a clean No-Intro set.
#   a loose ROM       becomes "<name>.zip"
#   a zip that isn't  (not a TorrentZip, other files in it such as a site's
#   that already      note, or the ROM inside not named as No-Intro names
#                     it) is made again; what's left out is listed
# The new zip is checked before the old file is removed: the ROM is read
# back out of it and, for a dump in the No-Intro list, its size, CRC32, MD5
# and SHA-1 and its name must be the list's (else the new zip is thrown
# away). --check: a report of how each zip and loose ROM stands (TorrentZip
# or not, other files, the ROM inside against the list), changing nothing. --level <n>: a plain zip at that deflate level instead
# (not matching No-Intro sets). Skipped: archives holding several ROMs,
# .7z archives, and names that are taken. Nothing is overwritten.
romset_compress() {
    local dry=0 style=torrentzip f inner size crc dcrc fmt x status game rname rc=0 n=0 same=0 skipped=0
    local dir src name zip why tmp got extra
    while [ $# -gt 0 ]; do
        case "$1" in
            -n) dry=1 ;;
            --torrentzip) style=torrentzip ;;
            --check) shift; romset_check "$@"; return ;;
            --level) [[ "${2:-}" =~ ^[1-9]$ ]] || { echo "--level needs 1-9" >&2; return 1; }; style="zip $2"; shift ;;
            *) break ;;
        esac
        shift
    done
    [ $# -gt 0 ] || { echo "Name the ROMs or folders to compress." >&2; return 1; }
    rs_need_perl || return 1
    [ "$dry" -eq 1 ] && echo "Dry run: nothing will be changed."
    local rows; rows="$(mktemp)"
    "$RS_SCAN" --tsv "$@" > "$rows"
    declare -A count=()
    while IFS=$'\x1f' read -r f inner _; do [ -n "$inner" ] && [ "$f" != ERROR ] && count[$f]=$(( ${count[$f]:-0} + 1 )); done < <(tr '\t' '\037' < "$rows")
    # the zip each ROM becomes: rows that could make the same one share a worker
    local key
    while IFS=$'\x1f' read -r f inner size crc dcrc fmt x status game rname; do
        if [ "$status" = verified ] && [ -n "$rname" ]; then name="${rname//\//-}"
        elif [ -n "$inner" ]; then name="${inner##*/}"; else name="${f##*/}"; fi
        key="${f%/*}/${name%.*}"; printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "${key,,}" "$f" "$inner" "$size" "$crc" "$dcrc" "$fmt" "$x" "$status" "$game" "$rname"
    done < <(tr '\t' '\037' < "$rows") > "$rows.k"
    rs_parallel "$([ "$dry" -eq 1 ] && echo looking at || echo zipping)" "$rows.k" rs_compress_one n same skipped rc
    [ "$rc" -eq 0 ] || rc=1
    rm -f "$rows" "$rows.k"
    echo "$([ "$dry" -eq 1 ] && echo "Would zip" || echo "Zipped") $n; $same already as No-Intro sets have them; skipped $skipped."
    return "$rc"
}

# rs_check_one <row> - the zip check for one ROM (romset_check's counters)
rs_check_one() {
    local f inner size crc dcrc fmt x status game rname m why rom
    local -a issues=()
    IFS=$'\x1f' read -r f inner size crc dcrc fmt x status game rname <<< "$1"
    [ "$f" = ERROR ] && { echo "  ! $inner"; return; }
    issues=()
    if [ -n "$inner" ]; then
        case "${f,,}" in *.zip) ;; *) echo "  to fix:   $(basename "$f") (a .7z: Compress takes only zips)"; fix=$((fix + 1)); return ;; esac
        [ "${count[$f]}" -eq 1 ] || { echo "  to fix:   $(basename "$f") (holds ${count[$f]} ROMs)"; fix=$((fix + 1)); return; }
        rm -rf "$tmp/x.$BASHPID"; unzip -q -o "$f" -d "$tmp/x.$BASHPID" 2>/dev/null; rom="$tmp/x.$BASHPID/$inner"
        [ "$(perl "$ROMZIP" info "$f" 2>/dev/null)" = torrentzip ] || issues+=("not a TorrentZip")
        local extra; extra="$(unzip -Z1 "$f" 2>/dev/null | grep -v '/$' | grep -vxF -- "$inner" | paste -sd, | sed 's/,/, /g')"
        [ -n "$extra" ] && issues+=("holds $extra")
    else
        rom="$f"; issues+=("loose")
    fi
    IFS=$'\t' read -r m why <<< "$(rs_dat_match "$rom")"
    if [ "$m" = match ] && [ -n "$inner" ] && [ "$inner" != "$rname" ]; then issues+=("the ROM inside is \"$inner\", No-Intro's name is \"$rname\""); fi
    case "$m" in
        match)
            if [ "${#issues[@]}" -eq 0 ]; then echo "  ok:       $(basename "$f") (TorrentZip; the ROM matches No-Intro: size, CRC32, MD5, SHA-1 ${why:0:12}...)"; ok=$((ok + 1))
            else echo "  to fix:   $(basename "$f") ($(IFS=';'; echo "${issues[*]}" | sed 's/;/; /g'); the ROM matches No-Intro)"; fix=$((fix + 1)); fi ;;
        mismatch) echo "  mismatch: $(basename "$f") ($why)"; bad=$((bad + 1)) ;;
        *)        echo "  unknown:  $(basename "$f") (not in the No-Intro list$([ "${#issues[@]}" -gt 0 ] && echo "; ${issues[*]}"))"; unk=$((unk + 1)) ;;
    esac
}

# romset_check <file-or-folder>... - how each zip and loose ROM stands
# against a clean No-Intro set, changing nothing:
#   ok        a TorrentZip holding just the ROM, named as No-Intro names
#             it, and the ROM matches the list (size, CRC32, MD5, SHA-1)
#   to fix    what Compress would change (not a TorrentZip, other files,
#             the name inside; or a loose ROM)
#   mismatch  the ROM's checksums aren't the list's dump
#   unknown   not in the No-Intro list
romset_check() {
    local f inner size crc dcrc fmt x status game rname tmp m why issues ok=0 fix=0 bad=0 unk=0 rom
    [ $# -gt 0 ] || { echo "Name the zips or folders to check." >&2; return 1; }
    local rows; rows="$(mktemp)"; tmp="$(mktemp -d)"
    "$RS_SCAN" --tsv "$@" > "$rows"
    declare -A count=()
    while IFS=$'\x1f' read -r f inner _; do [ -n "$inner" ] && [ "$f" != ERROR ] && count[$f]=$(( ${count[$f]:-0} + 1 )); done < <(tr '\t' '\037' < "$rows")
    tr '\t' '\037' < "$rows" | awk '{ print NR "\037" $0 }' > "$rows.k"
    rs_parallel checking "$rows.k" rs_check_one ok fix bad unk
    rm -rf "$rows" "$rows.k" "$tmp"
    echo "$ok as a clean No-Intro set has them, $fix to fix (Compress), $bad not matching No-Intro, $unk not in No-Intro."
    [ "$bad" -eq 0 ]
}

# rs_decompress_one <row> - Decompress for one zip (romset_decompress's settings)
rs_decompress_one() {
    local f inner size crc rest dir out tmp extra
    IFS=$'\x1f' read -r f inner size crc rest <<< "$1"
    [ "$f" = ERROR ] && { echo "! $inner"; rc=1; return; }
    [ -n "$inner" ] || return
    case "${f,,}" in *.zip) ;; *) echo "  skip (only zips): $(basename "$f")"; skipped=$((skipped + 1)); return ;; esac
    [ "${count[$f]}" -eq 1 ] || { echo "  skip (holds ${count[$f]} ROMs): $(basename "$f")"; skipped=$((skipped + 1)); return; }
    dir="$(dirname "$f")"; out="$dir/$(basename "$inner")"
    if [ -e "$out" ]; then echo "  skip (\"$(basename "$out")\" exists): $(basename "$f")"; skipped=$((skipped + 1)); return; fi
    extra="$(unzip -Z1 "$f" 2>/dev/null | grep -v '/$' | grep -vxF -- "$inner" | paste -sd, | sed 's/,/, /g')"
    if [ "$dry" -eq 1 ]; then echo "  would unzip: $(basename "$f") -> $(basename "$out")${extra:+ (leaving out: $extra)}"; n=$((n + 1)); return; fi
    tmp="$(mktemp -d "$dir/.curator-unzip.XXXXXX")" || { rc=1; return; }
    unzip -q -o "$f" -d "$tmp" 2>/dev/null
    if [ ! -f "$tmp/$inner" ] || [ "$(rs_crc "$tmp/$inner")" != "$crc" ]; then
        echo "  $(basename "$f"): the ROM didn't unpack right: kept the zip" >&2; rm -rf "$tmp"; rc=1; return
    fi
    mv -n -- "$tmp/$inner" "$out" && [ ! -e "$tmp/$inner" ] || { echo "  couldn't write $out" >&2; rm -rf "$tmp"; rc=1; return; }
    rm -rf "$tmp"; touch -r "$f" "$out"; rm -f -- "$f"
    echo "  unzipped: $(basename "$f") -> $(basename "$out")${extra:+ (left out: $extra)}"; n=$((n + 1))
}

# romset_decompress [-n] <file-or-folder>...
# Each zip holding one ROM becomes that loose ROM (named as inside the
# zip), checked against the CRC32 before the zip is removed. Other files in
# the zip (a site's note, say) are left out and listed. Skipped: zips
# holding several ROMs, .7z archives, and ROMs whose name is taken.
romset_decompress() {
    local dry=0 f inner size crc rest dir out n=0 skipped=0 rc=0 tmp extra
    [ "${1:-}" = -n ] && { dry=1; shift; }
    [ $# -gt 0 ] || { echo "Name the zips or folders to decompress." >&2; return 1; }
    [ "$dry" -eq 1 ] && echo "Dry run: nothing will be changed."
    local rows; rows="$(mktemp)"
    "$RS_SCAN" --tsv "$@" > "$rows"
    declare -A count=()
    while IFS=$'\x1f' read -r f inner _; do [ -n "$inner" ] && [ "$f" != ERROR ] && count[$f]=$(( ${count[$f]:-0} + 1 )); done < <(tr '\t' '\037' < "$rows")
    # the ROM each zip becomes: zips holding the same name share a worker
    local key
    while IFS=$'\x1f' read -r f inner rest; do
        key="${f%/*}/${inner##*/}"; printf '%s\037%s\037%s\037%s\n' "${key,,}" "$f" "$inner" "$rest"
    done < <(tr '\t' '\037' < "$rows") > "$rows.k"
    rs_parallel "$([ "$dry" -eq 1 ] && echo looking at || echo unzipping)" "$rows.k" rs_decompress_one n skipped rc
    [ "$rc" -eq 0 ] || rc=1
    rm -f "$rows" "$rows.k"
    echo "$([ "$dry" -eq 1 ] && echo "Would unzip" || echo "Unzipped") $n zip(s); skipped $skipped."
    return "$rc"
}

# ---------------------------------------------------------------- Parent/Clone

# romset_pc_update [--auto] - gets this system's Parent/Clone list if the
# mirror has a newer one (--auto: at most every 10 minutes, quiet unless
# something changed or failed)
romset_pc_update() {
    local auto=0 list ver have re tmp name games known
    [ "${1:-}" = --auto ] && auto=1
    if [ "$auto" -eq 1 ] && [ -s "$RS_PC_TSV" ] && [ -n "$(find "$RS_PC_VERSION" -mmin -10 2>/dev/null)" ]; then return 0; fi
    rs_need_perl || return 1
    mkdir -p "$RS_DATA"; tmp="$(mktemp -d)"
    if ! curl -fsSL -m 60 --retry 2 -o "$tmp/list.xml" "$RS_PC_LIST_URL"; then
        echo "Couldn't check for a newer $RS_NAME Parent/Clone list ($RS_PC_LIST_URL)$([ -s "$RS_PC_TSV" ] && echo ": using the one here")." >&2
        rm -rf "$tmp"; [ -s "$RS_PC_TSV" ]; return
    fi
    ver="$(tr -d '\n' < "$tmp/list.xml" | sed 's#<datfile>#\n#g' | grep -F "<name>$RS_PC_NAME</name>" | sed -n 's#.*<version>\([^<]*\)</version>.*#\1#p' | head -n1)"
    [ -n "$ver" ] || { echo "The mirror lists no \"$RS_PC_NAME\"." >&2; rm -rf "$tmp"; [ -s "$RS_PC_TSV" ]; return; }
    have="$(cat "$RS_PC_VERSION" 2>/dev/null)"
    if [ "$have" = "$ver" ] && [ -s "$RS_PC_TSV" ]; then
        touch "$RS_PC_VERSION"; [ "$auto" -eq 1 ] || echo "$RS_NAME Parent/Clone list: up to date ($ver)."
        rm -rf "$tmp"; return 0
    fi
    echo "Getting the $RS_NAME Parent/Clone list $ver (only this system's DAT, out of the mirror's pack)..." >&2
    re="^$(printf '%s' "$RS_PC_NAME" | sed 's/[][\.*^$()+?{}|]/\\&/g') \\("
    name="$(perl "$ROMZIP" remote "$RS_PC_ZIP_URL" "$re" "$tmp/pc.dat")" || { rm -rf "$tmp"; [ -s "$RS_PC_TSV" ]; return; }
    # this system's list, and agreeing with the No-Intro list in use
    grep -q "<name>$(printf '%s' "$RS_PC_NAME" | sed 's/&/\&amp;/g')</name>" <(head -c 4096 "$tmp/pc.dat") \
        || { echo "The Parent/Clone file ($name) isn't the $RS_NAME list: not used." >&2; rm -rf "$tmp"; return 1; }
    games="$(grep -c '<game ' "$tmp/pc.dat")"
    [ "$games" -gt 100 ] || { echo "The Parent/Clone file has too few games ($games): not used." >&2; rm -rf "$tmp"; return 1; }
    if [ -s "$RS_INDEX" ]; then
        known="$(grep -o 'sha1="[0-9a-f]*"' "$tmp/pc.dat" | cut -d'"' -f2 | sort -u | LC_ALL=C join - <(cut -f3 "$RS_INDEX" | LC_ALL=C sort -u) | wc -l)"
        total="$(grep -o 'sha1="[0-9a-f]*"' "$tmp/pc.dat" | sort -u | wc -l)"
        [ $(( known * 100 )) -ge $(( total * 80 )) ] || { echo "The Parent/Clone list doesn't agree with the No-Intro list ($known of $total dumps found): not used." >&2; rm -rf "$tmp"; return 1; }
    fi
    mv -f "$tmp/pc.dat" "$RS_PC_DAT"
    rs_pc_index && printf '%s\n' "$ver" > "$RS_PC_VERSION"
    echo "$RS_NAME Parent/Clone list: $ver ($games games, $(awk -F'\t' '{ t[$2] = 1 } END { print length(t) }' "$RS_PC_TSV") titles)." >&2
    rm -rf "$tmp"
}

# rs_pc_index - game -> title: the group is the parent and its clones; its
# title is the name of its USA release (else World, else Europe, else the
# parent), without the parts in brackets: "Adventure Island"
rs_pc_index() {
    awk '
        function un(s) { gsub(/&quot;/, "\"", s); gsub(/&apos;/, "\047", s); gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s); gsub(/&amp;/, "\\&", s); return s }
        /<game / {
            n = $0; sub(/.*<game name="/, "", n); sub(/".*/, "", n); n = un(n)
            p = n; if (match($0, /cloneof="[^"]*"/)) { p = un(substr($0, RSTART + 9, RLENGTH - 10)) }
            grp[n] = p; names[++c] = n
            r = (n ~ /\((USA|USA, [^)]*|[^)]*, USA)\)/) ? 1 : (n ~ /\(World\)/) ? 2 : (n ~ /\((Europe|Europe, [^)]*)\)/) ? 3 : 9
            if (n == p && r > 4) r = 4
            if (!(p in best) || r < rank[p] || (r == rank[p] && length(n) < length(best[p]))) { best[p] = n; rank[p] = r }
        }
        END {
            for (i = 1; i <= c; i++) {
                n = names[i]; t = best[grp[n]]
                gsub(/ \([^)]*\)/, "", t); gsub(/ \[[^]]*\]/, "", t); gsub(/\//, "-", t); sub(/ +$/, "", t)
                print n "\t" t
            }
        }' "$RS_PC_DAT" | LC_ALL=C sort -u > "$RS_PC_TSV.part" && mv -f "$RS_PC_TSV.part" "$RS_PC_TSV"
}

romset_pc_ready() { [ -s "$RS_PC_TSV" ]; }

# romset_retool_update [--auto] - gets retool's clone list for this system
# and its internal-config.json when they changed (--auto: at most once a
# day, quiet unless something changed or failed). The clone list is
# checked against the sha256 retool publishes for it.
romset_retool_update() {
    local auto=0 tmp pick file sum have url
    [ "${1:-}" = --auto ] && auto=1
    if [ "$auto" -eq 1 ] && [ -s "$RS_RETOOL_CONF" ] && [ -n "$(find "$RS_RETOOL_DIR/checked" -mmin -1440 2>/dev/null)" ]; then return 0; fi
    command -v perl > /dev/null && perl -MJSON::PP -e 1 2>/dev/null || { echo "retool's data needs perl with JSON::PP: 1G1R uses the Parent/Clone list." >&2; return 1; }
    mkdir -p "$RS_RETOOL_DIR"; tmp="$(mktemp -d)"
    if ! curl -fsSL -m 60 --retry 2 -o "$tmp/hash.json" "$RS_RETOOL_URL/clonelists/hash.json" \
        || ! curl -fsSL -m 60 --retry 2 -o "$tmp/config.json" "$RS_RETOOL_URL/config/internal-config.json"; then
        echo "Couldn't check for newer retool data ($RS_RETOOL_URL)$([ -s "$RS_RETOOL_CONF" ] && echo ": using the one here")." >&2
        rm -rf "$tmp"; [ -s "$RS_RETOOL_CONF" ]; return
    fi
    perl -MJSON::PP -e 'local $/; my $c = decode_json(<STDIN>); exit !($c->{defaultRegionOrder} && $c->{modernEditions})' < "$tmp/config.json" \
        || { echo "retool's internal-config.json isn't what it should be: not used." >&2; rm -rf "$tmp"; return 1; }
    cmp -s "$tmp/config.json" "$RS_RETOOL_CONF" || { mv -f "$tmp/config.json" "$RS_RETOOL_CONF"; [ "$auto" -eq 1 ] || echo "retool's internal-config.json: updated." >&2; }
    if pick="$(perl "$ROMSET_DIR/retool.pl" pick "$tmp/hash.json" "$RS_PC_NAME" "${RS_DAT_NAME:-}")"; then
        IFS=$'\t' read -r file sum <<< "$pick"
        have="$(cat "$RS_RETOOL_CL.sha256" 2>/dev/null)"
        if [ "$have" = "$sum" ] && [ -s "$RS_RETOOL_CL" ]; then
            [ "$auto" -eq 1 ] || echo "retool's $RS_NAME clone list: up to date."
        else
            url="$RS_RETOOL_URL/clonelists/$(printf '%s' "$file" | sed 's/%/%25/g; s/ /%20/g; s/#/%23/g; s/&/%26/g')"
            if curl -fsSL -m 60 --retry 2 -o "$tmp/cl.json" "$url" && [ "$(sha256sum < "$tmp/cl.json" | cut -d' ' -f1)" = "$sum" ]; then
                mv -f "$tmp/cl.json" "$RS_RETOOL_CL"; printf '%s\n' "$sum" > "$RS_RETOOL_CL.sha256"
                echo "retool's $RS_NAME clone list: $file ($(grep -o '"group"' "$RS_RETOOL_CL" | wc -l) groups)." >&2
            else
                echo "Couldn't get retool's $RS_NAME clone list right ($file)$([ -s "$RS_RETOOL_CL" ] && echo ": using the one here")." >&2
            fi
        fi
    else
        rm -f "$RS_RETOOL_CL" "$RS_RETOOL_CL.sha256"   # (retool has none for this system)
        [ "$auto" -eq 1 ] || echo "retool has no clone list for $RS_NAME: the Parent/Clone list groups."
    fi
    touch "$RS_RETOOL_DIR/checked"; rm -rf "$tmp"
}
romset_retool_ready() { [ -s "$RS_RETOOL_CL" ]; }
romset_pc_version() { cat "$RS_PC_VERSION" 2>/dev/null; }

# rs_titles <rows file> - "file<TAB>title" for each file holding one known ROM
rs_titles() {
    awk -F'\t' 'NR == FNR { t[$1] = $2; next }
                $1 != "ERROR" { n[$1]++; g[$1] = $9 }
                END { for (f in n) if (n[f] == 1 && (g[f] in t)) print f "\t" t[g[f]] }' "$RS_PC_TSV" "$1"
}

# romset_group [-n] [--all] <folder>...
# Puts the regional versions (and revisions) of a game, as No-Intro links
# them, into one folder named after the game: <folder>/Adventure Island/.
# Only titles you have two or more files of (--all: every known game). Only
# files directly in the folder are moved; nothing is overwritten.
romset_group() {
    local dry=0 all=0 d f t n=0 skipped=0 rc=0 rows
    while [ $# -gt 0 ]; do case "$1" in -n) dry=1 ;; --all) all=1 ;; *) break ;; esac; shift; done
    [ $# -gt 0 ] || { echo "Name the folders to group." >&2; return 1; }
    romset_pc_ready || { echo "No Parent/Clone list yet (it's downloaded first; check the connection)." >&2; return 1; }
    [ "$dry" -eq 1 ] && echo "Dry run: nothing will be moved."
    rows="$(mktemp)"
    for d in "$@"; do
        [ -d "$d" ] || { echo "Not a folder: $d" >&2; rc=1; continue; }
        d="${d%/}"
        "$RS_SCAN" --tsv --shallow "$d" > "$rows.scan"
        rs_titles "$rows.scan" | awk -F'\t' -v d="$d" '{ x = $1; sub(/\/[^\/]*$/, "", x) } x == d' > "$rows"
        declare -A cnt=()
        while IFS=$'\t' read -r f t; do cnt[$t]=$(( ${cnt[$t]:-0} + 1 )); done < "$rows"
        local pi=0 pt; pt="$(wc -l < "$rows")"
        while IFS=$'\t' read -r f t; do
            pi=$((pi + 1)); progress "$pi" "$pt" "$([ "$dry" -eq 1 ] && echo looking at || echo moving)" "$(basename "$f")"
            [ "$all" -eq 1 ] || [ "${cnt[$t]}" -ge 2 ] || continue
            if [ -e "$d/$t/$(basename "$f")" ]; then echo "  skip (\"$t/$(basename "$f")\" exists): $(basename "$f")"; skipped=$((skipped + 1)); continue; fi
            if [ "$dry" -eq 1 ]; then echo "  would move: $(basename "$f") -> $t/"; n=$((n + 1)); continue; fi
            mkdir -p "$d/$t" && mv -n -- "$f" "$d/$t/" && [ ! -e "$f" ] \
                && { echo "  moved: $(basename "$f") -> $t/"; n=$((n + 1)); } || { echo "  couldn't move $f" >&2; rc=1; }
        done < <(sort -t$'\t' -k2,2 -k1,1 "$rows")
        unset cnt
    done
    rm -f "$rows" "$rows.scan"; progress_done
    echo "$([ "$dry" -eq 1 ] && echo "Would move" || echo "Moved") $n file(s); skipped $skipped."
    return "$rc"
}

# romset_ungroup [-n] <folder>...
# Undoes romset_group: a game folder (the folder given, or one directly in
# it) whose ROMs are all versions of the game it's named after has them
# moved back up a level, and is removed when empty. Other folders are left
# alone.
romset_ungroup() {
    local dry=0 d g f t n=0 skipped=0 rc=0 rows bad
    [ "${1:-}" = -n ] && { dry=1; shift; }
    [ $# -gt 0 ] || { echo "Name the folders to ungroup." >&2; return 1; }
    romset_pc_ready || { echo "No Parent/Clone list yet (it's downloaded first; check the connection)." >&2; return 1; }
    [ "$dry" -eq 1 ] && echo "Dry run: nothing will be moved."
    rows="$(mktemp)"
    for d in "$@"; do
        [ -d "$d" ] || { echo "Not a folder: $d" >&2; rc=1; continue; }
        d="${d%/}"
        local gt gi=0; gt=$(( $(find "$d" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name "$RS_FILTERED" | wc -l) + 1 ))
        { printf '%s\n' "$d"; find "$d" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name "$RS_FILTERED" | LC_ALL=C sort; } | while IFS= read -r g; do
            gi=$((gi + 1)); progress "$gi" "$gt" "folders" "$(basename "$g")"
            [ -n "$(find "$g" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)" ] && continue   # game folders have no subfolders
            CURATOR_PROGRESS= "$RS_SCAN" --tsv --shallow "$g" > "$rows.scan" 2>/dev/null
            [ -s "$rows.scan" ] || continue
            rs_titles "$rows.scan" > "$rows"
            # every ROM in it known, and all of this folder's game
            bad="$(awk -F'\t' '$1 != "ERROR" { print $1 }' "$rows.scan" | sort -u | while IFS= read -r f; do
                       t="$(awk -F'\t' -v f="$f" '$1 == f { print $2 }' "$rows")"; [ "$t" = "$(basename "$g")" ] || echo x; done)"
            [ -z "$bad" ] || continue
            while IFS=$'\t' read -r f t; do
                if [ -e "$(dirname "$g")/$(basename "$f")" ]; then echo "  skip (\"$(basename "$f")\" exists above): $t/$(basename "$f")"; continue; fi
                if [ "$dry" -eq 1 ]; then echo "  would move: $t/$(basename "$f") -> ./"; continue; fi
                mv -n -- "$f" "$(dirname "$g")/" && [ ! -e "$f" ] && echo "  moved: $t/$(basename "$f") -> ./" || echo "  couldn't move $f" >&2
            done < "$rows"
            if [ "$dry" -eq 0 ]; then
                rmdir -- "$g" 2>/dev/null && echo "  removed the empty folder: $(basename "$g")/" \
                    || echo "  kept $(basename "$g")/: it still holds other files"
            fi
        done
    done
    rm -f "$rows" "$rows.scan"
    return "$rc"
}

# ---------------------------------------------------------------- filters
# A filter moves the files of games you don't want (a No-Intro tag in the
# name: "(Pirate)", "(Beta)"...; or an older revision) into "filtered/" in
# the games folder, keeping their path: Adventure Island/X.zip becomes
# filtered/Adventure Island/X.zip, and Unfilter moves it back. Curator still
# lists filtered games (to put them back); front ends leave them out (files
# in a folder named "filtered" aren't games to them). Why each file was
# filtered is kept in filtered/.curator-filtered.tsv (path<TAB>why<TAB>date).
# filtered/noload.txt tells ES-DE to skip the folder where it lists a games
# folder as it is.
RS_FILTERED=filtered
RS_FILTER_RECORD=.curator-filtered.tsv

# rs_filter_names <folder> - one line per file not filtered yet:
# path<TAB>name (No-Intro's name for a known dump, else the file's).
# Archives holding several ROMs are left out.
rs_filter_names() {
    "$RS_SCAN" --tsv "$1" | awk -F'\t' -v r="$1/" '
        $1 == "ERROR" { next }
        { rel = substr($1, length(r) + 1); if (("/" rel) ~ /\/filtered\//) next }
        ($1 in name) { multi[$1] = 1; next }
        { order[++n] = $1; name[$1] = $9 }
        END {
            for (i = 1; i <= n; i++) {
                f = order[i]; if (f in multi) continue
                nm = name[f]; if (nm == "") { nm = f; sub(/.*\//, "", nm); sub(/\.[^.]*$/, "", nm) }
                print f "\t" nm
            }
        }'
}

# rs_filter_plan <names> <tags> <latest> <list> [<one> <prefer>] - reads
# rs_filter_names lines. <tags>: tab-separated tags to filter; <latest> 1:
# also older revisions of a game you have a newer one of; <one> 1: one
# version of each game (1G1R) - the versions of a game are retool's clone
# list group (lib/retool.pl), else No-Intro's Parent/Clone group, else the
# names without tags; the one kept is, in order (retool's): a release
# before a pre-release (Beta, Proto, Demo...), Pirate or bad dump; the tag
# earliest in <prefer> (tab-separated, e.g. USA, World, Europe); the clone
# list's priority; not a rerelease; licensed; not budget; fewer pre-release tags; the
# newest revision; promoted, not demoted editions; the shortest name. Prints path<TAB>why for
# each file to filter; with <list> 1 instead each tag in the names and how
# many files have it (tag<TAB>count; "@rev<TAB>n" older revisions, "@one<TAB>n"
# what 1G1R would move).
# Tags: each element of a (...) group ("(USA, Europe)": USA, Europe; "(En,Fr)":
# En, Fr), a number at the end dropped ("Proto 2", "Rev A": Proto, Rev),
# "v1.1" as Version, dates as Dated; [...] groups keep their brackets ([b]).
rs_filter_plan() {
    local rt=/dev/null
    if [ "${5:-0}" = 1 ] || [ "$4" = 1 ]; then   # retool's groups and ranks for 1G1R
        rt="$(mktemp)"
        perl "$ROMSET_DIR/retool.pl" rank --clonelist "$RS_RETOOL_CL" --config "$RS_RETOOL_CONF" < "$1" > "$rt" 2>/dev/null || : > "$rt"
    fi
    awk -F'\t' -v want="$2" -v latest="$3" -v list="$4" -v one="${5:-0}" -v prefer="${6:-}" -v pctsv="$RS_PC_TSV" -v rtf="$rt" '
        function trim(s) { gsub(/^ +| +$/, "", s); return s }
        function kind(e) {
            if (e ~ /^Rev /) return "Rev"
            if (e ~ /^v[0-9]/) return "Version"
            if (e ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9](-[0-9][0-9])?$/) return "Dated"
            if (e ~ / [^ ]*[0-9][^ ]*$/) sub(/ [^ ]*$/, "", e)   # "Proto 2", "Byte-Off 2024"
            return e
        }
        function revval(e,   a, n, i, p, s) {   # comparable: zero-padded parts
            if (e ~ /^Rev /) e = substr(e, 5); else e = substr(e, 2)
            n = split(e, a, "."); s = ""
            for (i = 1; i <= n; i++) {
                p = a[i]
                if (p ~ /^[0-9]+$/) p = sprintf("%06d", p)
                else if (p ~ /^[A-Z]$/) p = sprintf("%06d", index("ABCDEFGHIJKLMNOPQRSTUVWXYZ", p))
                else p = sprintf("%6s", p)
                s = s p "."
            }
            return s
        }
        BEGIN {
            n = split(want, w, "\t"); for (i = 1; i <= n; i++) if (w[i] != "") WANT[w[i]] = 1
            n = split(prefer, w, "\t"); for (i = 1; i <= n; i++) if (w[i] != "" && !(w[i] in PREF)) PREF[w[i]] = i
            split("Beta Proto Demo Sample Alpha Promo Kiosk Pirate", w, " "); for (i in w) PRE[w[i]] = 1
            if ((one || list) && pctsv != "") while ((getline line < pctsv) > 0) { split(line, w, "\t"); TITLE[w[1]] = w[2] }
            while ((getline line < rtf) > 0) { split(line, w, "\t"); RG[w[1]] = w[2]; RP[w[1]] = w[3] + 0; RF[w[1]] = w[4] }
        }
        {
            f = $1; nm = $2; order[++nf] = f; why[f] = ""; rv[f] = "000000."; rt[f] = "the first release"
            name[f] = nm; pr[f] = 999; pre[f] = 0
            prio[f] = (f in RP) ? RP[f] : 1; fl[f] = (f in RF) ? RF[f] : ""
            if ((f in RG) && RG[f] != "-") gk[f] = "rt\t" RG[f]
            else if (nm in TITLE) gk[f] = "pc\t" TITLE[nm]
            else { t = nm; gsub(/ *(\([^()]*\)|\[[^][]*\])/, "", t); gk[f] = "nm\t" t }
            s = nm
            while (match(s, /\([^()]*\)|\[[^][]*\]/)) {
                g = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
                br = substr(g, 1, 1) == "["; in_ = substr(g, 2, length(g) - 2)
                if (!br && (in_ ~ /^Rev [0-9A-Z.]+$/ || in_ ~ /^v[0-9][0-9.]*[a-z]?$/)) { rv[f] = revval(in_); rt[f] = in_ }
                m = split(in_, el, ",")
                for (i = 1; i <= m; i++) {
                    e = trim(el[i]); if (e == "") continue
                    k = br ? "[" e "]" : kind(e)
                    if ((f, k) in got) continue
                    got[f, k] = 1; cnt[k]++
                    if (k in WANT) why[f] = why[f] (why[f] == "" ? "" : ", ") k
                    if ((k in PREF) && PREF[k] < pr[f]) pr[f] = PREF[k]
                    if (k in PRE) pre[f]++
                }
            }
            if (nm ~ /\[b[0-9]*\]/) pre[f]++   # a bad dump
            key = nm; gsub(/ \((Rev [0-9A-Z.]+|v[0-9][0-9.]*[a-z]?)\)/, "", key); keyof[f] = key
            if (why[f] == "" && (!(key in best) || rv[f] > best[key])) { best[key] = rv[f]; bestt[key] = rt[f] }
        }
        function has(f, c) { return index(fl[f], c) > 0 }
        function better(a, b) {   # a is a better version to keep than b (retool'"'"'s order)
            if ((pre[a] > 0) != (pre[b] > 0)) return pre[b] > 0   # a release before a Beta, Proto, Pirate, bad dump
            if (pr[a] != pr[b]) return pr[a] < pr[b]               # your regions and languages
            if (prio[a] != prio[b]) return prio[a] < prio[b]       # the clone list'"'"'s choice
            if (has(a, "m") != has(b, "m")) return has(b, "m")     # the original before a rerelease
            if (has(a, "u") != has(b, "u")) return has(b, "u")     # licensed before unlicensed
            if (has(a, "b") != has(b, "b")) return has(b, "b")     # not a budget edition
            if (pre[a] != pre[b]) return pre[a] < pre[b]
            if (rv[a] != rv[b]) return rv[a] > rv[b]               # the newest revision
            if (has(a, "p") != has(b, "p")) return has(a, "p")
            if (has(a, "d") != has(b, "d")) return has(b, "d")
            if (length(name[a]) != length(name[b])) return length(name[a]) < length(name[b])
            return name[a] < name[b]
        }
        END {
            for (i = 1; i <= nf; i++) {
                f = order[i]
                if ((latest || list) && why[f] == "" && rv[f] < best[keyof[f]]) {
                    older++
                    if (latest) why[f] = "older revision (" bestt[keyof[f]] " kept)"
                }
            }
            if (one || list) {   # 1G1R: the best version of each game, among what is left
                for (i = 1; i <= nf; i++) {
                    f = order[i]; if (why[f] != "") continue
                    k = gk[f]; if (!(k in keep) || better(f, keep[k])) keep[k] = f
                }
                for (i = 1; i <= nf; i++) {
                    f = order[i]; if (why[f] != "") continue
                    k = gk[f]; if (name[f] == name[keep[k]]) continue   # (copies of the kept one stay)
                    ones++
                    if (one) why[f] = "1G1R (" name[keep[k]] " kept)"
                }
            }
            for (i = 1; i <= nf; i++) { f = order[i]; if (!list && why[f] != "") print f "\t" why[f] }
            if (list) { for (k in cnt) print k "\t" cnt[k]; print "@rev\t" older + 0; print "@one\t" ones + 0 }
        }' "$1"
    [ "$rt" = /dev/null ] || rm -f "$rt"
}

# romset_filter [-n] [--tag <tag>]... [--latest] [--one [--prefer <tags>]] <games folder>
# romset_filter [-n] --files <games folder> <file>...    (by hand)
# romset_filter --list <games folder>                    (the tags there)
# Moves the files of games with any of the tags (and, --latest, older
# revisions: "(Rev 1)" when you have "(Rev 2)" of the same game and
# region; "(v1.0)" when you have "(v1.1)") into <games folder>/filtered/,
# keeping their path; --one: all but one version of each game (1G1R, see
# rs_filter_plan; --prefer "USA,World,Europe,En,Japan" the order, which is
# the default). Nothing is overwritten; romset_unfilter undoes it.
romset_filter() {
    local dry=0 latest=0 list=0 pick=0 one=0 prefer="USA	World	Europe	En	Japan" tags="" root f why rel dest d n=0 skipped=0 rc=0 plan names today total i=0
    while [ $# -gt 0 ]; do
        case "$1" in
            -n) dry=1 ;;
            --latest) latest=1 ;;
            --one) one=1 ;;
            --prefer) [ -n "${2:-}" ] || { echo "--prefer needs tags in order: \"USA,World,Europe\"" >&2; return 1; }
                      prefer="$(sed 's/ *, */\t/g; s/^ *//; s/ *$//' <<< "$2")"; shift ;;
            --list) list=1 ;;
            --files) pick=1 ;;
            --tag) [ -n "${2:-}" ] || { echo "--tag needs a tag (Pirate, Beta...)" >&2; return 1; }; tags+="$2"$'\t'; shift ;;
            *) break ;;
        esac
        shift
    done
    [ -d "${1:-}" ] || { echo "Name the games folder." >&2; return 1; }
    root="$(readlink -f "$1")"; shift
    plan="$(mktemp)"; names="$(mktemp)"
    if [ "$pick" -eq 1 ]; then
        for f; do
            f="$(readlink -f "$f")"; rel="${f#"$root"/}"
            if [ "$rel" = "$f" ] || [ ! -f "$f" ]; then echo "  not a file in $(basename "$root")/: $f" >&2; rc=1; continue; fi
            [[ "/$rel" == */filtered/* ]] && { echo "  already filtered: $rel"; continue; }
            printf '%s\tby hand\n' "$f"
        done > "$plan"
    else
        rs_filter_names "$root" > "$names"
        if [ "$list" -eq 1 ]; then rs_filter_plan "$names" "" 0 1 0 "$prefer"; rm -f "$plan" "$names"; return 0; fi
        [ -n "$tags" ] || [ "$latest" -eq 1 ] || [ "$one" -eq 1 ] || { echo "Name what to filter: --tag <tag> (Pirate, Beta...), --latest, --one." >&2; rm -f "$plan" "$names"; return 1; }
        [ "$one" -eq 0 ] || romset_retool_ready || romset_pc_ready || echo "(No Parent/Clone list: versions of a game are told by their names without tags.)"
        rs_filter_plan "$names" "$tags" "$latest" 0 "$one" "$prefer" > "$plan"
    fi
    [ "$dry" -eq 1 ] && echo "Dry run: nothing will be moved."
    today="$(date +%Y-%m-%d)"; total="$(wc -l < "$plan")"
    while IFS=$'\t' read -r f why; do
        i=$((i + 1)); progress "$i" "$total" "$([ "$dry" -eq 1 ] && echo looking at || echo moving)" "$(basename "$f")"
        rel="${f#"$root"/}"; dest="$root/$RS_FILTERED/$rel"
        if [ -e "$dest" ]; then echo "  skip (\"$RS_FILTERED/$rel\" exists): $rel"; skipped=$((skipped + 1)); continue; fi
        if [ "$dry" -eq 1 ]; then echo "  would filter: $rel ($why)"; n=$((n + 1)); continue; fi
        mkdir -p "$(dirname "$dest")" && mv -n -- "$f" "$dest" && [ ! -e "$f" ] \
            || { echo "  couldn't move $rel" >&2; rc=1; continue; }
        printf '%s\t%s\t%s\n' "$rel" "$why" "$today" >> "$root/$RS_FILTERED/$RS_FILTER_RECORD"
        [ -f "$root/$RS_FILTERED/noload.txt" ] || printf 'Games Curator filtered out (Unfilter puts them back). This file tells ES-DE to skip the folder.\n' > "$root/$RS_FILTERED/noload.txt"
        d="$(dirname "$f")"   # a game folder it leaves empty goes too (Unfilter makes it again)
        while [ "$d" != "$root" ] && rmdir -- "$d" 2>/dev/null; do d="$(dirname "$d")"; done
        echo "  filtered: $rel ($why)"; n=$((n + 1))
    done < "$plan"
    progress_done
    rm -f "$plan" "$names"
    echo "$([ "$dry" -eq 1 ] && echo "Would filter" || echo "Filtered") $n file(s) into $RS_FILTERED/; skipped $skipped.$([ "$n" -gt 0 ] && echo " Unfilter puts them back.")"
    return "$rc"
}

# rs_reasons <why> - the reasons a file was filtered, one per line: its
# tags ("Pirate, Beta"), or "older revision", "1G1R" (always alone: the
# kept version's name, which may hold ", ", follows them)
rs_reasons() {
    case "$1" in
        "older revision"*) echo "older revision" ;;
        "1G1R"*) echo "1G1R" ;;
        *) printf '%s\n' "${1//, /$'\n'}" ;;
    esac
}

# romset_unfilter [-n] [--tag <why>]... <games folder> [<file>...]
# romset_unfilter --list <games folder>   (why files were filtered: why<TAB>count)
# Moves filtered files back where they were (all of them; those filtered
# for one of the given reasons: a tag, "older revision", "by hand"; or the
# given files in filtered/). Nothing is overwritten.
romset_unfilter() {
    local dry=0 list=0 root fdir rec f rel why r t ok dest d n=0 skipped=0 rc=0 total i=0
    local -a tags=() files=()
    local -A WHY=() DONE=() CNT=()
    while [ $# -gt 0 ]; do
        case "$1" in
            -n) dry=1 ;;
            --list) list=1 ;;
            --tag) [ -n "${2:-}" ] || { echo "--tag needs a reason" >&2; return 1; }; tags+=("$2"); shift ;;
            *) break ;;
        esac
        shift
    done
    [ -d "${1:-}" ] || { echo "Name the games folder." >&2; return 1; }
    root="$(readlink -f "$1")"; shift
    fdir="$root/$RS_FILTERED"; rec="$fdir/$RS_FILTER_RECORD"
    [ -d "$fdir" ] || { [ "$list" -eq 1 ] || echo "Nothing is filtered in $(basename "$root")/."; return 0; }
    [ -f "$rec" ] && while IFS=$'\t' read -r rel why _; do WHY[$rel]="$why"; done < "$rec"
    if [ $# -gt 0 ]; then
        for f; do
            f="$(readlink -f "$f")"
            case "$f" in "$fdir"/*) [ -f "$f" ] && files+=("$f") ;; *) echo "  not a filtered file: $f" >&2; rc=1 ;; esac
        done
    else
        mapfile -d '' files < <(find "$fdir" -type f ! -path "$fdir/$RS_FILTER_RECORD" ! -path "$fdir/noload.txt" ! -path '*/.*' -print0 | LC_ALL=C sort -z)
    fi
    total=${#files[@]}
    [ "$list" -eq 1 ] || [ "$dry" -eq 0 ] || echo "Dry run: nothing will be moved."
    for f in "${files[@]+"${files[@]}"}"; do
        rel="${f#"$fdir"/}"; why="${WHY[$rel]:-no record}"
        if [ "$list" -eq 1 ]; then
            while IFS= read -r r; do CNT[$r]=$(( ${CNT[$r]:-0} + 1 )); done <<< "$(rs_reasons "$why")"
            continue
        fi
        i=$((i + 1)); progress "$i" "$total" "$([ "$dry" -eq 1 ] && echo looking at || echo moving)" "$(basename "$f")"
        if [ "${#tags[@]}" -gt 0 ]; then
            ok=0
            while IFS= read -r r; do
                for t in "${tags[@]}"; do [ "$r" = "$t" ] && ok=1; done
            done <<< "$(rs_reasons "$why")"
            [ "$ok" -eq 1 ] || continue
        fi
        dest="$root/$rel"
        if [ -e "$dest" ]; then echo "  skip (\"$rel\" exists): $RS_FILTERED/$rel"; skipped=$((skipped + 1)); continue; fi
        if [ "$dry" -eq 1 ]; then echo "  would put back: $rel ($why)"; n=$((n + 1)); continue; fi
        mkdir -p "$(dirname "$dest")" && mv -n -- "$f" "$dest" && [ ! -e "$f" ] \
            || { echo "  couldn't move $RS_FILTERED/$rel" >&2; rc=1; continue; }
        DONE[$rel]=1
        d="$(dirname "$f")"
        while [ "$d" != "$fdir" ] && rmdir -- "$d" 2>/dev/null; do d="$(dirname "$d")"; done
        echo "  put back: $rel"; n=$((n + 1))
    done
    if [ "$list" -eq 1 ]; then for r in "${!CNT[@]}"; do printf '%s\t%s\n' "$r" "${CNT[$r]}"; done; return 0; fi
    progress_done
    if [ "$dry" -eq 0 ]; then
        # the record: without what's back, or gone
        if [ -f "$rec" ]; then
            while IFS=$'\t' read -r rel why t; do
                [ -n "${DONE[$rel]:-}" ] || [ ! -e "$fdir/$rel" ] || printf '%s\t%s\t%s\n' "$rel" "$why" "$t"
            done < "$rec" > "$rec.new" && mv -f "$rec.new" "$rec"
            [ -s "$rec" ] || rm -f "$rec"
        fi
        if [ -z "$(find "$fdir" -type f ! -path "$fdir/$RS_FILTER_RECORD" ! -path "$fdir/noload.txt" -print -quit)" ]; then
            rm -f "$rec" "$fdir/noload.txt"; find "$fdir" -depth -type d -empty -delete 2>/dev/null
            [ -e "$fdir" ] || echo "  nothing filtered is left: removed $RS_FILTERED/"
        fi
    fi
    echo "$([ "$dry" -eq 1 ] && echo "Would put back" || echo "Put back") $n file(s); skipped $skipped."
    return "$rc"
}
