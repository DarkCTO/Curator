#!/usr/bin/env bash
# tests/esde_test.sh - tests for the ES-DE tool's scripts, all offline and
# synthetic: a fake release file (file:// URL) and fake AppImages for
# esde-install.sh, a temporary ROM folder and ES-DE data folder for
# esde-roms.sh, and saved scans for esde-gamelist.sh.
set -uo pipefail

T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
export XDG_CONFIG_HOME="$W/cfg"     # the install manifest goes here, not in ~/.config
export ESDE_APPDATA_DIR="$W/no-esde"
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has()  { grep -qF -- "$2" "$1"; }
not()  { ! "$@"; }

source "$T/lib/esde.sh"

echo "== lib/esde.sh"
check "xml_escape" [ "$(xml_escape "a&b<c>\"d'")" = "a&amp;b&lt;c&gt;&quot;d&apos;" ]
check "xml_unescape round trip" [ "$(xml_unescape "$(xml_escape "x&y <z> \"q\" 'r'")")" = "x&y <z> \"q\" 'r'" ]
S="$W/s/es_settings.xml"
esde_setting_set "$S" string ROMDirectory "~/ROMs & more"
check "settings file created" has "$S" '<string name="ROMDirectory" value="~/ROMs &amp; more" />'
printf '<?xml version="1.0"?>\n<bool name="A" value="true" />\n<string name="ROMDirectory" value="~/old" />\n<int name="B" value="3" />\n' > "$S"
esde_setting_set "$S" string ROMDirectory "~/new"
check "setting replaced in place, others kept" [ "$(sed -n 3p "$S")" = '<string name="ROMDirectory" value="~/new" />' ]
check "other settings kept" [ "$(grep -c name= "$S")" -eq 3 ]
check "setting read back" [ "$(esde_setting_get "$S" ROMDirectory)" = "~/new" ]
check "ROM dir expands ~" [ "$(esde_rom_dir "$S")" = "$HOME/new" ]
check "ROM dir default" [ "$(esde_rom_dir "$W/none.xml")" = "$HOME/ROMs" ]

echo "== esde-install.sh"
mkdir -p "$W/rel" "$W/apps"
printf 'fake appimage v1' > "$W/rel/ES-DE_x64.AppImage"
md5="$(md5sum "$W/rel/ES-DE_x64.AppImage" | cut -d' ' -f1)"
mkrel() {   # mkrel <md5>
    cat > "$W/rel/latest.json" <<EOF
{"stable": {"version": "9.9.9", "packages": [
  {"name": "LinuxAppImage", "filename": "ES-DE_x64.AppImage", "url": "file://$W/rel/ES-DE_x64.AppImage", "md5": "$1"},
  {"name": "LinuxAArch64AppImage", "filename": "ES-DE_aarch64.AppImage", "url": "file://$W/rel/none", "md5": "0"}]}}
EOF
}
if [ "$(uname -m)" = x86_64 ] && command -v jq >/dev/null; then
    mkrel "$md5"
    "$T/esde-install.sh" -n -d "$W/apps" --release "file://$W/rel/latest.json" > "$W/o" 2>&1
    check "dry run exits 0" [ $? -eq 0 ]
    check "dry run says it would download" has "$W/o" "would: download"
    check "dry run writes nothing" [ ! -e "$W/apps/ES-DE_x64.AppImage" ]
    "$T/esde-install.sh" -d "$W/apps" --release "file://$W/rel/latest.json" > "$W/o" 2>&1
    check "install exits 0" [ $? -eq 0 ]
    check "installed file matches" cmp -s "$W/apps/ES-DE_x64.AppImage" "$W/rel/ES-DE_x64.AppImage"
    check "installed file is executable" [ -x "$W/apps/ES-DE_x64.AppImage" ]
    "$T/esde-install.sh" -d "$W/apps" --release "file://$W/rel/latest.json" > "$W/o" 2>&1
    check "second run: already up to date" has "$W/o" "Already installed and up to date"
    printf 'fake appimage v2' > "$W/rel/ES-DE_x64.AppImage"
    mkrel 00000000000000000000000000000000
    "$T/esde-install.sh" -d "$W/apps" --release "file://$W/rel/latest.json" > "$W/o" 2>&1
    check "bad MD5: fails" [ $? -ne 0 ]
    check "bad MD5: says so" has "$W/o" "MD5 mismatch"
    check "bad MD5: old copy kept" [ "$(cat "$W/apps/ES-DE_x64.AppImage")" = "fake appimage v1" ]
    check "bad MD5: no partial file left" [ ! -e "$W/apps/ES-DE_x64.AppImage.part" ]
    mkrel "$(md5sum "$W/rel/ES-DE_x64.AppImage" | cut -d' ' -f1)"
    "$T/esde-install.sh" -d "$W/apps" --release "file://$W/rel/latest.json" > "$W/o" 2>&1
    check "update replaces a different copy" [ "$(cat "$W/apps/ES-DE_x64.AppImage")" = "fake appimage v2" ]
