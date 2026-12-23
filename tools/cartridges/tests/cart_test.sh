#!/usr/bin/env bash
# tests/cart_test.sh - tests the cartridges tool on synthetic ROMs (random
# bytes, hand-made headers) and synthetic No-Intro lists: no game data.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" CART_DATA_DIR="$W/data" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/xdg" XDG_CACHE_HOME="$W/cache" XDG_STATE_HOME="$W/state"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR CART_SYSTEM
export CART_DAT_AUTO=0 CART_DAT_BASE="file:///nonexistent" CURATOR_PROGRESS=
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to build the test zips"; exit 0; }
source "$T/lib/cart.sh"
crc() { cart_crc "$1"; }
sha() { sha1sum < "$1" | cut -d' ' -f1; }
md5() { md5sum < "$1" | cut -d' ' -f1; }
mkzip() {   # mkzip <zip> <file> <name inside> [<file> <name>]...
    python3 -I - "$@" <<'EOF'
import sys, zipfile
a = sys.argv[1:]
with zipfile.ZipFile(a[0], "w", zipfile.ZIP_DEFLATED) as z:
    for i in range(1, len(a), 2): z.write(a[i], a[i + 1])
EOF
}
# dat <DAT name> <file:name>... - a clrmamepro DAT listing those files
dat() {
    local name="$1" e f n; shift
    printf 'clrmamepro (\n\tname "%s"\n\tversion "2099.01.01"\n)\n\n' "$name"
    for e in "$@"; do
        f="${e%%:*}"; n="${e#*:}"
        printf 'game (\n\tname "%s"\n\tregion "%s"\n\trom ( name "%s" size %s crc %s md5 %s sha1 %s )\n)\n' \
            "${n%.*}" "$(printf '%s' "$n" | sed 's/^[^(]*(\([^)]*\)).*/\1/')" "$n" "$(stat -c %s "$f")" \
            "$(crc "$f" | tr a-f A-F)" "$(md5 "$f" | tr a-f A-F)" "$(sha "$f" | tr a-f A-F)"
    done
    for ((i = 0; i < 20; i++)); do printf 'game (\n\tname "Filler %s"\n\trom ( name "Filler %s.bin" size 16 crc %08X )\n)\n' "$i" "$i" "$i"; done
}

S="$W/src"; mkdir -p "$S"
# Game Boy: no header rule
head -c 32768 /dev/urandom > "$S/gb1.gb"; head -c 65536 /dev/urandom > "$S/gb2.gb"
# Lynx: a 64-byte LYNX header in front of the data No-Intro lists
head -c 131072 /dev/urandom > "$S/lynx.lyx"
{ printf 'LYNX\0\2\0\0\1\0'; printf 'TEST GAME'; head -c $((64 - 19)) /dev/zero; cat "$S/lynx.lyx"; } > "$S/lynx.lnx"
# N64: big-endian data, then byte-swapped and little-endian copies
{ printf '\x80\x37\x12\x40'; head -c $((1048576 - 4)) /dev/urandom; } > "$S/n64.z64"
cart_swap 2 < "$S/n64.z64" > "$S/n64.v64"; cart_swap 4 < "$S/n64.z64" > "$S/n64.n64"
# Mega Drive (genesis shares its list)
head -c 524288 /dev/urandom > "$S/md.md"
mkdir -p "$W/dats"
dat "Nintendo - Game Boy" "$S/gb1.gb:Game One (USA).gb" "$S/gb2.gb:Game Two (Japan) (Rev 1).gb" > "$W/dats/gb.dat"
dat "Atari - Atari Lynx" "$S/lynx.lyx:Lynx Game (USA, Europe).lyx" > "$W/dats/lynx.dat"
dat "Nintendo - Nintendo 64" "$S/n64.z64:N64 Game (USA).z64" > "$W/dats/n64.dat"
dat "Sega - Mega Drive - Genesis" "$S/md.md:Mega Game (World).md" > "$W/dats/md.dat"

