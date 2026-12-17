# lib/check_ops.sh - the engine shared by switch-check.sh, switch-scan.sh
# and switch-group.sh: reads what a Switch file holds (titles, names,
# tickets, NCAs and their sections) without extracting anything.
#
# Only two operations touch encrypted data, and they're the op_* pair with
# a compiled path and a --pure-bash path (same rule as every other job):
#   op_nca_header  the NCA header in the clear (smtool nca-header,
#                  or lib/ncz.sh ncz_nca_header)
#   op_nca_read    a byte range of one fs section in the clear (smtool
#                  nca-read, or lib/ncz.sh ncz_nca_read)
# Everything else here reads plain bytes (container tables, tickets, the
# XCI header) or parses what those two return, the same code for both
# paths - so both give the same report, which tests/check_test.sh checks.
#
# The calling script sets SCRIPT_DIR, SMTOOL, KEYS and PURE, runs with
# LC_ALL=C, and sources lib/binfmt.sh, nca_header.sh, nca_content.sh,
# bktr.sh and ncz.sh first.

# ---------------------------------------------------------------- small helpers

# _hle <outvar> <hex> <byte_off> <size> - little-endian integer from a hex
# string (no subshell).
_hle() {
    local _s="${2:$(( $3 * 2 )):$(( $4 * 2 ))}" _r="" _i
    for (( _i = ${#_s} - 2; _i >= 0; _i -= 2 )); do _r+="${_s:_i:2}"; done
    printf -v "$1" '%d' "0x${_r:-0}"
}

# _hlen <outvar> <hex_varname> <byte_off> <size> - _hle on a variable named
# by reference, so big tables aren't copied on every call.
_hlen() {
    local -n _hv="$2"
    local _s="${_hv:$(( $3 * 2 )):$(( $4 * 2 ))}" _r="" _i
    for (( _i = ${#_s} - 2; _i >= 0; _i -= 2 )); do _r+="${_s:_i:2}"; done
    printf -v "$1" '%d' "0x${_r:-0}"
}

# _hbe <outvar> <hex> <byte_off> <size> - the bytes as a big-endian hex
# string (title IDs and other u64 IDs are shown this way).
_hbe() {
    local _s="${2:$(( $3 * 2 )):$(( $4 * 2 ))}" _r="" _i
    for (( _i = ${#_s} - 2; _i >= 0; _i -= 2 )); do _r+="${_s:_i:2}"; done
    printf -v "$1" '%s' "$_r"
}

# _htext <outvar> <hex> - text up to the first NUL byte.
_htext() {
    local _s="$2" _e="" _i
    for (( _i = 0; _i < ${#_s}; _i += 2 )); do
        [ "${_s:_i:2}" = "00" ] && break
        _e+="\\x${_s:_i:2}"
    done
    printf -v "$1" '%b' "$_e"
}

# _hsize <outvar> <bytes> - "6.8 GiB" style (one decimal above KiB).
_hsize() {
    local _b="$2" _u=0 _w _f
    local -a _n=(B KiB MiB GiB TiB)
    if [ "$_b" -lt 1024 ]; then printf -v "$1" '%d B' "$_b"; return; fi
    _w="$_b"
    while [ "$_w" -ge 1048576 ] && [ "$_u" -lt 3 ]; do _w=$(( _w / 1024 )); _u=$(( _u + 1 )); done
    _f=$(( _w * 10 / 1024 ))
    printf -v "$1" '%d.%d %s' $(( _f / 10 )) $(( _f % 10 )) "${_n[_u + 1]}"
}

_chk_tmp() { CHK_TMP="${CHK_TMP:-$(mktemp -d)}"; }
chk_cleanup() { [ -z "${CHK_TMP:-}" ] || rm -rf "$CHK_TMP"; CHK_TMP=""; }

# ---------------------------------------------------------------- the two ops

# op_nca_header <container> <offset> - CHK_HDR: the 0xC00-byte header as hex
# (signature sector zeroed), CHK_HDR_PLAIN (1 = stored in the clear: a
# decrypted NCA), CHK_HDR_OK (1 = NCA3 magic). Cached per NCA.
CHK_HDR_KEY=""
op_nca_header() {
    local k="$1:$2"
    [ "$CHK_HDR_KEY" = "$k" ] && return 0
    CHK_HDR_KEY=""
    if [ "$PURE" -eq 1 ]; then
        ncz_nca_header "$1" "$2" || return 1
        CHK_HDR="$NCZ_HDR"; CHK_HDR_PLAIN="$NCZ_HDR_PLAIN"
    else
        CHK_HDR="$("$SMTOOL" nca-header "$1" "$2" --keys "$KEYS" 2>/dev/null | xxd -p | tr -d '\n')"
        [ "${#CHK_HDR}" -eq $(( 0xC00 * 2 )) ] || return 1
        CHK_HDR_PLAIN=0
        [ "$(_ncz_read_hex "$1" $(( $2 + 0x200 )) 4)" = "4e434133" ] && CHK_HDR_PLAIN=1
    fi
    CHK_HDR_OK=0
    [ "${CHK_HDR:$(( 0x200 * 2 )):8}" = "4e434133" ] && CHK_HDR_OK=1
    CHK_HDR_KEY="$k"
}

# op_nca_read <container> <offset> <section> <rel_off> <len> <out_file> -
# needs op_nca_header for the same NCA first. Title keys come from the
# file's tickets (NCZ_TITLEKEYS). Returns 3 when the section can't be read
# on its own (BKTR patch data).
op_nca_read() {
    local rid tk
    rid="${CHK_HDR:$(( 0x230 * 2 )):32}"
    tk="${NCZ_TITLEKEYS[$rid]:-}"
    if [ "$PURE" -eq 1 ]; then
        NCZ_HDR="$CHK_HDR"; NCZ_HDR_PLAIN="$CHK_HDR_PLAIN"
        ncz_nca_basic_info
        ncz_nca_read "$1" "$2" "$3" "$4" "$5" "$tk" > "$6"
    else
        local -a a=("$1" "$2" "$3" "$4" "$5" --keys "$KEYS")
        [ -n "$tk" ] && a+=(--titlekey "$tk")
        "$SMTOOL" nca-read "${a[@]}" > "$6"
    fi
}

# ---------------------------------------------------------------- names

chk_meta_type_name() {
    case "$1" in
        1) echo SystemProgram ;; 2) echo SystemData ;; 3) echo SystemUpdate ;;
        4) echo BootImagePackage ;; 5) echo BootImagePackageSafe ;;
        128) echo Application ;; 129) echo Patch ;; 130) echo AddOnContent ;;
        131) echo Delta ;; 132) echo DataPatch ;; *) echo "Unknown($1)" ;;
    esac
}
chk_content_type_name() {
    case "$1" in
        0) echo Meta ;; 1) echo Program ;; 2) echo Data ;; 3) echo Control ;;
        4) echo HtmlDocument ;; 5) echo LegalInformation ;; 6) echo DeltaFragment ;;
        *) echo "Unknown($1)" ;;
    esac
}
chk_nca_type_name() {
    case "$1" in
        0) echo Program ;; 1) echo Meta ;; 2) echo Control ;; 3) echo Manual ;;
        4) echo Data ;; 5) echo PublicData ;; *) echo "Unknown($1)" ;;
    esac
}
CHK_LANGS=(AmericanEnglish BritishEnglish Japanese French German LatinAmericanSpanish
           Spanish Italian Dutch CanadianFrench Portuguese Russian Korean
           TraditionalChinese SimplifiedChinese BrazilianPortuguese)

