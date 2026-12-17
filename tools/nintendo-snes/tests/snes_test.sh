#!/usr/bin/env bash
# tests/snes_test.sh - tests the SNES tool on synthetic ROMs (random bytes
# behind a hand-made cartridge header) and a synthetic No-Intro list: no
# game data.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" SNES_DATA_DIR="$W/data" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/xdg" XDG_CACHE_HOME="$W/cache"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR
export SNES_DAT_AUTO=0 SNES_DAT_URL="file:///nonexistent"   # (turned on below, with a local list)
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to build the test ROMs"; exit 0; }
source "$T/lib/snes.sh"

# mkrom <out> <size> <header offset> <title> <map mode> <rom type> <rom size n> <ram size n> <country> [bad]
# random data with a cartridge header whose checksum is right (or wrong with "bad")
mkrom() {
    python3 -I - "$@" <<'EOF'
import sys, os
out, size, at, title, mm, rt, rs, ram, country = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5], 16), int(sys.argv[6], 16), int(sys.argv[7]), int(sys.argv[8]), int(sys.argv[9])
bad = len(sys.argv) > 10
d = bytearray(os.urandom(size))
h = title.encode().ljust(21, b' ')[:21] + bytes([mm, rt, rs, ram, country, 0x01, 0x02]) + b'\xff\xff\x00\x00'
d[at:at + 32] = h
# the checksum with the header holding $FFFF/$0000 is the final one too
# (complement + checksum always add up to $1FE)
base = 1
while base * 2 <= size: base *= 2
rem = size - base
s = sum(d[:base]) + (sum(d[base:]) * (base // rem) if rem else 0)
s &= 0xFFFF
if bad: s ^= 0x1234
c = s ^ 0xFFFF
d[at + 28:at + 32] = bytes([c & 0xFF, c >> 8, s & 0xFF, s >> 8])
open(out, 'wb').write(d)
EOF
}
mkzip() {   # mkzip <zip> <file> <name in zip> [<file> <name>...]
    python3 -I - "$@" <<'EOF'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED)
a = sys.argv[2:]
for i in range(0, len(a), 2): z.write(a[i], a[i + 1])
z.close()
EOF
}
G="$W/games"; mkdir -p "$G/sub" "$W/src"
mkrom "$W/src/Game A (USA).sfc" 262144 32704 "GAME A" 20 02 8 1 1                 # LoROM, battery, 256K
mkrom "$W/src/Game B (Europe).sfc" 1572864 65472 "GAME B HIROM" 31 35 11 3 2         # HiROM FastROM SA-1, 1.5M (mirrored)
mkrom "$W/src/Hack.sfc" 262144 32704 "HACK" 20 00 8 0 1 bad                         # wrong checksum, not in the list
crc() { snes_crc "$1"; }
{
    printf 'clrmamepro (\n\tname "Nintendo - Super Nintendo Entertainment System"\n\tversion "2099.01.01"\n)\n\n'
    for g in "Game A (USA)" "Game B (Europe)"; do
        f="$W/src/$g.sfc"
        printf 'game (\n\tname "%s"\n\tregion "%s"\n\trom ( name "%s.sfc" size %s crc %s md5 %s sha1 %s )\n)\n' \
            "$g" "${g##*(}" "$g" "$(stat -c %s "$f")" "$(crc "$f" | tr a-f A-F)" "$(md5sum < "$f" | cut -c1-32)" "$(sha1sum < "$f" | cut -c1-40)"
    done
    for ((i = 0; i < 120; i++)); do printf 'game (\n\tname "Filler %s"\n\trom ( name "Filler %s.sfc" size 16 crc %08X )\n)\n' "$i" "$i" "$i"; done
} > "$W/test.dat"

# the library
cp "$W/src/Game A (USA).sfc" "$G/a-renamed.sfc"                                    # verified, wrong name
{ head -c 512 /dev/zero; cat "$W/src/Game A (USA).sfc"; } > "$G/Game A (copier).smc" # copier header
mkzip "$G/sub/b.zip" "$W/src/Game B (Europe).sfc" "Game B (Europe).sfc"            # verified in a zip
cp "$W/src/Hack.sfc" "$G/Hack.sfc"                                                  # unknown
mkzip "$G/two.zip" "$W/src/Game A (USA).sfc" "Game A (USA).sfc" "$W/src/Game B (Europe).sfc" "Game B (Europe).sfc"
echo "not a rom" > "$G/readme.txt"

echo "== cartridge headers"
check "LoROM: title, layout, chips, sizes, region" \
    [ "$(snes_header "$W/src/Game A (USA).sfc" | grep -E '^(LAYOUT|TITLE|SPEED|CHIP|ROMKB|RAMKB|REGION|TV)=' | tr '\n' ' ')" = "LAYOUT=LoROM TITLE=GAME A SPEED=SlowROM CHIP=ROM + RAM + battery ROMKB=256 RAMKB=2 REGION=USA TV=NTSC " ]