else
    echo "  (skipped: needs x86-64 and jq)"
fi
mkdir -p "$W/dl"; printf 'emu' > "$W/dl/Eden-Linux-test.AppImage"; printf 'x' > "$W/dl/notes.txt"
"$T/esde-install.sh" -n --no-esde -d "$W/apps" --emulator "$W/dl/Eden-Linux-test.AppImage" > "$W/o" 2>&1
check "emulator dry run links nothing" [ ! -e "$W/apps/Eden-Linux-test.AppImage" ]
"$T/esde-install.sh" --no-esde -d "$W/apps" --emulator "$W/dl/Eden-Linux-test.AppImage" > "$W/o" 2>&1
check "emulator linked" [ "$(readlink -f "$W/apps/Eden-Linux-test.AppImage")" = "$W/dl/Eden-Linux-test.AppImage" ]
check "emulator made executable" [ -x "$W/dl/Eden-Linux-test.AppImage" ]
"$T/esde-install.sh" --no-esde -d "$W/apps" --emulator "$W/dl/Eden-Linux-test.AppImage" > "$W/o" 2>&1
check "emulator again: already in place" has "$W/o" "Already in place"
"$T/esde-install.sh" --no-esde -d "$W/apps" --emulator "$W/dl/notes.txt" > "$W/o" 2>&1
check "non-AppImage refused" [ $? -ne 0 ]
printf 'emu2' > "$W/dl/Ryujinx-test.AppImage"
"$T/esde-install.sh" --no-esde --move -d "$W/apps" --emulator "$W/dl/Ryujinx-test.AppImage" > "$W/o" 2>&1
check "--move moves the file" [ -f "$W/apps/Ryujinx-test.AppImage" ] && [ ! -L "$W/apps/Ryujinx-test.AppImage" ] && [ ! -e "$W/dl/Ryujinx-test.AppImage" ]

echo "== esde-roms.sh"
H="$W/home"; R="$W/roms"; G="$W/games"; G2="$W/games2"
mkdir -p "$G" "$G2" "$W/snes"
"$T/esde-roms.sh" -n -H "$H" -r "$R" switch="$G" > "$W/o" 2>&1
check "dry run: nothing created" [ ! -e "$R" ] && [ ! -e "$H/settings/es_settings.xml" ]
"$T/esde-roms.sh" -H "$H" -r "$R" switch="$G" > "$W/o" 2>&1
check "link created" [ "$(readlink -f "$R/switch")" = "$G" ]
check "ROMDirectory written" [ "$(esde_setting_get "$H/settings/es_settings.xml" ROMDirectory)" = "$R" ]
"$T/esde-roms.sh" -H "$H" -r "$R" switch="$G" > "$W/o" 2>&1
check "again: already linked" has "$W/o" "already linked"
"$T/esde-roms.sh" -H "$H" -r "$R" switch="$G2" > "$W/o" 2>&1
check "repointed" [ "$(readlink -f "$R/switch")" = "$G2" ]
mkdir -p "$R/snes"; echo info > "$R/snes/systeminfo.txt"
"$T/esde-roms.sh" -H "$H" -r "$R" snes="$W/snes" > "$W/o" 2>&1
check "ES-DE's empty system folder replaced by a link" [ -L "$R/snes" ]
mkdir -p "$R/n64"; echo rom > "$R/n64/game.z64"
"$T/esde-roms.sh" -H "$H" -r "$R" n64="$G" > "$W/o" 2>&1
check "real folder with files: fails" [ $? -ne 0 ]
check "real folder with files: untouched" [ -f "$R/n64/game.z64" ] && [ ! -L "$R/n64" ]
"$T/esde-roms.sh" -H "$H" -r "$R" "bad name=$G" > "$W/o" 2>&1
check "bad system name refused" [ $? -ne 0 ]
"$T/esde-roms.sh" -u -H "$H" -r "$R" snes n64 > "$W/o" 2>&1
check "unlink removes the link" [ ! -e "$R/snes" ]
check "unlink leaves real folders" [ -f "$R/n64/game.z64" ]
check "unlink leaves the games folder" [ -d "$W/snes" ]

