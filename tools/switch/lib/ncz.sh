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
# A header stored in the clear (a decrypted NCA, "NCA3" readable as is) is
# detected on the first load after ncz_header_reset and read without
# decrypting; NCZ_HDR_PLAIN says which it was.
ncz_header_load() {
    local src="$1" base="$2"
    shift 2
    local hk k1 k2 s ct
    hk="$(_ncz_key header_key)"
    [ "${#hk}" -ge 64 ] || { echo "header_key not found in $KEYS" >&2; return 1; }
    k1="${hk:0:32}" k2="${hk:32:32}"
    NCZ_HDR="${NCZ_HDR:-}"
    if [ "${#NCZ_HDR}" -ne $(( 0xC00 * 2 )) ]; then
        NCZ_HDR="$(printf '%06144d' 0)"
        NCZ_HDR_PLAIN=0
        if [ "$(_ncz_read_hex "$src" $(( base + 0x200 )) 4)" = "4e434133" ]; then NCZ_HDR_PLAIN=1; fi
    fi
    for s in "$@"; do
        ct="$(_ncz_read_hex "$src" $(( base + s * 0x200 )) 512)"
        [ "${#ct}" -eq 1024 ] || { echo "could not read NCA header sector $s" >&2; return 1; }
        if [ "$NCZ_HDR_PLAIN" -eq 0 ]; then ct="$(xts_decrypt_sector "$k1" "$k2" "$s" "$ct")"; fi
        NCZ_HDR="${NCZ_HDR:0:$(( s * 1024 ))}$ct${NCZ_HDR:$(( (s + 1) * 1024 ))}"
    done
}

# ncz_header_reset - forget the previous NCA's header.
NCZ_HDR_PLAIN=0
ncz_header_reset() { NCZ_HDR=""; NCZ_HDR_PLAIN=0; }

