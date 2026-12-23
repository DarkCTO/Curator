#!/usr/bin/env bash
# tests/zso_test.sh - csotool's ZSO and disc.sh's zso on synthetic PS2, PS1
# and PSP disc images made here (random, text and empty sectors, an ISO 9660
# volume descriptor and root folder with a SYSTEM.CNF): no game data. A
# reader written from PCSX2's CsoFileReader with an LZ4 block decoder (in
# Python, below) checks the ZSO files independently. Everything happens in
# a temp folder; HOME and XDG_* point there.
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

# mkdisc <out> <sectors> <seed> ps2|ps1|psp - an ISO 9660 image: the volume
# descriptor at sector 16, the root folder at 20 with SYSTEM.CNF;1 (sector 21)
mkdisc() { python3 -I - "$@" <<'EOF'
import random, struct, sys
out, n, seed, kind = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
r = random.Random(seed); d = bytearray()
for i in range(n):
    k = r.random()
    d += bytes(2048) if k < 0.3 else (b"PS2 text sector " * 128 if k < 0.6 else r.randbytes(2048))
for s in range(16, 24): d[s * 2048:(s + 1) * 2048] = bytes(2048)
def rec(lba, size, name, flags):
    b = bytearray(33 + len(name) + (1 - len(name) % 2))
    b[0] = len(b); b[2:10] = struct.pack("<II", lba, 0) ; b[2:6] = struct.pack("<I", lba); b[6:10] = struct.pack(">I", lba)
    b[10:14] = struct.pack("<I", size); b[14:18] = struct.pack(">I", size)
    b[25] = flags; b[32] = len(name); b[33:33 + len(name)] = name
    return bytes(b)
v = 0x8000
d[v] = 1; d[v + 1:v + 6] = b"CD001"; d[v + 6] = 1
d[v + 8:v + 40] = (b"PSP GAME" if kind == "psp" else b"PLAYSTATION").ljust(32)
d[v + 40:v + 72] = b"SLUS_209.99".ljust(32)
d[v + 156:v + 190] = rec(20, 2048, b"\0", 2)
root = rec(20, 2048, b"\0", 2) + rec(20, 2048, b"\1", 2) + rec(23, 2048, b"README.TXT;1", 0) + rec(21, 60, b"SYSTEM.CNF;1", 0)
d[20 * 2048:20 * 2048 + len(root)] = root
cnf = b"BOOT2 = cdrom0:\\SLUS_209.99;1\r\nVER = 1.00\r\n" if kind == "ps2" else b"BOOT = cdrom:\\SLUS_009.99;1\r\n"
d[21 * 2048:21 * 2048 + len(cnf)] = cnf
open(out, "wb").write(d)
EOF
}
# pcsx2_read <zso> - the image as PCSX2's CsoFileReader gives it (LZ4 blocks)
pcsx2_read() { python3 -I - "$1" <<'EOF'
import struct, sys
def lz4_block(src, want):
    out = bytearray(); i = 0
    while len(out) < want:
        t = src[i]; i += 1
        lit = t >> 4
        if lit == 15:
            while True:
                b = src[i]; i += 1; lit += b
                if b != 255: break
        out += src[i:i + lit]; i += lit
        if len(out) >= want: break
        off = src[i] | src[i + 1] << 8; i += 2
        assert off, "offset 0"
        ml = t & 15
        if ml == 15:
            while True:
                b = src[i]; i += 1; ml += b
                if b != 255: break
        ml += 4
        for _ in range(ml): out.append(out[-off])
    return bytes(out[:want])
data = open(sys.argv[1], "rb").read()
assert data[:4] == b"ZISO"
hs, total, fs, ver, align = struct.unpack_from("<IQIBB", data, 4)
assert hs == 0x18 and ver == 1 and fs & (fs - 1) == 0
n = (total + fs - 1) // fs
idx = struct.unpack_from("<%dI" % (n + 1), data, 24)
o = sys.stdout.buffer; left = total
for i in range(n):
    a = (idx[i] & 0x7FFFFFFF) << align; b = (idx[i + 1] & 0x7FFFFFFF) << align
    f = data[a:a + fs] if idx[i] & 0x80000000 else lz4_block(data[a:b], fs)
    assert len(f) == fs, "frame %d" % i
    o.write(f[:min(fs, left)]); left -= min(fs, left)
EOF
}
sha() { sha1sum < "$1" | cut -d' ' -f1; }
zso_sha() { pcsx2_read "$1" | sha1sum | cut -d' ' -f1; }