# chk_sysver <v> - a system version number as "major.minor.micro".
chk_sysver() { printf '%d.%d.%d' $(( $1 >> 26 )) $(( ($1 >> 20) & 0x3F )) $(( ($1 >> 16) & 0xF )); }

# chk_keygen_fw <master key revision> - the first firmware using it.
chk_keygen_fw() {
    local -a fw=(1.0.0 3.0.0 3.0.1 4.0.0 5.0.0 6.0.0 6.2.0 7.0.0 8.1.0 9.0.0
                 9.1.0 12.1.0 13.0.0 14.0.0 15.0.0 16.0.0 17.0.0 18.0.0 19.0.0 20.0.0)
    if [ "$1" -lt "${#fw[@]}" ]; then echo "${fw[$1]}"; else echo "newer than ${fw[-1]}"; fi
}

# chk_version_label <type> <version> - "v1507328 (update 23)" style.
chk_version_label() {
    case "$1" in
        Patch)        echo "v$2 (update $(( $2 >> 16 )))" ;;
        AddOnContent) echo "v$2 (revision $(( $2 >> 16 )))" ;;
        SystemUpdate) echo "v$2 ($(chk_sysver "$2"))" ;;
        *)            echo "v$2" ;;
    esac
}

# chk_prefix_name <path> - a title name guessed from a file name: the base
# name up to the first '[' or '(' , trimmed.
chk_prefix_name() {
    local n="${1##*/}"
    n="${n%.*}"; n="${n%%[*}"; n="${n%%(*}"
    n="${n%"${n##*[![:space:]]}"}"
    printf '%s' "$n"
}

# ---------------------------------------------------------------- containers

# chk_open <file> - reads the container. Sets CHK_FILE, CHK_FMT (NSP, NSZ,
# XCI, XCZ), CHK_SIZE, CHK_E (array "abs_off size name" of the game's
# files: the NSP itself, or an XCI's secure partition), CHK_PARTS (XCI:
# "name abs_hdr_off size count" per partition), CHK_UPD (XCI: the update
# partition's files, like CHK_E), CHK_XCI_HDR (XCI: header hex 0x100-0x200)
# and loads the tickets into NCZ_TITLEKEYS.
chk_open() {
    local f="$1" line name off size pdata
    CHK_FILE="$f"; CHK_SIZE="$(stat -c%s "$f")"
    CHK_E=(); CHK_PARTS=(); CHK_UPD=(); CHK_XCI_HDR=""
    CHK_HDR_KEY=""
    declare -gA NCZ_TITLEKEYS=()
    case "${f,,}" in
        *.nsp|*.nsz)
            CHK_FMT="${f##*.}"; CHK_FMT="${CHK_FMT^^}"
            ncz_pfs0_open "$f" || return 1
            ncz_load_tickets "$f" "$NCZ_DATA_OFF" 2>/dev/null
            for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
                read -r name off size <<< "$line"
                CHK_E+=("$(( NCZ_DATA_OFF + off )) $size $name")
            done
            ;;
        *.xci|*.xcz)
            CHK_FMT="${f##*.}"; CHK_FMT="${CHK_FMT^^}"
            ncz_xci_root "$f" || return 1
            CHK_XCI_HDR="$(_ncz_read_hex "$f" $((0x100)) $((0x100)))"
            ncz_cont_open "$f" "$NCZ_XCI_ROOT" || return 1
            [ "$NCZ_KIND" = hfs0 ] || { echo "the root partition isn't an HFS0" >&2; return 1; }
            pdata="$NCZ_DATA_OFF"
            local -a root=("${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}")
            local pname poff psize
            for line in "${root[@]+"${root[@]}"}"; do
                read -r pname poff psize <<< "$line"
                poff=$(( pdata + poff ))
                if ! ncz_cont_open "$f" "$poff" 2>/dev/null; then
                    CHK_PARTS+=("$pname $poff $psize -1"); continue
                fi
                CHK_PARTS+=("$pname $poff $psize ${#NCZ_ENTRIES[@]}")
                case "$pname" in
                    secure)
                        ncz_load_tickets "$f" "$NCZ_DATA_OFF" 2>/dev/null
                        for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
                            read -r name off size <<< "$line"
                            CHK_E+=("$(( NCZ_DATA_OFF + off )) $size $name")
                        done ;;
                    update)
                        for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
                            read -r name off size <<< "$line"
                            CHK_UPD+=("$(( NCZ_DATA_OFF + off )) $size $name")
                        done ;;
                esac
            done
            ;;
        *) echo "not a Switch game file (.nsp, .nsz, .xci, .xcz): $f" >&2; return 1 ;;
    esac
}