_ncz_hdr_byte() { echo $(( 16#${NCZ_HDR:$(( $1 * 2 )):2} )); }
_ncz_hdr_raw()  { printf '%s' "${NCZ_HDR:$(( $1 * 2 )):$(( $2 * 2 ))}"; }

# ncz_nca_basic_info - after loading sector 1. Sets NCA_MAGIC_OK,
# NCA_CONTENT_TYPE (0 Program, 1 Meta, 2 Control, 3 Manual, 4 Data,
# 5 PublicData), NCA_MKEY_REV, NCA_KAEK_INDEX, NCA_RIGHTS_ID, and NCA_PLAIN
# (1 = header stored in the clear: a decrypted NCA).
ncz_nca_basic_info() {
    NCA_PLAIN="$NCZ_HDR_PLAIN"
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
    if [ "${NCZ_DATA_PLAIN:-0}" -eq 1 ]; then   # a decrypted NCA holds the table in the clear
        _ncz_raw "$src" $(( base + sec_off + tbl_off )) "$tbl_size" > "$tbl"
    else
        ncz_decrypt_range "$src" "$base" $(( sec_off + tbl_off )) "$tbl_size" "$key" "$base_ctr" > "$tbl"
    fi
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

# ---------------------------------------------------------------- decrypt / encrypt

# --compat records each section's original crypto type in reserved bytes of
# its fs header (0x1D0-0x200 is reserved in every NCA3 version; the tag is
# written only when those bytes are zero) so encrypting restores it
# exactly: "CURC" at 0x1F8, the type at 0x1FC.
NCZ_COMPAT_TAG_OFF=$((0x1F8))
NCZ_COMPAT_TAG=43555243

# _ncz_hdr_set <offset> <hex> - overwrite bytes of NCZ_HDR.
_ncz_hdr_set() { NCZ_HDR="${NCZ_HDR:0:$(( $1 * 2 ))}$2${NCZ_HDR:$(( $1 * 2 + ${#2} ))}"; }

# _ncz_set_fs_type <fs_index> <crypto_type> - in NCZ_HDR: sets the fs
# section's crypto type and recomputes its fs header hash (main header
# 0x280 + index*0x20 = SHA-256 of the 0x200-byte fs header).
_ncz_set_fs_type() {
    local i="$1" fs=$(( 0x400 + $1 * 0x200 )) hash
    NCZ_HDR="${NCZ_HDR:0:$(( (fs + 4) * 2 ))}$(printf '%02x' "$2")${NCZ_HDR:$(( (fs + 5) * 2 ))}"
    hash="$(printf '%s' "${NCZ_HDR:$(( fs * 2 )):1024}" | xxd -r -p | sha256sum | cut -c1-64)"
    NCZ_HDR="${NCZ_HDR:0:$(( (0x280 + i * 0x20) * 2 ))}$hash${NCZ_HDR:$(( (0x280 + i * 0x20 + 0x20) * 2 ))}"
}

# ncz_nca_crypt <container> <base> <nca_size> <titlekey_or_empty> <encrypt 0|1> <compat 0|1>
# Decrypts (encrypt=0) or encrypts (encrypt=1) one NCA to stdout - the
# bash counterpart of smtool's nca-decrypt / nca-encrypt.
#
# A decrypted NCA is the same size as the original: the header
# (0x000-0xC00, AES-XTS) and every section in the NCZ section list
# (ncz_sections: AES-CTR, BKTR subsections with their own counters)
# stored in the clear, everything else (gaps, padding, unencrypted
# sections) as is. By default no field changes, so encrypting gives back
# the original byte for byte, and its SHA-256 matches its file name.
# compat=1 when decrypting also marks those sections unencrypted (crypto
# type 1, fs header hashes updated) so other tools (hactool, emulators)
# read them directly, and records each section's original type (see
# NCZ_COMPAT_TAG); encrypting always restores recorded types exactly.
# compat=1 when encrypting also turns type-1 sections with no record
# (decrypted by another tool) into 3 (CTR), or 4 (BKTR) when the section
# has a BKTR subsection table - a guess, wrong for sections that were never
# encrypted (a Program NCA's logo section), and caught by the hash check.
# An NCA already in the wanted state is copied unchanged.
ncz_nca_crypt() {
    local src="$1" base="$2" size="$3" tk="$4" enc="$5" compat="$6"
    local i fs t key secs off ssize type skey sctr pos
    ncz_header_reset
    ncz_header_load "$src" "$base" 0 1 2 3 4 5 || return 1
    if [ "$NCZ_HDR_PLAIN" -ne "$enc" ]; then
        _ncz_raw "$src" "$base" "$size"
        return
    fi
    ncz_nca_basic_info
    [ "$NCA_MAGIC_OK" -eq 1 ] || { echo "not an NCA3 header (wrong header_key, or not an NCA)" >&2; return 1; }
    if [ "$enc" -eq 1 ]; then
        # A tag anywhere means --compat recorded every section it changed,
        # so untagged type-1 sections were never encrypted: no guessing.
        local tagged=0
        for (( i = 0; i < 4; i++ )); do
            if [ "$(_ncz_hdr_raw $(( 0x400 + i * 0x200 + NCZ_COMPAT_TAG_OFF )) 4)" = "$NCZ_COMPAT_TAG" ]; then tagged=1; fi
        done
        for (( i = 0; i < 4; i++ )); do
            fs=$(( 0x400 + i * 0x200 ))
            [ "$(_ncz_hdr_byte $(( fs + 3 )))" -ne 0 ] && [ "$(_ncz_hdr_byte $(( fs + 4 )))" -eq 1 ] || continue
            if [ "$(_ncz_hdr_raw $(( fs + NCZ_COMPAT_TAG_OFF )) 4)" = "$NCZ_COMPAT_TAG" ]; then   # recorded by --compat
                t="$(_ncz_hdr_byte $(( fs + NCZ_COMPAT_TAG_OFF + 4 )))"
                _ncz_hdr_set $(( fs + NCZ_COMPAT_TAG_OFF )) 0000000000000000
                _ncz_set_fs_type "$i" "$t"
            elif [ "$compat" -eq 1 ] && [ "$tagged" -eq 0 ]; then                             # not recorded: infer
                if [ "$(_ncz_le_int "$NCZ_HDR" $(( fs + 0x128 )) 8)" -gt 0 ]; then _ncz_set_fs_type "$i" 4
                else _ncz_set_fs_type "$i" 3; fi
            fi
        done
    fi
    key="$(ncz_nca_key "$tk")" || return 1
    secs="$(NCZ_DATA_PLAIN="$enc" ncz_sections "$src" "$base" "$size" "$key")" || return 1
    while read -r off ssize type skey sctr; do
        [ -n "$off" ] || continue
        case "$type" in 1|3) ;; *) echo "section crypto type $type isn't supported (only none, CTR and BKTR)" >&2; return 1 ;; esac
    done <<< "$secs"

    if [ "$enc" -eq 1 ]; then
        nca_encrypt_header "$NCZ_HDR" "$KEYS" | xxd -r -p
    else
        if [ "$compat" -eq 1 ]; then
            for (( i = 0; i < 4; i++ )); do
                fs=$(( 0x400 + i * 0x200 ))
                [ "$(_ncz_hdr_byte $(( fs + 3 )))" -ne 0 ] || continue
                t="$(_ncz_hdr_byte $(( fs + 4 )))"
                case "$t" in 3|4) ;; *) continue ;; esac
                if [ "$(_ncz_hdr_raw $(( fs + NCZ_COMPAT_TAG_OFF )) 8)" = "0000000000000000" ]; then
                    _ncz_hdr_set $(( fs + NCZ_COMPAT_TAG_OFF )) "$NCZ_COMPAT_TAG$(printf '%02x' "$t")000000"
                fi
                _ncz_set_fs_type "$i" 1
            done
        fi
        printf '%s' "$NCZ_HDR" | xxd -r -p
    fi
    pos=$((0xC00))
    while read -r off ssize type skey sctr; do
        [ -n "$off" ] || continue
        if [ "$off" -lt "$pos" ] || [ $(( off + ssize )) -gt "$size" ]; then echo "NCA sections overlap or run past the end" >&2; return 1; fi
        if [ "$off" -gt "$pos" ]; then _ncz_raw "$src" $(( base + pos )) $(( off - pos )); fi
        if [ "$type" -eq 1 ]; then _ncz_raw "$src" $(( base + off )) "$ssize"
        else ncz_decrypt_range "$src" "$base" "$off" "$ssize" "$skey" "$sctr"; fi
        pos=$(( off + ssize ))
    done <<< "$secs"
    if [ "$size" -gt "$pos" ]; then _ncz_raw "$src" $(( base + pos )) $(( size - pos )); fi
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

# ---------------------------------------------------------------- containers
# NSP/NSZ files are one PFS0; XCI/XCZ files hold a root HFS0 whose entries
# are HFS0 partitions (update, normal, secure, ...). Both formats are a
# header, an entry table, a string table and the file data, and differ
# only in the entry size (0x18 vs 0x40: HFS0 adds a hashed-region size
# and a SHA-256 of that region), so one reader and one writer cover both.

# ncz_cont_open <file> [<base>] - reads the PFS0 or HFS0 header at <base>
# (default 0). Sets NCZ_KIND (pfs0/hfs0), NCZ_ENTRIES (array of
# "name off size", off relative to the data region), NCZ_DATA_OFF (absolute
# start of the data region), NCZ_HDR_LEN (header length), NCZ_STRTAB
# (string table size) and NCZ_FIRST_FILE (absolute offset of the first
# file in table order).
ncz_cont_open() {
    local src="$1" base="${2:-0}" hdr count esz i e k off size noff names_hex name
    hdr="$(_ncz_read_hex "$src" "$base" 16)"
    case "${hdr:0:8}" in
        50465330) NCZ_KIND=pfs0; esz=$((0x18)) ;;   # "PFS0"
        48465330) NCZ_KIND=hfs0; esz=$((0x40)) ;;   # "HFS0"
        *) echo "no PFS0/HFS0 container at offset $base of $src" >&2; return 1 ;;
    esac
    count="$(_ncz_le_int "$hdr" 4 4)"
    NCZ_STRTAB="$(_ncz_le_int "$hdr" 8 4)"
    NCZ_HDR_LEN=$(( 0x10 + count * esz + NCZ_STRTAB ))
    NCZ_DATA_OFF=$(( base + NCZ_HDR_LEN ))
    local tables
    tables="$(_ncz_read_hex "$src" $(( base + 16 )) $(( count * esz + NCZ_STRTAB )))"
    names_hex="${tables:$(( count * esz * 2 ))}"
    NCZ_ENTRIES=()
    for (( i = 0; i < count; i++ )); do
        e=$(( i * esz ))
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

