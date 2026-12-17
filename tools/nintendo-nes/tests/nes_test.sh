#!/usr/bin/env bash
# tests/nes_test.sh - tests the NES tool on synthetic ROMs (random bytes
# behind hand-made headers) and a synthetic No-Intro list: no game data.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" NES_DATA_DIR="$W/data" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/xdg" XDG_CACHE_HOME="$W/cache"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR
export NES_DAT_AUTO=0 NES_DAT_URL="file:///nonexistent"   # (turned on below, with a local list)
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to build the test zips"; exit 0; }
source "$T/lib/nes.sh"

# hdr <hex of the 16 header bytes> > file
hdr() { printf '%s' "$1" | xxd -r -p; }
G="$W/games"; mkdir -p "$G/sub" "$W/src"
# game A: NES 2.0, mapper 3.2, 2 x 16K PRG, 4 x 8K CHR, vertical
head -c $((32768 + 32768)) /dev/urandom > "$W/src/a.bin"
# (NES 2.0: byte 7 = 0x08; byte 8 = 0x20, submapper 2)
{ hdr 4e45531a02043108200000000000000000 | head -c 16; } > "$W/src/a.hdr"
cat "$W/src/a.hdr" "$W/src/a.bin" > "$W/src/Game A (USA).nes"
# game B: iNES 1.0, mapper 1 with battery, 8 x 16K PRG, no CHR (CHR RAM), PAL
head -c $((8 * 16384)) /dev/urandom > "$W/src/b.bin"
hdr 4e45531a08001200000100000000000000 | head -c 16 > "$W/src/b.hdr"
cat "$W/src/b.hdr" "$W/src/b.bin" > "$W/src/Game B (Europe).nes"
crc() { nes_crc "$1"; }
sha() { sha1sum < "$1" | cut -d' ' -f1; }
md5() { md5sum < "$1" | cut -d' ' -f1; }
mkdir -p "$W/datsrc"
{
    printf 'clrmamepro (\n\tname "Nintendo - Nintendo Entertainment System"\n\tversion "2099.01.01"\n)\n\n'
    for g in "Game A (USA)" "Game B (Europe)"; do
        f="$W/src/$g.nes"; tail -c +17 "$f" > "$W/datsrc/unh"
        printf 'game (\n\tname "%s"\n\tregion "%s"\n\trom ( name "%s.nes" size %s crc %s md5 %s sha1 %s )\n)\n' \
            "$g" "${g##*(}" "$g" "$(stat -c %s "$f")" "$(crc "$f" | tr a-f A-F)" "$(md5 "$f" | tr a-f A-F)" "$(sha "$f" | tr a-f A-F)"
        printf 'game (\n\tname "%s"\n\tregion "x"\n\trom ( name "%s.unh" size %s crc %s md5 %s sha1 %s )\n)\n' \
            "$g" "$g" "$(stat -c %s "$W/datsrc/unh")" "$(crc "$W/datsrc/unh" | tr a-f A-F)" "$(md5 "$W/datsrc/unh")" "$(sha "$W/datsrc/unh")"
    done
    for ((i = 0; i < 120; i++)); do printf 'game (\n\tname "Filler %s"\n\trom ( name "Filler %s.nes" size 16 crc %08X )\n)\n' "$i" "$i" "$i"; done
} > "$W/test.dat"

# the library
cp "$W/src/Game A (USA).nes" "$G/a-renamed.nes"                         # verified, wrong name
python3 -I - "$W/src/Game B (Europe).nes" "$G/sub/b.zip" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as z: z.write(sys.argv[1], "Game B (Europe).nes")
EOF
{ hdr 4e45531a020431000000000000000000 | head -c 16; cat "$W/src/a.bin"; } > "$G/Game A (bad header).nes"   # header differs
cp "$W/src/a.bin" "$G/Game A headerless.nes"                             # no header
{ hdr 4e45531a01010000000000000000000000 | head -c 16; head -c 24576 /dev/urandom; } > "$G/Homebrew.nes"     # unknown
{ hdr 4e45531a0101f0f000000000446973 | head -c 16; head -c 24576 /dev/urandom; } > "$G/Dirty.nes"           # DiskDude-style junk
python3 -I - "$W/src/Game A (USA).nes" "$W/src/Game B (Europe).nes" "$G/two.zip" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[3], "w") as z:
    z.write(sys.argv[1], "Game A (USA).nes"); z.write(sys.argv[2], "Game B (Europe).nes")