check "HiROM FastROM with an SA-1, PAL" \
    [ "$(snes_header "$W/src/Game B (Europe).sfc" | grep -E '^(LAYOUT|SPEED|CHIP|REGION|TV)=' | tr '\n' ' ')" = "LAYOUT=HiROM SPEED=FastROM CHIP=ROM + SA-1 + RAM + battery REGION=Europe TV=PAL " ]
check "checksum worked out, a ROM of 1.5M mirrored like the cartridge" \
    [ "$(snes_checksum "$W/src/Game B (Europe).sfc")" = "$(snes_header "$W/src/Game B (Europe).sfc" | sed -n 's/^CHECKSUM=//p')" ]
head -c 70000 /dev/urandom > "$W/noise.sfc"
check "random bytes: no header found" [ "$(snes_header "$W/noise.sfc" | head -n1)" = "FOUND=0" ]
check "copier header told by size" [ "$(snes_copier 262656)" = 1 ] && [ "$(snes_copier 262144)" = 0 ]

echo "== without the No-Intro list"
"$T/snes-scan.sh" --curator "$G" > "$W/s0" 2>&1
check "scan works, games unverified" has "$W/s0" "not verified"
"$T/snes-rename.sh" -n "$G" > "$W/r0" 2>&1
check "rename refuses without the list" [ $? -ne 0 ] && has "$W/r0" "snes-dat.sh update"

echo "== the No-Intro list"
printf 'not a dat\n' > "$W/bad.dat"
"$T/snes-dat.sh" import "$W/bad.dat" > "$W/d" 2>&1
check "import refuses a file that isn't a DAT" [ $? -ne 0 ] && [ ! -e "$SNES_DATA_DIR/snes.dat" ]
"$T/snes-dat.sh" import "$W/test.dat" > "$W/d" 2>&1
check "import installs it and builds the index" [ $? -eq 0 ] && has "$W/d" "2099.01.01" && [ -s "$SNES_DATA_DIR/snes-index.tsv" ]
"$T/snes-dat.sh" status > "$W/d" 2>&1
check "status names the version" has "$W/d" "2099.01.01"

echo "== scan"
"$T/snes-scan.sh" --tsv "$G" > "$W/t"
st() { awk -F'\t' -v f="$1" '$1 == f || ($1 "/" $2) == f { print $8 }' "$W/t" | head -n1; }
check "verified, under any name" [ "$(st "$G/a-renamed.sfc")" = verified ]
check "copier header: matched without it" [ "$(st "$G/Game A (copier).smc")" = "copier header" ]
check "verified inside a zip" [ "$(st "$G/sub/b.zip")" = verified ]
check "unknown dump" [ "$(st "$G/Hack.sfc")" = unknown ]
check "both ROMs of a two-ROM zip" [ "$(grep -c "^$G/two.zip" "$W/t")" -eq 2 ]
check "other files ignored" not grep -q readme "$W/t"
"$T/snes-scan.sh" --curator "$G" > "$W/c"
check "copies of one game grouped (data crc), named from No-Intro" \
    [ "$(grep -c "^GROUP	snes-$(crc "$W/src/Game A (USA).sfc")	Game A (USA)	No-Intro verified, LoROM, 3 copies$" "$W/c")" -eq 1 ]
check "chips in the summary" grep -q "^GROUP	.*	Game B (Europe)	No-Intro verified, HiROM, SA-1 + RAM + battery, 2 copies$" "$W/c"
check "the best copy first" [ "$(grep "^FILE	snes-$(crc "$W/src/Game A (USA).sfc")" "$W/c" | head -n1 | cut -f4 | cut -d';' -f1)" != "copier header" ]

echo "== check"
"$T/snes-check.sh" "$G/Game A (copier).smc" > "$W/k" 2>&1
check "check: copier header found, data checksums given" has "$W/k" "512-byte copier header" && has "$W/k" "Without the copier header:"
check "check: cartridge checksum matches" has "$W/k" "matches the header"
check "check: No-Intro game and name" has "$W/k" "Game:        Game A (USA)" && has "$W/k" "File name:   Game A (USA).sfc"
"$T/snes-check.sh" "$G/Game A (copier).smc" > /dev/null 2>&1
check "check: a copier-header copy isn't 'verified' (exit 1)" [ $? -eq 1 ]
"$T/snes-check.sh" "$G/Hack.sfc" > "$W/k" 2>&1
check "check: a wrong cartridge checksum reported" has "$W/k" "the header says"
check "check: not in the list" has "$W/k" "not in the list"
"$T/snes-check.sh" "$G/sub/b.zip" > "$W/k" 2>&1
check "check: a verified zip exits 0" [ $? -eq 0 ] && has "$W/k" "verified: the file is No-Intro's dump"

