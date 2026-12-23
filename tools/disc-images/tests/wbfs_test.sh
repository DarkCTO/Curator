#!/usr/bin/env bash
# tests/wbfs_test.sh - wbfstool and disc.sh's WBFS on a synthetic 80 MiB
# Wii disc (tests/mkdisc.c: an encrypted partition with files, an
# apploader and main.dol, stretches no file uses; a made-up key): no game
# data, no real keys. A reader written from Dolphin's WbfsBlob.cpp (in
# Python, below) checks the WBFS files independently. Everything happens
# in a temp folder; HOME and XDG_* point there.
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
command -v python3 > /dev/null && command -v cc > /dev/null || { echo "SKIP: python3 and a C compiler are needed"; exit 0; }
make -s -C "$T/src/wbfstool" && make -s -C "$T/src/rvztool" || { echo "build failed"; exit 1; }
B="$T/bin/wbfstool"; R="$T/bin/rvztool"; SH="$T/disc.sh"
cd "$W"
cc -O2 -std=c11 -D_DEFAULT_SOURCE -I"$T/src/rvztool" "$T/tests/mkdisc.c" "$T/src/rvztool/lfg.c" "$T/src/rvztool/wii.c" -lcrypto -o mkdisc
./mkdisc wii wii.iso key.bin big > /dev/null
./mkdisc gc gc.iso > /dev/null