# chk_entry <name> - "abs_off size" of a game file entry, or nothing.
chk_entry() {
    local line off size name
    for line in "${CHK_E[@]+"${CHK_E[@]}"}"; do
        read -r off size name <<< "$line"
        [ "$name" = "$1" ] && { echo "$off $size"; return 0; }
    done
    return 1
}

# ---------------------------------------------------------------- sections

# chk_fs <i> - sets FS_PRESENT, FS_OFF, FS_SIZE (bytes in the NCA),
# FS_TYPE (0 RomFS, 1 PartitionFS), FS_HASH, FS_CRYPT, FS_BKTR (1 = has a
# BKTR subsection table), FS_SPARSE, FS_COMPRESSED, FS_TAG (the original
# crypto type recorded by switch-decrypt --compat, or empty) from CHK_HDR.
chk_fs() {
    local i="$1" fs=$(( 0x400 + $1 * 0x200 )) st en v
    _hle st "$CHK_HDR" $(( 0x240 + i * 0x10 )) 4
    _hle en "$CHK_HDR" $(( 0x240 + i * 0x10 + 4 )) 4
    _hle FS_HASH "$CHK_HDR" $(( fs + 3 )) 1
    FS_PRESENT=0
    if [ "$FS_HASH" -ne 0 ] && [ "$en" -gt "$st" ]; then FS_PRESENT=1; fi
    FS_OFF=$(( st * 0x200 )); FS_SIZE=$(( (en - st) * 0x200 ))
    _hle FS_TYPE "$CHK_HDR" $(( fs + 2 )) 1
    _hle FS_CRYPT "$CHK_HDR" $(( fs + 4 )) 1
    _hle v "$CHK_HDR" $(( fs + 0x128 )) 8; FS_BKTR=0; [ "$v" -gt 0 ] && FS_BKTR=1
    _hle v "$CHK_HDR" $(( fs + 0x150 )) 8; FS_SPARSE=0; [ "$v" -gt 0 ] && FS_SPARSE=1
    _hle v "$CHK_HDR" $(( fs + 0x180 )) 8; FS_COMPRESSED=0; [ "$v" -gt 0 ] && FS_COMPRESSED=1
    FS_TAG=""
    if [ "${CHK_HDR:$(( (fs + 0x1F8) * 2 )):8}" = "43555243" ]; then _hle FS_TAG "$CHK_HDR" $(( fs + 0x1FC )) 1; fi
}

