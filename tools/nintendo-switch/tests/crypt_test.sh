#!/usr/bin/env bash
# tests/crypt_test.sh - end-to-end test of switch-decrypt.sh and
# switch-encrypt.sh, both the default bin/smtool path and --pure-bash, on
# the SYNTHETIC files of tests/synth_nsp.sh (no game data involved), plus
# an NCA E with one encrypted and one never-encrypted section (like a real
# Program NCA's logo section). Checks, for each path:
#   - decrypting stores the header and every section in the clear: the
#     header reads "NCA3", and A's and B's sections (standard crypto,
#     titlekey crypto, a section before 0x4000, BKTR subsections and their
#     table) equal the plaintext they were built from
#   - -V passes, and encrypting gives back the original NSP byte for byte
#   - decrypting a decrypted file changes nothing
#   - --compat marks sections unencrypted with correct fs header hashes,
#     records the original types, and encrypting (no flag) restores the
#     original exactly - including E's never-encrypted section
#   - for compat files without that record (another tool's), encrypting
#     fails with a hint unless --compat, which guesses right for A and B
#   - an XCI's secure partition is decrypted, the rest left as is, and
#     encrypting restores the original XCI
#   - an NCA whose ticket is missing is left encrypted, and encrypting a
#     decrypted titlekey NCA without its ticket fails
# and that both paths write identical files.
#
# Needs real keys (header_key, key_area_key_application_02, titlekek_02),
# by default ~/.switch/prod.keys; skips if they're missing.
#
# Run: bash tests/crypt_test.sh [keys_file]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEYS="${1:-$HOME/.switch/prod.keys}"
for k in header_key key_area_key_application_02 titlekek_02; do
    grep -q "^$k\s*=" "$KEYS" 2>/dev/null || { echo "SKIP: $k not found in $KEYS"; exit 0; }
done
for t in xxd openssl sha256sum; do
    command -v "$t" >/dev/null || { echo "SKIP: $t not installed"; exit 0; }
done

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/pfs0.sh"
source "$SCRIPT_DIR/lib/ncz.sh"

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { echo "PASS: ${MODE:+[$MODE] }$1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: ${MODE:+[$MODE] }$1"; FAIL=$((FAIL + 1)); }

source "$SCRIPT_DIR/tests/synth_nsp.sh"

echo "--- building NCA E (section 0 AES-CTR, section 1 never encrypted)"
E="$W/e.tmp"
make_header 0 $((0xC000)) "" "$(aes_ecb_hex -e "$KAEK" "$CONTENT_KEY_A")" \
    "$((0x4000)) $((0x8000)) 2 3 0700000000000000" \
    "$((0x8000)) $((0xC000)) 2 1 0800000000000000" > "$E"
head -c $(( 0x4000 - 0xC00 )) /dev/zero >> "$E"
plain $((0x4000)) E0 > "$W/E0.plain"
ctr_encrypt $((0x4000)) "$CONTENT_KEY_A" "$(iv_upper 0700000000000000)" < "$W/E0.plain" >> "$E"
plain $((0x4000)) E1 >> "$E"
E="$(name_by_hash "$E" nca)"
mkdir -p "$W/ein"
pfs0_pack "$W/ein/E.nsp" "$E"
mkdir -p "$W/notik"
pfs0_pack "$W/notik/NoTicket.nsp" "$A" "$B"

MODE=""
run() {   # run <decrypt|encrypt> <args...>
    local -a m=()
    local s="switch-$1.sh"; shift
    [ "$MODE" = "pure" ] && m=(--pure-bash)
    bash "$SCRIPT_DIR/$s" "${m[@]}" -k "$KEYS" "$@" >"$W/log" 2>&1
}

# entry <container> <name> - "abs_offset size" of an NSP entry.
entry() {
    local line n o s
    ncz_pfs0_open "$1"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r n o s <<< "$line"
        [ "$n" = "$2" ] && { echo "$(( NCZ_DATA_OFF + o )) $s"; return 0; }
    done
    return 1
}
at() { dd if="$1" bs=64K iflag=skip_bytes,count_bytes skip="$2" count="$3" status=none; }

NAME="Test Game [0100ABCD00000000][v0]"