echo "== csotool"
mkdisc p2.iso 12000 1 ps2
P_SHA="$(sha p2.iso)"
check "compress to .zso" "$X" compress p2.iso p2.zso
check "a ZSO (ZISO)" test "$(head -c 4 p2.zso)" = ZISO
check "smaller" test "$(stat -c %s p2.zso)" -lt "$(stat -c %s p2.iso)"
check "verify" "$X" verify p2.zso
check "PCSX2's reading of it is the image" test "$(zso_sha p2.zso)" = "$P_SHA"
"$X" decompress p2.zso q.iso
check "decompress: byte for byte" cmp -s p2.iso q.iso
check "hash the same" test "$("$X" hash p2.zso)" = "$("$X" hash p2.iso)"
check "info: a ZSO of a PS2 disc" sh -c "'$X' info p2.zso | grep -q 'format	zso' && '$X' info p2.zso | grep -q 'platform	ps2'"
"$X" compress -j 1 p2.iso a.zso; "$X" compress -j 8 p2.iso b.zso
check "the same file with 1 and 8 threads" cmp -s a.zso b.zso
"$X" compress -b 16384 p2.iso c.zso
check "frames of 16 KiB: PCSX2's reading" test "$(zso_sha c.zso)" = "$P_SHA"
head -c 3000001 p2.iso > odd.iso
"$X" compress odd.iso odd.zso; "$X" decompress odd.zso odd2.iso
check "a size that isn't whole frames" cmp -s odd.iso odd2.iso
"$X" compress p2.iso p2.cso
check "a .cso of the same image is still Deflate" test "$(head -c 4 p2.cso)" = CISO
check "compressing a ZSO is refused" not "$X" compress p2.zso x.cso
cp p2.zso broken.zso
at="$(python3 -I -c 'import struct,sys; d=open(sys.argv[1],"rb").read(); i=struct.unpack_from("<I",d,24+30*4)[0]; assert not i>>31; print((i&0x7fffffff)+1)' p2.zso)"
head -c 64 /dev/zero | tr '\0' '\377' | dd of=broken.zso bs=1 seek="$at" conv=notrunc 2>/dev/null
check "a damaged compressed frame fails verify" not "$X" verify broken.zso
check "and decompress" not "$X" decompress broken.zso broken.iso

echo "== disc.sh"
mkdisc p1.iso 600 2 ps1
mkdisc pp.iso 3000 3 psp
mkdir d; cp p2.iso d/PS2.iso; cp p1.iso d/PS1.iso; cp pp.iso d/PSP.iso
"$SH" zso d > log.txt
check "zso: the PS2 and PSP discs made, the PS1 one skipped" grep -q '^2 made, 1 skipped, 0 failed' log.txt
check "zso: the originals kept" test -f d/PS2.iso -a -f d/PSP.iso
check "zso: the same as csotool's" cmp -s d/PS2.zso p2.zso
check "zso: PCSX2 reads the PSP one" test "$(zso_sha d/PSP.zso)" = "$(sha pp.iso)"
"$SH" cso d > log.txt
check "cso still takes only the PSP disc" grep -q '^1 made, 2 skipped, 0 failed' log.txt
mkdir e; mv d/PS2.zso e/
"$SH" compress e > log.txt
check "compress a ZSO: to CHD" grep -q '^1 compressed, 0 skipped, 0 failed' log.txt
check "a 24 MB PS2 disc: a CD CHD" test "$("$C" info e/PS2.chd | awk -F'\t' '$1 == "kind" { print $2 }')" = cd
"$C" extract e/PS2.chd ex.iso
check "its CHD is the exact disc" cmp -s ex.iso p2.iso
"$SH" zso e > log.txt
check "zso from a CD CHD" grep -q '^1 made' log.txt
check "zso from a CHD: the same file" cmp -s e/PS2.zso p2.zso
check "no temporary file left" test "$(ls e)" = "$(printf 'PS2.chd\nPS2.zso')"
mkdir f; cp p2.zso f/Game.zso
"$SH" compress --dvd f > /dev/null
check "--dvd: a DVD CHD" test "$("$C" info f/Game.chd | awk -F'\t' '$1 == "kind" { print $2 }')" = dvd
mkdir g; cp p2.zso g/Game.zso
check "info" sh -c "'$SH' info g/Game.zso | grep -q 'format	zso'"
check "verify" "$SH" verify g/Game.zso
"$SH" decompress g > log.txt
check "decompress: the exact disc, the .zso gone" sh -c 'grep -q "^1 decompressed" log.txt && cmp -s g/Game.iso p2.iso && ! test -e g/Game.zso'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