# chk_fs_data <i> - after chk_fs: FS_DATA_OFF / FS_DATA_SIZE, the data
# layer inside the section (past the hash layers). Returns 1 when the hash
# scheme isn't one with a known layout.
chk_fs_data() {
    local fs=$(( 0x400 + $1 * 0x200 )) n r
    case "$FS_HASH" in
        2)  _hle n "$CHK_HDR" $(( fs + 0x2C )) 4
            [ "$n" -ge 1 ] || return 1
            r=$(( fs + 0x30 + (n - 1) * 0x10 )) ;;
        3)  [ "${CHK_HDR:$(( (fs + 8) * 2 )):8}" = "49564643" ] || return 1
            _hle n "$CHK_HDR" $(( fs + 0x14 )) 4
            [ "$n" -ge 2 ] || return 1
            r=$(( fs + 0x18 + (n - 2) * 0x18 )) ;;
        *)  return 1 ;;
    esac
    _hle FS_DATA_OFF "$CHK_HDR" "$r" 8
    _hle FS_DATA_SIZE "$CHK_HDR" $(( r + 8 )) 8
    [ $(( FS_DATA_OFF + FS_DATA_SIZE )) -le "$FS_SIZE" ]
}

# chk_fs_readable - after chk_fs: whether the section's data can be read
# on its own (not patch data, not compressed or sparse).
chk_fs_readable() {
    [ "$FS_PRESENT" -eq 1 ] && [ "$FS_SPARSE" -eq 0 ] && [ "$FS_COMPRESSED" -eq 0 ] || return 1
    [ "$FS_CRYPT" -ne 4 ] || [ "$FS_BKTR" -eq 0 ] || return 1
    case "$FS_CRYPT" in 1|3|4) return 0 ;; esac
    [ "$CHK_HDR_PLAIN" -eq 1 ]
}