EOF
echo "not a rom" > "$G/readme.txt"

echo "== headers"
check "NES 2.0: format, mapper, submapper, sizes" \
    [ "$(nes_header "$W/src/Game A (USA).nes" | grep -E '^(FORMAT|MAPPER|SUBMAPPER|PRG|CHR|MIRRORING)=' | tr '\n' ' ')" = "FORMAT=NES 2.0 MAPPER=3 SUBMAPPER=2 PRG=32768 CHR=32768 MIRRORING=vertical " ]
check "iNES: battery, PAL, CHR RAM, mapper from both nibbles" \
    [ "$(nes_header "$W/src/Game B (Europe).nes" | grep -E '^(FORMAT|MAPPER|CHR|BATTERY|TV)=' | tr '\n' ' ')" = "FORMAT=iNES MAPPER=1 CHR=0 BATTERY=1 TV=PAL " ]
check "iNES with junk in bytes 12-15: flagged, mapper's high nibble ignored" \
    [ "$(nes_header "$G/Dirty.nes" | grep -E '^(MAPPER|DIRTY)=' | tr '\n' ' ')" = "MAPPER=15 DIRTY=1 " ]
check "no header: unknown format" [ "$(nes_header "$G/Game A headerless.nes" | head -n1)" = "FORMAT=unknown" ]

echo "== without the No-Intro list"
"$T/nes-scan.sh" --curator "$G" > "$W/s0" 2>&1
check "scan works, games unverified" has "$W/s0" "not verified"
"$T/nes-rename.sh" -n "$G" > "$W/r0" 2>&1
check "rename refuses without the list" [ $? -ne 0 ] && has "$W/r0" "nes-dat.sh update"

echo "== the No-Intro list"
printf 'not a dat\n' > "$W/bad.dat"
"$T/nes-dat.sh" import "$W/bad.dat" > "$W/d" 2>&1
check "import refuses a file that isn't a DAT" [ $? -ne 0 ] && [ ! -e "$NES_DATA_DIR/nes.dat" ]
"$T/nes-dat.sh" import "$W/test.dat" > "$W/d" 2>&1
check "import installs it and builds the index" [ $? -eq 0 ] && has "$W/d" "2099.01.01" && [ -s "$NES_DATA_DIR/nes-index.tsv" ]
NES_DAT_URL="file://$W/test.dat" "$T/nes-dat.sh" update > "$W/d" 2>&1
check "update: already up to date" has "$W/d" "Already up to date"
"$T/nes-dat.sh" status > "$W/d" 2>&1
check "status" has "$W/d" "2099.01.01, 124 ROM entries"

echo "== scan"
"$T/nes-scan.sh" --tsv "$G" > "$W/tsv" 2>&1
st() { awk -F'\t' -v p="$1" -v i="$2" '$1 == p && $2 == i { print $8 }' "$W/tsv"; }
check "verified (loose file, any name)" [ "$(st "$G/a-renamed.nes" "")" = verified ]
check "verified (inside a zip, without unpacking to disk)" [ "$(st "$G/sub/b.zip" "Game B (Europe).nes")" = verified ]
check "header differs" [ "$(st "$G/Game A (bad header).nes" "")" = "header differs" ]
check "no header" [ "$(st "$G/Game A headerless.nes" "")" = "no header" ]
check "unknown dump" [ "$(st "$G/Homebrew.nes" "")" = unknown ]
check "a zip with two ROMs: both read" [ "$(grep -c "^$G/two.zip	" "$W/tsv")" -eq 2 ]
check "other files ignored" not has "$W/tsv" readme.txt
"$T/nes-scan.sh" --curator "$G" > "$W/cur" 2>&1
A_ID="nes-$(crc "$W/src/a.bin")"
check "copies of the same game data are one game, named from No-Intro" \
    grep -qxF "$(printf 'GROUP\t%s\tGame A (USA)\tNo-Intro verified, mapper 3 (CNROM), 4 copies' "$A_ID")" "$W/cur"