echo "== the profiles"
check "30 systems, none of them NES/SNES (they have their own tools)" [ "$(cart_systems | wc -l)" -eq 30 ] && not grep -qE '^(nes|snes)	' "$T/systems.tsv"
check "every system is one other-systems knows" bash -c 'for s in $(cut -f1 "$1" | grep -v "^#"); do grep -q "^$s	" "$2" || { echo "$s"; exit 1; }; done' _ "$T/systems.tsv" "$T/../other-systems/systems.tsv"
( cart_use megadrive; echo "$CART_DATA" ) > "$W/p1"; ( cart_use genesis; echo "$CART_DATA" ) > "$W/p2"
check "megadrive and genesis share one list" cmp -s "$W/p1" "$W/p2"
check "an unknown system is refused" not bash -c 'source "$1/lib/cart.sh"; cart_use nosuch 2>/dev/null' _ "$T"
mkdir -p "$W/ROMS/GBA/sub"
check "the system from the folder name (any case, from a subfolder)" [ "$(cart_system_of "$W/ROMS/GBA/sub")" = gba ]
check "headers: Lynx" [ "$( (cart_use atarilynx; cart_format "$S/lynx.lnx") | tr '\n' ' ')" = "FORMAT=headered SKIP=64 NAME=TEST GAME " ]
( cart_use n64; cart_format "$S/n64.v64" | head -n1; cart_data_crc "$S/n64.n64" ) > "$W/p3"
check "N64: byte order seen, data put back in big-endian order" [ "$(cat "$W/p3")" = "FORMAT=byte-swapped"$'\n'"$(crc "$S/n64.z64")"$'\t'1048576 ]

echo "== the No-Intro lists"
printf 'not a dat\n' > "$W/bad.dat"
"$T/cart-dat.sh" --system gb import "$W/bad.dat" > "$W/d" 2>&1
check "import refuses a file that isn't a DAT" [ $? -ne 0 ]
"$T/cart-dat.sh" --system gb import "$W/dats/gb.dat" > "$W/d" 2>&1
check "import installs it and builds the index" [ $? -eq 0 ] && has "$W/d" "2099.01.01, 22 ROM entries"
for p in atarilynx:lynx n64:n64 genesis:md; do "$T/cart-dat.sh" --system "${p%%:*}" import "$W/dats/${p#*:}.dat" > /dev/null 2>&1; done
"$T/cart-dat.sh" status --all > "$W/d" 2>&1
check "status --all: installed and missing lists" grep -qE '^megadrive +Mega Drive.*2099.01.01' "$W/d" && grep -qE '^gba .*not installed' "$W/d"

echo "== the library"
L="$W/ROMS"; mkdir -p "$L/gb/sub" "$L/atarilynx" "$L/n64" "$L/megadrive" "$L/snes"
cp "$S/gb1.gb" "$L/gb/one.gb"                                         # verified, wrong name
mkzip "$L/gb/sub/two.zip" "$S/gb2.gb" "two.gb"                        # verified in a zip
head -c 16384 /dev/urandom > "$L/gb/Homebrew.gb"                      # unknown
mkzip "$L/gb/both.zip" "$S/gb1.gb" "Game One (USA).gb" "$S/gb2.gb" "x.gb"   # two ROMs
echo "not a rom" > "$L/gb/readme.txt"
cp "$S/lynx.lnx" "$L/atarilynx/lynx game.lnx"                         # header differs
cp "$S/lynx.lyx" "$L/atarilynx/Lynx Game (USA, Europe).lyx"           # verified
cp "$S/n64.z64" "$L/n64/a.z64"; cp "$S/n64.n64" "$L/n64/b.n64"; mkzip "$L/n64/c.zip" "$S/n64.v64" "c.v64"
cp "$S/md.md" "$L/megadrive/mega.md"
cp "$S/gb1.gb" "$L/snes/stray.gb"                                     # not a system of ours

echo "== scan"
"$T/cart-scan.sh" --tsv "$L/gb" > "$W/tsv" 2>&1
st() { awk -F'\t' -v p="$1" -v i="$2" '$1 == p && $2 == i { print $8 }' "$W/tsv"; }
check "the system from the folder name" [ "$(st "$L/gb/one.gb" "")" = verified ]
check "verified inside a zip" [ "$(st "$L/gb/sub/two.zip" "two.gb")" = verified ]
check "unknown dump" [ "$(st "$L/gb/Homebrew.gb" "")" = unknown ]
check "a zip with two ROMs: both read" [ "$(grep -c "^$L/gb/both.zip	" "$W/tsv")" -eq 2 ]
check "other files ignored" not has "$W/tsv" readme.txt
check "No-Intro's file name" [ "$(awk -F'\t' -v p="$L/gb/one.gb" '$1 == p { print $10 }' "$W/tsv")" = "Game One (USA).gb" ]
"$T/cart-scan.sh" --tsv "$L/atarilynx" > "$W/tsv" 2>&1
check "Lynx: headered copy, header differs, named with its own extension" \
    [ "$(st "$L/atarilynx/lynx game.lnx" "")" = "header differs" ] && grep -q $'\tLynx Game (USA, Europe).lnx$' "$W/tsv"
