#!/usr/bin/env bash
# tests/ncz_roundtrip.sh - end-to-end test of switch-compress.sh, both the
# default bin/smtool path and --pure-bash, on a SYNTHETIC NSP built at
# runtime (no game data involved).
#
# Builds encrypted NCAs that exercise every path in lib/ncz.sh:
#   A  Program NCA, standard crypto (key area), first section at 0x4000
#   B  Program NCA, titlekey crypto (ticket in the NSP), first section at
#      0x0C00 (before 0x4000), second section BKTR with two subsection
#      counters plus the tail (subsection table) range
#   C  Data NCA (delta fragment): dropped unless -K
#   D  .cnmt.nca: copied as-is
# then, for each path, compresses (with and without -K, with -V, solid
# and block), decompresses again, and checks:
#   - with -K the round trip is byte-identical to the original NSP
#   - without -K the delta fragment is gone and everything else survives
#   - the NCZ zstd stream really holds the DECRYPTED plaintext
#   - a block-compressed NCZ (NCZBLOCK, like nsz -B makes) decompresses
#     correctly, including a block stored uncompressed
#   - -B block compression round-trips byte-identically
# then does the same for a synthetic XCI (tests/xci_builder.sh) holding
# those files in its secure partition: -K round trip byte-identical, nsz's
# XCZ layout, other partitions dropped without -K, the card header's root
# hash matched after rebuilding; and finally that both paths write
# byte-identical NSZs/XCZs and can each decompress the other's output.
#
# Needs real keys (header_key, key_area_key_application_02, titlekek_02),
# by default ~/.switch/prod.keys; skips if they're missing.
#
# Run: bash tests/ncz_roundtrip.sh [keys_file]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEYS="${1:-$HOME/.switch/prod.keys}"
for k in header_key key_area_key_application_02 titlekek_02; do
    grep -q "^$k\s*=" "$KEYS" 2>/dev/null || { echo "SKIP: $k not found in $KEYS"; exit 0; }
done
for t in xxd openssl zstd sha256sum; do
    command -v "$t" >/dev/null || { echo "SKIP: $t not installed"; exit 0; }
