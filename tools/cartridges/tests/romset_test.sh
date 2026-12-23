#!/usr/bin/env bash
# tests/romset_test.sh - compress/decompress and group/ungroup (lib/romset.sh,
# lib/romzip.pl) on synthetic ROMs, a synthetic No-Intro list and a
# synthetic Parent/Clone pack served from file:// - no game data. Kept
# identical in nintendo-nes, nintendo-snes and cartridges: it works out
# which tool it's in. Everything happens in a temp folder; HOME and XDG_* point there too.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_CACHE_HOME="$W/cache" XDG_DATA_HOME="$W/xdg"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR
if [ -f "$T/lib/nes.sh" ]; then P=nes; EXT=nes; export NES_DATA_DIR="$W/data" NES_DAT_AUTO=0 NES_DAT_URL=file:///nonexistent
elif [ -f "$T/lib/cart.sh" ]; then P=cart; EXT=gb; export CART_DATA_DIR="$W/data" CART_DAT_AUTO=0 CART_DAT_BASE=file:///nonexistent CART_SYSTEM=gb
else P=snes; EXT=sfc; export SNES_DATA_DIR="$W/data" SNES_DAT_AUTO=0 SNES_DAT_URL=file:///nonexistent; fi
# where the scan keeps what it read
if [ "$P" = cart ]; then SCANCACHE="$XDG_CACHE_HOME/curator/cartridges/gb.scan.cache"; else SCANCACHE="$XDG_CACHE_HOME/curator/nintendo-$P/scan.cache"; fi
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to build the test zips"; exit 0; }
perl -MCompress::Raw::Zlib -e 1 2>/dev/null || { echo "SKIP: perl's Compress::Raw::Zlib is needed"; exit 0; }
source "$T/lib/$P.sh"
[ "$P" = cart ] && cart_use gb
source "$T/lib/romset.sh"
ZIPINFO() { perl "$T/lib/romzip.pl" info "$1"; }
crc() { cksum -a crc32b "$1" | awk '{ printf "%08X", $1 }'; }
sha() { sha1sum < "$1" | cut -d' ' -f1; }
md5() { md5sum < "$1" | cut -d' ' -f1; }
not() { ! "$@"; }

# ROMs: random bytes, behind an iNES header for the NES
mkrom() {   # mkrom <file> <KiB>
    if [ "$P" = nes ]; then { printf 'NES\x1a\x02\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'; head -c $(( $2 * 1024 )) /dev/urandom; } > "$1"
    else head -c $(( $2 * 1024 )) /dev/urandom > "$1"; fi
}
S="$W/src"; mkdir -p "$S"
mkrom "$S/Hero (USA).$EXT" 64
mkrom "$S/Hero no Bouken (Japan).$EXT" 64
mkrom "$S/Hero (Europe).$EXT" 64
mkrom "$S/Solo (USA).$EXT" 64
mkrom "$S/Homebrew.$EXT" 32
mkrom "$S/Odd (World) (Aftermarket) (Unl).$EXT" 16
for i in $(seq 1 110); do head -c 64 /dev/urandom > "$S/filler$i"; done

# the No-Intro list: the games, and fillers (a list needs over 100 ROMs)
{
    printf 'clrmamepro (\n\tname "Test"\n\tversion "2099.01.01"\n)\n\n'
    for g in "Hero (USA)" "Hero no Bouken (Japan)" "Hero (Europe)" "Solo (USA)"; do
        f="$S/$g.$EXT"
        printf 'game (\n\tname "%s"\n\tregion "x"\n\trom ( name "%s.%s" size %s crc %s md5 %s sha1 %s )\n)\n' "$g" "$g" "$EXT" "$(stat -c %s "$f")" "$(crc "$f")" "$(md5 "$f")" "$(sha "$f")"
    done
    # libretro's DAT gives some games a name without their tags
    f="$S/Odd (World) (Aftermarket) (Unl).$EXT"
    printf 'game (\n\tname "Odd (World)"\n\tregion "World"\n\trom ( name "Odd (World) (Aftermarket) (Unl).%s" size %s crc %s md5 %s sha1 %s )\n)\n' "$EXT" "$(stat -c %s "$f")" "$(crc "$f")" "$(md5 "$f")" "$(sha "$f")"
    for i in $(seq 1 110); do f="$S/filler$i"
        printf 'game (\n\tname "Filler %s (USA)"\n\tregion "USA"\n\trom ( name "Filler %s (USA).%s" size 64 crc %s md5 %s sha1 %s )\n)\n' "$i" "$i" "$EXT" "$(crc "$f")" "$(md5 "$f")" "$(sha "$f")"; done
} > "$W/test.dat"
bash "$T/$P-dat.sh" import "$W/test.dat" > /dev/null || { echo "couldn't install the test list"; exit 1; }