echo "== esde-gamelist.sh"
"$T/esde-roms.sh" -H "$H" -r "$R" switch="$G" > /dev/null 2>&1
GL="$H/gamelists/switch/gamelist.xml"
mkdir -p "$G/Kart & Co [0100152000022000]"
for f in "Kart & Co [0100152000022000]/base.nsp" "Kart & Co [0100152000022000]/upd.nsp" solo.nsp dlc.nsp old.nsp merged.nsp; do : > "$G/$f"; done
cat > "$W/scan" <<EOF
GROUP	0100152000022000	Kart & Co [0100152000022000]	base v0, update v1, 1 DLC, 3 files
FILE	0100152000022000	$G/Kart & Co [0100152000022000]/base.nsp	Base v0
FILE	0100152000022000	$G/Kart & Co [0100152000022000]/upd.nsp	Update v1507328 (3.0.3)
FILE	0100152000022000	$G/dlc.nsp	DLC 0100152000023001 v65536
GROUP	01000000000a0000	Solo "Game" <x> [01000000000A0000]	base v0, 1 file
FILE	01000000000a0000	$G/solo.nsp	Base v0
GROUP	01000000000b0000	Twice [01000000000B0000]	base v65536, 2 files
FILE	01000000000b0000	$G/old.nsp	Base v0
FILE	01000000000b0000	$G/merged.nsp	Base v65536 + Update v131072 (1.2)
FILE	01000000000b0000	/elsewhere/x.nsp	Base v0
EOF
gl() { "$T/esde-gamelist.sh" -H "$H" -r "$R" "$@"; }
gl -n --from "$W/scan" sync switch > "$W/o" 2>&1
check "dry run: no gamelist written" [ ! -e "$GL" ]
check "dry run shows the change" has "$W/o" "+		<name>Kart &amp; Co</name>"
gl --from "$W/scan" sync switch > "$W/o" 2>&1
check "sync exits 0" [ $? -eq 0 ]
check "gamelist is valid XML" xmllint --noout "$GL"
L="$(gl list switch)"
row() { printf '%s\n' "$L" | grep -F -- "$1"; }
check "base file: game name, visible" [ "$(row $'\t./Kart & Co [0100152000022000]/base.nsp\t' | cut -f3,4)" = $'Kart & Co\t-' ]
check "game folder: named" [ "$(row $'folder\t./Kart & Co [0100152000022000]\t' | cut -f3)" = "Kart & Co" ]
check "game folder: folder link to the game file" has "$GL" "<folderlink>base.nsp</folderlink>"
check "update hidden" [ "$(row 'upd.nsp' | cut -f4)" = hidden ]
check "DLC hidden, named" [ "$(row 'dlc.nsp' | cut -f3,4)" = $'Kart & Co (DLC)\thidden' ]
check "special characters kept" [ "$(row 'solo.nsp' | cut -f3)" = 'Solo "Game" <x>' ]
check "merged file is the one to launch" [ "$(row 'merged.nsp' | cut -f4)" = "-" ]
check "older base copy hidden" [ "$(row 'old.nsp' | cut -f4)" = hidden ]
check "file outside the system folder skipped" not has "$GL" "x.nsp"
check "summary counts" has "$W/o" "3 game(s): 3 to launch, 1 game folder(s) linked, 3 file(s) hidden"
cp "$GL" "$W/gl1"
gl --from "$W/scan" sync switch > "$W/o" 2>&1
check "sync again: unchanged" has "$W/o" "Gamelist unchanged"
# what ES-DE and the user add must survive a sync
awk '
    /<gameList>/ { print; print "\t<alternativeEmulator>\n\t\t<label>Ryujinx (Standalone)</label>\n\t</alternativeEmulator>"; next }
    /<name>Solo/ { print "\t\t<name>My Solo</name>\n\t\t<desc>Line one\nline &amp; two</desc>\n\t\t<favorite>true</favorite>\n\t\t<rating>0.8</rating>\n\t\t<unknowntag>x</unknowntag>"; next }
    { print }' "$W/gl1" > "$GL"