done

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/pfs0.sh"
source "$SCRIPT_DIR/lib/ncz.sh"

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()   { echo "PASS: ${MODE:+[$MODE] }$1"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL: ${MODE:+[$MODE] }$1"; FAIL=$((FAIL + 1)); }
key()  { grep -m1 -oP "^$1\s*=\s*\K[0-9a-fA-F]+" "$KEYS" | tr 'A-F' 'a-f' | cut -c1-"${2:-32}"; }

# set_hex <varname> <byte_offset> <hex> - overwrite bytes in a hex string.
set_hex() {
    local -n _set_hex_ref="$1"
    _set_hex_ref="${_set_hex_ref:0:$(( $2 * 2 ))}$3${_set_hex_ref:$(( $2 * 2 + ${#3} ))}"
}
le() { _ncz_le_hex "$1" "$2"; }

# Compressible plaintext of exactly N bytes.
plain() { yes "Curator synthetic NCZ test data $2 - the quick brown fox jumps over the lazy dog" | head -c "$1"; }

# ctr_encrypt <abs_off> <key> <iv_upper16hex> < plain > cipher
ctr_encrypt() { openssl enc -aes-128-ctr -K "$2" -iv "$(printf '%s%016x' "$3" $(( $1 >> 4 )))"; }

CONTENT_KEY_A="00112233445566778899aabbccddeeff"
TITLEKEY_DEC_B="ffeeddccbbaa99887766554433221100"
RIGHTS_ID_B="0100abcd000000000000000000000002"

# make_header <content_type> <size> <rights_id|""> <key_area_slot2_hex|""> <sections...>
# where each section is "start end hash_type crypt_type ctr_raw8 [bktr_off bktr_size]".
make_header() {
    local ctype="$1" size="$2" rid="$3" slot2="$4"
    shift 4
    local h i=0 s fs
    h="$(printf '%06144d' 0)"
    set_hex h $((0x200)) "4e434133"                         # NCA3
    set_hex h $((0x205)) "$(printf '%02x' "$ctype")"
    set_hex h $((0x206)) "00"; set_hex h $((0x220)) "03"    # master key rev 2
    set_hex h $((0x207)) "00"                               # application KAEK
    set_hex h $((0x208)) "$(le "$size" 8)"
    [ -n "$rid" ] && set_hex h $((0x230)) "$rid"
    [ -n "$slot2" ] && set_hex h $((0x320)) "$slot2"
    for s in "$@"; do
        read -r st en ht ct ctr boff bsize <<< "$s"
        set_hex h $(( 0x240 + i * 0x10 )) "$(le $(( st / 0x200 )) 4)$(le $(( en / 0x200 )) 4)"
        fs=$(( 0x400 + i * 0x200 ))
        set_hex h "$fs" "0200"
        set_hex h $(( fs + 3 )) "$(printf '%02x%02x' "$ht" "$ct")"
        set_hex h $(( fs + 0x140 )) "$ctr"
        if [ -n "${boff:-}" ]; then
            set_hex h $(( fs + 0x120 )) "$(le "$boff" 8)$(le "$bsize" 8)424b5452"
        fi
        i=$((i + 1))
    done
    nca_encrypt_header "$h" "$KEYS" | xxd -r -p
}

# Upper 8 bytes of the AES-CTR IV for a section: reverse(ctr_raw).
iv_upper() { hex_field_le "$1" 0 8; }

name_by_hash() { local h; h="$(sha256sum "$1" | cut -c1-32)"; mv "$1" "$W/$h.$2"; echo "$W/$h.$2"; }

echo "--- building synthetic NSP"
# ---- A: standard crypto, sections [0x4000,0x24000) PFS0 and [0x24000,0x64000) RomFS
A="$W/a.tmp"
KAEK="$(key key_area_key_application_02)"
make_header 0 $((0x64000)) "" "$(aes_ecb_hex -e "$KAEK" "$CONTENT_KEY_A")" \
    "$((0x4000)) $((0x24000)) 2 3 0100000000000000" \
    "$((0x24000)) $((0x64000)) 3 3 0200000000000000" > "$A"
head -c $(( 0x4000 - 0xC00 )) /dev/zero >> "$A"
plain $((0x20000)) A0 > "$W/A0.plain"; plain $((0x40000)) A1 > "$W/A1.plain"
ctr_encrypt $((0x4000))  "$CONTENT_KEY_A" "$(iv_upper 0100000000000000)" < "$W/A0.plain" >> "$A"
ctr_encrypt $((0x24000)) "$CONTENT_KEY_A" "$(iv_upper 0200000000000000)" < "$W/A1.plain" >> "$A"
A="$(name_by_hash "$A" nca)"

# ---- B: titlekey crypto, sections [0xC00,0x10C00) and BKTR [0x10C00,0x30C00)
B="$W/b.tmp"
B_CTR0="0300000000000000"; B_CTR1="0400000004000000"
make_header 0 $((0x30C00)) "$RIGHTS_ID_B" "" \
    "$((0xC00)) $((0x10C00)) 2 3 $B_CTR0" \
    "$((0x10C00)) $((0x30C00)) 3 4 $B_CTR1 $((0x18000)) $((0x8000))" > "$B"
plain $((0x10000)) B0 > "$W/B0.plain"
ctr_encrypt $((0xC00)) "$TITLEKEY_DEC_B" "$(iv_upper $B_CTR0)" < "$W/B0.plain" >> "$B"
# BKTR section: subsection data [0,0x8000) ctr_val 5, [0x8000,0x18000) ctr_val 9,
# then the subsection table at 0x18000 (0x8000 bytes) under the plain counter.
BKTR_BASE="$((0x10C00))"
BASE_UP="$(iv_upper $B_CTR1)"
plain $((0x8000))  B1a > "$W/B1a.plain"; plain $((0x10000)) B1b > "$W/B1b.plain"
ctr_encrypt "$BKTR_BASE"             "$TITLEKEY_DEC_B" "${BASE_UP:0:8}00000005" < "$W/B1a.plain" >> "$B"
ctr_encrypt $(( BKTR_BASE + 0x8000 )) "$TITLEKEY_DEC_B" "${BASE_UP:0:8}00000009" < "$W/B1b.plain" >> "$B"
{
    printf '00000000%s%s' "$(le 1 4)" "$(le $((0x18000)) 8)"           # block header
    printf "%0$(( 0x3FF0 * 2 ))d" 0                                     # bucket offsets
    printf '00000000%s%s' "$(le 2 4)" "$(le $((0x18000)) 8)"           # bucket 0 header
    printf '%s00000000%s' "$(le 0 8)" "$(printf '%08x' 5 | sed 's/\(..\)\(..\)\(..\)\(..\)/\4\3\2\1/')"
    printf '%s00000000%s' "$(le $((0x8000)) 8)" "$(printf '%08x' 9 | sed 's/\(..\)\(..\)\(..\)\(..\)/\4\3\2\1/')"
    printf "%0$(( (0x4000 - 0x10 - 2 * 0x10) * 2 ))d" 0
} | xxd -r -p > "$W/B1.table"
ctr_encrypt $(( BKTR_BASE + 0x18000 )) "$TITLEKEY_DEC_B" "$BASE_UP" < "$W/B1.table" >> "$B"
B="$(name_by_hash "$B" nca)"

# Ticket for B: RSA-2048/SHA-256 signature, titlekey wrapped with titlekek_02.
TIK="$W/${RIGHTS_ID_B}.tik"
{
    printf '04000100'; printf "%0$(( 0x13C * 2 ))d" 0                  # sig type + sig + pad -> body at 0x140
    printf "%0$(( 0x40 * 2 ))d" 0                                       # issuer
    printf '%s' "$(aes_ecb_hex -e "$(key titlekek_02)" "$TITLEKEY_DEC_B")"
    printf "%0$(( (0x2A0 - 0x190) * 2 ))d" 0
    printf '%s' "$RIGHTS_ID_B"
    printf "%0$(( (0x2C0 - 0x2B0) * 2 ))d" 0
} | xxd -r -p > "$TIK"
head -c $((0x700)) /dev/urandom > "$W/${RIGHTS_ID_B}.cert"

# ---- C: delta fragment (content type 4), D: cnmt (raw bytes)
C="$W/c.tmp"
make_header 4 $((0x5000)) "" "$(aes_ecb_hex -e "$KAEK" "$CONTENT_KEY_A")" \
    "$((0x4000)) $((0x5000)) 2 3 0500000000000000" > "$C"
head -c $(( 0x5000 - 0xC00 )) /dev/urandom >> "$C"
C="$(name_by_hash "$C" nca)"
D="$W/d.tmp"; head -c $((0x600)) /dev/urandom > "$D"; D="$(name_by_hash "$D" cnmt.nca)"

mkdir "$W/in"
pfs0_pack "$W/in/Test Game [0100ABCD00000000][v0].nsp" "$A" "$B" "$C" "$D" "$TIK" "$W/${RIGHTS_ID_B}.cert"
NSP="$W/in/Test Game [0100ABCD00000000][v0].nsp"
echo "    $(stat -c%s "$NSP") bytes, 6 files"

echo "--- building synthetic XCI (update: 1 non-NCA file, normal: empty, secure: the NSP's 6 files)"
source "$SCRIPT_DIR/tests/xci_builder.sh"
mkdir -p "$W/xp/update" "$W/xp/normal" "$W/xp/secure"
head -c 3000 /dev/urandom > "$W/xp/update/0123456789abcdef0123456789abcdef.nca"
cp "$A" "$B" "$C" "$D" "$TIK" "$W/${RIGHTS_ID_B}.cert" "$W/xp/secure/"
XN="Test Game [0100ABCD00000000][v0]"
XCI="$W/in/$XN.xci"
xb_xci "$XCI" "$W" "$W/xp/update" "$W/xp/normal" "$W/xp/secure"
echo "    $(stat -c%s "$XCI") bytes"

# xci_file <xci> <partition> <name> - one file of an XCI/XCZ to stdout.
xci_file() {
    local f="$1" p="$2" nm="$3" line n o s pdata
    ncz_xci_root "$f" && ncz_cont_open "$f" "$NCZ_XCI_ROOT" || return 1
    pdata="$NCZ_DATA_OFF"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r n o s <<< "$line"
        if [ "$n" = "$p" ]; then
            ncz_cont_open "$f" $(( pdata + o )) || return 1
            for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
                read -r n o s <<< "$line"
                [ "$n" = "$nm" ] && { _ncz_raw "$f" $(( NCZ_DATA_OFF + o )) "$s"; return 0; }
            done
        fi
    done
    return 1
}

MODE=""
# run <switch-compress.sh args...> - runs the current MODE's path with a
# fixed thread count, so outputs of the two paths can be compared byte for byte.
# A leading -D runs switch-decompress.sh instead (the reverse tool).
run() {
    local -a m=()
    local script=switch-compress.sh
    [ "$MODE" = "pure" ] && m=(--pure-bash)
    if [ "${1:-}" = "-D" ]; then script=switch-decompress.sh; shift; fi
    bash "$SCRIPT_DIR/$script" "${m[@]}" -t 2 -k "$KEYS" "$@" >"$W/log" 2>&1
}

# suite <smtool|pure> - every check, for one implementation.
suite() {
    MODE="$1"
    local R="$W/$MODE"
    mkdir -p "$R"
    echo "=== $MODE path"
    echo "--- compress with -K -V, then decompress"
    if run -K -V -o "$R/z" "$NSP"; then ok "compress -K -V succeeded"; else bad "compress -K -V (log below)"; cat "$W/log"; fi
    NSZ="$R/z/Test Game [0100ABCD00000000][v0].nsz"
    if [ -f "$NSZ" ]; then
        grep -q "verified" "$W/log" && ok "built-in -V verification ran" || bad "no verification output"
        [ "$(stat -c%s "$NSZ")" -lt $(( $(stat -c%s "$NSP") / 4 )) ] && ok "NSZ is much smaller ($(stat -c%s "$NSZ") bytes)" || bad "NSZ not smaller"
        if run -D -o "$R/u" "$NSZ" && cmp -s "$NSP" "$R/u/Test Game [0100ABCD00000000][v0].nsp"; then
            ok "round trip with -K is byte-identical"
        else
            bad "round trip with -K differs"; cat "$W/log"
        fi

        if bash "$SCRIPT_DIR/switch-compress.sh" ${MODE:+$([ "$MODE" = pure ] && echo --pure-bash)} -D -t 2 -k "$KEYS" -o "$R/uD" "$NSZ" >"$W/log" 2>&1 \
            && cmp -s "$NSP" "$R/uD/Test Game [0100ABCD00000000][v0].nsp"; then
            ok "switch-compress.sh -D still decompresses (same as switch-decompress.sh)"
        else
            bad "switch-compress.sh -D (log below)"; cat "$W/log"
        fi

        # String table with zero slack (names fill it exactly: 37 + 27 = 64),
        # the shape of a real DLC NSP that once failed the PFS0 writer.
        mkdir -p "$R/exact"
        head -c 100 /dev/urandom > "$W/exactfit_strtab_filler.bin"
        rm -f "$R/exact/Exact.nsp"; pfs0_pack "$R/exact/Exact.nsp" "$A" "$W/exactfit_strtab_filler.bin"
        if run -V -o "$R/exactz" "$R/exact/Exact.nsp" && run -D -o "$R/exactu" "$R/exactz/Exact.nsz" \
            && cmp -s "$R/exact/Exact.nsp" "$R/exactu/Exact.nsp"; then
            ok "string table with no slack round-trips"
        else
            bad "string table with no slack (log below)"; cat "$W/log"
        fi

        # The zstd stream of A's NCZ must be exactly A's decrypted sections.
        ncz_pfs0_open "$NSZ"
        for line in "${NCZ_ENTRIES[@]}"; do
            read -r name off size <<< "$line"
            case "$name" in
                "$(basename "${A%a}z")")
                    cnt="$(_ncz_le_int "$(_ncz_read_hex "$NSZ" $(( NCZ_DATA_OFF + off + 0x4000 + 8 )) 8)" 0 8)"
                    dd if="$NSZ" bs=64K iflag=skip_bytes,count_bytes skip=$(( NCZ_DATA_OFF + off + 0x4010 + cnt * 0x40 )) \
                       count=$(( size - 0x4010 - cnt * 0x40 )) status=none | zstd -dc > "$R/A.stream"
                    cat "$W/A0.plain" "$W/A1.plain" | cmp -s - "$R/A.stream" && ok "NCZ stream = decrypted plaintext (standard crypto)" || bad "NCZ stream for A is not the plaintext"
                    A_NCZ_OFF=$(( NCZ_DATA_OFF + off )); A_NCZ_SIZE="$size"; A_SECT_COUNT="$cnt"
                    ;;
                "$(basename "${B%a}z")")
                    cnt="$(_ncz_le_int "$(_ncz_read_hex "$NSZ" $(( NCZ_DATA_OFF + off + 0x4000 + 8 )) 8)" 0 8)"
                    [ "$cnt" -eq 4 ] && ok "BKTR split into 2 subsections + tail (4 NCZ sections)" || bad "B has $cnt sections, expected 4"
                    dd if="$NSZ" bs=64K iflag=skip_bytes,count_bytes skip=$(( NCZ_DATA_OFF + off + 0x4010 + cnt * 0x40 )) \
                       count=$(( size - 0x4010 - cnt * 0x40 )) status=none | zstd -dc > "$R/B.stream"
                    # stream starts at 0x4000, i.e. 0x3400 bytes into section 0
                    { tail -c +$(( 0x3400 + 1 )) "$W/B0.plain"; cat "$W/B1a.plain" "$W/B1b.plain" "$W/B1.table"; } \
                        | cmp -s - "$R/B.stream" && ok "NCZ stream = decrypted plaintext (titlekey + BKTR + section before 0x4000)" || bad "NCZ stream for B is not the plaintext"
                    ;;
            esac
        done
    fi

    echo "--- compress without -K (delta fragment dropped)"
    if run -o "$R/z2" "$NSP"; then
        ncz_pfs0_open "$R/z2/Test Game [0100ABCD00000000][v0].nsz"
        names="$(printf '%s\n' "${NCZ_ENTRIES[@]}" | cut -d' ' -f1 | tr '\n' ' ')"
        [[ "$names" != *"$(basename "$C")"* ]] && ok "delta fragment dropped" || bad "delta fragment still present"
        [ "${#NCZ_ENTRIES[@]}" -eq 5 ] && ok "other 5 files kept" || bad "expected 5 files, got ${#NCZ_ENTRIES[@]}"
        if run -D -o "$R/u2" "$R/z2/Test Game [0100ABCD00000000][v0].nsz"; then ok "decompress after drop succeeded (hashes OK)"; else bad "decompress after drop"; cat "$W/log"; fi
    else
        bad "compress without -K"; cat "$W/log"
    fi

    echo "--- block-compressed NCZ (NCZBLOCK)"
    if [ -n "${A_NCZ_OFF:-}" ]; then
        # Rebuild A's NCZ in block mode: 2^14-byte blocks, one forced raw.
        BLK="$R/blocks"; mkdir "$BLK"
        split -b 16384 -d -a 4 "$R/A.stream" "$BLK/b"
        head -c 16384 /dev/urandom > "$BLK/b0003"       # incompressible -> stored raw
        head -c 16384 "$BLK/b0003" > "$R/raw3"
        : > "$R/blockdata"; sizes=""; n=0
        for f in "$BLK"/b*; do
            zstd -q -19 -c "$f" > "$f.zst"
            if [ "$(stat -c%s "$f.zst")" -lt "$(stat -c%s "$f")" ]; then cat "$f.zst" >> "$R/blockdata"; s="$(stat -c%s "$f.zst")"
            else cat "$f" >> "$R/blockdata"; s="$(stat -c%s "$f")"; fi
            sizes+="$(le "$s" 4)"; n=$((n + 1))
        done
        dsize="$(stat -c%s "$R/A.stream")"
        BNCZ="$R/$(basename "${A%a}z")"
        {
            dd if="$NSZ" bs=64K iflag=skip_bytes,count_bytes skip="$A_NCZ_OFF" count=$(( 0x4010 + A_SECT_COUNT * 0x40 )) status=none
            printf '4e435a424c4f434b0201000e%s%s%s' "$(le "$n" 4)" "$(le "$dsize" 8)" "$sizes" | xxd -r -p
            cat "$R/blockdata"
        } > "$BNCZ"
        # Expected NCA: original A with block 3 of the plaintext replaced, re-encrypted.
        mkdir "$R/bin"; pfs0_pack "$R/bin/Block.nsz" "$BNCZ"
        if run -D -o "$R/bout" "$R/bin/Block.nsz" 2>/dev/null; then
            bad "block NCZ with altered block should fail the hash check"
        else
            grep -q "HASH MISMATCH" "$W/log" && ok "block NCZ decoded; altered raw block caught by hash check" || { bad "block NCZ decode error"; cat "$W/log"; }
        fi
        # Now with the real block 3 (stored raw) - must reproduce A exactly.
        rm -f "$R/blockdata"; sizes=""
        split -b 16384 -d -a 4 "$R/A.stream" "$BLK/c"
        for f in "$BLK"/c*; do
            if [ "${f##*/}" = "c0003" ]; then cat "$f" >> "$R/blockdata"; s=16384
            else zstd -q -19 -c "$f" > "$f.zst"; cat "$f.zst" >> "$R/blockdata"; s="$(stat -c%s "$f.zst")"; fi
            sizes+="$(le "$s" 4)"
        done
        {
            dd if="$NSZ" bs=64K iflag=skip_bytes,count_bytes skip="$A_NCZ_OFF" count=$(( 0x4010 + A_SECT_COUNT * 0x40 )) status=none
            printf '4e435a424c4f434b0201000e%s%s%s' "$(le "$n" 4)" "$(le "$dsize" 8)" "$sizes" | xxd -r -p
            cat "$R/blockdata"
        } > "$BNCZ"
        rm -f "$R/bin/Block.nsz"; pfs0_pack "$R/bin/Block.nsz" "$BNCZ"
        if run -D -o "$R/bout" -w "$R/bin/Block.nsz"; then
            ncz_pfs0_open "$R/bout/Block.nsp"
            read -r _ off size <<< "${NCZ_ENTRIES[0]}"
            dd if="$R/bout/Block.nsp" bs=64K iflag=skip_bytes,count_bytes skip=$(( NCZ_DATA_OFF + off )) count="$size" status=none \
                | cmp -s - "$A" && ok "block NCZ (incl. a raw-stored block) decompresses to the original NCA" || bad "block NCZ output differs from A"
        else
            bad "block NCZ decompress failed"; cat "$W/log"
        fi
    fi
    echo "--- block compression (-B -s 14), round trip"
    if run -K -B -s 14 -o "$R/zb" "$NSP"; then
        ncz_pfs0_open "$R/zb/Test Game [0100ABCD00000000][v0].nsz"
        blk=0
        for line in "${NCZ_ENTRIES[@]}"; do
            read -r name off size <<< "$line"
            [[ "$name" == *.ncz ]] || continue
            cnt="$(_ncz_le_int "$(_ncz_read_hex "$R/zb/Test Game [0100ABCD00000000][v0].nsz" $(( NCZ_DATA_OFF + off + 0x4008 )) 8)" 0 8)"
            [ "$(_ncz_read_hex "$R/zb/Test Game [0100ABCD00000000][v0].nsz" $(( NCZ_DATA_OFF + off + 0x4010 + cnt * 0x40 )) 8)" = "4e435a424c4f434b" ] && blk=$((blk + 1))
        done
        [ "$blk" -eq 2 ] && ok "both NCZs written in block mode" || bad "expected 2 block NCZs, found $blk"
        if run -D -o "$R/ub" "$R/zb/Test Game [0100ABCD00000000][v0].nsz" && cmp -s "$NSP" "$R/ub/Test Game [0100ABCD00000000][v0].nsp"; then
            ok "block-mode round trip is byte-identical"
        else
            bad "block-mode round trip differs"; cat "$W/log"
        fi
    else
        bad "block compression failed"; cat "$W/log"
    fi

    echo "--- XCI -> XCZ -> XCI"
    if run -K -V -o "$R/xk" "$XCI"; then ok "XCI compress -K -V succeeded"; else bad "XCI compress -K -V (log below)"; cat "$W/log"; fi
    if run -D -o "$R/xku" "$R/xk/$XN.xcz" && cmp -s "$XCI" "$R/xku/$XN.xci"; then
        ok "XCI round trip with -K is byte-identical (card header, cert, all partitions, hashes)"
    else
        bad "XCI round trip with -K differs (log below)"; cat "$W/log"
    fi
    grep -q "matches the card header" "$W/log" && ok "rebuilt layout matches the card header's root hash" || bad "no root-hash match reported"
    if run -V -o "$R/x" "$XCI"; then
        XCZ="$R/x/$XN.xcz"
        grep -q "update partition (1 file(s)" "$W/log" && ok "update partition dropped without -K" || bad "no dropped-partition message"
        cmp -s <(head -c $((0xF000)) "$XCI") <(head -c $((0xF000)) "$XCZ") && ok "card header and cert area kept" || bad "card header/cert area changed"
        ncz_xci_root "$XCZ"; ncz_cont_open "$XCZ" "$NCZ_XCI_ROOT"
        read -r n o s <<< "${NCZ_ENTRIES[0]}"
        [ "$n" = update ] && [ $(( NCZ_DATA_OFF + o )) -eq $(( 0xF000 + 0x8000 )) ] && [ "$s" -eq $((0x200)) ] \
            && ok "nsz XCZ layout (root header area 0x8000, empty partition 0x200)" || bad "unexpected XCZ layout: $n at $(( NCZ_DATA_OFF + o )) size $s"
        xci_file "$XCZ" secure "$(basename "${A%a}z")" > /dev/null && xci_file "$XCZ" secure "$(basename "${B%a}z")" > /dev/null \
            && ok "secure partition holds A and B as NCZ" || bad "NCZs missing from the secure partition"
        xci_file "$XCZ" secure "$(basename "$C")" > /dev/null && bad "delta fragment kept without -K" || ok "delta fragment dropped"
        if run -D -o "$R/xu" "$XCZ"; then
            grep -q "differs from the original card" "$W/log" && ok "layout difference reported after dropping partitions" || bad "no layout note"
            good=1
            for f in "$A" "$B" "$D" "$TIK" "$W/${RIGHTS_ID_B}.cert"; do
                xci_file "$R/xu/$XN.xci" secure "$(basename "$f")" | cmp -s - "$f" || good=0
            done
            [ "$good" -eq 1 ] && ok "every kept file comes back byte-identical" || bad "files differ after XCZ decompress"
        else
            bad "XCZ decompress failed (log below)"; cat "$W/log"
        fi
    else
        bad "XCI compress failed (log below)"; cat "$W/log"
    fi
}