# the Parent/Clone pack: Hero (Europe) is the parent, USA and Japan clones
pcdat() {   # pcdat <out> [<bad>] - the P/C XML; "bad": checksums No-Intro's list doesn't have
    {
        printf '<?xml version="1.0"?>\n<datafile>\n\t<header>\n\t\t<name>%s</name>\n\t\t<version>20990101-000000</version>\n\t</header>\n' "$(sed 's/&/\&amp;/g' <<< "$RS_PC_NAME")"
        g() { printf '\t<game name="%s"%s>\n\t\t<rom name="%s.%s" sha1="%s"/>\n\t</game>\n' "$1" "${2:+ cloneof=\"$2\"}" "$1" "$EXT" "${3:-$(sha "$S/$1.$EXT")}"; }
        g "Hero (Europe)"; g "Hero (USA)" "Hero (Europe)"; g "Hero no Bouken (Japan)" "Hero (Europe)"; g "Solo (USA)"
        for i in $(seq 1 110); do printf '\t<game name="Filler %s (USA)">\n\t\t<rom name="x" sha1="%s"/>\n\t</game>\n' "$i" \
            "$([ -n "${2:-}" ] && printf '%040d' "$i" || sha "$S/filler$i")"; done
        printf '</datafile>\n'
    } > "$1"
}
mkpack() {   # mkpack [<bad>] - the mirror: its list, and its pack holding the DAT
    mkdir -p "$W/mirror"; pcdat "$W/pc.dat" "${1:-}"
    python3 -I - "$W/pc.dat" "$W/mirror/pack zip.zip" "$RS_PC_NAME" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("Other - System (Parent-Clone) (20990101-000000).dat", "x" * 5000)
    z.write(sys.argv[1], sys.argv[3] + " (20990101-000000).dat")
    z.writestr("Zzz - Last (Parent-Clone) (20990101-000000).dat", "y" * 70000)
EOF
    printf '<clrmamepro><datfile><version>20990101-000000</version><name>%s</name><url>x</url></datfile><datfile><version>1</version><name>Other</name></datfile></clrmamepro>' \
        "$RS_PC_NAME" > "$W/mirror/list.xml"
}
mkpack
export CURATOR_PC_LIST_URL="file://$W/mirror/list.xml" CURATOR_PC_ZIP_URL="file://${W// /%20}/mirror/pack%20zip.zip"

echo "== romzip.pl: TorrentZip"
cp "$S/Hero (USA).$EXT" "$W/a.$EXT"; cp "$S/Solo (USA).$EXT" "$W/B.$EXT"
perl "$T/lib/romzip.pl" torrentzip "$W/t1.zip" "$W/B.$EXT" "$W/a.$EXT"
perl "$T/lib/romzip.pl" torrentzip "$W/t2.zip" "$W/a.$EXT" "$W/B.$EXT"
check "the same files make the same zip, in any order" cmp -s "$W/t1.zip" "$W/t2.zip"
check "info: torrentzip" [ "$(ZIPINFO "$W/t1.zip")" = torrentzip ]
python3 -I - "$W/t1.zip" > "$W/py" <<'EOF'
import sys, zipfile, zlib, struct
d = open(sys.argv[1], "rb").read()
e = d.rindex(b"PK\x05\x06"); n, size, off, cl = struct.unpack("<HIIH", d[e+10:e+22])
z = zipfile.ZipFile(sys.argv[1]); i = z.infolist()
print("names", [x.filename for x in i])
print("comment ok", d[e+22:].decode() == "TORRENTZIPPED-%08X" % (zlib.crc32(d[off:off+size]) & 0xffffffff))
print("dates", set(x.date_time for x in i))
print("flags", set((x.flag_bits, x.compress_type, x.create_system, x.extra) for x in i))
print("test", z.testzip())
EOF
check "sorted case-insensitively" has "$W/py" "names ['a.$EXT', 'B.$EXT']"
check "comment: TORRENTZIPPED- and the central directory's CRC32" has "$W/py" "comment ok True"
check "fixed date 1996-12-24 23:32" has "$W/py" "dates {(1996, 12, 24, 23, 32, 0)}"
check "deflate maximum, MS-DOS, no extra fields" has "$W/py" "flags {(2, 8, 0, b'')}"
check "the zip reads back" has "$W/py" "test None"
perl "$T/lib/romzip.pl" zip 6 "$W/z6.zip" "$W/a.$EXT"
check "info: a plain zip's level" [ "$(ZIPINFO "$W/z6.zip")" = "zip 6" ]

echo "== the Parent/Clone list"
bash "$T/$P-dat.sh" pc > "$W/pc1" 2>&1
check "read out of the mirror's pack" has "$W/pc1" "Parent/Clone list: 20990101-000000 (114 games"
check "regions linked; titled by the USA name" [ "$(awk -F'\t' -v g="Hero no Bouken (Japan)" '$1 == g { print $2 }' "$RS_PC_TSV")" = Hero ]
check "a game on its own is its own title" [ "$(awk -F'\t' '$1 == "Solo (USA)" { print $2 }' "$RS_PC_TSV")" = Solo ]
bash "$T/$P-dat.sh" pc > "$W/pc2" 2>&1
check "second time: up to date" has "$W/pc2" "up to date (20990101-000000)"
bash "$T/$P-dat.sh" status > "$W/st" 2>&1
check "status shows it" has "$W/st" "Parent/Clone list: 20990101-000000"
cp "$RS_PC_TSV" "$W/good.tsv"; rm -f "$RS_PC_VERSION"; mkpack bad
bash "$T/$P-dat.sh" pc > "$W/pc3" 2>&1
check "a list that disagrees with No-Intro's is refused" has "$W/pc3" "doesn't agree with the No-Intro list"
check "... and the good one is kept" cmp -s "$RS_PC_TSV" "$W/good.tsv"
mkpack; echo 20990101-000000 > "$RS_PC_VERSION"

