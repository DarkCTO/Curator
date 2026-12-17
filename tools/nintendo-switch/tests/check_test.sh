#!/usr/bin/env bash
# tests/check_test.sh - tests switch-check.sh, switch-scan.sh,
# switch-group.sh and switch-ungroup.sh, both the default bin/smtool path
# and --pure-bash, on SYNTHETIC files built at runtime (no game data):
#   - the two ops (nca-header, nca-read) against known plaintext: standard
#     crypto, title-key crypto, unaligned ranges, BKTR refused, and a
#     decrypted NCA read as is
#   - a synthetic game: base (Program + Control with a NACP), update, DLC,
#     a merged NSP holding all three, a second game with a missing content
#     and a ':' in its name, a file holding both games, and an XCI
#   - check: names, contents, sections, files, components, problems, -V
#   - scan: grouping, every output format
#   - group then ungroup gives back the original tree; skips what it must
#   - both paths give identical reports and scans
#
# Needs real keys (header_key, key_area_key_application_*), by default
# ~/.switch/prod.keys; skips if they're missing.
#
# Run: bash tests/check_test.sh [keys_file]
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEYS="${1:-$HOME/.switch/prod.keys}"
grep -q "^header_key\s*=" "$KEYS" 2>/dev/null || { echo "SKIP: header_key not found in $KEYS"; exit 0; }
for t in xxd openssl sha256sum; do
    command -v "$t" >/dev/null || { echo "SKIP: $t not installed"; exit 0; }
done

for f in binfmt nca_header nca_content pfs0 hfs0 romfs bktr romfs_build nca_build ncz; do
    source "$SCRIPT_DIR/lib/$f.sh"
done
source "$SCRIPT_DIR/lib/switch_ops.sh"
source "$SCRIPT_DIR/lib/squashfs.sh"
PURE=1

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { echo "PASS: ${MODE:+[$MODE] }$1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: ${MODE:+[$MODE] }$1"; FAIL=$((FAIL + 1)); }
MODE=""
HAVE_SMTOOL=0; [ -x "$SCRIPT_DIR/bin/smtool" ] && { "$SCRIPT_DIR/bin/smtool" 2>&1 || true; } | grep -q nca-read && HAVE_SMTOOL=1

# ---------------------------------------------------------------- the two ops
source "$SCRIPT_DIR/tests/synth_nsp.sh"      # A (standard crypto), B (title key + BKTR), TIK, NSP