check "the best copy is listed first" [ "$(awk -F'\t' -v g="$A_ID" '$1 == "FILE" && $2 == g { print $4; exit }' "$W/cur" | cut -d';' -f1)" = verified ]
check "a wrongly named file shows its No-Intro name" has "$W/cur" "(No-Intro name: Game A (USA).nes)"

echo "== check"
"$T/nes-check.sh" "$G/sub/b.zip" > "$W/c" 2>&1; rc=$?
check "check: verified exits 0" [ "$rc" -eq 0 ]
check "check: header details" has "$W/c" "Mapper:     1 (MMC1 (SxROM))" && has "$W/c" "CHR ROM:    none (CHR RAM)" && has "$W/c" "Battery:    yes (saves)" && has "$W/c" "TV system:  PAL"
check "check: checksums with and without the header" has "$W/c" "SHA-1:      $(sha "$W/src/Game B (Europe).nes")" && has "$W/c" "    CRC32:    $(crc "$W/src/b.bin")"
check "check: game and region from No-Intro" has "$W/c" "Game:       Game B (Europe)" && has "$W/c" "Region:     Europe)"
"$T/nes-check.sh" "$G/Game A (bad header).nes" > "$W/c" 2>&1; rc=$?
check "check: header differs exits 1, says so" [ "$rc" -eq 1 ] && has "$W/c" "header differs"
"$T/nes-check.sh" "$G/Homebrew.nes" > "$W/c" 2>&1
check "check: unknown dump" has "$W/c" "not in the list"
"$T/nes-check.sh" "$G/readme.txt" > "$W/c" 2>&1
check "check: not a ROM" [ $? -eq 1 ] && has "$W/c" "Not a NES ROM"

echo "== rename"
before="$(cd "$G" && find . -type f | sort)"
"$T/nes-rename.sh" -n "$G" > "$W/r" 2>&1
check "dry run changes nothing" [ "$(cd "$G" && find . -type f | sort)" = "$before" ]
check "dry run: a wrongly named file" has "$W/r" "would rename: a-renamed.nes -> Game A (USA).nes"
check "dry run: an archive keeps its extension" has "$W/r" "would rename: b.zip -> Game B (Europe).zip"
check "unknown dumps and multi-ROM archives skipped" has "$W/r" "skip (not in No-Intro): $G/Homebrew.nes" && has "$W/r" "skip (holds 2 ROMs): $G/two.zip"
"$T/nes-rename.sh" "$G" > "$W/r" 2>&1
check "renamed" [ -f "$G/Game A (USA).nes" ] && [ -f "$G/sub/Game B (Europe).zip" ] && [ ! -e "$G/a-renamed.nes" ]
check "contents unchanged" cmp -s "$G/Game A (USA).nes" "$W/src/Game A (USA).nes"
check "a name already taken: skipped, nothing overwritten" has "$W/r" "already exists" && [ -f "$G/Game A (bad header).nes" ]
"$T/nes-rename.sh" "$G" > "$W/r" 2>&1
check "second run: nothing to rename" has "$W/r" "0 renamed"

echo "== tui.sh (non-interactive)"
bash "$T/tui.sh" --scan "$G" > "$W/t" 2>&1
check "--scan is the Curator scan" grep -q "^GROUP	$A_ID	Game A (USA)	" "$W/t"
CURATOR_GAMES_DIR="$G" bash "$T/tui.sh" --games-dir > "$W/t"
check "--games-dir: Curator's games folder by default" [ "$(cat "$W/t")" = "$G" ]

