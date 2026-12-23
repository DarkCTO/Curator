#!/usr/bin/env bash
# tests/wux_test.sh - wuxtool and disc.sh on synthetic Wii U images made
# here (random sectors, repeats, zero runs): no game data. A reader written
# from Cemu's wud.cpp (in Python, below) checks the WUX files independently.
# Everything happens in a temp folder; HOME and XDG_* point there.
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
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to make the test images"; exit 0; }
make -s -C "$T/src/wuxtool" || { echo "build failed"; exit 1; }
X="$T/bin/wuxtool"; SH="$T/disc.sh"
cd "$W"

# mkwud <out> <sectors> <extra bytes> <seed>
mkwud() { python3 -I - "$@" <<'EOF'
import random, sys
out, n, extra, seed = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
r = random.Random(seed); S = 0x8000; secs = []
for i in range(n):
    k = r.random()
    if i == 0: s = b"WUP-P-TSTE" + bytes(r.getrandbits(8) for _ in range(S - 10))
    elif k < 0.3: s = bytes(S)
    elif k < 0.5 and secs: s = r.choice(secs)
    else: s = r.randbytes(S)
    secs.append(s)
data = b"".join(secs) + r.randbytes(extra)
open(out, "wb").write(data)
EOF
}
# cemu_read <wux> - the disc as Cemu's wud_readData gives it, to stdout
cemu_read() { python3 -I - "$1" <<'EOF'
import struct, sys
f = open(sys.argv[1], "rb"); h = f.read(32)
m0, m1, ss = struct.unpack_from("<III", h, 0); size, flags = struct.unpack_from("<QI", h, 16)
assert h[:4] == b"WUX0" and m1 == 0x1099d02e, "not a WUX"
n = (size + ss - 1) // ss
idx = struct.unpack("<%dI" % n, f.read(4 * n))
arr = 32 + 4 * n; arr = (arr + ss - 1) // ss * ss
o = sys.stdout.buffer; left = size
for i in idx:
    f.seek(arr + i * ss); b = f.read(min(ss, left)); o.write(b); left -= len(b)
EOF
}
sha() { sha1sum < "$1" | cut -d' ' -f1; }

echo "== wuxtool"
mkwud a.wud 300 1234 1; mkwud b.wud 257 0 2; mkwud c.wud 1 0 3
for w in a b c; do
    check "$w: compress" "$X" compress $w.wud $w.wux
    check "$w: verify" "$X" verify $w.wux
    check "$w: Cemu's reading of it is the image" test "$(cemu_read $w.wux | sha1sum | cut -d' ' -f1)" = "$(sha $w.wud)"
    check "$w: hash the same" test "$("$X" hash $w.wud)" = "$("$X" hash $w.wux)"
    check "$w: decompress" "$X" decompress $w.wux $w.out
    check "$w: byte for byte" cmp -s $w.wud $w.out
done
check "repeats stored once" test "$(stat -c %s a.wux)" -lt "$(( $(stat -c %s a.wud) * 8 / 10 ))"
check "the same file twice" sh -c "'$X' compress a.wud a2.wux && cmp -s a.wux a2.wux"
check "info: the product code" sh -c "'$X' info a.wux | grep -q 'product_code	WUP-P-TSTE'"
check "info: stored sectors" sh -c "'$X' info a.wux | grep -q '^stored_sectors'"
head -c $(( $(stat -c %s a.wux) - 40000 )) a.wux > cut.wux
check "a cut-short WUX fails verify" not "$X" verify cut.wux
check "and decompress" not "$X" decompress cut.wux cut.out
check "compressing a WUX is refused" not "$X" compress a.wux x.wux
check "not a WUX" not "$X" verify a.wud

echo "== disc.sh"
mkdir d; cp a.wud b.wud d/
"$SH" compress -n d > log.txt
check "-n: WUX" grep -q 'a.wux: WUX' log.txt
check "-n changes nothing" test "$(ls d)" = "$(printf 'a.wud\nb.wud')"
"$SH" compress d > log.txt
check "compress: 2 done" grep -q '^2 compressed, 0 skipped, 0 failed' log.txt
check "only WUX left" test "$(ls d)" = "$(printf 'a.wux\nb.wux')"
check "verify" "$SH" verify d
check "info" sh -c "'$SH' info d/a.wux | grep -q 'format	wux'"
"$SH" decompress d > log.txt
check "decompress: 2 done" grep -q '^2 decompressed, 0 skipped, 0 failed' log.txt
check "byte for byte" sh -c 'cmp -s d/a.wud a.wud && cmp -s d/b.wud b.wud'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