check "Lynx: the name in the header" grep -q $'\theadered\tTEST GAME\t' "$W/tsv"
check "Lynx: the headerless copy is verified" [ "$(st "$L/atarilynx/Lynx Game (USA, Europe).lyx" "")" = verified ]
"$T/cart-scan.sh" --tsv "$L/n64" > "$W/tsv" 2>&1
check "N64: .z64 verified, .n64 and zipped .v64 matched in another byte order" \
    [ "$(st "$L/n64/a.z64" ""):$(st "$L/n64/b.n64" ""):$(st "$L/n64/c.zip" c.v64)" = "verified:byte order differs:byte order differs" ]
"$T/cart-scan.sh" --tsv --system genesis "$L/megadrive" > "$W/tsv" 2>&1
check "--system overrides the folder; genesis uses the shared list" [ "$(st "$L/megadrive/mega.md" "")" = verified ]

"$T/cart-scan.sh" --curator "$L" > "$W/cur" 2>&1
GB1="gb/$(crc "$S/gb1.gb")"; N64="n64/$(crc "$S/n64.z64")"; LYNX="atarilynx/$(crc "$S/lynx.lyx")"
check "a main ROM folder: each system's subfolder, ids carry the system" \
    grep -qxF "$(printf 'GROUP\t%s\tGame One (USA)\tGame Boy, No-Intro verified, 2 copies' "$GB1")" "$W/cur"
check "copies in other byte orders are one game" grep -q "^GROUP	$N64	N64 Game (USA)	Nintendo 64, No-Intro verified, 3 copies" "$W/cur"
check "headered and headerless copies are one game" grep -q "^GROUP	$LYNX	Lynx Game (USA, Europe)	.*2 copies" "$W/cur"
check "folders not named after a system of ours are left out" not has "$W/cur" "$L/snes"
check "the best copy first" [ "$(awk -F'\t' -v g="$N64" '$1 == "FILE" && $2 == g { print $3; exit }' "$W/cur")" = "$L/n64/a.z64" ]
check "a wrongly named file shows its No-Intro name" has "$W/cur" "(No-Intro name: Game One (USA).gb)"
"$T/cart-scan.sh" "$L" > "$W/list" 2>&1
check "the readable list, by system" has "$W/list" "== Game Boy (" && has "$W/list" "== Nintendo 64 ("
"$T/cart-scan.sh" --tsv "$W" > "$W/e" 2>&1
check "--tsv without a system: refused" [ $? -ne 0 ] && has "$W/e" "needs one system"
"$T/cart-scan.sh" --curator "$L/gba-none" > "$W/e" 2>&1
check "a missing folder: an ERROR line" grep -q '^ERROR	Not found' "$W/e"

echo "== check"
"$T/cart-check.sh" "$L/gb/sub/two.zip" > "$W/c" 2>&1; rc=$?
check "check: verified exits 0" [ "$rc" -eq 0 ] && has "$W/c" "Game:       Game Two (Japan) (Rev 1)" && has "$W/c" "Region:     Japan"
"$T/cart-check.sh" "$L/atarilynx/lynx game.lnx" > "$W/c" 2>&1; rc=$?
check "check: Lynx header, checksums without it, exit 1" [ "$rc" -eq 1 ] && has "$W/c" "Header:     yes, 64 bytes" && has "$W/c" "    CRC32:    $(crc "$S/lynx.lyx")" && has "$W/c" "Name in header: TEST GAME"
"$T/cart-check.sh" "$L/n64/b.n64" > "$W/c" 2>&1
check "check: N64 byte order" has "$W/c" "Byte order: little-endian (.n64)" && has "$W/c" "another byte order" && has "$W/c" "File name:  N64 Game (USA).n64"
"$T/cart-check.sh" "$L/gb/readme.txt" > "$W/c" 2>&1
check "check: not a ROM" [ $? -eq 1 ] && has "$W/c" "Not a Game Boy ROM"
"$T/cart-check.sh" "$W/src/gb1.gb" > "$W/c" 2>&1
check "check: no system, no guess" [ $? -eq 1 ] && has "$W/c" "Which system?"

