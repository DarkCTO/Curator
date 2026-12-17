#!/usr/bin/env bash
# lib/ncz.sh - pure-bash NCZ/NSZ support: switch-compress.sh's --pure-bash
# path, and the container (PFS0/ticket) helpers both of its paths share.
# src/smtool/ncz.c is the compiled counterpart of the NCZ functions here;
# the two produce byte-identical output (tests/ncz_roundtrip.sh).
#
# NCZ is the compressed-NCA format introduced by nsz
# (https://github.com/nicoboss/nsz, docs/formats.md). It's reimplemented
# here from nsz 5.0.0's source - solid and block compression, and
# decompression of both - with bash + dd + xxd + openssl + the zstd CLI,
# reading NCAs directly out of their NSP/NSZ container (never extracting
# them to disk first). nsz itself is not used.
#
# Sources (must be sourced first): lib/binfmt.sh, lib/nca_header.sh
# (xts_decrypt_sector, aes_ecb_hex), lib/nca_content.sh
# (nca_content_key_titlekey), lib/bktr.sh (_bktr_parse_bucket0_subsections).
# Expects $KEYS (prod.keys path) to be set by the caller.
#
# NCZ layout (confirmed against nsz 5.0.0 SolidCompressor.py/Decompressor.py):
#   0x0000  first 0x4000 bytes of the NCA, copied raw (header stays encrypted)
#   0x4000  "NCZSECTN", u64 count, count x { u64 offset, u64 size,
#           u64 cryptoType, u64 0, key[16], counter[16] }
#   [opt]   "NCZBLOCK" block header + block size list (block mode, -B)
#   ...     one zstd frame: the NCA from 0x4000 to its end, with every
#           CTR section decrypted. Bytes between 0x4000 and the first
#           section (if any) are included raw and not listed as a section.
# Section list (nsz BaseFs.getEncryptionSections): one entry per NCA fs
# section sorted by offset, cryptoType 4 (BKTR) written as 3, counter =
# reverse(fsheader[0x140:0x148]) || 8 zero bytes. A BKTR section is split
# into one entry per subsection-table entry (counter bytes 4-7 = the
# entry's ctr value, big-endian) plus a tail entry (tables etc.) that
# uses the plain section counter. AES-CTR's low 64 bits are always the
# absolute NCA offset >> 4.

NCZ_INCOMPRESSIBLE=$((0x4000))

# _ncz_key <name> - hex value of a key from $KEYS.
_ncz_key() {
    grep -m1 -oP "^$1\s*=\s*\K[0-9a-fA-F]+" "$KEYS" | tr -d '\n' | tr 'A-F' 'a-f'
}