suite() {
    MODE="$1"
    local R="$W/$MODE" a b off size
    mkdir -p "$R"
    echo "=== $MODE path"
    if run decrypt -V -o "$R/dec" "$NSP"; then
        ok "decrypt -V succeeded"
        DEC="$R/dec/$NAME.nsp"
        read -r a size <<< "$(entry "$DEC" "$(basename "$A")")"
        read -r b size <<< "$(entry "$DEC" "$(basename "$B")")"
        [ "$(at "$DEC" $(( a + 0x200 )) 4)" = "NCA3" ] && [ "$(at "$DEC" $(( b + 0x200 )) 4)" = "NCA3" ] \
            && ok "headers stored in the clear" || bad "headers not decrypted"
        cat "$W/A0.plain" "$W/A1.plain" | cmp -s - <(at "$DEC" $(( a + 0x4000 )) $(( 0x60000 ))) \
            && ok "standard-crypto sections decrypted" || bad "A's sections aren't the plaintext"
        cat "$W/B0.plain" "$W/B1a.plain" "$W/B1b.plain" "$W/B1.table" | cmp -s - <(at "$DEC" $(( b + 0xC00 )) $(( 0x30000 ))) \
            && ok "titlekey, early-section and BKTR (subsections + table) decrypted" || bad "B's sections aren't the plaintext"
        grep -q "re-encrypts to the original" "$W/log" && ok "-V re-encrypted and checked" || bad "-V didn't verify"
        if run encrypt -o "$R/enc" "$R/dec" && cmp -s "$NSP" "$R/enc/$NAME.nsp"; then
            ok "encrypt gives back the original NSP byte for byte"
        else
            bad "encrypted NSP differs (log below)"; cat "$W/log"
        fi
        run decrypt -o "$R/dec2" "$R/dec"
        grep -q "already decrypted" "$W/log" && cmp -s "$DEC" "$R/dec2/$NAME.nsp" \
            && ok "decrypting a decrypted file changes nothing" || bad "second decrypt changed the file"
    else
        bad "decrypt failed (log below)"; cat "$W/log"
    fi

    if run decrypt --compat -V -o "$R/cdec" "$NSP" "$W/ein/E.nsp"; then
        CDEC="$R/cdec/$NAME.nsp"
        read -r a size <<< "$(entry "$CDEC" "$(basename "$A")")"
        local fsh hash_ok=1 i
        for i in 0 1; do
            fsh="$(at "$CDEC" $(( a + 0x400 + i * 0x200 )) $((0x200)) | sha256sum | cut -c1-64)"
            [ "$fsh" = "$(at "$CDEC" $(( a + 0x280 + i * 0x20 )) 32 | xxd -p | tr -d '\n')" ] || hash_ok=0
        done
        [ "$(at "$CDEC" $(( a + 0x404 )) 1 | xxd -p)" = "01" ] && [ "$(at "$CDEC" $(( a + 0x400 + 0x1F8 )) 5 | xxd -p)" = "4355524303" ] \
            && [ "$hash_ok" -eq 1 ] && ok "--compat: sections marked unencrypted, original type recorded, fs hashes updated" \
            || bad "--compat header fields wrong"
        if run encrypt -o "$R/cenc" "$R/cdec" && cmp -s "$NSP" "$R/cenc/$NAME.nsp" && cmp -s "$W/ein/E.nsp" "$R/cenc/E.nsp"; then
            ok "--compat files encrypt back exactly, no flag needed (incl. a never-encrypted section)"
        else
            bad "--compat round trip differs (log below)"; cat "$W/log"
        fi
        # Another tool's compat file: same, without the record.
        mkdir -p "$R/foreign"
        cp "$CDEC" "$R/foreign/$NAME.nsp"
        local f="$R/foreign/$NAME.nsp" nca sec fs
        for nca in "$A" "$B"; do
            read -r off size <<< "$(entry "$f" "$(basename "$nca")")"
            for sec in 0 1; do
                fs=$(( off + 0x400 + sec * 0x200 ))
                head -c 8 /dev/zero | dd of="$f" bs=1 seek=$(( fs + 0x1F8 )) conv=notrunc status=none
                at "$f" "$fs" $((0x200)) | sha256sum | cut -c1-64 | xxd -r -p \
                    | dd of="$f" bs=1 seek=$(( off + 0x280 + sec * 0x20 )) conv=notrunc status=none
            done
        done
        if run encrypt -o "$R/fenc" "$R/foreign"; then
            bad "untagged compat file encrypted without --compat"
        else
            grep -q "try --compat" "$W/log" && ok "untagged compat file without --compat: hash check fails, with a hint" || bad "no --compat hint"
        fi
        if run encrypt --compat -o "$R/fenc2" "$R/foreign" && cmp -s "$NSP" "$R/fenc2/$NAME.nsp"; then
            ok "--compat guesses A's and B's crypto (CTR, BKTR) right"
        else
            bad "--compat guess failed (log below)"; cat "$W/log"
        fi
    else
        bad "decrypt --compat failed (log below)"; cat "$W/log"
    fi

    if run decrypt -o "$R/xdec" "$XCI" && run encrypt -o "$R/xenc" "$R/xdec"; then
        cmp -s <(xci_secure_nca "$R/xdec/$XN.xci" "$(basename "$A")" | head -c $((0x204)) | tail -c 4) <(printf NCA3) \
            && ok "XCI secure partition decrypted" || bad "XCI NCAs not decrypted"
        cmp -s "$XCI" "$R/xenc/$XN.xci" && ok "XCI encrypts back byte for byte" || bad "XCI round trip differs"
    else
        bad "XCI decrypt/encrypt failed (log below)"; cat "$W/log"
    fi

    run decrypt -o "$R/ntdec" "$W/notik"
    read -r b size <<< "$(entry "$R/ntdec/NoTicket.nsp" "$(basename "$B")")"
    grep -q "no ticket for rights ID" "$W/log" && [ "$(at "$R/ntdec/NoTicket.nsp" $(( b + 0x200 )) 4)" != "NCA3" ] \
        && ok "NCA without its ticket left encrypted" || bad "missing ticket not handled"
    mkdir -p "$R/nt2"
    read -r b size <<< "$(entry "$R/dec/$NAME.nsp" "$(basename "$B")")"
    at "$R/dec/$NAME.nsp" "$b" "$size" > "$R/nt2/$(basename "$B")"
    pfs0_pack "$R/nt2/OnlyB.nsp" "$R/nt2/$(basename "$B")"
    if run encrypt -o "$R/nt2out" "$R/nt2/OnlyB.nsp"; then
        bad "encrypting a titlekey NCA without its ticket should fail"
    else
        grep -q "can't encrypt" "$W/log" && ok "decrypted titlekey NCA without its ticket: encrypt fails" || bad "unexpected error"
    fi
}