# blocks <a> <b> - per 2 MiB of a: "=" b has the same, "0" b has zeros, "X" anything else
blocks() { python3 -I - "$1" "$2" <<'EOF'
import sys
a = open(sys.argv[1], "rb"); b = open(sys.argv[2], "rb"); S = 2 << 20; out = ""
while True:
    x = a.read(S)
    if not x: break
    y = b.read(len(x))
    out += "=" if x == y else "0" if y == bytes(len(y)) else "X"
print(out)
EOF
}
# dolphin_read <wbfs> <size> - the disc as Dolphin's WbfsFileReader gives it
# (pieces x.wbf1... appended), missing blocks as zeros, to stdout
dolphin_read() { python3 -I - "$1" "$2" <<'EOF'
import os, struct, sys
p, size = sys.argv[1], int(sys.argv[2])
data = open(p, "rb").read(); i = 1
while os.path.exists(p[:-1] + str(i)): data += open(p[:-1] + str(i), "rb").read(); i += 1
assert data[:4] == b"WBFS"
n_hd, hd_s, blk_s = struct.unpack_from(">IBB", data, 4)
assert len(data) == n_hd << hd_s, "size != head"
blk = 1 << blk_s; per = (143432 * 2 * 0x8000 + blk - 1) // blk
t = struct.unpack_from(">%dH" % per, data, (1 << hd_s) + 0x100)
o = sys.stdout.buffer
for i in range((size + blk - 1) // blk):
    n = min(blk, size - i * blk)
    o.write(data[t[i] * blk: t[i] * blk + n] if t[i] else bytes(n))
EOF
}

echo "== wbfstool"
check "no key: refused" not "$B" create wii.iso w.wbfs
check "no key: nothing left" test -z "$(ls w.wbf* 2>/dev/null)"
check "a wrong key: refused" sh -c "head -c 16 /dev/urandom > bad.key; ! '$B' create --keys bad.key wii.iso w.wbfs 2>/dev/null"
check "GameCube: refused" not "$B" create --keys key.bin gc.iso g.wbfs
check "create" "$B" create --keys key.bin wii.iso w.wbfs
check "verify" "$B" verify w.wbfs
check "only the used blocks kept" test "$(stat -c %s w.wbfs)" -le $((8 * 2097152))
check "info: the game" sh -c "'$B' info w.wbfs | grep -q 'game_id	RTSP01'"
check "info: a single-layer disc" sh -c "'$B' info w.wbfs | grep -q 'iso_size	4699979776'"
check "extract" "$B" extract w.wbfs x.iso
check "the extracted disc: a single layer" test "$(stat -c %s x.iso)" -eq 4699979776
map="$(blocks wii.iso x.iso)"
check "the used blocks are the disc's, the rest zeros ($map)" test "$map" = "==0=000000000000==00000000000000000=00000"
check "the files' blocks kept" sh -c "echo '$map' | cut -c17,18,36 | grep -qx '==='"
check "Dolphin's reading is the extracted disc" test "$(dolphin_read w.wbfs 4699979776 | sha1sum | cut -d' ' -f1)" = "$(sha1sum < x.iso | cut -d' ' -f1)"
check "hash: the WBFS's and the extracted disc's agree" test "$("$B" hash w.wbfs)" = "$("$B" hash x.iso)"
check "made again: the same file" sh -c "'$B' create --keys key.bin wii.iso w2.wbfs > /dev/null 2>&1 && cmp -s w.wbfs w2.wbfs"
check "from the scrubbed disc: the same file" sh -c "'$B' create --keys key.bin x.iso w3.wbfs > /dev/null 2>&1 && cmp -s w.wbfs w3.wbfs"
mkdir sp
check "--split: one piece for a small disc" sh -c "'$B' create --split --keys key.bin wii.iso sp/w.wbfs > /dev/null 2>&1 && test \"\$(ls sp)\" = w.wbfs"
rm sp/w.wbfs
check "--split-size 5 MiB: pieces" sh -c "'$B' create --split-size 5242880 --keys key.bin wii.iso sp/w.wbfs > /dev/null 2>&1 && test \"\$(ls sp | tr '\n' ' ')\" = 'w.wbf1 w.wbf2 w.wbfs '"
check "the pieces are the whole file, cut" sh -c "cat sp/w.wbfs sp/w.wbf1 sp/w.wbf2 | cmp -s - w.wbfs"
check "Dolphin's reading of the pieces" test "$(dolphin_read sp/w.wbfs 4699979776 | sha1sum | cut -d' ' -f1)" = "$(sha1sum < x.iso | cut -d' ' -f1)"
# pieces as wit/Dolphin read them: cut the file in two by hand
mkdir pc; head -c 4194304 w.wbfs > pc/w.wbfs; tail -c +4194305 w.wbfs > pc/w.wbf1
check "pieces: read as one" test "$("$B" hash pc/w.wbfs)" = "$("$B" hash w.wbfs)"
check "pieces: verify" "$B" verify pc/w.wbfs
rm pc/w.wbf1
check "a missing piece: verify fails" not "$B" verify pc/w.wbfs
cp w.wbfs broken.wbfs; printf '\xff\xff' | dd of=broken.wbfs bs=1 seek=$((512 + 256)) conv=notrunc 2>/dev/null
check "a block number past the end: verify fails" not "$B" verify broken.wbfs

echo "== the scrubbed disc in RVZ"
check "RVZ of it" "$R" compress --keys key.bin x.iso x.rvz
check "verify (scrubbed groups aren't damage)" sh -c "'$R' verify x.rvz | grep -q '^scrubbed_groups'"
check "back byte for byte" sh -c "'$R' decompress x.rvz y.iso && cmp -s x.iso y.iso"

echo "== disc.sh"
mkdir -p "$XDG_CONFIG_HOME/curator"; cp key.bin "$XDG_CONFIG_HOME/curator/wii-keys.bin"
mkdir d; cp wii.iso d/Game.iso; cp gc.iso d/Cube.iso
"$SH" wbfs -n d > log.txt
check "wbfs -n: the Wii disc" grep -q 'Game.wbfs' log.txt
check "wbfs -n: GameCube skipped" grep -q 'Cube.iso: not a Wii disc' log.txt
check "wbfs -n changes nothing" test "$(ls d | wc -l)" -eq 2
"$SH" wbfs d > log.txt
check "wbfs: made" grep -q '^1 made, 1 skipped, 0 failed' log.txt
check "wbfs: the original kept" test -f d/Game.iso
check "wbfs: the same as wbfstool's" cmp -s d/Game.wbfs w.wbfs
"$SH" compress --keep d/Game.iso > /dev/null
mkdir e; mv d/Game.rvz e/
"$SH" wbfs e > log.txt
check "wbfs from an RVZ" cmp -s e/Game.wbfs w.wbfs
check "no temporary file left" test "$(ls e)" = "$(printf 'Game.rvz\nGame.wbfs')"
check "verify" "$SH" verify d/Game.wbfs
check "info" sh -c "'$SH' info d/Game.wbfs | grep -q 'format	wbfs'"
mkdir f; cp w.wbfs f/Game.wbfs
"$SH" compress f > log.txt
check "compress a WBFS: to RVZ" grep -q '^1 compressed, 0 skipped, 0 failed' log.txt
check "compress a WBFS: only the RVZ left" test "$(ls f)" = Game.rvz
check "its RVZ is the scrubbed disc" test "$("$R" hash f/Game.rvz | grep sha1)" = "$("$B" hash w.wbfs | grep sha1)"
mkdir h; cp pc/w.wbfs h/Game.wbfs; tail -c +4194305 w.wbfs > h/Game.wbf1
"$SH" decompress h > log.txt
check "decompress a WBFS in pieces: to .iso" grep -q '^1 decompressed, 0 skipped, 0 failed' log.txt
check "the pieces deleted, the .iso there" test "$(ls h)" = Game.iso
check "the .iso is the scrubbed disc" cmp -s h/Game.iso x.iso

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