cp "$GL" "$W/gl2"
gl --from "$W/scan" sync switch > "$W/o" 2>&1
check "user edits, multi-line text, unknown tags, alternativeEmulator kept" cmp -s "$GL" "$W/gl2"
gl --names --from "$W/scan" sync switch > "$W/o" 2>&1
check "--names overwrites a custom name" [ "$(gl list switch | grep solo.nsp | cut -f3)" = 'Solo "Game" <x>' ]
check "--names keeps the rest" has "$GL" "<rating>0.8</rating>"
check "backup kept" [ -f "$GL.bak" ]
gl set switch solo.nsp favorite > /dev/null 2>&1
check "set without value removes a tag" not has "$GL" "<favorite>"
gl set switch ./solo.nsp kidgame true > /dev/null 2>&1
check "set adds a tag" has "$GL" "<kidgame>true</kidgame>"
gl set switch solo.nsp favorite true > /dev/null 2>&1
check "list: favorite column" [ "$(gl list switch | grep solo.nsp | cut -f4,5)" = $'-\tfavorite' ]
gl set switch new.nsp name "Brand new" > /dev/null 2>&1
check "set creates an entry" [ "$(gl list switch | grep new.nsp | cut -f1,3)" = $'game\tBrand new' ]
gl set switch solo.nsp path x > /dev/null 2>&1
check "path can't be set" [ $? -ne 0 ]
rm "$G/old.nsp"
gl -n clean switch > "$W/o" 2>&1
check "clean dry run lists missing files" has "$W/o" "would remove: ./old.nsp"
check "clean dry run keeps the entry" has "$GL" "./old.nsp"
gl clean switch > "$W/o" 2>&1
check "clean removes missing files" not has "$GL" "./old.nsp"
check "clean removes entries for never-existing files" not has "$GL" "./new.nsp"
check "clean keeps the rest" has "$GL" "./solo.nsp"
check "gamelist still valid XML" xmllint --noout "$GL"
gl bogus switch > /dev/null 2>&1
check "unknown command fails" [ $? -ne 0 ]
gl list "Bad/System" > /dev/null 2>&1
check "bad system name fails" [ $? -ne 0 ]

echo "== esde-uninstall.sh"
M="$XDG_CONFIG_HOME/curator/es-de-installed.tsv"
rm -f "$M"
U="$W/u"; A="$U/apps"; H="$U/home"; R="$U/roms"; G="$U/games"
mkdir -p "$G" "$U/dl" "$H/settings"
: > "$G/game.nsp"
printf '<?xml version="1.0"?>\n<string name="ROMDirectory" value="~/old" />\n<bool name="X" value="true" />\n' > "$H/settings/es_settings.xml"
printf 'emu' > "$U/dl/Eden-u.AppImage"; printf 'emu2' > "$U/dl/Ryujinx-u.AppImage"
if [ "$(uname -m)" = x86_64 ] && command -v jq >/dev/null; then
    "$T/esde-install.sh" -d "$A" --release "file://$W/rel/latest.json" > /dev/null 2>&1
