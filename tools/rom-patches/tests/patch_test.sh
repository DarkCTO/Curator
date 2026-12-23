#!/usr/bin/env bash
# tests/patch_test.sh - the ROM patch tool on random bytes and patches
# made here (some by hand, byte by byte, from the format specs): no game
# data. Everything happens in a temp folder; HOME and XDG_* point there.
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
has() { grep -qF -- "$2" "$1"; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to build the test zips"; exit 0; }
PL="$T/lib/patch.pl"; SH="$T/patch.sh"
crc() { cksum -a crc32b "$1" | awk '{ printf "%08x", $1 }'; }
sha() { sha1sum < "$1" | cut -d" " -f1; }
mkzip() { python3 -I - "$@" <<'EOF'
import sys, zipfile
a = sys.argv[1:]
with zipfile.ZipFile(a[0], "w", zipfile.ZIP_DEFLATED) as z:
    for i in range(1, len(a), 2): z.write(a[i], a[i + 1])
EOF
}
cd "$W"

# the files: a ROM, a longer and a shorter changed copy
head -c 1048576 /dev/urandom > rom.bin
cp rom.bin grown.bin; printf 'HELLO' | dd of=grown.bin bs=1 seek=1000 conv=notrunc 2>/dev/null
head -c 70000 /dev/zero | dd of=grown.bin bs=1 seek=5000 conv=notrunc 2>/dev/null; head -c 3000 /dev/urandom >> grown.bin
head -c 600000 rom.bin > short.bin; printf 'X' | dd of=short.bin bs=1 seek=7 conv=notrunc 2>/dev/null

echo "== made and applied (lib/patch.pl)"
for t in grown short; do for f in ips ups bps; do
    perl "$PL" create rom.bin $t.bin $t.$f && perl "$PL" apply rom.bin $t.$f out > /dev/null
    check "$f: original -> $t" cmp -s out $t.bin
done; done
check "IPS: a long run of one byte is one run record" [ "$(stat -c %s grown.ips)" -lt 4000 ]
check "IPS: a shorter file: the cut length after EOF" [ "$(tail -c 6 short.ips | od -An -tx1 | tr -d ' \n')" = "454f46$(printf '%06x' 600000)" ]
perl "$PL" apply grown.bin grown.ups back > "$W/o"
check "UPS: given its result, it gives the original back" cmp -s back rom.bin && has "$W/o" "APPLIED ups reverse"
perl "$PL" apply short.bin grown.bps x > /dev/null 2> "$W/e"
check "BPS: another ROM is refused (exit 2), with what it wants" [ $? -eq 2 ] && has "$W/e" "it wants 1048576 bytes, CRC32 $(crc rom.bin)"
cp grown.bps broken.bps; printf 'Z' | dd of=broken.bps bs=1 seek=20 conv=notrunc 2>/dev/null
perl "$PL" apply rom.bin broken.bps x > /dev/null 2> "$W/e"
check "a damaged patch is refused (exit 3)" [ $? -eq 3 ] && has "$W/e" "own checksum"
printf 'nothing' > none.ips
perl "$PL" apply rom.bin none.ips x > /dev/null 2>&1
check "not a patch (exit 3)" [ $? -eq 3 ]

# by hand, from the specs
printf 'ABCDEFGH' > src8
perl -MCompress::Raw::Zlib -e '
    sub v { my $d = shift; my $o = ""; while (1) { my $x = $d & 0x7f; $d >>= 7; if (!$d) { $o .= chr(0x80 | $x); last } $o .= chr($x); $d-- } $o }
    my $p = "BPS1" . v(8) . v(12) . v(0)
        . v(((4 - 1) << 2) | 2) . v(4 << 1)          # source copy: 4 bytes from offset 4 (EFGH)
        . v(((2 - 1) << 2) | 1) . "xy"               # target read: "xy"
        . v(((6 - 1) << 2) | 3) . v(4 << 1);         # target copy: 6 bytes from offset 4, overlapping
    $p .= pack("VV", Compress::Raw::Zlib::crc32("ABCDEFGH"), Compress::Raw::Zlib::crc32("EFGHxyxyxyxy"));
    $p .= pack("V", Compress::Raw::Zlib::crc32($p)); print $p' > hand.bps
perl "$PL" apply src8 hand.bps out8 > /dev/null
check "BPS by hand: source copy, target read, overlapping target copy" [ "$(cat out8)" = EFGHxyxyxyxy ]
# IPS by hand: a record, a run record, a record past the end
printf 'PATCH\x00\x00\x01\x00\x02hi\x00\x00\x04\x00\x00\x00\x03z\x00\x00\x0a\x00\x01!EOF' > hand.ips
perl "$PL" apply src8 hand.ips outi > /dev/null
check "IPS by hand: record, run, growing the file" [ "$(od -An -c outi | tr -s ' ' | tr -d '\n')" = " A h i D z z z H \\0 \\0 !" ]
perl -e 'binmode STDOUT; print "\0" x 4_600_000' > big0; cp big0 big1
printf 'Q' | dd of=big1 bs=1 seek=$((0x454F46)) conv=notrunc 2>/dev/null
perl "$PL" create big0 big1 eof.ips && perl "$PL" apply big0 eof.ips outb > /dev/null
check "IPS: a change at offset 0x454F46 (reads as EOF) still works" cmp -s outb big1

echo "== patch.sh"
mkdir -p lib/snes lib/nes lib/gb
cp rom.bin lib/gb/Game.gb
"$SH" apply lib/gb/Game.gb grown.bps > o 2>&1
check "apply: next to the ROM, named after the patch" cmp -s "lib/gb/Game [grown].gb" grown.bin && has o "checked against the patch's checksums"
"$SH" apply lib/gb/Game.gb grown.bps > o 2>&1
check "apply: nothing overwritten" [ $? -ne 0 ] && has o "already exists"
check "apply: the ROM itself unchanged" cmp -s lib/gb/Game.gb rom.bin
"$SH" apply -o "$W/multi/two.gb" lib/gb/Game.gb grown.bps hand.ips > o 2>&1
check "apply: several patches in turn, -o" [ -f multi/two.gb ] && has o "applied hand.ips (IPS"
echo "read me" > readme.txt; mkzip game.zip rom.bin "Game (USA).gb"; mkzip patch.zip grown.ups "Translation.ups" readme.txt "readme.txt"
"$SH" apply -o z.gb game.zip patch.zip > o 2>&1
check "apply: ROM and patch inside zips" cmp -s z.gb grown.bin
mkzip pack.zip grown.bps "A.bps" short.bps "B.bps"
"$SH" apply -o y.gb rom.bin pack.zip > o 2>&1
check "a pack of patches: asks which" [ $? -ne 0 ] && has o "name the one to use"
"$SH" apply -o y.gb rom.bin "pack.zip#B.bps" > o 2>&1
check "... and takes the one named" cmp -s y.gb short.bin
# headers
{ head -c 512 /dev/zero; cat rom.bin; } > lib/snes/Headered.sfc
"$SH" apply -o s.sfc lib/snes/Headered.sfc grown.bps > o 2>&1
check "a copier header the patch doesn't expect: patched without it, left off" cmp -s s.sfc grown.bin && has o "512-byte header"
{ printf 'NES\x1a\x08\x00\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00'; cat rom.bin; } > lib/nes/Game.nes
"$SH" apply -o n.nes lib/nes/Game.nes grown.bps > o 2>&1
check "an iNES header the patch doesn't expect: put back on the result" [ "$(head -c 4 n.nes)" = $'NES\x1a' ] && cmp -s <(tail -c +17 n.nes) grown.bin
"$SH" apply -o u.sfc --unheadered lib/snes/Headered.sfc grown.ips > o 2>&1
check "--unheadered: an IPS for the headerless ROM" cmp -s u.sfc grown.bin
"$SH" apply -o w.gb short.bin grown.bps > o 2>&1
check "the wrong ROM: refused, exit 2" [ $? -eq 2 ] && has o "not the ROM this patch is for"

echo "== info, find"
mkdir -p "$XDG_DATA_HOME/curator/cartridges/test"
printf '%s\t%s\tsha\tmd5\tTest Game (USA)\tTest Game (USA).gb\tUSA\n' "$(crc rom.bin)" 1048576 > "$XDG_DATA_HOME/curator/cartridges/test/test-index.tsv"
"$SH" info grown.bps > o 2>&1
check "info: the ROM it's for, by No-Intro name" has o "For:     1048576 bytes, CRC32 $(crc rom.bin) - Test Game (USA) (No-Intro)" && has o "Makes:   1051576 bytes"
"$SH" info grown.ips > o 2>&1
check "info: IPS has no checksums" has o "no checksums"
mkdir -p lib/zips; mkzip "lib/zips/In Zip.zip" rom.bin "In Zip.gb"; cp short.bin lib/gb/other.gb
"$SH" find grown.bps lib > o 2>&1
check "find: loose, zipped, and behind a header" has o "found: lib/gb/Game.gb" && has o "found: lib/zips/In Zip.zip#In Zip.gb" && has o "found: lib/snes/Headered.sfc (with a 512-byte header" && has o "found: lib/nes/Game.nes (with a 16-byte header"
check "find: not the others" not has o "other.gb"
"$SH" find grown.ips lib > o 2>&1
check "find: an IPS can't be looked up" [ $? -ne 0 ] && has o "no checksums"

echo "== batch"
B="$W/batch"; mkdir -p "$B/roms/snes" "$B/roms/zips" "$B/p/sub" "$B/x"
head -c 262144 /dev/urandom > "$B/x/A.bin"; head -c 131072 /dev/urandom > "$B/x/B.bin"; head -c 65536 /dev/urandom > "$B/x/C.bin"
for g in A B C; do cp "$B/x/$g.bin" "$B/x/$g.mod"; printf 'PATCHED %s' "$g" | dd of="$B/x/$g.mod" bs=1 seek=100 conv=notrunc 2>/dev/null; done
cp "$B/x/A.bin" "$B/roms/a.gb"
{ head -c 512 /dev/zero; cat "$B/x/B.bin"; } > "$B/roms/snes/b.sfc"
mkzip "$B/roms/zips/c.zip" "$B/x/C.bin" "C (USA).gb"
printf 'not a rom\n' > "$B/roms/notes.txt"
perl "$PL" create "$B/x/A.bin" "$B/x/A.mod" "$B/p/a.bps"                          # BPS: names its ROM itself
perl "$PL" create "$B/x/B.bin" "$B/x/B.mod" "$B/x/b.ips"                          # IPS + romhacking.net readme
printf 'B Hack\r\n\r\nROM / ISO Information:\r\nDatabase match: B Game (USA)\r\nDatabase: No-Intro: Test\r\nFile/ROM SHA-1: %s\r\nFile/ROM CRC32: %s\r\n' \
    "$(sha "$B/x/B.bin")" "$(crc "$B/x/B.bin" | tr a-f A-F)" > "$B/x/readme.txt"
mkzip "$B/p/B Hack v1.zip" "$B/x/b.ips" "b.ips" "$B/x/readme.txt" "Readme.txt"
perl "$PL" create "$B/x/C.bin" "$B/x/C.mod" "$B/x/c.ips"                          # IPS, readme names the game only
printf 'Database match: C Game (USA)\n' > "$B/x/c.txt"
mkzip "$B/p/sub/C Translation.zip" "$B/x/c.ips" "c.ips" "$B/x/c.txt" "c.txt"
printf '%s\t65536\tsha\tmd5\tC Game (USA)\tC Game (USA).gb\tUSA\n' "$(crc "$B/x/C.bin")" > "$XDG_DATA_HOME/curator/cartridges/test/c-index.tsv"
cp "$B/x/c.ips" "$B/p/d.ips"; printf 'MD5: %s\n' "0123456789abcdef0123456789abcdef" > "$B/p/d.txt"   # its ROM isn't there
cp "$B/x/c.ips" "$B/p/e.ips"                                                       # nothing says which ROM
mkzip "$B/p/Variants.zip" "$B/x/b.ips" "Headered.ips" "$B/x/c.ips" "Unheadered.ips" "$B/x/readme.txt" "readme.txt"
head -c 40960 /dev/urandom > "$B/x/D.bin"; cp "$B/x/D.bin" "$B/x/D.mod"; printf 'D' | dd of="$B/x/D.mod" bs=1 seek=9 conv=notrunc 2>/dev/null
{ printf 'NES\x1a\x02\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'; cat "$B/x/D.bin"; } > "$B/x/D.nes"
mkzip "$B/roms/zips/d.zip" "$B/x/D.nes" "D (Japan).nes"
perl "$PL" create "$B/x/D.bin" "$B/x/D.mod" "$B/p/D Fix.bps"                    # BPS for the headerless data, ROM zipped with its header
"$SH" batch -n --roms "$B/roms" "$B/p" > o 2>&1
check "batch -n: says what it would do, makes nothing" has o "4 to apply, 0 there already, 1 without their ROM, 3 skipped" && [ -z "$(find "$B/roms" -name "*\[*")" ]
"$SH" batch --roms "$B/roms" "$B/p" > o 2>&1
check "BPS: its ROM found by the patch's own checksum" cmp -s "$B/roms/a [a].gb" "$B/x/A.mod"
check "IPS: its ROM found by the readme's checksum, headered copy patched without the header" cmp -s "$B/roms/snes/b [B Hack v1].sfc" "$B/x/B.mod"
check "IPS: its ROM found by the readme's No-Intro name, inside a zip" cmp -s "$B/roms/zips/C (USA) [C Translation].gb" "$B/x/C.mod"
check "a zipped ROM unpacked when only its headerless data matches: iNES header kept" [ "$(head -c 4 "$B/roms/zips/D (Japan) [D Fix].nes")" = $'NES\x1a' ] && cmp -s <(tail -c +17 "$B/roms/zips/D (Japan) [D Fix].nes") "$B/x/D.mod"
check "a readme's hash with no ROM: said so" has o "no ROM: $B/p/d.ips (wants md5 0123456789abcdef0123456789abcdef)"
check "an IPS naming no ROM: skipped, said why" has o "skip: $B/p/e.ips: IPS with no ROM named"
check "several IPS variants sharing a readme: skipped, said why" has o "Variants.zip" && has o "pick one with apply"
check "the ROMs themselves unchanged" cmp -s "$B/roms/a.gb" "$B/x/A.bin" && cmp -s "$B/roms/snes/b.sfc" <(head -c 512 /dev/zero; cat "$B/x/B.bin")
"$SH" batch --roms "$B/roms" --out-dir "$B/out" "$B/p/a.bps" > o 2>&1
check "--out-dir: the copies go there" cmp -s "$B/out/a [a].gb" "$B/x/A.mod"
"$SH" batch --roms "$B/roms" "$B/p" > o 2>&1
check "again: what's there already is skipped" has o "0 applied, 4 there already"

echo "== create"
"$SH" create rom.bin grown.bin made.bps > o 2>&1
check "create: checked by applying it" [ -f made.bps ] && has o "checked: it turns rom.bin into grown.bin"
"$SH" create rom.bin grown.bin made.bps > o 2>&1
check "create: nothing overwritten" [ $? -ne 0 ]
"$SH" create rom.bin grown.bin made.xyz > o 2>&1
check "create: the format from the name" [ $? -ne 0 ] && has o ".ips, .ups or .bps"
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