echo "== rename"
"$T/snes-rename.sh" -n "$G" > "$W/r" 2>&1
check "dry run: says what would be renamed" has "$W/r" "would rename: a-renamed.sfc -> Game A (USA).sfc"
check "dry run: nothing renamed" [ -e "$G/a-renamed.sfc" ]
"$T/snes-rename.sh" "$G" > "$W/r" 2>&1
check "verified loose ROM gets the No-Intro name" [ -e "$G/Game A (USA).sfc" ] && [ ! -e "$G/a-renamed.sfc" ]
check "a copier-header ROM keeps its extension (and the verified copy got the .sfc name)" [ -e "$G/Game A (USA).smc" ] && has "$W/r" "copier header"
check "a zip keeps its extension" [ -e "$G/sub/Game B (Europe).zip" ]
check "unknown and two-ROM zips skipped" [ -e "$G/Hack.sfc" ] && [ -e "$G/two.zip" ]
"$T/snes-rename.sh" "$G" > "$W/r" 2>&1
check "again: everything named right" has "$W/r" "0 renamed"
cp "$G/Game A (USA).sfc" "$G/another.sfc"
"$T/snes-rename.sh" "$G" > "$W/r" 2>&1
check "a taken name is never overwritten" [ -e "$G/another.sfc" ] && has "$W/r" "already exists"

echo "== Curator"
M="$W/main"; mkdir -p "$M/Snes" "$M/nes"; cp "$W/src/Game A (USA).sfc" "$M/Snes/"; cp "$W/src/Hack.sfc" "$M/nes/x.sfc"
bash "$T/tui.sh" --scan "$M" > "$W/t" 2>&1
check "--scan of a main ROM folder: only its snes subfolder" grep -q "	$M/Snes/" "$W/t" && not grep -q "$M/nes/" "$W/t"
CURATOR_GAMES_DIR="$M" bash "$T/tui.sh" --games-dir > "$W/t"
check "--games-dir: Curator's folder, narrowed to snes" [ "$(head -n1 "$W/t")" = "$M/Snes" ]
echo "== the newest list before verifying"
AD="$W/autodata"; V="$W/served.dat"
sed 's/version "2099.01.01"/version "2099.01.02"/' "$W/test.dat" > "$V"
au() { SNES_DAT_AUTO=1 SNES_DATA_DIR="$AD" SNES_DAT_URL="file://$V" "$@"; }
au "$T/snes-scan.sh" --tsv "$G" > "$W/a" 2> "$W/ae"
check "no list yet: the scan gets it first, then verifies" has "$W/ae" "list updated: 2099.01.02" && grep -q $'\tverified\t' "$W/a"
sed 's/version "2099.01.01"/version "2099.01.03"/' "$W/test.dat" > "$V"
au "$T/snes-scan.sh" --tsv "$G" > /dev/null 2> "$W/ae"
check "checked at most every 10 minutes" not has "$W/ae" "updated" && [ "$(SNES_DATA_DIR="$AD" bash -c 'source "$1/lib/snes.sh"; snes_dat_version' _ "$T")" = 2099.01.02 ]
rm -f "$AD/.checked"
au "$T/snes-check.sh" "$G/Hack.sfc" > /dev/null 2> "$W/ae"
check "a newer list replaces the old one before checking" has "$W/ae" "list updated: 2099.01.02 -> 2099.01.03"
rm -f "$AD/.checked"
au "$T/snes-scan.sh" --tsv "$G" > /dev/null 2> "$W/ae"
check "unchanged: nothing said" [ ! -s "$W/ae" ]
rm -f "$AD/.checked"
SNES_DAT_AUTO=1 SNES_DATA_DIR="$AD" SNES_DAT_URL="file://$W/gone.dat" "$T/snes-scan.sh" --tsv "$G" > "$W/a" 2> "$W/ae"
check "offline: says so, verifies with the list it has" has "$W/ae" "couldn't check" && grep -q $'\tverified\t' "$W/a"
SNES_DATA_DIR="$AD" "$T/snes-dat.sh" import "$W/test.dat" > /dev/null 2>&1
rm -f "$AD/.checked"
au "$T/snes-scan.sh" --tsv "$G" > /dev/null 2> "$W/ae"
check "a list you imported isn't replaced by itself" not has "$W/ae" "updated" && [ "$(SNES_DATA_DIR="$AD" bash -c 'source "$1/lib/snes.sh"; snes_dat_version' _ "$T")" = 2099.01.01 ]
au "$T/snes-dat.sh" update > "$W/ae" 2>&1
check "... but update does" [ "$(SNES_DATA_DIR="$AD" bash -c 'source "$1/lib/snes.sh"; snes_dat_version' _ "$T")" = 2099.01.03 ]
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