# xci_secure_nca <xci> <name> - one file of the secure partition to stdout.
xci_secure_nca() {
    local line n o s pdata
    ncz_xci_root "$1"; ncz_cont_open "$1" "$NCZ_XCI_ROOT"; pdata="$NCZ_DATA_OFF"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r n o s <<< "$line"
        [ "$n" = secure ] && ncz_cont_open "$1" $(( pdata + o ))
    done
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r n o s <<< "$line"
        [ "$n" = "$2" ] && { at "$1" $(( NCZ_DATA_OFF + o )) "$s"; return 0; }
    done
    return 1
}

if [ -x "$SCRIPT_DIR/bin/smtool" ] && { "$SCRIPT_DIR/bin/smtool" 2>&1 || true; } | grep -q nca-decrypt; then
    suite smtool
else
    echo "SKIP: smtool path (bin/smtool missing or too old - run make -C src/smtool)"
fi
suite pure

if [ -d "$W/smtool/dec" ]; then
    MODE=""
    echo "=== smtool vs pure bash"
    cmp -s "$W/smtool/dec/$NAME.nsp" "$W/pure/dec/$NAME.nsp" && ok "identical decrypted NSP from both paths" || bad "decrypted NSPs differ"
    cmp -s "$W/smtool/cdec/$NAME.nsp" "$W/pure/cdec/$NAME.nsp" && cmp -s "$W/smtool/cdec/E.nsp" "$W/pure/cdec/E.nsp" \
        && ok "identical --compat output from both paths" || bad "--compat outputs differ"
    cmp -s "$W/smtool/xdec/$XN.xci" "$W/pure/xdec/$XN.xci" && ok "identical decrypted XCI from both paths" || bad "decrypted XCIs differ"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