echo "=== ops: nca-header / nca-read"
ncz_pfs0_open "$NSP"; ncz_load_tickets "$NSP" "$NCZ_DATA_OFF"
entry_off() { local l n o s; for l in "${NCZ_ENTRIES[@]}"; do read -r n o s <<< "$l"; [ "$n" = "$1" ] && echo $(( NCZ_DATA_OFF + o )); done; }
AOFF="$(entry_off "${A##*/}")"; BOFF="$(entry_off "${B##*/}")"
TKB="${NCZ_TITLEKEYS[$RIGHTS_ID_B]}"

# bash_read <container> <off> <sec> <rel> <len> <tk> - ncz_nca_read after loading the header
bash_read() { ncz_nca_header "$1" "$2" && ncz_nca_read "$@"; }
smt_read()  { local -a a=("$1" "$2" "$3" "$4" "$5" --keys "$KEYS"); [ -n "$6" ] && a+=(--titlekey "$6"); "$SCRIPT_DIR/bin/smtool" nca-read "${a[@]}"; }

check_read() {   # <label> <expected file> <container> <off> <sec> <rel> <len> <tk>
    local label="$1" exp="$2"; shift 2
    bash_read "$@" > "$W/rb" 2>/dev/null
    if cmp -s "$exp" "$W/rb"; then ok "bash: $label"; else bad "bash: $label"; fi
    if [ "$HAVE_SMTOOL" -eq 1 ]; then
        smt_read "$@" > "$W/rs" 2>/dev/null
        if cmp -s "$exp" "$W/rs"; then ok "smtool: $label"; else bad "smtool: $label"; fi
    fi
}
check_read "standard crypto, whole section" "$W/A0.plain" "$NSP" "$AOFF" 0 0 $((0x20000)) ""
tail -c +$(( 0x123 + 1 )) "$W/A1.plain" | head -c 1000 > "$W/exp1"
check_read "standard crypto, unaligned range" "$W/exp1" "$NSP" "$AOFF" 1 $((0x123)) 1000 ""
tail -c +6 "$W/B0.plain" | head -c 77 > "$W/exp2"
check_read "title key crypto, unaligned range" "$W/exp2" "$NSP" "$BOFF" 0 5 77 "$TKB"

bash_read "$NSP" "$BOFF" 1 0 16 "$TKB" > /dev/null 2>&1; rc=$?
[ "$rc" -eq 3 ] && ok "bash: BKTR section refused (exit 3)" || bad "bash: BKTR section: exit $rc, wanted 3"
if [ "$HAVE_SMTOOL" -eq 1 ]; then
    smt_read "$NSP" "$BOFF" 1 0 16 "$TKB" > /dev/null 2>&1; rc=$?
    [ "$rc" -eq 3 ] && ok "smtool: BKTR section refused (exit 3)" || bad "smtool: BKTR section: exit $rc, wanted 3"
    ncz_nca_header "$NSP" "$AOFF"; printf '%s' "$NCZ_HDR" | xxd -r -p > "$W/hb"
    "$SCRIPT_DIR/bin/smtool" nca-header "$NSP" "$AOFF" --keys "$KEYS" > "$W/hs"
    cmp -s "$W/hb" "$W/hs" && ok "nca-header: smtool and bash give the same header" || bad "nca-header differs between paths"
fi
# a decrypted NCA (lossless): sections stored in the clear are read as is
bash "$SCRIPT_DIR/switch-decrypt.sh" --pure-bash -k "$KEYS" -o "$W/dec" "$NSP" > /dev/null 2>&1
DNSP="$W/dec/${NSP##*/}"
if [ -f "$DNSP" ]; then
    ncz_pfs0_open "$DNSP"
    check_read "decrypted NCA read as is" "$W/exp1" "$DNSP" "$(entry_off "${A##*/}")" 1 $((0x123)) 1000 ""
else
    bad "switch-decrypt.sh couldn't make the decrypted test file"
fi

# ---------------------------------------------------------------- synthetic game
echo "--- building a synthetic game library"
F="$W/f"; mkdir -p "$F"

# hashname <file> <ext> - rename to <first 32 hex of SHA-256>.<ext>, print path
hashname() { local id; id="$(sha256sum "$1" | cut -c1-32)"; mv "$1" "$F/$id.$2"; echo "$F/$id.$2"; }
le() { _ncz_le_hex "$1" "$2"; }
txt() { printf '%s' "$1" | xxd -p | tr -d '\n'; }

# make_nacp <out> <name> <publisher> <display_version> [<french name>]
make_nacp() {
    local h; h="$(printf "%0$(( 0x4000 * 2 ))d" 0)"
    put() { h="${h:0:$(( $1 * 2 ))}$2${h:$(( $1 * 2 + ${#2} ))}"; }
    put 0 "$(txt "$2")"; put $((0x200)) "$(txt "$3")"
    put $((0x300)) "$(txt "$2")"; put $((0x500)) "$(txt "$3")"          # BritishEnglish
    [ -n "${5:-}" ] && { put $((3 * 0x300)) "$(txt "$5")"; put $((3 * 0x300 + 0x200)) "$(txt "$3")"; }
    put $((0x3060)) "$(txt "$4")"
    printf '%s' "$h" | xxd -r -p > "$1"
}

# build_nca <ext> <title_id> <romfs_dir> <exefs files...> - plaintext NCA via nca_build_program
build_nca() {
    local ext="$1" tid="$2" rd="$3"; shift 3
    local -a ex=("$@")
    nca_build_program "$F/n.tmp" "$KEYS" "$tid" ex "$rd" >/dev/null 2>&1 || { echo "nca_build_program failed" >&2; return 1; }
    hashname "$F/n.tmp" "$ext"
}

# make_cnmt <out> <type_num> <title_id> <version> <ext_hex> <record>... where a
# record is "<content type num> <nca path or missing:<id>:<size>>"
make_cnmt() {
    local out="$1" t="$2" tid="$3" ver="$4" ext="$5" r ct p id size hash
    shift 5
    {
        _ncz_le_hex $(( 16#$tid )) 8; le "$ver" 4; printf '%02x00' "$t"; le $(( ${#ext} / 2 )) 2; le $# 2
        printf '%028d' 0; printf '%s' "$ext"
        for r in "$@"; do
            read -r ct p <<< "$r"
            if [[ "$p" == missing:* ]]; then id="${p#missing:}"; size="${id#*:}"; id="${id%%:*}"; hash="$id$id"
            else hash="$(sha256sum "$p" | cut -c1-64)"; id="${hash:0:32}"; size="$(stat -c%s "$p")"; fi
            printf '%s%s%s%02x00' "$hash" "$id" "$(le "$size" 6)" "$ct"
        done
        printf '%064d' 0
    } | xxd -r -p > "$out"
}
idhex() { _ncz_le_hex $(( 16#$1 )) 8; }

# build_meta <cnmt file> - an encrypted Meta NCA packing that cnmt (nca_build_meta
# with its cnmt builder swapped for a copy of the file)
build_meta() {
    eval "$(declare -f nca_build_cnmt | sed '1s/nca_build_cnmt/_orig_nca_build_cnmt/')"
    nca_build_cnmt() { cp "$CNMT_FILE" "$1"; }
    CNMT_FILE="$1" nca_build_meta "$F/m.tmp" "$KEYS" 0100cccc00000000 0 "" "" "" "" "" >/dev/null 2>&1
    eval "$(declare -f _orig_nca_build_cnmt | sed '1s/_orig_nca_build_cnmt/nca_build_cnmt/')"
    hashname "$F/m.tmp" cnmt.nca
}

mkdir -p "$W/ex" "$W/r_prog/sub" "$W/r_ctl" "$W/r_ctl2" "$W/r_ctl3" "$W/r_dlc"
head -c 3000 /dev/urandom > "$W/ex/main"
# main.npdm: nca_build_program zeroes 0x200 bytes at the ACID offset (u32 at
# 0x78), so it must be a small valid offset - never random bytes, which made
# it seek gigabytes into the file
{ printf '4d455441'; printf "%0$(( 0x74 * 2 ))d" 0; printf '80000000'; printf "%0$(( 0x280 * 2 ))d" 0; } | xxd -r -p > "$W/ex/main.npdm"
echo "hello" > "$W/r_prog/a.txt"; head -c 5000 /dev/urandom > "$W/r_prog/sub/b.bin"
make_nacp "$W/r_ctl/control.nacp" "Synth Game" "Curator Tests" "1.0.0" "Jeu Synthétique"
head -c 2000 /dev/urandom > "$W/r_ctl/icon_AmericanEnglish.dat"
make_nacp "$W/r_ctl2/control.nacp" "Synth Game" "Curator Tests" "1.1.0"
make_nacp "$W/r_ctl3/control.nacp" "Other: Game" "Curator Tests" "2.0"
head -c 4000 /dev/urandom > "$W/r_dlc/dlc.bin"

P="$(build_nca nca 0100cccc00000000 "$W/r_prog" "$W/ex/main" "$W/ex/main.npdm")"
C="$(build_nca nca 0100cccc00000000 "$W/r_ctl" "$W/ex/main.npdm")"
C2="$(build_nca nca 0100cccc00000800 "$W/r_ctl2" "$W/ex/main.npdm")"
C3="$(build_nca nca 0100dddd00000000 "$W/r_ctl3" "$W/ex/main.npdm")"
D="$(build_nca nca 0100cccc00001001 "$W/r_dlc" "$W/ex/main.npdm")"
[ -f "$P" ] && [ -f "$D" ] || { echo "FAIL: building the synthetic NCAs"; exit 1; }

make_cnmt "$W/base.cnmt" 128 0100cccc00000000 0 "$(idhex 0100cccc00000800)$(le $((5 << 26)) 4)$(le 0 4)" "1 $P" "3 $C"
make_cnmt "$W/upd.cnmt" 129 0100cccc00000800 65536 "$(idhex 0100cccc00000000)$(le $((5 << 26 | 1 << 20)) 4)$(le 0 4)" "3 $C2"
make_cnmt "$W/dlc.cnmt" 130 0100cccc00001001 0 "$(idhex 0100cccc00000000)$(le 65536 4)$(le 0 4)" "2 $D"
make_cnmt "$W/oth.cnmt" 128 0100dddd00000000 0 "$(idhex 0100dddd00000800)$(le 0 4)$(le 0 4)" \
    "1 missing:0123456789abcdef0123456789abcdef:4096" "3 $C3"
MB="$(build_meta "$W/base.cnmt")"; MU="$(build_meta "$W/upd.cnmt")"
MD="$(build_meta "$W/dlc.cnmt")"; MO="$(build_meta "$W/oth.cnmt")"

L="$W/lib"; mkdir -p "$L"
pfs0_pack "$L/Synth Game [0100CCCC00000000][v0].nsp" "$MB" "$P" "$C"
pfs0_pack "$L/Synth Game [0100CCCC00000800][v65536].nsp" "$MU" "$C2"
pfs0_pack "$L/Synth Game DLC [0100CCCC00001001][v0].nsp" "$MD" "$D"
pfs0_pack "$L/Synth Game merged.nsp" "$MB" "$P" "$C" "$MU" "$C2" "$MD" "$D"
pfs0_pack "$L/Other [0100DDDD00000000].nsp" "$MO" "$C3"
pfs0_pack "$L/Two games.nsp" "$MB" "$P" "$C" "$MO" "$C3"
echo "not a game" > "$L/broken.nsp"
source "$SCRIPT_DIR/tests/xci_builder.sh"
mkdir -p "$W/xg/update" "$W/xg/normal" "$W/xg/secure"     # not xp/: synth_nsp.sh's files are there
cp "$MB" "$P" "$C" "$W/xg/secure/"
xb_xci "$L/Synth Card.xci" "$W" "$W/xg/update" "$W/xg/normal" "$W/xg/secure"
echo "    $(ls "$L" | wc -l) files"

BASE="$L/Synth Game [0100CCCC00000000][v0].nsp"
runck() { local -a m=(); [ "$MODE" = pure ] && m=(--pure-bash); bash "$SCRIPT_DIR/switch-check.sh" "${m[@]}" -k "$KEYS" "$@"; }
runsc() { local -a m=(); [ "$MODE" = pure ] && m=(--pure-bash); bash "$SCRIPT_DIR/switch-scan.sh" "${m[@]}" -k "$KEYS" "$@"; }
has() { grep -qF -- "$2" "$1"; }

suite() {
    MODE="$1"
    local R="$W/out_$MODE" rc
    mkdir -p "$R"
    echo "=== $MODE path"

    runck --files "$BASE" > "$R/base.txt" 2>&1; rc=$?
    [ "$rc" -eq 0 ] && ok "check: base game has no problems" || { bad "check: base game exit $rc"; cat "$R/base.txt"; }
    has "$R/base.txt" "Name               Synth Game" && has "$R/base.txt" "Display version    1.0.0" \
        && has "$R/base.txt" "Publisher          Curator Tests" && ok "check: name, publisher, version from the NACP" || bad "check: NACP fields missing"
    has "$R/base.txt" "French                 Jeu Synthétique" && ok "check: per-language names (UTF-8)" || bad "check: per-language names missing"
    has "$R/base.txt" "Required system    5.0.0" && has "$R/base.txt" "Update title       0100cccc00000800" \
        && ok "check: extended header (required system, update title)" || bad "check: extended header"
    [ "$(grep -c '  present' "$R/base.txt")" -eq 2 ] && ok "check: both contents present" || bad "check: contents not shown present"
    has "$R/base.txt" "main.npdm" && has "$R/base.txt" "sub/b.bin" && has "$R/base.txt" "control.nacp" \
        && ok "check: PartitionFS and RomFS files listed (with --files)" || bad "check: file listing"
    has "$R/base.txt" "Application_0100cccc00000000.cnmt" && ok "check: Meta NCA's AES-CTR PartitionFS read" || bad "check: Meta NCA contents"

    runck "$L/Other [0100DDDD00000000].nsp" > "$R/other.txt" 2>&1; rc=$?
    [ "$rc" -eq 2 ] && has "$R/other.txt" "MISSING" && has "$R/other.txt" "Program content 0123456789abcdef0123456789abcdef is missing" \
        && ok "check: missing content reported (exit 2)" || { bad "check: missing content (exit $rc)"; cat "$R/other.txt"; }

    runck "$L/Synth Game merged.nsp" > "$R/merged.txt" 2>&1
    has "$R/merged.txt" "Application  0100cccc00000000" && has "$R/merged.txt" "Patch  0100cccc00000800  v65536 (update 1)" \
        && has "$R/merged.txt" "AddOnContent  0100cccc00001001" && has "$R/merged.txt" "Needs game version v65536" \
        && ok "check: merged file lists all three titles" || bad "check: merged titles"

    runck "$L/Synth Card.xci" > "$R/xci.txt" 2>&1; rc=$?
    [ "$rc" -eq 0 ] && has "$R/xci.txt" "Gamecard" && has "$R/xci.txt" "header hash OK" && has "$R/xci.txt" "secure" \
        && has "$R/xci.txt" "Name               Synth Game" && ok "check: XCI (gamecard, partitions, titles)" || { bad "check: XCI (exit $rc)"; cat "$R/xci.txt"; }

    runck --components "$BASE" > "$R/comp.txt" 2>&1
    [ "$(grep -c '^COMPONENT' "$R/comp.txt")" -eq 3 ] && has "$R/comp.txt" "Meta NCA" && ok "check --components" || bad "check --components"
    runck -c "${P##*/}" "$BASE" > "$R/one.txt" 2>&1
    has "$R/one.txt" "sub/b.bin" && ! has "$R/one.txt" "Titles" && ok "check -c: one component, with its RomFS files" || bad "check -c"
    runck -c "${MB##*/}" "$BASE" > "$R/onemeta.txt" 2>&1
    has "$R/onemeta.txt" "Contents" && ok "check -c on a Meta NCA shows its title" || bad "check -c on a Meta NCA"

    runck -V "$BASE" > "$R/v.txt" 2>&1; rc=$?
    [ "$rc" -eq 0 ] && [ "$(grep -c 'OK (matches its name)' "$R/v.txt")" -eq 3 ] && [ "$(grep -c 'record hash OK' "$R/v.txt")" -eq 2 ] \
        && ok "check -V: hashes match names and content records" || { bad "check -V (exit $rc)"; cat "$R/v.txt"; }
    cp "$BASE" "$W/damaged.nsp"
    printf 'X' | dd of="$W/damaged.nsp" bs=1 seek=$(( $(stat -c%s "$W/damaged.nsp") - 100 )) conv=notrunc status=none
    runck -V "$W/damaged.nsp" > "$R/dmg.txt" 2>&1; rc=$?
    [ "$rc" -eq 2 ] && has "$R/dmg.txt" "MISMATCH" && ok "check -V: a damaged NCA is caught" || bad "check -V: damage not caught (exit $rc)"

    runsc --tsv "$L" > "$R/scan.tsv" 2>&1
    runsc "$L" > "$R/scan.txt" 2>&1
    runsc --curator "$L" > "$R/scan.cur" 2>&1
    [ "$(grep -c "^TITLE" "$R/scan.tsv")" -eq 10 ] && ok "scan --tsv: every title of every file" || { bad "scan --tsv: $(grep -c '^TITLE' "$R/scan.tsv") titles, wanted 10"; cat "$R/scan.tsv"; }
    grep -q "^ERROR	.*broken.nsp" "$R/scan.tsv" && ok "scan: unreadable file reported" || bad "scan: broken file not reported"
    has "$R/scan.txt" "Synth Game [0100CCCC00000000]  (base v0, update v65536 (1.1.0), 1 DLC, 6 files)" \
        && ok "scan: game grouped with its update and DLC" || { bad "scan: grouping"; cat "$R/scan.txt"; }
    has "$R/scan.txt" "Base v0 (1.0.0) + Update v65536 (1.1.0) + 1 DLC" && ok "scan: merged file described" || bad "scan: merged file"
    [ "$(grep -c 'Two games.nsp' "$R/scan.txt")" -eq 2 ] && ok "scan: a two-game file appears under both games" || bad "scan: two-game file"
    has "$R/scan.txt" "Other: Game [0100DDDD00000000]" && ok "scan: second game named from its NACP" || bad "scan: second game"
    [ "$(grep -c '^GROUP' "$R/scan.cur")" -eq 2 ] && [ "$(grep -c '^FILE' "$R/scan.cur")" -eq 8 ] \
        && ok "scan --curator: 2 games, 8 file entries" || { bad "scan --curator"; cat "$R/scan.cur"; }
}

if [ "$HAVE_SMTOOL" -eq 1 ]; then suite smtool; else echo "SKIP: smtool path (bin/smtool missing or too old)"; fi
suite pure

if [ "$HAVE_SMTOOL" -eq 1 ]; then
    MODE=""
    echo "=== smtool vs pure bash"
    for f in base.txt other.txt merged.txt xci.txt comp.txt one.txt onemeta.txt v.txt scan.tsv scan.txt scan.cur; do
        cmp -s "$W/out_smtool/$f" "$W/out_pure/$f" && ok "identical: $f" || { bad "differs: $f"; diff "$W/out_smtool/$f" "$W/out_pure/$f" | head; }
    done
fi

# ---------------------------------------------------------------- group / ungroup
MODE=""
echo "=== group / ungroup"
tree_sum() { (cd "$1" && find . -type f -exec sha256sum {} + | sort; find . -type d | sort) | sha256sum; }
G="$W/g"; cp -r "$L" "$G"; echo "notes" > "$G/notes.txt"
before="$(tree_sum "$G")"
bash "$SCRIPT_DIR/switch-group.sh" -n -k "$KEYS" "$G" > "$W/glog" 2>&1
[ "$(tree_sum "$G")" = "$before" ] && has "$W/glog" "would move" && ok "group -n moves nothing" || bad "group -n changed files"
bash "$SCRIPT_DIR/switch-group.sh" -k "$KEYS" "$G" > "$W/glog" 2>&1
[ -f "$G/Synth Game [0100CCCC00000000]/Synth Game merged.nsp" ] && [ -f "$G/Synth Game [0100CCCC00000000]/Synth Card.xci" ] \
    && [ -f "$G/Synth Game [0100CCCC00000000]/Synth Game DLC [0100CCCC00001001][v0].nsp" ] \
    && ok "group: base, update, DLC, merged and XCI in the game's folder" || { bad "group: game folder"; cat "$W/glog"; ls -R "$G"; }
[ -f "$G/Other - Game [0100DDDD00000000]/Other [0100DDDD00000000].nsp" ] && ok "group: ':' in a name made safe" || bad "group: sanitized folder name"
[ -f "$G/Two games.nsp" ] && has "$W/glog" "holds several games" && ok "group: two-game file left in place" || bad "group: two-game file"
[ -f "$G/broken.nsp" ] && [ -f "$G/notes.txt" ] && ok "group: unreadable and non-game files left in place" || bad "group: moved what it shouldn't"
bash "$SCRIPT_DIR/switch-group.sh" -k "$KEYS" "$G" > "$W/glog2" 2>&1
has "$W/glog2" "0 file(s) moved" && ok "group again: nothing more to do" || bad "group again moved files"
echo "keep" > "$G/Other - Game [0100DDDD00000000]/readme.txt"
bash "$SCRIPT_DIR/switch-ungroup.sh" "$G" > "$W/ulog" 2>&1
[ -d "$G/Other - Game [0100DDDD00000000]" ] && has "$W/ulog" "still holds other files" \
    && ok "ungroup: a folder with other files is kept" || bad "ungroup: removed a folder holding other files"
rm "$G/Other - Game [0100DDDD00000000]/readme.txt"; rmdir "$G/Other - Game [0100DDDD00000000]"
[ "$(tree_sum "$G")" = "$before" ] && ok "group then ungroup gives back the original tree" || { bad "tree differs after ungroup"; ls -R "$G"; }
mkdir -p "$G/Synth Game [0100CCCC00000000]"
mv "$G/Synth Game merged.nsp" "$G/Synth Game [0100CCCC00000000]/"
cp "$G/Synth Game [0100CCCC00000000]/Synth Game merged.nsp" "$G/"
bash "$SCRIPT_DIR/switch-ungroup.sh" "$G/Synth Game [0100CCCC00000000]" > "$W/ulog" 2>&1
has "$W/ulog" "already exists" && [ -f "$G/Synth Game [0100CCCC00000000]/Synth Game merged.nsp" ] \
    && ok "ungroup: never overwrites; a game folder can be given directly" || bad "ungroup overwrote or didn't skip"

echo "=== bundle (switch-bundle.sh, lib/squashfs.sh)"
# needs a SquashFS AppImage runtime: $SWITCH_BUNDLE_TEST_RUNTIME, or the one
# switch-bundle.sh downloaded before; never downloads one itself. Every
# bundle is made in the scratch folder and deleted with it.
RT="${SWITCH_BUNDLE_TEST_RUNTIME:-$(ls -1t "${XDG_CACHE_HOME:-$HOME/.cache}"/curator/switch-bundle/runtime/*-uruntime-appimage-squashfs-* 2>/dev/null | head -n1)}"
if [ ! -f "$RT" ]; then
    echo "SKIP: no AppImage runtime (set SWITCH_BUNDLE_TEST_RUNTIME, or run switch-bundle.sh once)"
else
    BW="$W/bundle"; mkdir -p "$BW/in1" "$BW/in2" "$BW/emu" "$BW/home"
    cp "$BASE" "$BW/in1/"
    cp "$BASE" "$L/Synth Game [0100CCCC00000800][v65536].nsp" "$BW/in2/"
    # a fake Eden: an AppImage whose AppRun writes down how it was started
    printf '#!/bin/sh\n{ echo "args: $*"; echo "data: $XDG_DATA_HOME"; echo "config: $XDG_CONFIG_HOME"; } > "$BUNDLE_TEST_LOG"\n' > "$BW/emu/AppRun"
    printf 'f\tAppRun\t%s\t755\n' "$BW/emu/AppRun" > "$BW/emu/spec"
    cat "$RT" > "$BW/Eden-test.AppImage"
    SQFS_APPEND=1 squashfs_pack "$BW/Eden-test.AppImage" "$BW/emu/spec" 0 && chmod 755 "$BW/Eden-test.AppImage"
    bun() { bash "$SCRIPT_DIR/switch-bundle.sh" -k "$KEYS" -c "$BW/cache" --emulator "$BW/Eden-test.AppImage" --runtime "$RT" "$@"; }
    bun -n -o "$BW/out" "$BW/in1" > "$BW/log" 2>&1
    has "$BW/log" "would make: $BW/out/Synth Game [0100CCCC00000000][v0].AppImage" && [ ! -e "$BW/out" ] \
        && ok "bundle -n: says what it would make, makes nothing" || { bad "bundle -n"; cat "$BW/log"; }
    bun -o "$BW/out" "$BW/in1" > "$BW/log" 2>&1; rc=$?
    B1="$BW/out/Synth Game [0100CCCC00000000][v0].AppImage"
    [ "$rc" -eq 0 ] && [ -x "$B1" ] && ok "bundle: a single base file" || { bad "bundle: single base (rc $rc)"; cat "$BW/log"; }
    if [ -x "$B1" ]; then
        cmp -s <(head -c "$(stat -c %s "$RT")" "$B1") "$RT" && ok "bundle: starts with the runtime" || bad "bundle: runtime"
        ( cd "$BW" && "$B1" --appimage-extract > /dev/null 2>&1 )
        X="$BW/squashfs-root"
        cmp -s "$X/game/$(basename "$BASE")" "$BASE" && cmp -s "$X/eden/Eden.AppImage" "$BW/Eden-test.AppImage" \
            && cmp -s "$X/keys/prod.keys" "$KEYS" && [ -x "$X/AppRun" ] && [ -f "$X/game.desktop" ] \
            && [ "$(stat -c %a "$X/keys/prod.keys")" = 600 ] \
            && ok "bundle: holds the game, the emulator, the keys (mode 600) and AppRun" || { bad "bundle: contents"; ls -lR "$X"; }
        grep -qx 'Name=Synth Game' "$X/game.desktop" && ok "bundle: desktop entry named after the game" || bad "bundle: desktop entry"
        rm -rf "$X"
        bun -o "$BW/out" "$BW/in1" > "$BW/log" 2>&1
        has "$BW/log" "up to date" && ok "bundle: a second run leaves it alone" || { bad "bundle: rerun"; cat "$BW/log"; }
        # running it: the portable data folder next to it, keys copied there
        if command -v fusermount3 > /dev/null || command -v fusermount > /dev/null; then
            mv "$B1" "$BW/home/game.AppImage"
            BUNDLE_TEST_LOG="$BW/run.log" "$BW/home/game.AppImage" --extra > "$BW/runout" 2>&1
            has "$BW/run.log" "args: -f -g " && has "$BW/run.log" "/game/$(basename "$BASE") --extra" \
                && ok "bundle run: starts the emulator full screen on its game" || { bad "bundle run: arguments"; cat "$BW/run.log" "$BW/runout"; }
            has "$BW/run.log" "data: $BW/home/game.AppImage.data/share" && has "$BW/run.log" "config: $BW/home/game.AppImage.data/config" \
                && [ -d "$BW/home/game.AppImage.data" ] && ok "bundle run: saves and settings go next to the bundle" || bad "bundle run: data folder"
            cmp -s "$BW/home/game.AppImage.data/share/eden/keys/prod.keys" "$KEYS" \
                && [ "$(stat -c %a "$BW/home/game.AppImage.data/share/eden/keys/prod.keys")" = 600 ] \
                && ok "bundle run: keys copied for the emulator (mode 600)" || bad "bundle run: keys"
        else
            echo "SKIP: bundle run (no FUSE)"
        fi
    fi
    # the synthetic update can't be merged (no Program NCA; the merge refuses
    # it), which tests the failure path: reported, nothing half-written
    bun -o "$BW/out2" "$BW/in2" > "$BW/log" 2>&1; rc=$?
    [ "$rc" -ne 0 ] && has "$BW/log" "merge failed" && [ -z "$(ls -A "$BW/out2" 2>/dev/null)" ] \
        && ok "bundle: a failed merge is reported, no bundle left behind" || { bad "bundle: failed merge (rc $rc)"; cat "$BW/log"; ls -la "$BW/out2"; }
    bun -o "$BW/out3" "$L/Synth Game [0100CCCC00000800][v65536].nsp" > "$BW/log" 2>&1
    has "$BW/log" "skipped: no base game" && ok "bundle: an update alone is skipped" || { bad "bundle: update alone"; cat "$BW/log"; }
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