# ncz_pfs0_open <file> - ncz_cont_open for a whole-file PFS0 (NSP/NSZ).
ncz_pfs0_open() {
    ncz_cont_open "$1" 0 || return 1
    [ "$NCZ_KIND" = pfs0 ] || { echo "not a PFS0 container (NSP/NSZ): $1" >&2; return 1; }
}

# ncz_xci_root <file> - the root HFS0's offset (XCI header field 0x130,
# normally 0xF000). Sets NCZ_XCI_ROOT, NCZ_XCI_ROOT_SIZE (field 0x138) and
# NCZ_XCI_ROOT_HASH (field 0x140, SHA-256 of the original root header).
ncz_xci_root() {
    local hdr
    hdr="$(_ncz_read_hex "$1" $((0x100)) $((0x60)))"
    [ "${hdr:0:8}" = "48454144" ] || { echo "not an XCI/XCZ (no HEAD magic at 0x100): $1" >&2; return 1; }
    NCZ_XCI_ROOT="$(_ncz_le_int "$hdr" $((0x30)) 8)"
    NCZ_XCI_ROOT_SIZE="$(_ncz_le_int "$hdr" $((0x38)) 8)"
    NCZ_XCI_ROOT_HASH="${hdr:$(( 0x40 * 2 )):64}"
}

