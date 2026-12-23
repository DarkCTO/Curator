#!/usr/bin/env bash
# tests/cso_test.sh - csotool and disc.sh's CSO on a synthetic PSP disc
# image made here (random, text and empty sectors, a "PSP GAME" volume
# descriptor): no game data. A reader written from PPSSPP's
# CISOFileBlockDevice (in Python, below) checks the CSO files
# independently. Everything happens in a temp folder; HOME and XDG_* point
# there.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/xdg" XDG_CACHE_HOME="$W/cache" XDG_STATE_HOME="$W/state"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed"; exit 0; }
make -s -C "$T/src/csotool" && make -s -C "$T/src/chdtool" || { echo "build failed"; exit 1; }
X="$T/bin/csotool"; C="$T/bin/chdtool"; SH="$T/disc.sh"
cd "$W"

# mkpsp <out> <sectors> <seed>
mkpsp() { python3 -I - "$@" <<'EOF'
import random, sys
out, n, seed = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
r = random.Random(seed); d = bytearray()
for i in range(n):
    k = r.random()
    d += bytes(2048) if k < 0.3 else (b"PSP text sector " * 128 if k < 0.6 else r.randbytes(2048))
d[0x8000:0x8800] = bytes(2048); d[0x8000] = 1; d[0x8001:0x8006] = b"CD001"
d[0x8008:0x8010] = b"PSP GAME"; d[0x8028:0x8048] = b"UCUS98765".ljust(32)
open(out, "wb").write(d)
EOF
}
# ppsspp_read <cso> - the image as PPSSPP's CISOFileBlockDevice gives it
ppsspp_read() { python3 -I - "$1" <<'EOF'
import struct, sys, zlib
data = open(sys.argv[1], "rb").read()
assert data[:4] == b"CISO"
hs, total, fs, ver, align = struct.unpack_from("<IQIBB", data, 4)
assert ver <= 1 and fs & (fs - 1) == 0 and fs >= 0x800
n = (total + fs - 1) // fs
idx = struct.unpack_from("<%dI" % (n + 1), data, 24)
assert (idx[n] & 0x7FFFFFFF) << align <= len(data)
o = sys.stdout.buffer; left = total
for i in range(n):
    a = (idx[i] & 0x7FFFFFFF) << align; b = (idx[i + 1] & 0x7FFFFFFF) << align
    if idx[i] & 0x80000000: f = data[a:a + fs]
    else:
        z = zlib.decompressobj(-15); f = z.decompress(data[a:b], fs)
        assert len(f) == fs, "frame %d: %d bytes" % (i, len(f))
    o.write(f[:min(fs, left)]); left -= min(fs, left)
EOF
}
sha() { sha1sum < "$1" | cut -d' ' -f1; }
cso_sha() { ppsspp_read "$1" | sha1sum | cut -d' ' -f1; }

echo "== csotool"
mkpsp p.iso 12000 1
P_SHA="$(sha p.iso)"
check "compress" "$X" compress p.iso p.cso
check "smaller" test "$(stat -c %s p.cso)" -lt "$(stat -c %s p.iso)"
check "verify" "$X" verify p.cso
check "PPSSPP's reading of it is the image" test "$(cso_sha p.cso)" = "$P_SHA"
"$X" decompress p.cso q.iso
check "decompress: byte for byte" cmp -s p.iso q.iso
check "hash the same" test "$("$X" hash p.cso)" = "$("$X" hash p.iso)"
check "info: the volume ID" sh -c "'$X' info p.cso | grep -q 'volume_id	UCUS98765'"
"$X" compress -j 1 p.iso a.cso; "$X" compress -j 8 p.iso b.cso
check "the same file with 1 and 8 threads" cmp -s a.cso b.cso
"$X" compress -b 16384 p.iso c.cso
check "frames of 16 KiB: verify" "$X" verify c.cso
check "frames of 16 KiB: PPSSPP's reading" test "$(cso_sha c.cso)" = "$P_SHA"
head -c 3000001 p.iso > odd.iso
"$X" compress odd.iso odd.cso; "$X" decompress odd.cso odd2.iso
check "a size that isn't whole frames" cmp -s odd.iso odd2.iso
# (CSO has no checksums: damage shows only where it breaks a compressed
# frame. Frame 16, the volume descriptor, is one.)
cp p.cso broken.cso
at="$(python3 -I -c 'import struct,sys; d=open(sys.argv[1],"rb").read(); i=struct.unpack_from("<I",d,24+16*4)[0]; assert not i>>31; print((i&0x7fffffff)+4)' p.cso)"
head -c 16 /dev/zero | tr '\0' '\377' | dd of=broken.cso bs=1 seek="$at" conv=notrunc 2>/dev/null
check "a damaged compressed frame fails verify" not "$X" verify broken.cso
check "and decompress" not "$X" decompress broken.cso broken.iso
check "compressing a CSO is refused" not "$X" compress p.cso x.cso

echo "== disc.sh"
mkdir d; cp p.iso d/Game.iso; head -c 100000 /dev/urandom > d/Other.iso
"$SH" cso d > log.txt
check "cso: the PSP disc made, the other skipped" grep -q '^1 made, 1 skipped, 0 failed' log.txt
check "cso: the original kept" test -f d/Game.iso
check "cso: the same as csotool's" cmp -s d/Game.cso p.cso
mkdir e; mv d/Game.cso e/
"$SH" compress e > log.txt
check "compress a CSO: to CHD" grep -q '^1 compressed, 0 skipped, 0 failed' log.txt
check "its CHD is a DVD" test "$("$C" info e/Game.chd | awk -F'\t' '$1 == "kind" { print $2 }')" = dvd
"$C" extract e/Game.chd ex.iso
check "its CHD is the exact disc" cmp -s ex.iso p.iso
"$SH" cso e > log.txt
check "cso from a CHD" grep -q '^1 made' log.txt
check "cso from a CHD: the same file" cmp -s e/Game.cso p.cso
check "no temporary file left" test "$(ls e)" = "$(printf 'Game.chd\nGame.cso')"
mkdir f; cp p.cso f/Game.ciso
check "a PSP .ciso: info" sh -c "'$SH' info f/Game.ciso | grep -q 'format	cso'"
check "a PSP .ciso: verify" "$SH" verify f/Game.ciso
"$SH" decompress f > log.txt
check "a PSP .ciso: decompress" grep -q '^1 decompressed' log.txt
check "a PSP .ciso: the exact disc, the .ciso gone" sh -c 'cmp -s f/Game.iso p.iso && ! test -e f/Game.ciso'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