echo "== compress"
G="$W/games/$P"; mkdir -p "$G"
cp "$S/Hero no Bouken (Japan).$EXT" "$G/jp.$EXT"                    # loose, verified, wrong name
cp "$S/Solo (USA).$EXT" "$G/Solo (USA).$EXT"                        # loose
cp "$S/Homebrew.$EXT" "$G/Homebrew.$EXT"                            # loose, unknown
python3 -I - "$S/Hero (USA).$EXT" "$G/Hero (USA).zip" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    z.write(sys.argv[1], sys.argv[1].rsplit("/", 1)[1]); z.writestr("Site's note.txt", "downloaded from somewhere")
EOF
bash "$T/$P-compress.sh" --check "$G" > "$W/k0" 2>&1
check "check: a site's zip is to fix" has "$W/k0" "to fix:   Hero (USA).zip (not a TorrentZip; holds Site's note.txt; the ROM matches No-Intro)"
check "check: a loose ROM is to fix" has "$W/k0" "to fix:   jp.$EXT (loose; the ROM matches No-Intro)"
check "check: an unknown ROM" has "$W/k0" "unknown:  Homebrew.$EXT"
bash "$T/$P-compress.sh" -n "$G" > "$W/c0" 2>&1
check "dry run: a site's zip is to be made again" has "$W/c0" "would rezip: Hero (USA).zip (not a TorrentZip; holds Site's note.txt)"
check "dry run: a loose ROM is zipped under its No-Intro name" has "$W/c0" "would zip: jp.$EXT -> Hero no Bouken (Japan).zip (TorrentZip)"
check "dry run changes nothing" [ -f "$G/jp.$EXT" ] && [ ! -e "$G/Hero no Bouken (Japan).zip" ]
bash "$T/$P-compress.sh" "$G" > "$W/c1" 2>&1
check "compress: 4 zipped" has "$W/c1" "Zipped 4; 0 already"
check "each zip's ROM checked against No-Intro's checksums" has "$W/c1" "the ROM matches No-Intro: SHA-1 $(sha "$S/Solo (USA).$EXT" | cut -c1-12)..."
bash "$T/$P-compress.sh" --check "$G" > "$W/k1" 2>&1
check "check afterwards: all ok" has "$W/k1" "3 as a clean No-Intro set has them, 0 to fix (Compress), 0 not matching No-Intro, 1 not in No-Intro."
check "check: ok names the checksums" has "$W/k1" "ok:       Hero no Bouken (Japan).zip (TorrentZip; the ROM matches No-Intro: size, CRC32, MD5, SHA-1"
check "no loose ROMs left" [ -z "$(find "$G" -name "*.$EXT")" ]
allz=1; for z in "$G"/*.zip; do [ "$(ZIPINFO "$z")" = torrentzip ] || allz=0; done
check "every zip is a TorrentZip" [ "$allz" = 1 ]
check "the ROM inside is named as No-Intro names it" [ "$(unzip -Z1 "$G/Hero no Bouken (Japan).zip")" = "Hero no Bouken (Japan).$EXT" ]
check "the site's note is gone, and said so" [ "$(unzip -Z1 "$G/Hero (USA).zip")" = "Hero (USA).$EXT" ] && has "$W/c1" "holds Site's note.txt"
check "an unknown ROM keeps its name" [ "$(unzip -Z1 "$G/Homebrew.zip")" = "Homebrew.$EXT" ]
check "the zipped ROM is the same" [ "$(unzip -p "$G/Solo (USA).zip" | sha1sum | cut -d' ' -f1)" = "$(sha "$S/Solo (USA).$EXT")" ]
bash "$T/$P-compress.sh" "$G" > "$W/c2" 2>&1
check "second time: nothing to do" has "$W/c2" "Zipped 0; 4 already"
sha1sum "$G"/*.zip > "$W/sums"

echo "== decompress"
bash "$T/$P-decompress.sh" -n "$G" > "$W/d0" 2>&1
check "dry run" has "$W/d0" "would unzip: Hero (USA).zip -> Hero (USA).$EXT" && [ -f "$G/Hero (USA).zip" ]
bash "$T/$P-decompress.sh" "$G" > "$W/d1" 2>&1
check "decompress: 4 unzipped" has "$W/d1" "Unzipped 4 zip(s)"
check "the ROMs are back, unchanged" [ "$(sha "$G/Hero no Bouken (Japan).$EXT")" = "$(sha "$S/Hero no Bouken (Japan).$EXT")" ] && [ -z "$(find "$G" -name '*.zip')" ]
bash "$T/$P-compress.sh" "$G" > /dev/null 2>&1
check "compressing again gives the very same zips" sha1sum -c --quiet "$W/sums"
python3 -I - "$S/Hero (USA).$EXT" "$S/Solo (USA).$EXT" "$G/two.zip" "$EXT" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[3], "w") as z: z.write(sys.argv[1], "1." + sys.argv[4]); z.write(sys.argv[2], "2." + sys.argv[4])
EOF
bash "$T/$P-decompress.sh" "$G/two.zip" > "$W/d2" 2>&1
check "a zip of several ROMs is left alone" [ -f "$G/two.zip" ]
check "... and said so" has "$W/d2" "holds 2 ROMs"
rm -f "$G/two.zip"
cp "$S/Solo (USA).$EXT" "$W/solo.$EXT"; cp "$W/solo.$EXT" "$G/Solo (USA).$EXT"
bash "$T/$P-decompress.sh" "$G/Solo (USA).zip" > "$W/d3" 2>&1
check "a name that's taken is skipped, nothing overwritten" has "$W/d3" "exists" && [ -f "$G/Solo (USA).zip" ]
rm -f "$G/Solo (USA).$EXT"
L="$W/lvl"; mkdir -p "$L"; cp "$S/Solo (USA).$EXT" "$L/"
bash "$T/$P-compress.sh" --level 6 "$L" > /dev/null 2>&1
check "--level 6: a plain zip at that level" [ "$(ZIPINFO "$L/Solo (USA).zip")" = "zip 6" ]

echo "== group / ungroup"
mkdir -p "$G/Mine"; cp "$S/Hero (Europe).$EXT" "$G/Mine/"                # a folder of the user's own
bash "$T/$P-group.sh" -n "$G" > "$W/g0" 2>&1
check "dry run: the two Hero versions" has "$W/g0" "would move: Hero (USA).zip -> Hero/" && has "$W/g0" "would move: Hero no Bouken (Japan).zip -> Hero/"
check "dry run: a game you have once stays" not has "$W/g0" "Solo"
bash "$T/$P-group.sh" "$G" > "$W/g1" 2>&1
check "group: moved into Hero/" [ -f "$G/Hero/Hero (USA).zip" ] && [ -f "$G/Hero/Hero no Bouken (Japan).zip" ]
check "files in other folders aren't moved" [ -f "$G/Mine/Hero (Europe).$EXT" ]
bash "$T/$P-group.sh" -n --all "$G" > "$W/g2" 2>&1
check "--all: games you have once too" has "$W/g2" "would move: Solo (USA).zip -> Solo/"
check "--all: unknown ROMs stay" not has "$W/g2" "Homebrew"
bash "$T/$P-ungroup.sh" "$G" > "$W/u1" 2>&1
check "ungroup: back, folder removed" [ -f "$G/Hero (USA).zip" ] && [ -f "$G/Hero no Bouken (Japan).zip" ] && [ ! -e "$G/Hero" ]
check "ungroup leaves other folders alone" [ -f "$G/Mine/Hero (Europe).$EXT" ]
bash "$T/$P-group.sh" "$G" > /dev/null 2>&1; echo "keep" > "$G/Hero/notes.txt"
bash "$T/$P-ungroup.sh" "$G/Hero" > "$W/u2" 2>&1
check "ungroup a game folder itself; kept while it holds other files" [ -f "$G/Hero (USA).zip" ] && has "$W/u2" "kept Hero/" && [ -f "$G/Hero/notes.txt" ]

echo "== titles in Curator's scan"
"$T/$P-scan.sh" --curator "$G" > "$W/cur" 2>/dev/null
check "all three versions carry the game's title" [ "$(grep -c "^GROUP.*"$'\t'"Hero\$" "$W/cur")" -eq 3 ]
check "a game on its own carries its own" grep -q "^GROUP.*Solo (USA)"$'\t'".*"$'\t'"Solo\$" "$W/cur"
check "an unknown ROM has no title" [ "$(grep '^GROUP' "$W/cur" | grep Homebrew | awk -F'\t' '{ print NF }')" -eq 4 ]

echo "== progress (what the menus show while a job runs)"
# a mv on PATH keeps every update; the jobs write it as .part, then mv it
mkdir -p "$W/bin"
cat > "$W/bin/mv" <<EOF
#!/bin/bash
case "\${@: -1}" in *.prog) cat "\${@: -2:1}" >> "$W/seen" ;; esac
exec /usr/bin/mv "\$@"
EOF
chmod +x "$W/bin/mv"
prog() { rm -f "$W/seen"; PATH="$W/bin:$PATH" CURATOR_PROGRESS="$W/p.prog" "$@" > "$W/pout" 2>&1; }
CURATOR_SCAN_CACHE=0 prog bash "$T/$P-group.sh" -n --all "$G"
check "group reports reading n/N, then each move" grep -q "^[0-9]*"$'\t'"[0-9]*"$'\t'"reading" "$W/seen" && grep -q $'\t'"looking at"$'\t' "$W/seen"
check "the last update is n = N" awk -F'\t' 'END { exit !($1 == $2) }' "$W/seen"
check "the progress file is gone afterwards" [ ! -e "$W/p.prog" ] && [ ! -e "$W/p.prog.part" ]
prog bash "$T/$P-compress.sh" --check "$G"
check "zip check reports checking n/N" grep -q $'\t'"checking"$'\t' "$W/seen"
prog bash "$T/$P-ungroup.sh" -n "$G"
check "ungroup reports folders n/N" grep -q $'\t'"folders"$'\t' "$W/seen"
bash "$T/$P-compress.sh" --check "$G" > "$W/pout" 2> "$W/perr"
check "without a menu or terminal, no progress anywhere" [ ! -s "$W/perr" ] && not grep -q reading "$W/pout"

echo "== several at once"
X="$W/par"; mkdir -p "$X"
for i in $(seq 1 12); do cp "$S/Solo (USA).$EXT" "$X/copy$i.$EXT"; done   # all become "Solo (USA).zip"
for i in $(seq 1 30); do mkrom "$X/home$i.$EXT" 8; done                 # each its own zip
CURATOR_JOBS=8 bash "$T/$P-compress.sh" "$X" > "$W/par1" 2>&1
check "the same name from 12 files: one zip, the rest left alone" [ -f "$X/Solo (USA).zip" ] && [ "$(find "$X" -name "copy*.$EXT" | wc -l)" -eq 11 ]
check "30 others zipped by 8 workers" [ "$(find "$X" -name 'home*.zip' | wc -l)" -eq 30 ] && [ -z "$(find "$X" -name "home*.$EXT")" ]
check "the counts add up across workers" has "$W/par1" "Zipped 31; 0 already as No-Intro sets have them; skipped 11."
check "no temporary folders left" [ -z "$(find "$X" -name '.curator-*')" ]
okz=1; for i in 1 7 30; do unzip -p "$X/home$i.zip" > "$W/back"; [ "$(crc "$W/back")" = "$(unzip -Z -v "$X/home$i.zip" | awk '/32-bit CRC/ { print toupper($NF) }')" ] && [ "$(ZIPINFO "$X/home$i.zip")" = torrentzip ] || okz=0; done
check "the zips read back, TorrentZips" [ "$okz" -eq 1 ]
CURATOR_JOBS=8 bash "$T/$P-decompress.sh" "$X" > "$W/par2" 2>&1
check "decompress by 8 workers: all back" [ "$(find "$X" -name 'home*.zip' | wc -l)" -eq 0 ] && [ "$(find "$X" -name "home*.$EXT" | wc -l)" -eq 30 ]
check "and the one made from 12 copies" [ -f "$X/Solo (USA).$EXT" ] && [ ! -e "$X/Solo (USA).zip" ]

echo "== the scan's cache"
"$T/$P-scan.sh" --tsv "$X" > "$W/sc1" 2>/dev/null
check "kept in the cache folder" [ -s "$SCANCACHE" ]
"$T/$P-scan.sh" --tsv "$X" > "$W/sc2" 2>/dev/null
check "a scan from the cache is the same" cmp -s "$W/sc1" "$W/sc2"
CURATOR_SCAN_CACHE=0 CURATOR_JOBS=1 "$T/$P-scan.sh" --tsv "$X" > "$W/sc3" 2>/dev/null
check "and the same as reading every file, one at a time" cmp -s "$W/sc1" "$W/sc3"
cp "$S/Hero (USA).$EXT" "$X/home3.$EXT"
"$T/$P-scan.sh" --tsv "$X" > "$W/sc4" 2>/dev/null
check "a changed file is read again" grep -q "home3.$EXT"$'\t'".*verified"$'\t'"Hero (USA)" "$W/sc4"
rm "$X/home4.$EXT"; "$T/$P-scan.sh" --tsv "$X" > "$W/sc5" 2>/dev/null
check "a removed file is gone from the scan and the cache" not grep -q "home4.$EXT" "$W/sc5" && not grep -q "home4.$EXT" "$SCANCACHE"

echo "== filter / unfilter"
F="$W/filt"; mkdir -p "$F/Grouped"
mkrom "$F/Thing (USA) (Pirate).$EXT" 8; mkrom "$F/Thing (USA).$EXT" 8
mkrom "$F/Quest (Europe).$EXT" 8; mkrom "$F/Grouped/Quest (Europe) (Rev 1).$EXT" 8; mkrom "$F/Quest (Europe) (Rev 2).$EXT" 8
mkrom "$F/Quest (USA).$EXT" 8; mkrom "$F/Space (World) (Proto 2).$EXT" 8; mkrom "$F/Tool (Japan) (v1.0).$EXT" 8; mkrom "$F/Tool (Japan) (v1.10).$EXT" 8
bash "$T/$P-filter.sh" --list "$F" > "$W/fl" 2>&1
check "list: tags and counts" grep -qx "Pirate"$'\t'"1" "$W/fl" && grep -qx "Proto"$'\t'"1" "$W/fl" && grep -qx "Rev"$'\t'"2" "$W/fl" && grep -qx "Europe"$'\t'"3" "$W/fl"
check "list: older revisions (Quest (Europe), its Rev 1, Tool v1.0)" grep -qx "@rev"$'\t'"3" "$W/fl"
bash "$T/$P-filter.sh" -n --tag Pirate --latest "$F" > "$W/f0" 2>&1
check "dry run: says what, moves nothing" has "$W/f0" "would filter: Thing (USA) (Pirate).$EXT (Pirate)" && [ ! -e "$F/filtered" ]
O="$W/odd"; mkdir -p "$O"; cp "$S/Odd (World) (Aftermarket) (Unl).$EXT" "$O/odd.$EXT"
bash "$T/$P-filter.sh" -n --tag Unl "$O" > "$W/fo" 2>&1
check "tags come from No-Intro's full name, not the DAT's short game name" has "$W/fo" "would filter: odd.$EXT (Unl)"
check "dry run: the older revision, and which is kept" has "$W/f0" "would filter: Grouped/Quest (Europe) (Rev 1).$EXT (older revision (Rev 2 kept))"
check "v1.10 is newer than v1.0" has "$W/f0" "would filter: Tool (Japan) (v1.0).$EXT (older revision (v1.10 kept))"
bash "$T/$P-filter.sh" --tag Pirate --latest "$F" > "$W/f1" 2>&1
check "filter: 4 moved" has "$W/f1" "Filtered 4 file(s) into filtered/"
check "the path is kept: filtered/Grouped/..." [ -f "$F/filtered/Grouped/Quest (Europe) (Rev 1).$EXT" ] && [ -f "$F/filtered/Thing (USA) (Pirate).$EXT" ]
check "the game folder it left empty is gone" [ ! -e "$F/Grouped" ]
check "the rest stays: latest revision, other regions, untagged" [ -f "$F/Quest (Europe) (Rev 2).$EXT" ] && [ -f "$F/Quest (USA).$EXT" ] && [ -f "$F/Thing (USA).$EXT" ] && [ -f "$F/Space (World) (Proto 2).$EXT" ]
check "why each was filtered is kept" [ "$(wc -l < "$F/filtered/.curator-filtered.tsv")" -eq 4 ] && grep -q "^Thing (USA) (Pirate).$EXT"$'\t'"Pirate"$'\t' "$F/filtered/.curator-filtered.tsv"
check "ES-DE is told to skip the folder (noload.txt)" [ -f "$F/filtered/noload.txt" ]
"$T/$P-scan.sh" --curator "$F" > "$W/fc" 2>/dev/null
check "the scan marks filtered files" grep -q "^FILE.*filtered/Thing (USA) (Pirate).$EXT"$'\t'"filtered out; " "$W/fc"
check "and games with only filtered files" grep -q "^GROUP.*Thing (USA) (Pirate).*filtered out" "$W/fc"
bash "$T/$P-filter.sh" --tag Pirate --latest "$F" > "$W/f2" 2>&1
check "filtering again: filtered files aren't looked at" has "$W/f2" "Filtered 0 file(s)"
bash "$T/$P-filter.sh" --files "$F" "$F/Space (World) (Proto 2).$EXT" > "$W/f3" 2>&1
check "by hand" [ -f "$F/filtered/Space (World) (Proto 2).$EXT" ] && grep -q "by hand" "$F/filtered/.curator-filtered.tsv"
bash "$T/$P-unfilter.sh" --list "$F" > "$W/ul" 2>&1
check "unfilter list: the reasons" grep -qx "Pirate"$'\t'"1" "$W/ul" && grep -qx "older revision"$'\t'"3" "$W/ul" && grep -qx "by hand"$'\t'"1" "$W/ul"
bash "$T/$P-ungroup.sh" "$F" > /dev/null 2>&1
check "ungroup leaves filtered/ alone" [ -f "$F/filtered/Thing (USA) (Pirate).$EXT" ] && [ -f "$F/filtered/Grouped/Quest (Europe) (Rev 1).$EXT" ]
bash "$T/$P-unfilter.sh" --tag Pirate "$F" > "$W/u3" 2>&1
check "unfilter one reason: just that" [ -f "$F/Thing (USA) (Pirate).$EXT" ] && [ -f "$F/filtered/Tool (Japan) (v1.0).$EXT" ]
check "its line is gone from the record" not grep -q "^Thing" "$F/filtered/.curator-filtered.tsv"
mkrom "$F/Tool (Japan) (v1.0).$EXT" 8   # its place taken meanwhile
bash "$T/$P-unfilter.sh" -n "$F" > "$W/u4" 2>&1
check "unfilter dry run moves nothing" [ -f "$F/filtered/Space (World) (Proto 2).$EXT" ] && has "$W/u4" "would put back: Grouped/Quest (Europe) (Rev 1).$EXT"
bash "$T/$P-unfilter.sh" "$F" > "$W/u5" 2>&1
check "unfilter all: back where they were (folder made again)" [ -f "$F/Grouped/Quest (Europe) (Rev 1).$EXT" ] && [ -f "$F/Quest (Europe).$EXT" ] && [ -f "$F/Space (World) (Proto 2).$EXT" ]
check "a taken place: skipped, kept in filtered/" has "$W/u5" "skip (\"Tool (Japan) (v1.0).$EXT\" exists)" && [ -f "$F/filtered/Tool (Japan) (v1.0).$EXT" ]
rm "$F/Tool (Japan) (v1.0).$EXT"; bash "$T/$P-unfilter.sh" "$F" > "$W/u6" 2>&1
check "the last one back: filtered/ removed, record and noload.txt too" [ -f "$F/Tool (Japan) (v1.0).$EXT" ] && [ ! -e "$F/filtered" ] && has "$W/u6" "removed filtered/"

echo "== one game, one ROM (1G1R)"
O="$W/one"; mkdir -p "$O/Hero"
cp "$S/Hero (USA).$EXT" "$S/Hero (Europe).$EXT" "$O/Hero/"; cp "$S/Hero no Bouken (Japan).$EXT" "$O/"   # one game (Parent/Clone)
cp "$S/Solo (USA).$EXT" "$O/"                                                                       # alone
mkrom "$O/Thing (Japan).$EXT" 8; mkrom "$O/Thing (USA) (Beta).$EXT" 8; mkrom "$O/Thing (USA) (Virtual Console).$EXT" 8   # by name
mkrom "$O/Zed, The (Japan).$EXT" 8; mkrom "$O/Zed, The (USA).$EXT" 8
bash "$T/$P-filter.sh" --list "$O" > "$W/ol" 2>&1
check "list: what 1G1R would move" grep -qx "@one"$'\t'"5" "$W/ol"
bash "$T/$P-filter.sh" -n --one "$O" > "$W/o0" 2>&1
check "the versions of a game by the Parent/Clone list: USA kept" has "$W/o0" "would filter: Hero no Bouken (Japan).$EXT (1G1R (Hero (USA) kept))" && has "$W/o0" "would filter: Hero/Hero (Europe).$EXT (1G1R (Hero (USA) kept))"
check "a game alone stays" not has "$W/o0" "Solo"
check "by name without tags; a release before a Beta" has "$W/o0" "would filter: Thing (USA) (Beta).$EXT (1G1R (Thing (USA) (Virtual Console) kept))" && has "$W/o0" "would filter: Thing (Japan).$EXT"
bash "$T/$P-filter.sh" -n --one --prefer "Japan, USA" "$O" > "$W/o1" 2>&1
check "your order: Japan first" has "$W/o1" "would filter: Hero/Hero (USA).$EXT (1G1R (Hero no Bouken (Japan) kept))" && has "$W/o1" "(1G1R (Thing (Japan) kept))"
bash "$T/$P-filter.sh" --one --tag Beta "$O" > "$W/o2" 2>&1
check "1G1R with a tag: the tag first, then one of the rest" grep -q "Thing (USA) (Beta).$EXT"$'\t'"Beta"$'\t' "$O/filtered/.curator-filtered.tsv" && [ -f "$O/Thing (USA) (Virtual Console).$EXT" ] && [ -f "$O/Hero/Hero (USA).$EXT" ]
bash "$T/$P-unfilter.sh" --list "$O" > "$W/ou" 2>&1
check "unfilter list: 1G1R, and a kept name with a comma doesn't split" grep -qx "1G1R"$'\t'"4" "$W/ou" && grep -qx "Beta"$'\t'"1" "$W/ou" && [ "$(wc -l < "$W/ou")" -eq 2 ]
bash "$T/$P-unfilter.sh" --tag 1G1R "$O" > "$W/ou2" 2>&1
check "unfilter 1G1R: those back, the Beta stays" [ -f "$O/Hero no Bouken (Japan).$EXT" ] && [ -f "$O/Zed, The (Japan).$EXT" ] && [ -f "$O/filtered/Thing (USA) (Beta).$EXT" ]

echo "== 1G1R with retool's data"
RT="$W/retool"; mkdir -p "$RT/clonelists" "$RT/config"
export CURATOR_RETOOL_URL="file://$RT"; RS_RETOOL_URL="$CURATOR_RETOOL_URL"   # (read when romset.sh was sourced)
CL="$(sed 's/ (Parent-Clone)$//; s/\( ([^()]*)\)*$//' <<< "$RS_PC_NAME") (No-Intro).json"
cat > "$RT/config/internal-config.json" << 'EOF'
{"defaultRegionOrder": {"USA": {}, "World": {}, "Europe": {}, "Japan": {}, "Asia": {}},
 "languages": {"English": "En", "Japanese": "Ja"},
 "ignoreTags": [], "promoteEditions": [], "budgetEditions": [["(Budget)", "string"]],
 "modernEditions": [["\\s?\\((?:\\w*?,?\\s)*Virtual Console(?:,?\\s\\w*?)*\\)", "regex"]],
 "demoteEditions": [["(Aftermarket)", "string"]]}
EOF
cat > "$RT/clonelists/$CL" << 'EOF'
{"description": {"name": "test"}, "variants": [
 {"group": "Sky Ace", "titles": [{"searchTerm": "Sky Ace"}, {"searchTerm": "Sora no Ace"}, {"searchTerm": "Sky Ace Plus", "priority": 2}]},
 {"group": "Block - Tengen", "titles": [{"searchTerm": "Block (Tengen)"}]},
 {"group": "Pirates", "titles": [{"searchTerm": "Pirate Ace (Gang) (Pirate)", "nameType": "regionFree"}]}
]}
EOF
printf '{\n\t"%s": "%s",\n\t"Other - System (No-Intro).json": "00"\n}\n' "$CL" "$(sha256sum < "$RT/clonelists/$CL" | cut -d' ' -f1)" > "$RT/clonelists/hash.json"
check "no retool data yet" not romset_retool_ready
romset_retool_update > "$W/rt0" 2>&1
check "retool's clone list for this system, by the Parent/Clone name" romset_retool_ready && has "$W/rt0" "clone list: $CL (3 groups)" && [ -s "$RS_RETOOL_CONF" ]
romset_retool_update > "$W/rt1" 2>&1
check "again: up to date" has "$W/rt1" "clone list: up to date"
romset_retool_update --auto > "$W/rt2" 2>&1
check "--auto: not checked again within a day, quietly" [ ! -s "$W/rt2" ]
cp "$RS_RETOOL_CL" "$W/cl.keep"; echo '{"variants": []}' > "$RT/clonelists/$CL"; rm -f "$RS_RETOOL_CL.sha256"
romset_retool_update > "$W/rt3" 2>&1
check "a clone list not matching its sha256: refused, the one here kept" has "$W/rt3" "using the one here" && cmp -s "$RS_RETOOL_CL" "$W/cl.keep"
cp "$W/cl.keep" "$RT/clonelists/$CL"; romset_retool_update > /dev/null 2>&1
R="$W/rt"; mkdir -p "$R"
for g in "Sky Ace (USA)" "Sora no Ace (Japan)" "Sky Ace Plus (USA)" "Block (USA)" "Block (USA) (Tengen) (Unl)" \
         "Quest (USA) (Proto)" "Quest (Europe)" "Hop (USA) (Virtual Console)" "Hop (USA)" "Hop (Europe)" "Hop (Japan) (Rev 1) (Budget)" "Hop (Japan)" \
         "Pirate Ace (Asia) (Gang) (Pirate)" "Pirate Ace (Asia) (Pirate)"; do mkrom "$R/$g.$EXT" 8; done
bash "$T/$P-filter.sh" -n --one "$R" > "$W/r0" 2>&1
check "the clone list joins differently named titles" has "$W/r0" "would filter: Sora no Ace (Japan).$EXT (1G1R (Sky Ace (USA) kept))"
check "its priority, within a region" has "$W/r0" "would filter: Sky Ace Plus (USA).$EXT (1G1R (Sky Ace (USA) kept))"
check "and keeps apart what it says is another game (Tengen's)" not has "$W/r0" "Block"
check "a release in Europe before a USA prototype" has "$W/r0" "would filter: Quest (USA) (Proto).$EXT (1G1R (Quest (Europe) kept))"
check "the original before a Virtual Console rerelease (after the region, as retool does)" has "$W/r0" "would filter: Hop (USA) (Virtual Console).$EXT (1G1R (Hop (USA) kept))" && has "$W/r0" "would filter: Hop (Europe).$EXT (1G1R (Hop (USA) kept))"
bash "$T/$P-filter.sh" -n --one --prefer Japan "$R" > "$W/r1" 2>&1
check "a budget edition after an older revision (retool: budget before versions)" has "$W/r1" "would filter: Hop (Japan) (Rev 1) (Budget).$EXT (1G1R (Hop (Japan) kept))"
check "a regionFree search term: that name only, its own game" not has "$W/r0" "Pirate Ace"
printf '{"Unrelated - System (No-Intro).json": "00"}\n' > "$RT/clonelists/hash.json"
romset_retool_update > "$W/rt4" 2>&1
check "retool has none for the system: the old one goes" has "$W/rt4" "retool has no clone list" && not romset_retool_ready
bash "$T/$P-filter.sh" -n --one "$R" > "$W/r2" 2>&1
check "without it: names without tags (Sky Ace Plus is a game of its own, the Pirate Aces one)" not has "$W/r2" "Sky Ace Plus" && has "$W/r2" "would filter: Quest (USA) (Proto).$EXT" && has "$W/r2" "would filter: Pirate Ace"
unset CURATOR_RETOOL_URL

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