# ncz_contw_begin <out> <pfs0|hfs0> <base> <reserve> - start an output
# container at byte <base> of <out> with <reserve> zero bytes held for its
# header (the header is written last, once every entry is known). Base 0
# creates <out>; any other base appends, and <out> must end exactly there.
# Files are then appended back to back after the reserved area:
#     ncz_contw_mark; producer >> "$NCZW_OUT"; ncz_contw_commit <name>
# (appending in the current shell, not through a pipe into a function,
# keeps the recorded entry list and the producer's exit status visible).
# NCZW_HASH=1 fills in HFS0 hashes (SHA-256 of each file's first 0x200
# bytes) the way a gamecard image has them; 0 leaves them zero like nsz.
NCZW_HASH=0
ncz_contw_begin() {
    NCZW_OUT="$1"; NCZW_KIND="$2"; NCZW_BASE="$3"; NCZW_HDR_SIZE="$4"
    NCZW_NAMES=(); NCZW_OFFS=(); NCZW_SIZES=(); NCZW_HSIZES=(); NCZW_HASHES=()
    if [ "$3" -eq 0 ]; then
        head -c "$4" /dev/zero > "$1"
    else
        [ "$(stat -c%s "$1")" -eq "$3" ] || { echo "ncz_contw_begin: $1 doesn't end at $3" >&2; return 1; }
        head -c "$4" /dev/zero >> "$1"
    fi
}
ncz_contw_mark() { NCZW_START="$(stat -c%s "$NCZW_OUT")"; }
ncz_contw_commit() {
    local size hsize=0 hash=""
    size=$(( $(stat -c%s "$NCZW_OUT") - NCZW_START ))
    if [ "$NCZW_KIND" = hfs0 ] && [ "$NCZW_HASH" -eq 1 ]; then
        hsize=$(( size < 0x200 ? size : 0x200 ))
        hash="$(_ncz_raw "$NCZW_OUT" "$NCZW_START" "$hsize" | sha256sum | cut -c1-64)"
    fi
    NCZW_NAMES+=("$1"); NCZW_OFFS+=("$NCZW_START"); NCZW_SIZES+=("$size")
    NCZW_HSIZES+=("$hsize"); NCZW_HASHES+=("$hash")
}