# chk_pfs0_files <nca_off> <i> - after chk_fs/chk_fs_data: the PartitionFS
# section's files as "size name" lines in PFS_FILES, and PFS_DATA (absolute
# offset of its data region inside the section). Returns 1 if unreadable.
chk_pfs0_files() {
    local off="$1" i="$2" hex count strtab hlen line name o s
    _chk_tmp
    op_nca_read "$CHK_FILE" "$off" "$i" "$FS_DATA_OFF" $(( FS_DATA_SIZE < 16 ? FS_DATA_SIZE : 16 )) "$CHK_TMP/p" 2>/dev/null || return 1
    hex="$(xxd -p "$CHK_TMP/p" | tr -d '\n')"
    [ "${hex:0:8}" = "50465330" ] || return 1
    _hle count "$hex" 4 4; _hle strtab "$hex" 8 4
    hlen=$(( 0x10 + count * 0x18 + strtab ))
    [ "$hlen" -le "$FS_DATA_SIZE" ] || return 1
    op_nca_read "$CHK_FILE" "$off" "$i" "$FS_DATA_OFF" "$hlen" "$CHK_TMP/p" 2>/dev/null || return 1
    ncz_cont_open "$CHK_TMP/p" 0 2>/dev/null || return 1
    PFS_FILES=(); PFS_ENTRIES=("${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}")
    PFS_DATA=$(( FS_DATA_OFF + NCZ_HDR_LEN ))
    for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
        read -r name o s <<< "$line"
        PFS_FILES+=("$s $name")
    done
}