fi
"$T/esde-install.sh" --no-esde -d "$A" --emulator "$U/dl/Eden-u.AppImage" > /dev/null 2>&1
"$T/esde-install.sh" --no-esde --move -d "$A" --emulator "$U/dl/Ryujinx-u.AppImage" > /dev/null 2>&1
"$T/esde-roms.sh" -H "$H" -r "$R" switch="$G" > /dev/null 2>&1
echo "ES-DE list" > "$R/systems.txt"; mkdir -p "$R/gc"; echo info > "$R/gc/systeminfo.txt"
mkdir -p "$H/gamelists/switch"; echo '<gameList/>' > "$H/gamelists/switch/gamelist.xml"
check "manifest records the changes" [ "$(wc -l < "$M")" -ge 5 ]
"$T/esde-uninstall.sh" -n -H "$H" > "$W/o" 2>&1
check "uninstall dry run: link still there" [ -L "$R/switch" ]
check "uninstall dry run: emulator link still there" [ -L "$A/Eden-u.AppImage" ]
check "uninstall dry run says it would remove the ROM folder" has "$W/o" "would: remove the ROM folder"
check "uninstall dry run: manifest kept" [ -s "$M" ]
"$T/esde-uninstall.sh" -H "$H" > "$W/o" 2>&1
check "uninstall exits 0" [ $? -eq 0 ]
check "ROM link removed" [ ! -e "$R/switch" ] && [ ! -L "$R/switch" ]
check "game files untouched" [ -f "$G/game.nsp" ]
check "ROM folder (created by Curator, only ES-DE leftovers) removed" [ ! -e "$R" ]
check "ROMDirectory restored" [ "$(esde_setting_get "$H/settings/es_settings.xml" ROMDirectory)" = "~/old" ]
check "other settings kept" has "$H/settings/es_settings.xml" '<bool name="X" value="true" />'
if [ "$(uname -m)" = x86_64 ] && command -v jq >/dev/null; then
    check "ES-DE AppImage deleted" [ ! -e "$A/ES-DE_x64.AppImage" ]
fi
check "emulator link removed" [ ! -e "$A/Eden-u.AppImage" ] && [ ! -L "$A/Eden-u.AppImage" ]
check "linked emulator itself kept" [ -f "$U/dl/Eden-u.AppImage" ]
check "moved emulator back where it was" [ -f "$U/dl/Ryujinx-u.AppImage" ] && [ ! -e "$A/Ryujinx-u.AppImage" ]
check "ES-DE data kept" [ -f "$H/gamelists/switch/gamelist.xml" ]
check "manifest emptied and removed" [ ! -e "$M" ]
"$T/esde-uninstall.sh" -H "$H" > "$W/o" 2>&1
check "second uninstall: nothing to do" has "$W/o" "Nothing recorded"
# changed since: a repointed link and a user file in the ROM folder stay
"$T/esde-roms.sh" -H "$H" -r "$R" switch="$G" > /dev/null 2>&1
ln -sfn "$U/dl" "$R/switch"; : > "$R/my-notes.txt"
esde_setting_set "$H/settings/es_settings.xml" string ROMDirectory "~/old"
"$T/esde-roms.sh" -H "$H" -r "$R" snes="$G" > /dev/null 2>&1
"$T/esde-uninstall.sh" -H "$H" > "$W/o" 2>&1
check "repointed link left alone" [ "$(readlink -f "$R/switch")" = "$U/dl" ]
check "our other link removed" [ ! -e "$R/snes" ]
check "ROM folder with your files kept" [ -f "$R/my-notes.txt" ]
check "kept things reported" has "$W/o" "now points elsewhere"
# purge, with a backup
"$T/esde-uninstall.sh" --purge --backup "$U/backup.tar.gz" -H "$H" > "$W/o" 2>&1
check "purge deletes the data folder" [ ! -e "$H" ]
check "backup made first" tar -tzf "$U/backup.tar.gz" home/gamelists/switch/gamelist.xml
mkdir -p "$U/notesde/stuff"
"$T/esde-uninstall.sh" --purge -H "$U/notesde" > "$W/o" 2>&1
check "purge refuses a folder that isn't ES-DE's" [ -d "$U/notesde/stuff" ]
"$T/esde-uninstall.sh" --backup "$U/b2.tar.gz" -H "$H" > "$W/o" 2>&1
check "--backup without --purge refused" [ $? -ne 0 ]

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
