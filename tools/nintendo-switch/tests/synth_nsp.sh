# tests/synth_nsp.sh - builds the SYNTHETIC encrypted test files shared by
# tests/ncz_roundtrip.sh and tests/crypt_test.sh (no game data involved).
# Source it after setting SCRIPT_DIR, KEYS and W (a scratch directory) and
# sourcing lib/binfmt.sh, nca_header.sh, pfs0.sh and ncz.sh. It sets:
#   A  Program NCA, standard crypto (key area), first section at 0x4000;
#      $W/A0.plain and $W/A1.plain hold its two sections' plaintext
#   B  Program NCA, titlekey crypto (ticket in the NSP), first section at
#      0x0C00 (before 0x4000), second section BKTR with two subsection
#      counters plus the tail (subsection table) range; plaintext in
#      $W/B0.plain, $W/B1a.plain, $W/B1b.plain, $W/B1.table
#   C  Data NCA (delta fragment)
#   D  .cnmt.nca (random bytes, copied as is by every tool)
#   TIK, RIGHTS_ID_B, and the cert $W/$RIGHTS_ID_B.cert
#   NSP  "$W/in/Test Game [0100ABCD00000000][v0].nsp" with all six files
#   XCI  "$W/in/Test Game [0100ABCD00000000][v0].xci" (tests/xci_builder.sh):
#        update partition with one non-NCA file, empty normal partition,
#        the six files in the secure partition; XN is its base name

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
        # fs header hash, as in every real NCA (the console checks it)
        set_hex h $(( 0x280 + i * 0x20 )) "$(printf '%s' "${h:$(( fs * 2 )):1024}" | xxd -r -p | sha256sum | cut -c1-64)"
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