# chk_romfs_open <nca_off> <i> - after chk_fs/chk_fs_data: reads the RomFS
# header and its directory and file tables. Sets RFS_DT, RFS_FT (table
# hex) and RFS_DATA (offset of file data inside the section).
chk_romfs_open() {
    local off="$1" i="$2" hex hs dto dts fto fts dat
    _chk_tmp
    [ "$FS_DATA_SIZE" -ge $((0x50)) ] || return 1
    op_nca_read "$CHK_FILE" "$off" "$i" "$FS_DATA_OFF" $((0x50)) "$CHK_TMP/r" 2>/dev/null || return 1
    hex="$(xxd -p "$CHK_TMP/r" | tr -d '\n')"
    _hle hs "$hex" 0 8
    [ "$hs" -eq $((0x50)) ] || return 1
    _hle dto "$hex" $((0x18)) 8; _hle dts "$hex" $((0x20)) 8
    _hle fto "$hex" $((0x38)) 8; _hle fts "$hex" $((0x40)) 8
    _hle dat "$hex" $((0x48)) 8
    [ $(( dto + dts )) -le "$FS_DATA_SIZE" ] && [ $(( fto + fts )) -le "$FS_DATA_SIZE" ] || return 1
    op_nca_read "$CHK_FILE" "$off" "$i" $(( FS_DATA_OFF + dto )) "$dts" "$CHK_TMP/r" 2>/dev/null || return 1
    RFS_DT="$(xxd -p "$CHK_TMP/r" | tr -d '\n')"
    op_nca_read "$CHK_FILE" "$off" "$i" $(( FS_DATA_OFF + fto )) "$fts" "$CHK_TMP/r" 2>/dev/null || return 1
    RFS_FT="$(xxd -p "$CHK_TMP/r" | tr -d '\n')"
    RFS_DT_N=$(( ${#RFS_DT} / 2 )); RFS_FT_N=$(( ${#RFS_FT} / 2 ))
    RFS_DATA=$(( FS_DATA_OFF + dat ))
}

# _rfs_name <outvar> <table_var> <entry_off> <name_field_off> - an entry's name.
_rfs_name() {
    local -n _t="$2"
    local _len
    _hlen _len "$2" $(( $3 + $4 - 4 )) 4
    _htext "$1" "${_t:$(( ($3 + $4) * 2 )):$(( _len * 2 ))}"
}

# chk_romfs_list - after chk_romfs_open: every file as "size<TAB>path"
# lines (directory order, depth first) in RFS_LIST. Walked by awk: bash
# copies a whole variable on every substring, far too slow for the
# megabyte tables of a big game.
chk_romfs_list() {
    RFS_LIST=()
    local line
    while IFS= read -r line; do RFS_LIST+=("$line"); done < <(
        printf '%s\n%s\n' "$RFS_DT" "$RFS_FT" | awk '
        BEGIN { for (i = 0; i < 16; i++) H[substr("0123456789abcdef", i + 1, 1)] = i }
        NR == 1 { dt = $0 } NR == 2 { ft = $0 }
        function le(t, off, n,   v, i, p) {
            v = 0
            for (i = n - 1; i >= 0; i--) { p = (off + i) * 2 + 1; v = v * 256 + H[substr(t, p, 1)] * 16 + H[substr(t, p + 1, 1)] }
            return v
        }
        function name(t, off, noff,   len, s, i, p) {
            len = le(t, off + noff - 4, 4); s = ""
            for (i = 0; i < len; i++) { p = (off + noff + i) * 2 + 1; s = s sprintf("%c", H[substr(t, p, 1)] * 16 + H[substr(t, p + 1, 1)]) }
            return s
        }
        function walk(d, path,   fe, c) {
            fe = le(dt, d + 12, 4)
            while (fe != 4294967295 && fe * 2 < length(ft)) {
                printf "%d\t%s%s\n", le(ft, fe + 16, 8), path, name(ft, fe, 32)
                fe = le(ft, fe + 4, 4)
            }
            c = le(dt, d + 8, 4)
            while (c != 4294967295 && c * 2 < length(dt)) {
                walk(c, path name(dt, c, 24) "/")
                c = le(dt, c + 4, 4)
            }
        }
        END { if (length(dt) >= 48) walk(0, "") }')
}

# chk_romfs_find <name> - after chk_romfs_open: "data_off size" (data_off
# inside the section) of a file in the RomFS root directory.
chk_romfs_find() {
    local fe o size name
    _hlen fe RFS_DT $((0xC)) 4
    while [ "$fe" -ne $((0xFFFFFFFF)) ] && [ "$fe" -lt "$RFS_FT_N" ]; do
        _rfs_name name RFS_FT "$fe" $((0x20))
        if [ "$name" = "$1" ]; then
            _hlen o RFS_FT $(( fe + 8 )) 8
            _hlen size RFS_FT $(( fe + 0x10 )) 8
            echo "$(( RFS_DATA + o )) $size"
            return 0
        fi
        _hlen fe RFS_FT $(( fe + 4 )) 4
    done
    return 1
}

# ---------------------------------------------------------------- titles

# chk_cnmt <meta_nca_off> - CNMT_HEX: the packaged content meta inside a
# Meta NCA (section 0, a PartitionFS holding one .cnmt file).
chk_cnmt() {
    local off="$1" line name o s
    CNMT_HEX=""
    op_nca_header "$CHK_FILE" "$off" || return 1
    [ "$CHK_HDR_OK" -eq 1 ] || { CHK_WHY="the Meta NCA header doesn't decrypt (wrong keys?)"; return 1; }
    chk_fs 0
    if ! chk_fs_readable || ! chk_fs_data 0 || ! chk_pfs0_files "$off" 0; then
        CHK_WHY="could not read the Meta NCA's PartitionFS"; return 1
    fi
    for line in "${PFS_ENTRIES[@]+"${PFS_ENTRIES[@]}"}"; do
        read -r name o s <<< "$line"
        [[ "$name" == *.cnmt ]] || continue
        op_nca_read "$CHK_FILE" "$off" 0 $(( PFS_DATA + o )) "$s" "$CHK_TMP/c" 2>/dev/null || break
        CNMT_HEX="$(xxd -p "$CHK_TMP/c" | tr -d '\n')"
        return 0
    done
    CHK_WHY="no .cnmt inside the Meta NCA"; return 1
}

# chk_parse_cnmt - from CNMT_HEX: CN_TID, CN_VER, CN_TYPE (name), CN_BASE
# (base title ID), CN_EXT (lines "label<TAB>value"), CN_CONTENTS (array of
# "type_name id size hash").
chk_parse_cnmt() {
    local h="$CNMT_HEX" t ext cnt i e id size ct hash v x
    _hbe CN_TID "$h" 0 8
    _hle CN_VER "$h" 8 4
    _hle t "$h" $((0xC)) 1
    CN_TYPE="$(chk_meta_type_name "$t")"
    _hle ext "$h" $((0xE)) 2
    _hle cnt "$h" $((0x10)) 2
    CN_BASE="$CN_TID"; CN_EXT=()
    case "$CN_TYPE" in
        Application)
            _hbe x "$h" $((0x20)) 8; CN_EXT+=("Update title	$x")
            _hle v "$h" $((0x28)) 4; CN_EXT+=("Required system	$(chk_sysver "$v") (v$v)") ;;
        Patch)
            _hbe CN_BASE "$h" $((0x20)) 8; CN_EXT+=("Base title	$CN_BASE")
            _hle v "$h" $((0x28)) 4; CN_EXT+=("Required system	$(chk_sysver "$v") (v$v)") ;;
        AddOnContent)
            _hbe CN_BASE "$h" $((0x20)) 8; CN_EXT+=("Base title	$CN_BASE")
            _hle v "$h" $((0x28)) 4; CN_EXT+=("Needs game version	$(chk_version_label Patch "$v")") ;;
        DataPatch)
            _hbe CN_BASE "$h" $((0x28)) 8; CN_EXT+=("Base title	$CN_BASE") ;;
    esac
    CN_CONTENTS=()
    for (( i = 0; i < cnt; i++ )); do
        e=$(( 0x20 + ext + i * 0x38 ))
        hash="${h:$(( e * 2 )):64}"
        id="${h:$(( (e + 0x20) * 2 )):32}"
        _hle size "$h" $(( e + 0x30 )) 6
        _hle ct "$h" $(( e + 0x36 )) 1
        CN_CONTENTS+=("$(chk_content_type_name "$ct") $id $size $hash")
    done
}