if [ -x "$SCRIPT_DIR/bin/smtool" ] && { "$SCRIPT_DIR/bin/smtool" 2>&1 || true; } | grep -q ncz-compress; then
    suite smtool
else
    echo "SKIP: smtool path (bin/smtool missing or built without NCZ support - run make -C src/smtool)"
fi
suite pure

if [ -d "$W/smtool" ]; then
    echo "=== smtool vs pure bash"
    NAME="Test Game [0100ABCD00000000][v0]"
    for MODE in smtool pure; do run -K -L -o "$W/$MODE/zl" "$NSP" || { MODE=""; bad "-L compression failed"; cat "$W/log"; }; done
    MODE=""
    cmp -s "$W/smtool/zl/$NAME.nsz" "$W/pure/zl/$NAME.nsz" && ok "identical NSZ from both paths (-L long mode)" || bad "NSZs differ between paths (-L)"
    for d in z z2 zb; do
        cmp -s "$W/smtool/$d/$NAME.nsz" "$W/pure/$d/$NAME.nsz" \
            && ok "identical NSZ from both paths ($d)" || bad "NSZs differ between paths ($d)"
    done
    MODE=pure;   run -D -o "$W/x1" "$W/smtool/zl/$NAME.nsz"; rc1=$?
    MODE=smtool; run -D -o "$W/x2" "$W/pure/zb/$NAME.nsz"; rc2=$?
    MODE=""
    [ "$rc1" -eq 0 ] && cmp -s "$NSP" "$W/x1/$NAME.nsp" && ok "pure bash decompresses smtool's NSZ" || bad "pure bash on smtool's NSZ"
    [ "$rc2" -eq 0 ] && cmp -s "$NSP" "$W/x2/$NAME.nsp" && ok "smtool decompresses pure bash's block NSZ" || bad "smtool on pure bash's block NSZ"
    for d in x xk; do
        cmp -s "$W/smtool/$d/$XN.xcz" "$W/pure/$d/$XN.xcz" \
            && ok "identical XCZ from both paths ($d)" || bad "XCZs differ between paths ($d)"
    done
    MODE=pure; run -D -o "$W/x3" "$W/smtool/xk/$XN.xcz"; rc3=$?
    MODE=""
    [ "$rc3" -eq 0 ] && cmp -s "$XCI" "$W/x3/$XN.xci" && ok "pure bash decompresses smtool's XCZ" || bad "pure bash on smtool's XCZ"
fi


echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