# _ncz_le_int <hex> <byte_off> <size> - little-endian integer field of a hex blob.
_ncz_le_int() {
    local chunk="${1:$(( $2 * 2 )):$(( $3 * 2 ))}" r="" i
    for (( i = ${#chunk} - 2; i >= 0; i -= 2 )); do r+="${chunk:i:2}"; done
    echo $(( 16#${r:-0} ))
}

# _ncz_le_hex <value> <size> - value as little-endian hex of <size> bytes.
_ncz_le_hex() {
    local be r="" i
    be="$(printf "%0$(( $2 * 2 ))x" "$1")"
    for (( i = ${#be} - 2; i >= 0; i -= 2 )); do r+="${be:i:2}"; done
    printf '%s' "$r"
}

# _ncz_read_hex <file> <offset> <size> - bytes as a lowercase hex string.
_ncz_read_hex() {
    dd if="$1" bs=64K iflag=skip_bytes,count_bytes skip="$2" count="$3" status=none | xxd -p | tr -d '\n'
}

# ---------------------------------------------------------------- NCA header

# ncz_header_load <container> <base_offset> <sector>...
# Decrypts the given header sectors (0x200 each, AES-XTS with header_key,
# big-endian sector tweak - lib/nca_header.sh's xts_decrypt_sector) of the
# NCA starting at <base_offset> into NCZ_HDR, a hex string covering
# 0x000-0xC00 where sectors not loaded are zeros. Sector 1 = main header
# (0x200-0x3FF), sectors 2-5 = fs headers 0-3. Sector 0 (signatures) is
# never needed. ~0.7s per sector, hence loading only what's needed.
ncz_header_load() {
    local src="$1" base="$2"
    shift 2
    local hk k1 k2 s ct
    hk="$(_ncz_key header_key)"
    [ "${#hk}" -ge 64 ] || { echo "header_key not found in $KEYS" >&2; return 1; }
    k1="${hk:0:32}" k2="${hk:32:32}"
    NCZ_HDR="${NCZ_HDR:-}"
    [ "${#NCZ_HDR}" -eq $(( 0xC00 * 2 )) ] || NCZ_HDR="$(printf '%06144d' 0)"
    for s in "$@"; do
        ct="$(_ncz_read_hex "$src" $(( base + s * 0x200 )) 512)"
        [ "${#ct}" -eq 1024 ] || { echo "could not read NCA header sector $s" >&2; return 1; }
        NCZ_HDR="${NCZ_HDR:0:$(( s * 1024 ))}$(xts_decrypt_sector "$k1" "$k2" "$s" "$ct")${NCZ_HDR:$(( (s + 1) * 1024 ))}"
    done
}

# ncz_header_reset - forget the previous NCA's header.
ncz_header_reset() { NCZ_HDR=""; }

_ncz_hdr_byte() { echo $(( 16#${NCZ_HDR:$(( $1 * 2 )):2} )); }
_ncz_hdr_raw()  { printf '%s' "${NCZ_HDR:$(( $1 * 2 )):$(( $2 * 2 ))}"; }

# ncz_nca_basic_info - after loading sector 1. Sets NCA_MAGIC_OK,
# NCA_CONTENT_TYPE (0 Program, 1 Meta, 2 Control, 3 Manual, 4 Data,
# 5 PublicData), NCA_MKEY_REV, NCA_KAEK_INDEX, NCA_RIGHTS_ID.
ncz_nca_basic_info() {
    NCA_MAGIC_OK=0
    [ "$(_ncz_hdr_raw $((0x200)) 4)" = "4e434133" ] && NCA_MAGIC_OK=1   # "NCA3"
    NCA_CONTENT_TYPE="$(_ncz_hdr_byte $((0x205)))"
    local t1 t2
    t1="$(_ncz_hdr_byte $((0x206)))"
    t2="$(_ncz_hdr_byte $((0x220)))"
    NCA_MKEY_REV=$(( t1 > t2 ? t1 : t2 ))
    [ "$NCA_MKEY_REV" -gt 0 ] && NCA_MKEY_REV=$(( NCA_MKEY_REV - 1 ))
    NCA_KAEK_INDEX="$(_ncz_hdr_byte $((0x207)))"
    NCA_RIGHTS_ID="$(_ncz_hdr_raw $((0x230)) 16)"
}

# ncz_nca_key <titlekey_hex_or_empty> - prints the NCA's AES-CTR content
# key: key area slot 2 unwrapped with key_area_key_<kind>_<rev>
# (standard crypto), or the ticket's titlekey unwrapped with
# titlekek_<rev> (titlekey crypto, RightsId non-zero).
ncz_nca_key() {
    local titlekey="$1" rev_hex
    rev_hex="$(printf '%02x' "$NCA_MKEY_REV")"
    if [ "$NCA_RIGHTS_ID" != "00000000000000000000000000000000" ]; then
        [ -n "$titlekey" ] || { echo "missing title key for rights ID $NCA_RIGHTS_ID (no matching ticket in this file)" >&2; return 1; }
        nca_content_key_titlekey "$titlekey" "$NCA_MKEY_REV" "$KEYS"
        return
    fi
    local kind kaek
    case "$NCA_KAEK_INDEX" in
        0) kind=application ;; 1) kind=ocean ;; 2) kind=system ;;
        *) echo "unexpected key area index $NCA_KAEK_INDEX" >&2; return 1 ;;
    esac
    kaek="$(_ncz_key "key_area_key_${kind}_${rev_hex}" | cut -c1-32)"
    [ "${#kaek}" -eq 32 ] || { echo "key_area_key_${kind}_${rev_hex} not found in $KEYS (keys too old for this game?)" >&2; return 1; }
    aes_ecb_hex -d "$kaek" "$(_ncz_hdr_raw $((0x320)) 16)"
}

# ---------------------------------------------------------------- AES-CTR streams

# _ncz_ctr_iv <counter32hex> <abs_offset_aligned> - full 16-byte IV.
_ncz_ctr_iv() { printf '%s%016x' "${1:0:16}" $(( $2 >> 4 )); }

# ncz_decrypt_range <container> <base> <abs_off> <size> <key> <counter> -
# writes the decrypted NCA bytes [abs_off, abs_off+size) to stdout.
# Handles offsets that aren't 16-byte aligned by starting at the aligned
# block and dropping the extra leading bytes.
ncz_decrypt_range() {
    local src="$1" base="$2" off="$3" size="$4" key="$5" ctr="$6"
    local a=$(( off & ~15 )) pre
    pre=$(( off - a ))
    if [ "$pre" -eq 0 ]; then
        dd if="$src" bs=1M iflag=skip_bytes,count_bytes skip=$(( base + a )) count="$size" status=none \
            | openssl enc -d -aes-128-ctr -K "$key" -iv "$(_ncz_ctr_iv "$ctr" "$a")"
    else
        dd if="$src" bs=1M iflag=skip_bytes,count_bytes skip=$(( base + a )) count=$(( size + pre )) status=none \
            | openssl enc -d -aes-128-ctr -K "$key" -iv "$(_ncz_ctr_iv "$ctr" "$a")" \
            | tail -c +$(( pre + 1 ))
    fi
}

# ncz_encrypt_stdin <abs_off> <key> <counter> - AES-CTR-encrypts stdin as
# the NCA bytes starting at abs_off (CTR is its own inverse).
ncz_encrypt_stdin() {
    local off="$1" key="$2" ctr="$3"
    local a=$(( off & ~15 )) pre
    pre=$(( off - a ))
    if [ "$pre" -eq 0 ]; then
        openssl enc -aes-128-ctr -K "$key" -iv "$(_ncz_ctr_iv "$ctr" "$a")"
    else
        { head -c "$pre" /dev/zero; cat; } \
            | openssl enc -aes-128-ctr -K "$key" -iv "$(_ncz_ctr_iv "$ctr" "$a")" \
            | tail -c +$(( pre + 1 ))
    fi
}

# _ncz_raw <container> <offset> <size> - raw bytes to stdout.
_ncz_raw() {
    dd if="$1" bs=1M iflag=skip_bytes,count_bytes skip="$2" count="$3" status=none
}

# _ncz_take <size> - copy exactly <size> bytes from stdin to stdout.
_ncz_take() {
    [ "$1" -gt 0 ] || return 0
    dd bs=1M iflag=fullblock,count_bytes count="$1" status=none
}

# ---------------------------------------------------------------- sections

# ncz_sections <container> <base> <nca_size> <key>
# Needs header sectors 1-5 loaded. Prints the NCZSECTN entries, one per
# line: "<offset> <size> <cryptoType> <key> <counter>". Sets NCZ_PACKED=1
# when the fs sections are contiguous and end exactly at <nca_size>
# (nsz's isNcaPacked; otherwise nsz copies the NCA uncompressed).
ncz_sections() {
    local src="$1" base="$2" nca_size="$3" key="$4"
    local i fs start end hash_type
    local -a order=()
    for (( i = 0; i < 4; i++ )); do
        fs=$(( 0x400 + i * 0x200 ))
        hash_type="$(_ncz_hdr_byte $(( fs + 3 )))"
        [ "$hash_type" -ne 0 ] || continue
        start="$(_ncz_le_int "$NCZ_HDR" $(( 0x240 + i * 0x10 )) 4)"
        order+=("$(( start * 0x200 )) $i")
    done
    NCZ_PACKED=1
    [ "${#order[@]}" -gt 0 ] || { NCZ_PACKED=0; return 0; }

    local off size ctype ctr_raw base_ctr next=""
    while read -r off i; do
        fs=$(( 0x400 + i * 0x200 ))
        start="$(_ncz_le_int "$NCZ_HDR" $(( 0x240 + i * 0x10 )) 4)"
        end="$(_ncz_le_int "$NCZ_HDR" $(( 0x240 + i * 0x10 + 4 )) 4)"
        size=$(( (end - start) * 0x200 ))
        [ -z "$next" ] || [ "$off" -eq "$next" ] || NCZ_PACKED=0
        next=$(( off + size ))
        ctype="$(_ncz_hdr_byte $(( fs + 4 )))"
        ctr_raw="$(_ncz_hdr_raw $(( fs + 0x140 )) 8)"
        base_ctr="$(hex_field_le "$ctr_raw" 0 8)0000000000000000"

        if [ "$ctype" -eq 4 ] && [ "$(_ncz_le_int "$NCZ_HDR" $(( fs + 0x128 )) 8)" -gt 0 ]; then
            _ncz_bktr_sections "$src" "$base" "$off" "$size" "$key" "$base_ctr" "$fs" || return 1
        else
            [ "$ctype" -eq 4 ] && ctype=3
            echo "$off $size $ctype $key $base_ctr"
        fi
    done < <(printf '%s\n' "${order[@]}" | sort -n -k1,1)
    [ "$next" -eq "$nca_size" ] || NCZ_PACKED=0
}

# _ncz_bktr_sections <container> <base> <sec_off> <sec_size> <key> <base_ctr> <fs_hdr_off>
# One NCZSECTN entry per BKTR subsection entry, then the tail.
_ncz_bktr_sections() {
    local src="$1" base="$2" sec_off="$3" sec_size="$4" key="$5" base_ctr="$6" fs="$7"
    local tbl_off tbl_size tbl rc
    tbl_off="$(_ncz_le_int "$NCZ_HDR" $(( fs + 0x120 )) 8)"
    tbl_size="$(_ncz_le_int "$NCZ_HDR" $(( fs + 0x128 )) 8)"
    tbl="$(mktemp)"
    ncz_decrypt_range "$src" "$base" $(( sec_off + tbl_off )) "$tbl_size" "$key" "$base_ctr" > "$tbl"
    local -a offs=() ctrs=()
    local o c table_end=""
    while read -r o c; do
        if [ -z "$c" ]; then table_end="$o"; else offs+=("$o"); ctrs+=("$c"); fi
    done < <(_bktr_parse_bucket0_subsections "$tbl")
    rm -f "$tbl"
    local n="${#offs[@]}" j e tail_off
    if [ "$n" -eq 0 ]; then
        echo "$sec_off $sec_size 3 $key $base_ctr"
        return 0
    fi
    for (( j = 0; j < n; j++ )); do
        if [ $(( j + 1 )) -lt "$n" ]; then e="${offs[j+1]}"; else e="$table_end"; fi
        [ -n "$e" ] || { echo "BKTR subsection table has no end offset" >&2; return 1; }
        printf '%s %s 3 %s %s%08x0000000000000000\n' \
            $(( sec_off + offs[j] )) $(( e - offs[j] )) "$key" "${base_ctr:0:8}" "${ctrs[j]}"
    done
    tail_off=$(( sec_off + table_end ))
    echo "$tail_off $(( sec_off + sec_size - tail_off )) 3 $key $base_ctr"
}

# ---------------------------------------------------------------- compress

# ncz_compress <container> <base> <nca_size> <sections_file> <level> <long 0|1> <threads> [<block_exp>]
# Writes the NCZ to stdout. sections_file holds ncz_sections output
# (lines "<offset> <size> <type> <key> <counter>"; a "PACKED=" line is
# ignored). With <block_exp> (14-32), writes a block NCZ instead of a
# solid one (see _ncz_block_frames).
# zstd settings match smtool's ncz-compress exactly (checksum on, LDM with
# windowLog 27 for --long, <threads> workers for solid, single-threaded
# per block) so both paths produce byte-identical NCZs.
ncz_compress() {
    local src="$1" base="$2" nca_size="$3" secfile="$4" level="$5" long="$6" threads="$7" block_exp="${8:-0}"
    local -a zargs=(-q -c "-$level")
    [ "$level" -gt 19 ] && zargs+=(--ultra)
    [ "$long" -eq 1 ] && zargs+=(--long=27)

    local count off size ctype key ctr first_off=""
    local clean
    clean="$(mktemp)"
    grep -v '^PACKED=' "$secfile" | grep . > "$clean"
    secfile="$clean"
    count="$(grep -c . "$secfile")"

    # 1) raw first 0x4000 bytes, 2) NCZSECTN header, 3) one zstd frame.
    _ncz_raw "$src" "$base" "$NCZ_INCOMPRESSIBLE" || return 1
    {
        printf '4e435a534543544e'   # "NCZSECTN"
        _ncz_le_hex "$count" 8
        while read -r off size ctype key ctr; do
            _ncz_le_hex "$off" 8; _ncz_le_hex "$size" 8; _ncz_le_hex "$ctype" 8
            printf '0000000000000000%s%s' "$key" "$ctr"
        done < "$secfile"
    } | xxd -r -p

    {
        read -r first_off _ < "$secfile"
        if [ "$first_off" -gt "$NCZ_INCOMPRESSIBLE" ]; then
            _ncz_raw "$src" $(( base + NCZ_INCOMPRESSIBLE )) $(( first_off - NCZ_INCOMPRESSIBLE ))
        fi
        local s e
        while read -r off size ctype key ctr; do
            s="$off"; e=$(( off + size ))
            [ "$s" -lt "$NCZ_INCOMPRESSIBLE" ] && s="$NCZ_INCOMPRESSIBLE"
            [ "$e" -gt "$s" ] || continue
            if [ "$ctype" -eq 3 ] || [ "$ctype" -eq 4 ]; then
                ncz_decrypt_range "$src" "$base" "$s" $(( e - s )) "$key" "$ctr"
            else
                _ncz_raw "$src" $(( base + s )) $(( e - s ))
            fi
        done < "$secfile"
    } | if [ "$block_exp" -gt 0 ]; then
            _ncz_block_frames "$block_exp" $(( nca_size - NCZ_INCOMPRESSIBLE )) "${zargs[@]}" --single-thread
        else
            zstd "${zargs[@]}" "-T$threads"
        fi
    local rc=$?
    rm -f "$clean"
    return $rc
}

# _ncz_block_frames <exp> <total_bytes> <zstd args...> - reads the
# plaintext stream on stdin and writes the NCZBLOCK header, the block size
# list and the blocks (nsz -B layout: each 2^exp block is its own zstd
# frame, or stored raw when compressing doesn't make it smaller).
_ncz_block_frames() {
    local exp="$1" total="$2"
    shift 2
    local bsize=$(( 1 << exp )) nblocks i len clen sizes="" dir
    nblocks=$(( (total + bsize - 1) / bsize ))
    dir="$(mktemp -d)"
    : > "$dir/data"
    for (( i = 0; i < nblocks; i++ )); do
        _ncz_take "$bsize" > "$dir/blk"
        len="$(stat -c%s "$dir/blk")"
        [ "$len" -gt 0 ] || { echo "unexpected end of NCA data at block $i" >&2; rm -rf "$dir"; return 1; }
        zstd "$@" "$dir/blk" > "$dir/blk.zst" || { rm -rf "$dir"; return 1; }
        clen="$(stat -c%s "$dir/blk.zst")"
        if [ "$clen" -lt "$len" ]; then cat "$dir/blk.zst" >> "$dir/data"; else cat "$dir/blk" >> "$dir/data"; clen="$len"; fi
        sizes+="$(_ncz_le_hex "$clen" 4)"
    done
    {
        printf '4e435a424c4f434b0201%02x%02x' 0 "$exp"   # "NCZBLOCK", version 2, type 1
        _ncz_le_hex "$nblocks" 4
        _ncz_le_hex "$total" 8
        printf '%s' "$sizes"
    } | xxd -r -p
    cat "$dir/data"
    rm -rf "$dir"
}

# ---------------------------------------------------------------- decompress

# ncz_decompress <container> <base> <ncz_size> - writes the original NCA
# to stdout. Handles solid and block (NCZBLOCK) NCZs. Sets nothing.
ncz_decompress() {
    local src="$1" base="$2" ncz_size="$3"
    local hdr count pos
    hdr="$(_ncz_read_hex "$src" $(( base + NCZ_INCOMPRESSIBLE )) 16)"
    [ "${hdr:0:16}" = "4e435a534543544e" ] || { echo "not an NCZ (no NCZSECTN header)" >&2; return 1; }
    count="$(_ncz_le_int "$hdr" 8 8)"
    local sec_hex
    sec_hex="$(_ncz_read_hex "$src" $(( base + NCZ_INCOMPRESSIBLE + 16 )) $(( count * 0x40 )))"
    pos=$(( NCZ_INCOMPRESSIBLE + 16 + count * 0x40 ))

    # Section list, with nsz's implicit raw gap section first if needed.
    local -a s_off=() s_size=() s_type=() s_key=() s_ctr=()
    local i b
    for (( i = 0; i < count; i++ )); do
        b=$(( i * 0x40 ))
        s_off+=("$(_ncz_le_int "$sec_hex" "$b" 8)")
        s_size+=("$(_ncz_le_int "$sec_hex" $(( b + 8 )) 8)")
        s_type+=("$(_ncz_le_int "$sec_hex" $(( b + 16 )) 8)")
        s_key+=("${sec_hex:$(( (b + 32) * 2 )):32}")
        s_ctr+=("${sec_hex:$(( (b + 48) * 2 )):32}")
    done
    if [ "$count" -gt 0 ] && [ "${s_off[0]}" -gt "$NCZ_INCOMPRESSIBLE" ]; then
        s_off=("$NCZ_INCOMPRESSIBLE" "${s_off[@]}")
        s_size=($(( s_off[1] - NCZ_INCOMPRESSIBLE )) "${s_size[@]}")
        s_type=(1 "${s_type[@]}"); s_key=("" "${s_key[@]}"); s_ctr=("" "${s_ctr[@]}")
    fi

    _ncz_raw "$src" "$base" "$NCZ_INCOMPRESSIBLE" || return 1
    {
        local n="${#s_off[@]}" s e
        for (( i = 0; i < n; i++ )); do
            s="${s_off[i]}"; e=$(( s_off[i] + s_size[i] ))
            [ "$i" -eq 0 ] && [ "$s" -lt "$NCZ_INCOMPRESSIBLE" ] && s="$NCZ_INCOMPRESSIBLE"
            [ "$e" -gt "$s" ] || continue
            if [ "${s_type[i]}" -eq 3 ] || [ "${s_type[i]}" -eq 4 ]; then
                _ncz_take $(( e - s )) | ncz_encrypt_stdin "$s" "${s_key[i]}" "${s_ctr[i]}"
            else
                _ncz_take $(( e - s ))
            fi
        done
    } < <(_ncz_plain_stream "$src" "$base" "$ncz_size" "$pos")
}

# _ncz_plain_stream <container> <base> <ncz_size> <pos> - the decompressed
# NCA data from 0x4000 on, for a solid or block NCZ whose section table
# ends at <pos>.
_ncz_plain_stream() {
    local src="$1" base="$2" ncz_size="$3" pos="$4"
    if [ "$(_ncz_read_hex "$src" $(( base + pos )) 8)" != "4e435a424c4f434b" ]; then   # "NCZBLOCK"
        _ncz_raw "$src" $(( base + pos )) $(( ncz_size - pos )) | zstd -q -d -c
        return
    fi
    local bh exp nblocks dsize bsize list off run_start=-1 run_len=0 i csize dsz
    bh="$(_ncz_read_hex "$src" $(( base + pos )) 24)"
    exp=$(( 16#${bh:22:2} ))
    nblocks="$(_ncz_le_int "$bh" 12 4)"
    dsize="$(_ncz_le_int "$bh" 16 8)"
    [ "$exp" -ge 14 ] && [ "$exp" -le 32 ] || { echo "corrupt NCZBLOCK header (block size 2^$exp)" >&2; return 1; }
    bsize=$(( 1 << exp ))
    list="$(_ncz_read_hex "$src" $(( base + pos + 24 )) $(( nblocks * 4 )))"
    off=$(( base + pos + 24 + nblocks * 4 ))
    # Consecutive compressed blocks are separate zstd frames; one `zstd -d`
    # call decodes a whole run of them back to back. A block whose stored
    # size isn't smaller than its decompressed size is stored raw.
    for (( i = 0; i < nblocks; i++ )); do
        csize="$(_ncz_le_int "$list" $(( i * 4 )) 4)"
        dsz="$bsize"
        if [ "$i" -eq $(( nblocks - 1 )) ] && [ $(( dsize % bsize )) -gt 0 ]; then dsz=$(( dsize % bsize )); fi
        if [ "$csize" -lt "$dsz" ]; then
            [ "$run_start" -ge 0 ] || run_start="$off"
            run_len=$(( run_len + csize ))
        else
            if [ "$run_start" -ge 0 ]; then
                _ncz_raw "$src" "$run_start" "$run_len" | zstd -q -d -c
                run_start=-1; run_len=0
            fi
            _ncz_raw "$src" "$off" "$dsz"
        fi
        off=$(( off + csize ))
    done
    [ "$run_start" -lt 0 ] || _ncz_raw "$src" "$run_start" "$run_len" | zstd -q -d -c
}

# ---------------------------------------------------------------- tickets

# ncz_load_tickets <container> <data_off> - fills the associative array
# NCZ_TITLEKEYS[rights_id]=titlekey from every .tik in a PFS0 container
# (nsz itself uses only one ticket per file; reading all of them also
# covers multi-title NSPs). Expects entries in NCZ_ENTRIES ("name off size").
ncz_load_tickets() {
    local src="$1" data_off="$2" name off size hex sig sig_size body tk rid
    declare -gA NCZ_TITLEKEYS=()
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r name off size <<< "$line"
        [[ "$name" == *.tik ]] || continue
        hex="$(_ncz_read_hex "$src" $(( data_off + off )) $(( size < 0x400 ? size : 0x400 )))"
        sig="$(_ncz_le_int "$hex" 0 4)"
        case "$sig" in
            65536|65539) sig_size=$((0x200)) ;;   # RSA-4096 SHA1/SHA256
            65537|65540) sig_size=$((0x100)) ;;   # RSA-2048 SHA1/SHA256
            65538|65541) sig_size=$((0x3C)) ;;    # ECDSA SHA1/SHA256
            *) echo "  skipping $name: unknown ticket signature type $sig" >&2; continue ;;
        esac
        body=$(( (4 + sig_size + 0x3F) & ~0x3F ))
        tk="${hex:$(( (body + 0x40) * 2 )):32}"
        rid="${hex:$(( (body + 0x160) * 2 )):32}"
        [ "$tk" != "00000000000000000000000000000000" ] && NCZ_TITLEKEYS[$rid]="$tk"
    done
    return 0
}

# ---------------------------------------------------------------- PFS0 containers

# ncz_pfs0_open <container> - reads a PFS0 (NSP/NSZ) header. Sets
# NCZ_ENTRIES (array of "name off size", off relative to the data region),
# NCZ_DATA_OFF (start of the data region), NCZ_STRTAB (string table size)
# and NCZ_FIRST_FILE (absolute offset of the first file in table order).
ncz_pfs0_open() {
    local src="$1" hdr count i e k off size noff names_hex name
    hdr="$(_ncz_read_hex "$src" 0 16)"
    [ "${hdr:0:8}" = "50465330" ] || { echo "not a PFS0 container (NSP/NSZ): $src" >&2; return 1; }
    count="$(_ncz_le_int "$hdr" 4 4)"
    NCZ_STRTAB="$(_ncz_le_int "$hdr" 8 4)"
    NCZ_DATA_OFF=$(( 0x10 + count * 0x18 + NCZ_STRTAB ))
    local tables
    tables="$(_ncz_read_hex "$src" 16 $(( count * 0x18 + NCZ_STRTAB )))"
    names_hex="${tables:$(( count * 0x18 * 2 ))}"
    NCZ_ENTRIES=()
    for (( i = 0; i < count; i++ )); do
        e=$(( i * 0x18 ))
        off="$(_ncz_le_int "$tables" "$e" 8)"
        size="$(_ncz_le_int "$tables" $(( e + 8 )) 8)"
        noff="$(_ncz_le_int "$tables" $(( e + 16 )) 4)"
        name="${names_hex:$(( noff * 2 ))}"
        for (( k = 0; k < ${#name}; k += 2 )); do
            [ "${name:k:2}" = "00" ] && break
        done
        name="$(printf '%s' "${name:0:k}" | xxd -r -p)"
        NCZ_ENTRIES+=("$name $off $size")
    done
    NCZ_FIRST_FILE="$NCZ_DATA_OFF"
    if [ "$count" -gt 0 ]; then
        read -r _ off _ <<< "${NCZ_ENTRIES[0]}"
        NCZ_FIRST_FILE=$(( NCZ_DATA_OFF + off ))
    fi
    return 0
}

# ncz_pfs0w_begin <out> <header_size> - start an output container like
# nsz's Pfs0Stream: <header_size> bytes reserved (zeros) for the header,
# files appended back to back after it.
ncz_pfs0w_begin() {
    NCZW_OUT="$1"; NCZW_HDR_SIZE="$2"
    NCZW_NAMES=(); NCZW_OFFS=(); NCZW_SIZES=()
    head -c "$2" /dev/zero > "$1"
}

# ncz_pfs0w_mark / ncz_pfs0w_commit <name> - bracket appending one file:
#     ncz_pfs0w_mark; producer >> "$NCZW_OUT"; ncz_pfs0w_commit <name>
# (appending in the current shell, not through a pipe into a function,
# keeps the recorded entry list and the producer's exit status visible).
ncz_pfs0w_mark() { NCZW_START="$(stat -c%s "$NCZW_OUT")"; }
ncz_pfs0w_commit() {
    NCZW_NAMES+=("$1"); NCZW_OFFS+=("$NCZW_START")
    NCZW_SIZES+=($(( $(stat -c%s "$NCZW_OUT") - NCZW_START )))
}

# ncz_pfs0w_finish <string_table_size> - write the header (nsz layout:
# names NUL-joined plus a trailing NUL, zero-padded to the original string
# table size unless they no longer fit; offsets relative to the end of
# this header).
ncz_pfs0w_finish() {
    local strtab="$1" n="${#NCZW_NAMES[@]}" i names_len=0 h
    for (( i = 0; i < n; i++ )); do names_len=$(( names_len + ${#NCZW_NAMES[i]} + 1 )); done
    [ "$names_len" -le "$strtab" ] || strtab="$names_len"
    h=$(( 0x10 + n * 0x18 + strtab ))
    [ "$h" -le "$NCZW_HDR_SIZE" ] || { echo "PFS0 header ($h bytes) doesn't fit the reserved $NCZW_HDR_SIZE bytes" >&2; return 1; }
    {
        printf '50465330%s%s00000000' "$(_ncz_le_hex "$n" 4)" "$(_ncz_le_hex "$strtab" 4)"
        local noff=0
        for (( i = 0; i < n; i++ )); do
            printf '%s%s%s00000000' "$(_ncz_le_hex $(( NCZW_OFFS[i] - h )) 8)" \
                "$(_ncz_le_hex "${NCZW_SIZES[i]}" 8)" "$(_ncz_le_hex "$noff" 4)"
            noff=$(( noff + ${#NCZW_NAMES[i]} + 1 ))
        done
        for (( i = 0; i < n; i++ )); do
            printf '%s' "${NCZW_NAMES[i]}" | xxd -p | tr -d '\n'; printf '00'
        done
        if [ "$strtab" -gt "$names_len" ]; then printf "%0$(( (strtab - names_len) * 2 ))d" 0; fi
    } | tr -d '\n' | xxd -r -p | dd of="$NCZW_OUT" conv=notrunc status=none
}