# chk_nacp <control_nca_off> - NACP_HEX (the 0x4000-byte control.nacp) and
# CTRL_LIST (the Control NCA's RomFS files, "size<TAB>path").
chk_nacp() {
    local off="$1" i loc
    NACP_HEX=""; CTRL_LIST=()
    op_nca_header "$CHK_FILE" "$off" || return 1
    [ "$CHK_HDR_OK" -eq 1 ] || return 1
    for (( i = 0; i < 4; i++ )); do
        chk_fs "$i"
        [ "$FS_PRESENT" -eq 1 ] && [ "$FS_TYPE" -eq 0 ] || continue
        chk_fs_readable && chk_fs_data "$i" && chk_romfs_open "$off" "$i" || return 1
        chk_romfs_list; CTRL_LIST=("${RFS_LIST[@]+"${RFS_LIST[@]}"}")
        loc="$(chk_romfs_find control.nacp)" || return 1
        op_nca_read "$CHK_FILE" "$off" "$i" ${loc% *} ${loc#* } "$CHK_TMP/n" 2>/dev/null || return 1
        NACP_HEX="$(xxd -p "$CHK_TMP/n" | tr -d '\n')"
        [ "${#NACP_HEX}" -ge $(( 0x3070 * 2 )) ] || { NACP_HEX=""; return 1; }
        return 0
    done
    return 1
}

# chk_parse_nacp - from NACP_HEX: NP_NAME / NP_PUB (first language that has
# a name), NP_DVER, NP_NAMES (array "language<TAB>name<TAB>publisher").
chk_parse_nacp() {
    local l n p
    NP_NAME=""; NP_PUB=""; NP_NAMES=()
    for (( l = 0; l < 16; l++ )); do
        _htext n "${NACP_HEX:$(( l * 0x300 * 2 )):1024}"
        _htext p "${NACP_HEX:$(( (l * 0x300 + 0x200) * 2 )):512}"
        [ -n "$n" ] || continue
        NP_NAMES+=("${CHK_LANGS[l]}	$n	$p")
        [ -n "$NP_NAME" ] || { NP_NAME="$n"; NP_PUB="$p"; }
    done
    _htext NP_DVER "${NACP_HEX:$(( 0x3060 * 2 )):32}"
}

# chk_titles [names 0|1] - every title in the open file. Fills T_* arrays
# (index = title): T_TID T_TYPE T_VER T_BASE T_META T_CNMT (the cnmt hex)
# T_NAME T_PUB T_DVER T_NACP (the NACP hex). Unreadable Meta NCAs go to
# CHK_ERRORS. With names=1 (default), Application and Patch titles get
# their name from their Control NCA when this file holds it.
chk_titles() {
    local want_names="${1:-1}" line off size name n=0 c loc
    T_TID=(); T_TYPE=(); T_VER=(); T_BASE=(); T_META=(); T_CNMT=()
    T_NAME=(); T_PUB=(); T_DVER=(); T_NACP=(); CHK_ERRORS=()
    for line in "${CHK_E[@]+"${CHK_E[@]}"}"; do
        read -r off size name <<< "$line"
        [[ "$name" == *.cnmt.nca ]] || continue
        CHK_WHY="could not read the Meta NCA"
        if ! chk_cnmt "$off"; then CHK_ERRORS+=("$name: $CHK_WHY"); continue; fi
        chk_parse_cnmt
        T_TID[n]="$CN_TID"; T_TYPE[n]="$CN_TYPE"; T_VER[n]="$CN_VER"; T_BASE[n]="$CN_BASE"
        T_META[n]="$name"; T_CNMT[n]="$CNMT_HEX"
        T_NAME[n]=""; T_PUB[n]=""; T_DVER[n]=""; T_NACP[n]=""
        if [ "$want_names" -eq 1 ]; then
            for c in "${CN_CONTENTS[@]+"${CN_CONTENTS[@]}"}"; do
                [ "${c%% *}" = Control ] || continue
                c="${c#* }"; c="${c%% *}"
                loc="$(chk_entry "$c.nca")" || break
                if chk_nacp "${loc% *}"; then
                    chk_parse_nacp
                    T_NAME[n]="$NP_NAME"; T_PUB[n]="$NP_PUB"; T_DVER[n]="$NP_DVER"; T_NACP[n]="$NACP_HEX"
                fi
                break
            done
        fi
        n=$(( n + 1 ))
    done
}

# chk_firmware - XCI: the system update version in the update partition
# (its SystemUpdate title), as "x.y.z", or nothing.
chk_firmware() {
    local line off size name save=("${CHK_E[@]+"${CHK_E[@]}"}") v=""
    for line in "${CHK_UPD[@]+"${CHK_UPD[@]}"}"; do
        read -r off size name <<< "$line"
        [[ "$name" == *.cnmt.nca ]] || continue
        chk_cnmt "$off" 2>/dev/null || continue
        chk_parse_cnmt
        if [ "$CN_TYPE" = SystemUpdate ]; then v="$(chk_sysver "$CN_VER")"; break; fi
    done
    CHK_E=("${save[@]+"${save[@]}"}")
    printf '%s' "$v"
}
