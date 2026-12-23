#!/usr/bin/env bash
# tests/chd_test.sh - chdtool and disc.sh on synthetic discs made here
# (tests/mkcd.py: CD, GD-ROM and DVD images with real EDC/ECC; tests/mkdisc.c:
# GameCube and Wii): no game data, no real keys. Everything happens in a
# temp folder; HOME and XDG_* point there.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/xdg" XDG_CACHE_HOME="$W/cache" XDG_STATE_HOME="$W/state"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR CURATOR_WII_KEYS
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to make the test discs"; exit 0; }
make -s -C "$T/src/chdtool" || { echo "build failed"; exit 1; }
C="$T/bin/chdtool"; SH="$T/disc.sh"
sums() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha1sum); }
cd "$W"
KINDS="redump single iso gdi dvd"
for k in $KINDS; do python3 -I "$T/tests/mkcd.py" "$k" "src/$k" 11 > /dev/null || bad "mkcd $k"; done
index() { ls "src/$1"/*.cue "src/$1"/*.gdi "src/$1"/*.iso 2>/dev/null | head -n1; }

echo "== chdtool: create, verify, the same tracks"
for k in $KINDS; do
    i="$(index $k)"; mode=create-cd; [ $k = dvd ] && mode=create-dvd
    check "$k: create" "$C" $mode "$i" "$k.chd"
    check "$k: verify" "$C" verify "$k.chd"
    check "$k: tracks' checksums" test "$("$C" hash "$i")" = "$("$C" hash "$k.chd")"
done
check "gdi: a GD-ROM" test "$("$C" info gdi.chd | awk -F'\t' '$1 == "kind" { print $2 }')" = gdrom
check "dvd: a DVD" test "$("$C" info dvd.chd | awk -F'\t' '$1 == "kind" { print $2 }')" = dvd
check "no .part left" test -z "$(ls *.part 2>/dev/null)"

echo "== chdtool: every codec"
for cl in cdlz cdzl cdzs cdfl cdlz,cdzl,cdfl; do
    check "redump, $cl" sh -c "'$C' create-cd -c $cl '$(index redump)' c.chd && '$C' verify c.chd > /dev/null"
done
for cl in lzma zlib zstd huff flac lzma,zlib,huff,flac; do
    check "dvd, $cl" sh -c "'$C' create-dvd -c $cl src/dvd/*.iso c.chd && '$C' verify c.chd > /dev/null && test \"\$('$C' hash c.chd)\" = \"\$('$C' hash dvd.chd)\""
done
check "the same CHD with -j1 and -j8" sh -c "'$C' create-cd -j 1 '$(index redump)' a.chd && '$C' create-cd -j 8 '$(index redump)' b.chd && cmp -s a.chd b.chd"

echo "== chdtool: extract, and the CHD made again is the same"
for k in $KINDS; do
    case $k in gdi) e=gdi ;; dvd|iso) e=iso ;; *) e=cue ;; esac
    mkdir -p "ex/$k"
    check "$k: extract to .$e" "$C" extract "$k.chd" "ex/$k/out.$e"
    check "$k: extracted tracks' checksums" test "$("$C" hash "ex/$k/out.$e")" = "$("$C" hash "$k.chd")"
    mode=create-cd; [ $k = dvd ] && mode=create-dvd
    "$C" $mode "ex/$k/out.$e" again.chd > /dev/null
    check "$k: the same overall SHA-1" test "$("$C" info again.chd | grep '^sha1')" = "$("$C" info $k.chd | grep '^sha1')"
done
check "iso: extracted byte for byte" cmp -s ex/iso/out.iso src/iso/*.iso
check "dvd: extracted byte for byte" cmp -s ex/dvd/out.iso src/dvd/*.iso
check "redump: the .bin tracks byte for byte" sh -c 'cd ex/redump && for n in 1 2 3; do cmp -s "out (Track $n).bin" ../../src/redump/*"(Track $n).bin" || exit 1; done'
check "a multi-track CD won't extract to .iso" not "$C" extract redump.chd x.iso

echo "== chdtool: damage is found"
cp redump.chd broken.chd
sz=$(stat -c %s broken.chd); printf '\x5a' | dd of=broken.chd bs=1 seek=$((sz / 2)) conv=notrunc 2>/dev/null
check "a changed byte in the data" not "$C" verify broken.chd
cp dvd.chd broken.chd; printf '\x01' | dd of=broken.chd bs=1 seek=100 conv=notrunc 2>/dev/null
check "a changed byte in the header's SHA-1" not "$C" verify broken.chd
check "not a CHD" not "$C" info src/dvd/Dvd.iso

echo "== disc.sh"
cp -r src d
before="$(sums d)"
"$SH" compress -n d > plan.txt
check "-n changes nothing" test "$(sums d)" = "$before"
check "-n: the GD-ROM" grep -q 'CHD (GD-ROM)' plan.txt
check "-n: a track file isn't its own image" not grep -q 'Track 1).bin$' plan.txt
check "-n: small .iso is a CD" grep -q 'Plain.chd: CHD (CD)' plan.txt
"$SH" compress d > log.txt
check "compress: 5 done" grep -q '^5 compressed, 0 skipped, 0 failed' log.txt
check "compress: only CHDs left" test "$(find d -type f ! -name '*.chd' | wc -l)" -eq 0
check "verify" "$SH" verify d
"$SH" compress d > log.txt
check "compress again: nothing to do" grep -q 'No disc images' log.txt
"$SH" decompress d > log.txt
check "decompress: 5 done" grep -q '^5 decompressed, 0 skipped, 0 failed' log.txt
check "decompress: no CHD left" test "$(find d -name '*.chd' | wc -l)" -eq 0
check "decompress: the .iso is back as .iso, byte for byte" cmp -s d/iso/Plain.iso src/iso/Plain.iso
check "decompress: the redump disc byte for byte" test "$(sums d/redump)" = "$(sums src/redump)"
"$SH" compress --keep --dvd d/dvd > /dev/null
check "--keep keeps the original" test -f d/dvd/Dvd.iso
check "--dvd makes a DVD CHD" test "$("$C" info d/dvd/Dvd.chd | awk -F'\t' '$1 == "kind" { print $2 }')" = dvd
"$SH" compress d/dvd > log.txt
check "an existing CHD isn't overwritten" grep -q 'Dvd.chd is there already, skipped' log.txt
mkdir m; cp src/redump/*.cue m/; cp "src/redump/Test Disc (Track 1).bin" m/
check "a missing track: fails" not "$SH" compress m > log.txt
check "a missing track: the files are kept" test "$(ls m | wc -l)" -eq 2
check "a missing track: said which" grep -q "Track 2).bin, which isn't there" log.txt
cp src/iso/Plain.iso m/Game.nkit.iso
"$SH" compress m/Game.nkit.iso > log.txt
check "an NKit image is skipped" grep -q 'NKit' log.txt
cp d/dvd/Dvd.chd broken.chd; sz=$(stat -c %s broken.chd); printf '\x5a' | dd of=broken.chd bs=1 seek=$((sz / 2)) conv=notrunc 2>/dev/null
check "verify finds a broken one" not "$SH" verify broken.chd
check "decompress keeps a broken one" sh -c "! '$SH' decompress broken.chd > /dev/null 2>&1; test -f broken.chd"

if command -v cc > /dev/null; then
    echo "== disc.sh: GameCube and Wii (RVZ)"
    make -s -C "$T/src/rvztool" || bad "rvztool build"
    cc -O2 -std=c11 -D_DEFAULT_SOURCE -I"$T/src/rvztool" "$T/tests/mkdisc.c" "$T/src/rvztool/lfg.c" "$T/src/rvztool/wii.c" -lcrypto -o mkdisc
    mkdir g; ./mkdisc gc g/Cube.iso > /dev/null; ./mkdisc wii g/Wee.iso key.bin > /dev/null
    before="$(sums g)"
    check "no key: Wii fails, GameCube works" sh -c "! '$SH' compress g > log.txt; grep -q '^1 compressed, 0 skipped, 1 failed' log.txt"
    check "no key: the Wii image is kept" test -f g/Wee.iso
    mkdir -p "$XDG_CONFIG_HOME/curator"; cp key.bin "$XDG_CONFIG_HOME/curator/wii-keys.bin"
    "$SH" compress g > log.txt
    check "with the key: Wii too" grep -q '^1 compressed, 0 skipped, 0 failed' log.txt
    check "only RVZ left" test "$(ls g)" = "$(printf 'Cube.rvz\nWee.rvz')"
    check "verify" "$SH" verify g
    check "info: Wii" sh -c "'$SH' info g/Wee.rvz | grep -q 'platform	wii'"
    "$SH" decompress g > /dev/null
    check "back byte for byte" test "$(sums g)" = "$before"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