echo "== rename"
before="$(cd "$L" && find . -type f | sort)"
"$T/cart-rename.sh" -n "$L/gb" > "$W/r" 2>&1
check "dry run changes nothing" [ "$(cd "$L" && find . -type f | sort)" = "$before" ]
check "dry run: names" has "$W/r" "would rename: one.gb -> Game One (USA).gb" && has "$W/r" "would rename: two.zip -> Game Two (Japan) (Rev 1).zip"
check "unknown dumps and multi-ROM archives skipped" has "$W/r" "skip (not in No-Intro): $L/gb/Homebrew.gb" && has "$W/r" "skip (holds 2 ROMs): $L/gb/both.zip"
"$T/cart-rename.sh" "$L/gb" "$L/atarilynx" > /dev/null 2>&1
"$T/cart-rename.sh" "$L/n64" > "$W/r" 2>&1
check "renamed" [ -f "$L/gb/Game One (USA).gb" ] && [ -f "$L/gb/sub/Game Two (Japan) (Rev 1).zip" ] && [ -f "$L/atarilynx/Lynx Game (USA, Europe).lnx" ]
check "N64: each keeps its own extension" [ -f "$L/n64/N64 Game (USA).z64" ] && [ -f "$L/n64/N64 Game (USA).n64" ] && [ -f "$L/n64/N64 Game (USA).zip" ]
check "contents unchanged" cmp -s "$L/n64/N64 Game (USA).n64" "$S/n64.n64"

echo "== compress, decompress"
"$T/cart-compress.sh" "$L/gb/Game One (USA).gb" > "$W/z" 2>&1
check "compress: a TorrentZip named as No-Intro" [ -f "$L/gb/Game One (USA).zip" ] && [ ! -e "$L/gb/Game One (USA).gb" ] && [ "$(perl "$T/lib/romzip.pl" info "$L/gb/Game One (USA).zip")" = torrentzip ]
"$T/cart-compress.sh" --check "$L/gb/Game One (USA).zip" > "$W/z" 2>&1
check "compress --check: ok" has "$W/z" "1 as a clean No-Intro set has them"
"$T/cart-decompress.sh" "$L/gb/Game One (USA).zip" > "$W/z" 2>&1
check "decompress: back to the loose ROM" cmp -s "$L/gb/Game One (USA).gb" "$S/gb1.gb"

echo "== filter"
"$T/cart-filter.sh" --tag Rev "$L/gb" > "$W/f" 2>&1
check "filter: a tagged game moves into filtered/" [ -f "$L/gb/filtered/sub/Game Two (Japan) (Rev 1).zip" ]
"$T/cart-scan.sh" --curator "$L/gb" > "$W/cur" 2>&1
check "the scan still lists it, filtered out" grep -q "^FILE	gb/$(crc "$S/gb2.gb")	$L/gb/filtered/sub/.*	filtered out; verified" "$W/cur"
"$T/cart-unfilter.sh" "$L/gb" > "$W/f" 2>&1
check "unfilter puts it back" [ -f "$L/gb/sub/Game Two (Japan) (Rev 1).zip" ] && [ ! -e "$L/gb/filtered" ]

echo "== tui.sh (non-interactive)"
bash "$T/tui.sh" --scan "$L" > "$W/t" 2>&1
check "--scan is the Curator scan of every system" grep -q "^GROUP	$GB1	" "$W/t" && grep -q "^GROUP	$N64	" "$W/t"
CURATOR_GAMES_DIR="$L" bash "$T/tui.sh" --games-dir > "$W/t"
check "--games-dir: Curator's games folder" [ "$(cat "$W/t")" = "$L" ]
check "declares every system to ES-DE" [ "$(grep -c '^# curator-esde-system: ' "$T/tui.sh")" -eq 30 ]
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