M="$W/main"; mkdir -p "$M/Nes" "$M/snes"
cp "$W/src/Game A (USA).nes" "$M/Nes/"; cp "$W/src/Game B (Europe).nes" "$M/snes/stray.nes"
CURATOR_GAMES_DIR="$M" bash "$T/tui.sh" --games-dir > "$W/t"
check "--games-dir: a main ROM folder narrows to its nes subfolder" [ "$(cat "$W/t")" = "$M/Nes" ]
bash "$T/tui.sh" --scan "$M" > "$W/t" 2>&1
check "--scan of a main ROM folder: only its nes subfolder" grep -q "	$M/Nes/" "$W/t" && not grep -q "$M/snes" "$W/t"
mkdir -p "$W/xdg/curator/nes"; printf 'x' > "$W/xdg/curator/nes/nes.dat"
( unset NES_DATA_DIR; export XDG_DATA_HOME="$W/xdg"; source "$T/lib/nes.sh" )
check "the list moves from the old tool name's folder (nes) to nintendo-nes" [ -f "$W/xdg/curator/nintendo-nes/nes.dat" ] && [ ! -e "$W/xdg/curator/nes" ]
echo "== the newest list before verifying"
AD="$W/autodata"; V="$W/served.dat"
sed 's/version "2099.01.01"/version "2099.01.02"/' "$W/test.dat" > "$V"
au() { NES_DAT_AUTO=1 NES_DATA_DIR="$AD" NES_DAT_URL="file://$V" "$@"; }
au "$T/nes-scan.sh" --tsv "$G" > "$W/a" 2> "$W/ae"
check "no list yet: the scan gets it first, then verifies" has "$W/ae" "list updated: 2099.01.02" && grep -q $'\tverified\t' "$W/a"
sed 's/version "2099.01.01"/version "2099.01.03"/' "$W/test.dat" > "$V"
au "$T/nes-scan.sh" --tsv "$G" > /dev/null 2> "$W/ae"
check "checked at most every 10 minutes" not has "$W/ae" "updated" && [ "$(NES_DATA_DIR="$AD" bash -c 'source "$1/lib/nes.sh"; nes_dat_version' _ "$T")" = 2099.01.02 ]
rm -f "$AD/.checked"
au "$T/nes-check.sh" "$G/Homebrew.nes" > /dev/null 2> "$W/ae"
check "a newer list replaces the old one before checking" has "$W/ae" "list updated: 2099.01.02 -> 2099.01.03"
rm -f "$AD/.checked"
au "$T/nes-scan.sh" --tsv "$G" > /dev/null 2> "$W/ae"
check "unchanged: nothing said" [ ! -s "$W/ae" ]
rm -f "$AD/.checked"
NES_DAT_AUTO=1 NES_DATA_DIR="$AD" NES_DAT_URL="file://$W/gone.dat" "$T/nes-scan.sh" --tsv "$G" > "$W/a" 2> "$W/ae"
check "offline: says so, verifies with the list it has" has "$W/ae" "couldn't check" && grep -q $'\tverified\t' "$W/a"
NES_DATA_DIR="$AD" "$T/nes-dat.sh" import "$W/test.dat" > /dev/null 2>&1
rm -f "$AD/.checked"
au "$T/nes-scan.sh" --tsv "$G" > /dev/null 2> "$W/ae"
check "a list you imported isn't replaced by itself" not has "$W/ae" "updated" && [ "$(NES_DATA_DIR="$AD" bash -c 'source "$1/lib/nes.sh"; nes_dat_version' _ "$T")" = 2099.01.01 ]
au "$T/nes-dat.sh" update > "$W/ae" 2>&1
check "... but update does" [ "$(NES_DATA_DIR="$AD" bash -c 'source "$1/lib/nes.sh"; nes_dat_version' _ "$T")" = 2099.01.03 ]
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