# ncz_cont_names_len <name>... - string table bytes the names need (each
# NUL-terminated).
ncz_cont_names_len() {
    local n len=0
    for n in "$@"; do len=$(( len + ${#n} + 1 )); done
    echo "$len"
}

# ncz_cont_strtab <pfs0|hfs0> <count> <names_len> <spec> - string table
# size for a header: a number (kept if the names fit, else names_len),
# "exact" (names_len) or "align" (padded so the header ends on 0x200).
ncz_cont_strtab() {
    local esz=$((0x18)) fixed
    [ "$1" = hfs0 ] && esz=$((0x40))
    case "$4" in
        exact) echo "$3" ;;
        align) fixed=$(( 0x10 + $2 * esz + $3 ))
               echo $(( $3 + ( (fixed + 0x1FF) & ~0x1FF ) - fixed )) ;;
        *)     if [ "$3" -le "$4" ]; then echo "$4"; else echo "$3"; fi ;;
    esac
}

# ncz_contw_finish <strtab_spec> - write the header into the reserved area
# (names NUL-joined, zero-padded per ncz_cont_strtab; offsets relative to
# the end of the header). Sets NCZW_HDR_LEN. An HFS0 with no files ends
# right after its header (nsz's layout for a dropped partition).
ncz_contw_finish() {
    local n="${#NCZW_NAMES[@]}" i names_len strtab h noff=0
    names_len="$(ncz_cont_names_len "${NCZW_NAMES[@]+"${NCZW_NAMES[@]}"}")"
    strtab="$(ncz_cont_strtab "$NCZW_KIND" "$n" "$names_len" "$1")"
    if [ "$NCZW_KIND" = hfs0 ]; then h=$(( 0x10 + n * 0x40 + strtab )); else h=$(( 0x10 + n * 0x18 + strtab )); fi
    [ "$h" -le "$NCZW_HDR_SIZE" ] || { echo "container header ($h bytes) doesn't fit the reserved $NCZW_HDR_SIZE bytes" >&2; return 1; }
    {
        if [ "$NCZW_KIND" = hfs0 ]; then printf '48465330'; else printf '50465330'; fi
        printf '%s%s00000000' "$(_ncz_le_hex "$n" 4)" "$(_ncz_le_hex "$strtab" 4)"
        for (( i = 0; i < n; i++ )); do
            printf '%s%s%s' "$(_ncz_le_hex $(( NCZW_OFFS[i] - NCZW_BASE - h )) 8)" \
                "$(_ncz_le_hex "${NCZW_SIZES[i]}" 8)" "$(_ncz_le_hex "$noff" 4)"
            if [ "$NCZW_KIND" = hfs0 ]; then
                printf '%s%016d%s' "$(_ncz_le_hex "${NCZW_HSIZES[i]}" 4)" 0 "${NCZW_HASHES[i]:-$(printf '%064d' 0)}"
            else
                printf '00000000'
            fi
            noff=$(( noff + ${#NCZW_NAMES[i]} + 1 ))
        done
        for (( i = 0; i < n; i++ )); do
            printf '%s' "${NCZW_NAMES[i]}" | xxd -p | tr -d '\n'; printf '00'
        done
        if [ "$strtab" -gt "$names_len" ]; then printf "%0$(( (strtab - names_len) * 2 ))d" 0; fi
    } | tr -d '\n' | xxd -r -p | dd of="$NCZW_OUT" bs=64K oflag=seek_bytes seek="$NCZW_BASE" conv=notrunc status=none
    NCZW_HDR_LEN="$h"
    if [ "$NCZW_KIND" = hfs0 ] && [ "$n" -eq 0 ]; then
        truncate -s $(( NCZW_BASE + h )) "$NCZW_OUT"
    fi
}

# PFS0 shorthands (whole-file container at offset 0).
ncz_pfs0w_begin() { ncz_contw_begin "$1" pfs0 0 "$2"; }
ncz_pfs0w_mark() { ncz_contw_mark; }
ncz_pfs0w_commit() { ncz_contw_commit "$1"; }
ncz_pfs0w_finish() { ncz_contw_finish "$1"; }

# ---------------------------------------------------------------- reading (switch-check / switch-scan)
# Bash twins of smtool's nca-header and nca-read.

# ncz_nca_header <container> <base> - loads header sectors 1-5 into NCZ_HDR
# (sector 0, the signatures, stays zero) and runs ncz_nca_basic_info. A
# header that doesn't decrypt to NCA3 is still loaded, for the caller to
# report.
ncz_nca_header() {
    ncz_header_reset
    ncz_header_load "$1" "$2" 1 2 3 4 5 || return 1
    ncz_nca_basic_info
}

# ncz_nca_read <container> <base> <section> <rel_off> <len> <titlekey_or_empty>
# Needs ncz_nca_header for this NCA first. Writes <len> bytes of fs section
# <section>, from <rel_off> into it, in the clear to stdout. Returns 3 when
# the section can't be read on its own (BKTR patch data, AES-XTS).
ncz_nca_read() {
    local src="$1" base="$2" sec="$3" rel="$4" len="$5" tk="$6"
    local fs=$(( 0x400 + sec * 0x200 )) start end ctype key ctr
    start=$(( $(_ncz_le_int "$NCZ_HDR" $(( 0x240 + sec * 0x10 )) 4) * 0x200 ))
    end=$(( $(_ncz_le_int "$NCZ_HDR" $(( 0x240 + sec * 0x10 + 4 )) 4) * 0x200 ))
    if [ "$(_ncz_hdr_byte $(( fs + 3 )))" -eq 0 ] || [ "$end" -le "$start" ]; then echo "NCA has no section $sec" >&2; return 1; fi
    if [ "$rel" -gt $(( end - start )) ] || [ "$len" -gt $(( end - start - rel )) ]; then echo "read past the end of section $sec" >&2; return 1; fi
    ctype="$(_ncz_hdr_byte $(( fs + 4 )))"
    if [ "$NCZ_HDR_PLAIN" -eq 0 ]; then
        if [ "$ctype" -eq 4 ] && [ "$(_ncz_le_int "$NCZ_HDR" $(( fs + 0x128 )) 8)" -gt 0 ]; then
            echo "section $sec is BKTR patch data (needs the base game)" >&2; return 3
        fi
        case "$ctype" in 1|3|4) ;; *) echo "section crypto type $ctype isn't supported" >&2; return 3 ;; esac
    fi
    if [ "$NCZ_HDR_PLAIN" -eq 1 ] || [ "$ctype" -eq 1 ]; then
        _ncz_raw "$src" $(( base + start + rel )) "$len"
        return
    fi
    key="$(ncz_nca_key "$tk")" || return 1
    ctr="$(hex_field_le "$(_ncz_hdr_raw $(( fs + 0x140 )) 8)" 0 8)0000000000000000"
    ncz_decrypt_range "$src" "$base" $(( start + rel )) "$len" "$key" "$ctr"
}
