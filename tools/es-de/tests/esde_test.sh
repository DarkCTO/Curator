#!/usr/bin/env bash
# tests/esde_test.sh - tests for the ES-DE tool's scripts, all offline and
# synthetic: a fake release file (file:// URL) and fake AppImages for
# esde-install.sh, a temporary ROM folder and ES-DE data folder for
# esde-roms.sh, and saved scans for esde-gamelist.sh.
set -uo pipefail

T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
# a home of its own: nothing here may touch your real ~/.config, ~/.cache
# (merged games, ScreenScraper's answers) or ~/.local/share
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_CACHE_HOME="$W/cache" XDG_DATA_HOME="$W/data"
mkdir -p "$HOME"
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
mkdir -p "$W/main/NES" "$W/main/Nintendo/snes" "$W/main/.hidden/psx" "$W/main/switch"
check "system subfolder: named after the ES-DE system, any case" [ "$(esde_system_subdir "$W/main" nes)" = "$W/main/NES" ]
check "system subfolder: one level further down" [ "$(esde_system_subdir "$W/main/" snes)" = "$W/main/Nintendo/snes" ]
check "system subfolder: hidden folders skipped, none found" not esde_system_subdir "$W/main" psx
check "system subfolder: the folder itself when named so" [ "$(esde_system_subdir "$W/main/switch" switch)" = "$W/main/switch" ]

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
H="$W/home"; R="$W/roms"; G="$W/games"
mkdir -p "$G/Kart & Co [0100152000022000]"
for f in "Kart & Co [0100152000022000]/base.nsp" "Kart & Co [0100152000022000]/upd.nsp" dlc.nsp solo.nsp lone-update.nsp; do printf 'x' > "$G/$f"; done
cat > "$W/rscan" <<EOF
GROUP	0100152000022000	Kart & Co [0100152000022000]	base v0, update v1, 1 DLC, 3 files
FILE	0100152000022000	$G/Kart & Co [0100152000022000]/base.nsp	Base v0
FILE	0100152000022000	$G/Kart & Co [0100152000022000]/upd.nsp	Update v1507328 (3.0.3)
FILE	0100152000022000	$G/dlc.nsp	DLC 0100152000023001 v65536
GROUP	01000000000a0000	Solo: The "Game" [01000000000A0000]	base v0, 1 file
FILE	01000000000a0000	$G/solo.nsp	Base v0
GROUP	01000000000c0000	Lonely [01000000000C0000]	no base game, update v1, 1 file
FILE	01000000000c0000	$G/lone-update.nsp	Update v65536
EOF
# a stand-in for the Switch tool: scan from the file above, "merge" = a file in the cache
FT="$W/faketool/tui.sh"; mkdir -p "$W/faketool"
# (the title ID is 0100152000022000 for Kart's files, else made from the first
# file's name; a "merge" is a sparse file of $FAKE_SIZE bytes)
cat > "$FT" <<'EOF'
#!/usr/bin/env bash
# curator-tool-games: yes
# curator-esde-system: switch
case "$1" in
    --scan) cat "$RSCAN" ;;
    --playable)
        shift; dry=0; [ "$1" = -n ] && { dry=1; shift; }
        c="$1"; shift
        if [ $# -eq 1 ]; then [ $dry -eq 1 ] && printf 'ready\t%s\n' "$1" || echo "$1"; exit 0; fi
        case "$1" in *Kart*) id=0100152000022000 ;; *) id="$(printf '%s' "$1" | md5sum | cut -c1-16)" ;; esac
        m="$c/$id/merged.nsp"
        if [ $dry -eq 1 ]; then
            if [ -f "$m" ]; then printf 'ready\t%s\n' "$m"; else printf 'merge\t%s\t%s\n' "${FAKE_SIZE:-1000}" "$c/$id"; fi
            exit 0
        fi
        [ -f "$m" ] || { mkdir -p "$c/$id"; truncate -s "${FAKE_SIZE:-1000}" "$m"; }
        echo "$m" ;;
esac
EOF
chmod +x "$FT"; export RSCAN="$W/rscan"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > %q\n' "$W/emu-args" > "$W/fake-emu"; chmod +x "$W/fake-emu"
before="$(cd "$G" && find . -printf '%p %s %T@\n' | sort)"
rr() { "$T/esde-roms.sh" -H "$H" -r "$R" -c "$W/cache" --tool "$FT" "$@"; }
rr -n switch="$G" > "$W/o" 2>&1
check "dry run: nothing created" [ ! -e "$R" ] && [ ! -e "$H/settings/es_settings.xml" ]
check "dry run lists the entries" has "$W/o" "would add: Kart & Co [0100152000022000].sh"
rr switch="$G" > "$W/o" 2>&1
check "make entries exits 0" [ $? -eq 0 ]
check "system folder is a real folder" [ -d "$R/switch" ] && [ ! -L "$R/switch" ]
check "one launcher per game" [ "$(find "$R/switch" -name '*.sh' | wc -l)" -eq 2 ]
check "launcher named after the game" [ -x "$R/switch/Kart & Co [0100152000022000].sh" ]
check "unsafe characters left out of names" [ -f "$R/switch/Solo - The Game [01000000000A0000].sh" ]
check "game without a base not listed" [ -z "$(find "$R/switch" -name '*Lonely*')" ]
check "no update or DLC entries" [ "$(find "$R/switch" -mindepth 1 ! -name .curator-entries | wc -l)" -eq 2 ]
check "summary counts" has "$W/o" "merge mode: 3 game(s): 2 added, 0 updated, 0 removed, 1 without a base game not listed"
check "ROMDirectory written" [ "$(esde_setting_get "$H/settings/es_settings.xml" ROMDirectory)" = "$R" ]
C="$H/custom_systems/es_systems.xml"
check "custom switch system written" [ "$(esde_override_state "$C" switch)" = curator ]
check "custom systems file is valid XML" xmllint --noout "$C"
check "custom system runs the launchers" has "$C" '%EMULATOR_OS-SHELL% %ROM% eden'
check "games folder unchanged" [ "$(cd "$G" && find . -printf '%p %s %T@\n' | sort)" = "$before" ]
out="$(bash "$R/switch/Kart & Co [0100152000022000].sh" --prepare 2>/dev/null)"
check "launcher --prepare gives the merged file" [ "$out" = "$W/cache/switch/0100152000022000/merged.nsp" ]
ESDE_LAUNCH_EMULATOR="$W/fake-emu" bash "$R/switch/Kart & Co [0100152000022000].sh" eden > /dev/null 2>&1
check "launcher starts Eden on the merged file" [ "$(tr '\n' ' ' < "$W/emu-args")" = "-f -g $W/cache/switch/0100152000022000/merged.nsp " ]
ESDE_LAUNCH_EMULATOR="$W/fake-emu" bash "$R/switch/Solo - The Game [01000000000A0000].sh" ryujinx > /dev/null 2>&1
check "single-file game: plays the file itself (Ryujinx)" [ "$(cat "$W/emu-args")" = "$G/solo.nsp" ]
check "launch log written" [ -s "$W/cache/switch/launch.log" ]
rr switch="$G" > "$W/o" 2>&1
check "again: entries updated, none added" has "$W/o" "0 added, 2 updated, 0 removed"
grep -v solo "$W/rscan" > "$W/rscan2" && cp "$W/rscan2" "$W/rscan"
rr switch="$G" > "$W/o" 2>&1
check "entry for a game that's gone removed" [ ! -e "$R/switch/Solo - The Game [01000000000A0000].sh" ]
: > "$R/switch/my-own.txt"
rr -m base switch="$G" > "$W/o" 2>&1
check "base mode: link to the base file" [ "$(readlink "$R/switch/Kart & Co [0100152000022000].nsp")" = "$G/Kart & Co [0100152000022000]/base.nsp" ]
check "base mode: launchers removed" [ -z "$(find "$R/switch" -name '*.sh')" ]
check "base mode: custom system removed" [ "$(esde_override_state "$C" switch)" = none ]
check "base mode: custom file Curator created deleted" [ ! -e "$C" ]
check "your own file in the folder kept" [ -f "$R/switch/my-own.txt" ]
rm "$R/switch/my-own.txt"
mkdir -p "$H/custom_systems"
printf '<?xml version="1.0"?>\n<systemList>\n    <system>\n        <name>snes</name>\n    </system>\n</systemList>\n' > "$C"
rr switch="$G" > "$W/o" 2>&1
check "existing custom systems kept" has "$C" "<name>snes</name>"
check "Curator's entry added next to them" [ "$(esde_override_state "$C" switch)" = curator ]
check "custom file still valid XML" xmllint --noout "$C"
printf '<?xml version="1.0"?>\n<systemList>\n    <system>\n        <name>switch</name>\n    </system>\n</systemList>\n' > "$W/own.xml"
H2="$W/home2"; mkdir -p "$H2/custom_systems"; cp "$W/own.xml" "$H2/custom_systems/es_systems.xml"
"$T/esde-roms.sh" -H "$H2" -r "$W/roms2" -c "$W/cache" --tool "$FT" switch="$G" > "$W/o" 2>&1
check "your own switch system: falls back to base mode" has "$W/o" "using base mode"
check "your own switch system untouched" cmp -s "$W/own.xml" "$H2/custom_systems/es_systems.xml"
mkdir -p "$W/roms3/switch"; : > "$W/roms3/switch/game.nsp"
"$T/esde-roms.sh" -H "$H2" -r "$W/roms3" --tool "$FT" switch="$G" > "$W/o" 2>&1
check "system folder with someone else's files: refused" [ $? -ne 0 ] && [ -f "$W/roms3/switch/game.nsp" ] && [ ! -e "$W/roms3/switch/.curator-entries" ]
mkdir -p "$W/roms4"; ln -s "$G" "$W/roms4/switch"; manifest_add romlink "$W/roms4/switch" "$G"
"$T/esde-roms.sh" -H "$H2" -r "$W/roms4" --tool "$FT" -m base switch="$G" > "$W/o" 2>&1
check "old whole-folder link replaced by entries" [ -d "$W/roms4/switch" ] && [ ! -L "$W/roms4/switch" ] && [ -f "$W/roms4/switch/.curator-entries" ]
check "games folder still unchanged" [ "$(cd "$G" && find . -printf '%p %s %T@\n' | sort)" = "$before" ]
rr -u switch > "$W/o" 2>&1
check "-u removes the entries and folder" [ ! -e "$R/switch" ]
check "-u removes Curator's custom system, keeps yours" [ "$(esde_override_state "$C" switch)" = none ] && has "$C" "<name>snes</name>"
"$T/esde-roms.sh" -H "$H" -r "$R" "bad name=$G" > "$W/o" 2>&1
check "bad system name refused" [ $? -ne 0 ]

# a tool whose games are single files with no title IDs (like the NES tool)
NG="$W/games-nesx"; mkdir -p "$NG"; : > "$NG/a.nes"; : > "$NG/b.zip"; : > "$NG/b2.nes"; : > "$NG/c.nes"
printf 'GROUP\tnes-0000000a\tGame A (USA)\tNo-Intro verified\nFILE\tnes-0000000a\t%s\tverified\nFILE\tnes-0000000a\t%s\theader differs\n' "$NG/b2.nes" "$NG/a.nes" > "$W/nscan"
printf 'GROUP\tnes-0000000b\tGame B: Part 2\tunknown dump\nFILE\tnes-0000000b\t%s\tunknown\n' "$NG/b.zip" >> "$W/nscan"
printf 'GROUP\tnes-0000000c\tGame A (USA)\tunknown dump\nFILE\tnes-0000000c\t%s\tunknown\n' "$NG/c.nes" >> "$W/nscan"
"$T/esde-roms.sh" -H "$H" -r "$W/roms8" --from "$W/nscan" nesx="$NG" > "$W/o" 2>&1
check "single-file games: one link per game, named by the game alone" [ "$(readlink "$W/roms8/nesx/Game A (USA).nes")" = "$NG/b2.nes" ]
check "single-file games: the tool's first (best) file is the one linked" not has "$W/o" "a.nes"
check "single-file games: ':' made safe, extension kept" [ -L "$W/roms8/nesx/Game B - Part 2.zip" ]
check "single-file games: two games with one name: (2)" [ "$(readlink "$W/roms8/nesx/Game A (USA) (2).nes")" = "$NG/c.nes" ]
# filtered out by a game tool (a folder named "filtered"): no entry; a game with an unfiltered copy keeps it
mkdir -p "$NG/filtered/sub"; : > "$NG/filtered/d.nes"; : > "$NG/filtered/sub/e.nes"; : > "$NG/e2.nes"
printf 'GROUP\tnes-0000000d\tGame D (USA) (Pirate)\tunknown dump, filtered out\nFILE\tnes-0000000d\t%s\tfiltered out; unknown\n' "$NG/filtered/d.nes" >> "$W/nscan"
printf 'GROUP\tnes-0000000e\tGame E (USA)\tunknown dump\nFILE\tnes-0000000e\t%s\tfiltered out; unknown\nFILE\tnes-0000000e\t%s\tunknown\n' "$NG/filtered/sub/e.nes" "$NG/e2.nes" >> "$W/nscan"
"$T/esde-roms.sh" -H "$H" -r "$W/roms8" --from "$W/nscan" nesx="$NG" > "$W/o" 2>&1
check "filtered games get no entry" [ ! -e "$W/roms8/nesx/Game D (USA) (Pirate).nes" ] && has "$W/o" "1 filtered out"
check "a game's unfiltered copy is linked, not its filtered one" [ "$(readlink "$W/roms8/nesx/Game E (USA).nes")" = "$NG/e2.nes" ]
check "esde_filtered: below the games folder only" esde_filtered "$NG/filtered/d.nes" "$NG" && not esde_filtered "$NG/a.nes" "$NG" && not esde_filtered "/x/filtered/g/a.nes" "/x/filtered/g"

# a system no Curator tool handles: its folder is linked as is
GB="$W/games-x68k"; mkdir -p "$GB"; : > "$GB/Some Game (Japan).dim"
mkdir -p "$W/roms5/x68000"
"$T/esde-roms.sh" -n -H "$H" -r "$W/roms5" x68000="$GB" > "$W/o" 2>&1
check "no tool for the system: dry run says it would link" has "$W/o" "would: link x68000 -> " && [ -d "$W/roms5/x68000" ] && [ ! -L "$W/roms5/x68000" ]
"$T/esde-roms.sh" -H "$H" -r "$W/roms5" x68000="$GB" > "$W/o" 2>&1
check "no tool for the system: its folder is linked (empty folder replaced)" [ $? -eq 0 ] && [ "$(readlink "$W/roms5/x68000")" = "$GB" ]
check "the link is recorded for uninstall" grep -qxF "romlink	$W/roms5/x68000	$GB" "$(esde_manifest)"
"$T/esde-roms.sh" -H "$H" -r "$W/roms5" x68000="$GB" > "$W/o" 2>&1
check "second run: the link is already there" has "$W/o" "already there"
GB2="$W/games-x68k2"; mkdir -p "$GB2"
"$T/esde-roms.sh" -H "$H" -r "$W/roms5" x68000="$GB2" > "$W/o" 2>&1
check "another games folder: the link is moved" [ "$(readlink "$W/roms5/x68000")" = "$GB2" ]
mkdir -p "$W/roms6/x68000"; : > "$W/roms6/x68000/mine.dim"
"$T/esde-roms.sh" -H "$H" -r "$W/roms6" x68000="$GB" > "$W/o" 2>&1
check "a folder with someone else's files: not replaced" [ $? -ne 0 ] && [ -f "$W/roms6/x68000/mine.dim" ] && [ ! -L "$W/roms6/x68000" ]
mkdir -p "$W/roms7"; ln -s "$GB" "$W/roms7/x68000"
"$T/esde-roms.sh" -H "$H" -r "$W/roms7" x68000="$GB2" > "$W/o" 2>&1
check "a link Curator didn't make: left alone" [ $? -ne 0 ] && [ "$(readlink "$W/roms7/x68000")" = "$GB" ]
"$T/esde-roms.sh" -H "$H" -r "$W/roms5" -u x68000 > "$W/o" 2>&1
check "-u removes the link, not the games" [ ! -e "$W/roms5/x68000" ] && [ -f "$GB/Some Game (Japan).dim" ]

# a tool whose games are launchers (curator-esde-launchers: yes, the eXo
# converter): a link per game, and a custom system entry that runs them
LT="$W/launch-tool"; LG="$W/games-w3x"; mkdir -p "$LT" "$LG"
printf '#!/usr/bin/env bash\n# curator-tool-games: yes\n# curator-esde-system: windows3x\n# curator-esde-launchers: yes\n' > "$LT/tui.sh"
printf '#!/usr/bin/env bash\n# curator-launcher: exo\tP\tA\necho a\n' > "$LG/Game A (1993).sh"
printf 'GROUP\twindows3x/P/A\tGame A (1993)\tP, played with rust-dos\nFILE\twindows3x/P/A\t%s\tlauncher (rust-dos)\nFILE\twindows3x/P/A\t%s\tgame zip in the collection, 1MB\n' "$LG/Game A (1993).sh" "$W/coll/Game A (1993).zip" > "$W/lscan"
"$T/esde-roms.sh" -H "$H" -r "$W/roms9" --tool "$LT/tui.sh" --from "$W/lscan" windows3x="$LG" > "$W/o" 2>&1
check "launchers: one link per game, to its launcher" [ "$(readlink "$W/roms9/windows3x/Game A (1993).sh")" = "$LG/Game A (1993).sh" ]
check "launchers: ES-DE told to run them (custom system entry)" grep -q 'Curator launcher">%EMULATOR_OS-SHELL% %ROM%' "$H/custom_systems/es_systems.xml" \
    && [ "$(esde_override_state "$H/custom_systems/es_systems.xml" windows3x)" = curator ]
"$T/esde-roms.sh" -H "$H" -r "$W/roms9" -u windows3x > "$W/o" 2>&1
check "launchers: -u removes the links and the entry" [ ! -e "$W/roms9/windows3x" ] && [ "$(esde_override_state "$H/custom_systems/es_systems.xml" windows3x)" = none ]

echo "== esde-cache.sh"
CR="$W/ccache"
mkentry() {   # mkentry <id> <size> <age in days>
    mkdir -p "$CR/switch/$1"; truncate -s "$2" "$CR/switch/$1/game-$1.nsp"
    touch -d "$3 days ago" "$CR/switch/$1/.last-used"
}
reset_cache() {
    rm -rf "$CR"
    mkentry aaaaaaaaaaaaaaaa 3G 30; mkentry bbbbbbbbbbbbbbbb 3G 20; mkentry cccccccccccccccc 3G 10
}
ec() { "$T/esde-cache.sh" -c "$CR" "$@"; }
reset_cache
ec status --tsv > "$W/o"
check "status: oldest first" [ "$(grep ENTRY "$W/o" | cut -f2 | tr '\n' ' ')" = "switch/aaaaaaaaaaaaaaaa switch/bbbbbbbbbbbbbbbb switch/cccccccccccccccc " ]
check "status: total" [ "$(grep TOTAL "$W/o" | cut -f2)" -ge $((9 * 1024 * 1024 * 1024)) ]
ec status > "$W/o"
check "status: readable summary" has "$W/o" "3 merged game(s), 9.0GB in all; limit: none"
ec --limit 8G -n fit $((4 * 1024 * 1024 * 1024)) > "$W/o"
check "fit dry run: removes nothing" [ -d "$CR/switch/aaaaaaaaaaaaaaaa" ]
check "fit dry run: says what it would remove" has "$W/o" "would remove: switch/aaaaaaaaaaaaaaaa"
ec --limit 8G fit $((4 * 1024 * 1024 * 1024)) > "$W/o"
check "fit: played longest ago removed first, until it fits" [ ! -e "$CR/switch/aaaaaaaaaaaaaaaa" ] && [ ! -e "$CR/switch/bbbbbbbbbbbbbbbb" ]
check "fit: most recent kept" [ -d "$CR/switch/cccccccccccccccc" ]
reset_cache
ec --limit 10G fit 0 > "$W/o"
check "fit: under the limit, nothing removed" [ "$(ec status --tsv | grep -c ENTRY)" -eq 3 ]
ec --limit 5G fit 0 --keep "$CR/switch/aaaaaaaaaaaaaaaa" > "$W/o"
check "fit: the game's own entry is kept even if oldest" [ -d "$CR/switch/aaaaaaaaaaaaaaaa" ]
check "fit: others removed to get under a lowered limit" [ ! -e "$CR/switch/bbbbbbbbbbbbbbbb" ] && [ -d "$CR/switch/cccccccccccccccc" ]
reset_cache
ec --limit 2G fit $((3 * 1024 * 1024 * 1024)) > "$W/o"
check "fit: merge bigger than the limit is reported" has "$W/o" "bigger than the limit"
check "fit: and everything else was cleared for it" [ "$(ec status --tsv | grep -c ENTRY)" -eq 0 ]
reset_cache
ec fit $((100 * 1024 * 1024 * 1024)) > "$W/o"
check "fit: no limit, nothing removed" [ "$(ec status --tsv | grep -c ENTRY)" -eq 3 ]
ec --mode saving fit 1000 --keep "$CR/switch/cccccccccccccccc" > "$W/o"
check "space-saving: every other merged game removed" [ "$(ec status --tsv | grep ENTRY | cut -f2)" = "switch/cccccccccccccccc" ]
reset_cache
( exec 8> "$CR/switch/aaaaaaaaaaaaaaaa/.lock"; flock 8; sleep 3 ) &
sleep 0.5
ec --mode saving fit 1000 > "$W/o"
check "a game being merged is never removed" [ -d "$CR/switch/aaaaaaaaaaaaaaaa" ] && has "$W/o" "being merged right now"
wait
reset_cache
ec clear switch/bbbbbbbbbbbbbbbb > "$W/o"
check "clear one game" [ ! -e "$CR/switch/bbbbbbbbbbbbbbbb" ] && [ -d "$CR/switch/cccccccccccccccc" ]
ec -n clear > "$W/o"
check "clear dry run keeps everything" [ "$(ec status --tsv | grep -c ENTRY)" -eq 2 ]
ec clear > "$W/o"
check "clear all" [ "$(ec status --tsv | grep -c ENTRY)" -eq 0 ]
ec --limit lots fit 0 > "$W/o" 2>&1
check "bad limit refused" [ $? -ne 0 ]
# through the launchers, with the settings from es-de.conf
mkdir -p "$XDG_CONFIG_HOME/curator"
printf 'CACHE_DIR=%s\nCACHE_MODE=saving\n' "$W/lcache" > "$XDG_CONFIG_HOME/curator/es-de.conf"
cat > "$W/rscan" <<EOF
GROUP	0100000000aa0000	Alpha [0100000000AA0000]	base v0, 2 files
FILE	0100000000aa0000	$G/alpha.nsp	Base v0
FILE	0100000000aa0000	$G/alpha-upd.nsp	Update v65536
GROUP	0100000000bb0000	Beta [0100000000BB0000]	base v0, 2 files
FILE	0100000000bb0000	$G/beta.nsp	Base v0
FILE	0100000000bb0000	$G/beta-upd.nsp	Update v65536
EOF
"$T/esde-roms.sh" -H "$H" -r "$W/lroms" -c "$W/lcache" --tool "$FT" switch="$G" > /dev/null 2>&1
ESDE_LAUNCH_EMULATOR="$W/fake-emu" bash "$W/lroms/switch/Alpha [0100000000AA0000].sh" > /dev/null 2>&1
check "launch: merged game cached" [ "$("$T/esde-cache.sh" status --tsv | grep -c ENTRY)" -eq 1 ]
check "launch: last played time recorded" [ -n "$(find "$W/lcache/switch" -name .last-used)" ]
ESDE_LAUNCH_EMULATOR="$W/fake-emu" bash "$W/lroms/switch/Beta [0100000000BB0000].sh" > /dev/null 2>&1
check "space-saving launch: the other game's merge cleared" [ "$("$T/esde-cache.sh" status --tsv | grep -c ENTRY)" -eq 1 ]
check "space-saving launch: the new game is the one cached" [ "$(cat "$W/emu-args" | tail -n1)" = "$(find "$W/lcache/switch" -name merged.nsp)" ]
check "cache actions logged" grep -q "cache: Space-saving mode" "$W/lcache/switch/launch.log"
printf 'CACHE_DIR=%s\nCACHE_LIMIT=1500\n' "$W/lcache" > "$XDG_CONFIG_HOME/curator/es-de.conf"
FAKE_SIZE=1000 ESDE_LAUNCH_EMULATOR="$W/fake-emu" bash "$W/lroms/switch/Alpha [0100000000AA0000].sh" > /dev/null 2>&1
check "limit launch: the older merge removed to stay under the limit" [ "$("$T/esde-cache.sh" status --tsv | grep -c ENTRY)" -eq 1 ]
rm -f "$XDG_CONFIG_HOME/curator/es-de.conf"
"$T/esde-roms.sh" -H "$H" -r "$W/lroms" -u switch > /dev/null 2>&1
cat > "$W/rscan" <<EOF
GROUP	0100152000022000	Kart & Co [0100152000022000]	base v0, update v1, 1 DLC, 3 files
FILE	0100152000022000	$G/Kart & Co [0100152000022000]/base.nsp	Base v0
FILE	0100152000022000	$G/Kart & Co [0100152000022000]/upd.nsp	Update v1507328 (3.0.3)
FILE	0100152000022000	$G/dlc.nsp	DLC 0100152000023001 v65536
EOF

echo "== esde-gamelist.sh (Curator entries)"
grep -q solo "$W/rscan" || cat >> "$W/rscan" <<EOF
GROUP	01000000000a0000	Solo: The "Game" [01000000000A0000]	base v0, 1 file
FILE	01000000000a0000	$G/solo.nsp	Base v0
EOF
rr switch="$G" > /dev/null 2>&1
GL="$H/gamelists/switch/gamelist.xml"
mkdir -p "$(dirname "$GL")"
printf '<?xml version="1.0"?>\n<gameList>\n\t<game>\n\t\t<path>./old-layout/upd.nsp</path>\n\t\t<name>Old</name>\n\t</game>\n</gameList>\n' > "$GL"
"$T/esde-gamelist.sh" -H "$H" -r "$R" sync switch > "$W/o" 2>&1
check "sync names Curator entries" [ "$("$T/esde-gamelist.sh" -H "$H" -r "$R" list switch | grep 'Kart' | cut -f3)" = "Kart & Co" ]
check "sync keeps punctuation in names" [ "$("$T/esde-gamelist.sh" -H "$H" -r "$R" list switch | grep 'Solo' | cut -f3)" = 'Solo: The "Game"' ]
check "sync drops entries for files that are gone" not has "$GL" "old-layout"
rr -u switch > /dev/null 2>&1
rm -rf "$GL" "$W/cache"

echo "== esde-gamelist.sh (plain folder)"
G="$W/games-plain"; mkdir -p "$G" "$R"; rm -rf "$R/switch"; ln -s "$G" "$R/switch"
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

echo "== esde-emulators.sh"
if command -v jq >/dev/null; then
(
    # its own home, so ES-DE's ~/... find rules only see what the tests put there
    export HOME="$W/eh" XDG_DATA_HOME="$W/eh/data" XDG_CONFIG_HOME="$W/eh/cfg" XDG_CACHE_HOME="$W/eh/cache"
    export ESDE_APPDATA_DIR="$W/eh/ES-DE" ESDE_RESOURCES_DIR="$W/eres" ESDE_EMULATORS_FILE="$W/emus.tsv" CURATOR_ROOT="$W/cur"
    mkdir -p "$HOME" "$W/eres" "$W/api" "$W/keysrc" "$W/cur/tools/fake" "$W/fgames/sub" "$W/nogames"
    cat > "$W/eres/es_systems.xml" <<EOF
<?xml version="1.0"?>
<systemList>
    <system>
        <name>fakesys</name>
        <fullname>Fake System</fullname>
        <path>%ROMPATH%/fakesys</path>
        <extension>.fk .FK</extension>
        <command label="Alpha (Standalone)">%EMULATOR_ALPHA% -f %ROM%</command>
        <command label="Beta &amp; Co">%EMULATOR_BETA% %ROM%</command>
        <command label="Gamma">%EMULATOR_GAMMA% %ROM%</command>
    </system>
</systemList>
EOF
    cat > "$W/eres/es_find_rules.xml" <<EOF
<?xml version="1.0"?>
<ruleList>
    <emulator name="ALPHA">
        <rule type="systempath">
            <entry>curator-test-no-such-alpha</entry>
        </rule>
        <rule type="staticpath">
            <entry>~/Applications/Alpha*.AppImage</entry>
        </rule>
    </emulator>
    <emulator name="BETA">
        <rule type="staticpath">
            <entry>~/Applications/Beta*.AppImage</entry>
        </rule>
    </emulator>
    <emulator name="GAMMA">
        <rule type="staticpath">
            <entry>~/Applications/Gamma*.AppImage</entry>
        </rule>
    </emulator>
</ruleList>
EOF
    printf '#!/usr/bin/env bash\n# curator-tool-games: yes\n# curator-esde-system: fakesys\n[ "$1" = --system-files ] && printf "key.bin\\t%%s\\n" "%s"\n' "$W/keysrc/key.bin" > "$W/cur/tools/fake/tui.sh"
    printf 'secret key' > "$W/keysrc/key.bin"
    touch "$W/fgames/a.fk" "$W/fgames/sub/b.FK" "$W/fgames/readme.txt" "$W/nogames/readme.txt"
    A="$(uname -m)"
    printf 'ALPHA\t%s\tfile://%s/api/alpha.json\t^Alpha-v[0-9.]+-x\\.AppImage$\tzsync:^Alpha\\.zsync$\tkey.bin=@DATA@/alpha/keys/key.bin\thttps://example.org\n' "$A" "$W" > "$W/emus.tsv"
    printf 'BETA\t%s\tfile://%s/api/beta.json\t^Beta-.*\\.AppImage$\t-\t-\thttps://example.org\n' "$A" "$W" >> "$W/emus.tsv"
    mkalpha() {   # mkalpha <version> [<sha1 to claim>]
        printf 'alpha emulator %s' "$1" > "$W/api/Alpha-v$1-x.AppImage"
        local sha="${2:-$(sha1sum "$W/api/Alpha-v$1-x.AppImage" | cut -d' ' -f1)}"
        printf 'zsync: 0.6.2\nFilename: Alpha-v%s-x.AppImage\nLength: %s\nSHA-1: %s\n\n\001\002binary' "$1" "$(stat -c %s "$W/api/Alpha-v$1-x.AppImage")" "$sha" > "$W/api/Alpha.zsync"
        cat > "$W/api/alpha.json" <<EOF
{"tag_name": "v$1", "assets": [
 {"name": "Alpha-v$1-y.AppImage", "browser_download_url": "file://$W/api/none", "size": 0},
 {"name": "Alpha-v$1-x.AppImage", "browser_download_url": "file://$W/api/Alpha-v$1-x.AppImage", "size": 0},
 {"name": "Alpha.zsync", "browser_download_url": "file://$W/api/Alpha.zsync", "size": 0}]}
EOF
    }
    mkbeta() {   # mkbeta <sha256 to claim>
        printf 'beta emulator' > "$W/api/Beta-1-x.AppImage"
        cat > "$W/api/beta.json" <<EOF
{"tag_name": "1", "assets": [{"name": "Beta-1-x.AppImage", "browser_download_url": "file://$W/api/Beta-1-x.AppImage", "size": 13, "digest": "sha256:$1"}]}
EOF
    }
    em() { "$T/esde-emulators.sh" "$@"; }
    AP="$HOME/Applications"
    # controllers: a stand-in for /proc/bus/input/devices, a local profile set
    printf 'I: Bus=0003 Vendor=045e Product=028e Version=0110\nN: Name="Microsoft X-Box 360 pad"\nH: Handlers=event21 js0\n\nI: Bus=0011 Vendor=0001 Product=0001 Version=ab83\nN: Name="AT Translated Set 2 keyboard"\nH: Handlers=sysrq kbd event3 leds\n\nI: Bus=0003 Vendor=1234 Product=5678 Version=0100\nN: Name="Weird Pad"\nH: Handlers=event22 js1\n' > "$W/input-devices"
    python3 -I - "$W/autoconfig.zip" <<'PYEOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("udev/Microsoft X-Box 360 pad.cfg", 'input_driver = "udev"\ninput_device = "Microsoft X-Box 360 pad"\ninput_device_display_name = "Xbox 360 Controller"\ninput_vendor_id = "1118"\ninput_product_id = "654"\ninput_b_btn = "0"\ninput_l3_btn = null # none\n')
    z.writestr("udev/Bad.cfg", 'input_device = "x"\n$(touch /tmp/pwned)\n')
    z.writestr("sdl2/Some Pad.cfg", 'input_driver = "sdl2"\ninput_device = "Some Pad"\n')
    z.writestr("android/Phone.cfg", 'input_driver = "android"\n')
    z.writestr("udev/readme.txt", 'not a profile')
PYEOF
    export ESDE_INPUT_DEVICES="$W/input-devices" ESDE_AUTOCONFIG_URL="file://$W/autoconfig.zip"
    mkalpha 1.0
    em status --tsv fakesys="$W/fgames" > "$W/o"
    check "status: games counted by ES-DE's extensions" [ "$(grep ^SYSTEM "$W/o" | cut -f3)" = 2 ]
    check "status: ES-DE's first command is the default" [ "$(grep ^SYSTEM "$W/o" | cut -f4)" = ALPHA ]
    check "status: missing, downloadable default" grep -q $'^EMU\tfakesys\tALPHA\tAlpha (Standalone)\tmissing\t-\tyes\tyes\tdownload$' "$W/o"
    check "status: alternative with an unknown source" grep -q $'^EMU\tfakesys\tGAMMA\tGamma\tmissing\t-\tno\tno\t-$' "$W/o"
    check "status: labels unescaped" grep -q $'\tBeta & Co\t' "$W/o"
    em setup fakesys="$W/nogames" > "$W/o" 2>&1
    check "setup: a system without games is skipped" has "$W/o" "no games in"
    check "setup: ... and nothing downloaded" [ ! -e "$AP" ]
    em -n setup fakesys="$W/fgames" > "$W/o" 2>&1
    check "setup dry run: says it would download" has "$W/o" "would: download file://$W/api/Alpha-v1.0-x.AppImage"
    check "setup dry run: nothing written" [ ! -e "$AP" ] && [ ! -e "$XDG_DATA_HOME/alpha" ]
    em setup fakesys="$W/fgames" > "$W/o" 2>&1
    check "setup: exits 0" [ $? -eq 0 ]
    check "setup: this machine's AppImage downloaded" cmp -s "$AP/Alpha-v1.0-x.AppImage" "$W/api/Alpha-v1.0-x.AppImage"
    check "setup: executable" [ -x "$AP/Alpha-v1.0-x.AppImage" ]
    check "setup: checked against the .zsync SHA-1 and length" has "$W/o" "checked: SHA-1 size"
    check "setup: the tool's files copied where it reads them" cmp -s "$XDG_DATA_HOME/alpha/keys/key.bin" "$W/keysrc/key.bin"
    check "setup: copied files are private" [ "$(stat -c %a "$XDG_DATA_HOME/alpha/keys/key.bin")" = 600 ]
    check "setup: recorded" grep -q $'^emulator\t'"$AP/Alpha-v1.0-x.AppImage"$'\tALPHA\tv1.0\tv1.0/Alpha-v1.0-x.AppImage/-$' "$(esde_manifest)"
    em status --tsv fakesys > "$W/o"
    check "status: now installed by Curator" grep -q $'\tALPHA\tAlpha (Standalone)\tcurator\t' "$W/o"
    em setup fakesys > "$W/o" 2>&1
    check "setup again: up to date" has "$W/o" "Up to date"
    mkalpha 1.1
    em update > "$W/o" 2>&1
    check "update: newer release downloaded" [ -x "$AP/Alpha-v1.1-x.AppImage" ]
    check "update: older copy deleted" [ ! -e "$AP/Alpha-v1.0-x.AppImage" ]
    check "update: only the newest recorded" [ "$(grep -c '^emulator' "$(esde_manifest)")" -eq 1 ]
    mkalpha 1.2 0000000000000000000000000000000000000000
    em update > "$W/o" 2>&1
    check "bad SHA-1: fails" [ $? -ne 0 ]
    check "bad SHA-1: says so" has "$W/o" "SHA-1 mismatch"
    check "bad SHA-1: old copy kept, nothing partial" [ -x "$AP/Alpha-v1.1-x.AppImage" ] && [ ! -e "$AP/Alpha-v1.2-x.AppImage" ] && [ ! -e "$AP/Alpha-v1.2-x.AppImage.part" ]
    mkalpha 1.1
    rm "$W/api/Alpha.zsync"
    em update > "$W/o" 2>&1
    check "no checksum to be had: not downloaded" has "$W/o" "can't be checked"
    mkalpha 1.1
    mkbeta 0000000000000000000000000000000000000000000000000000000000000000
    em setup --emulator beta fakesys > "$W/o" 2>&1
    check "bad SHA-256 digest: refused" has "$W/o" "SHA-256 mismatch" && [ ! -e "$AP/Beta-1-x.AppImage" ]
    mkbeta "$(printf 'beta emulator' | sha256sum | cut -d' ' -f1)"
    em setup --emulator beta fakesys > "$W/o" 2>&1
    check "an alternative on request, checked by digest and size" has "$W/o" "checked: SHA-256 size" && [ -x "$AP/Beta-1-x.AppImage" ]
    em setup --emulator gamma fakesys > "$W/o" 2>&1
    check "an emulator without a known source: install it yourself" [ $? -ne 0 ] && has "$W/o" "install it yourself"
    em setup --emulator delta fakesys > "$W/o" 2>&1
    check "an emulator ES-DE doesn't run for the system: refused" has "$W/o" "doesn't run DELTA"
    # RetroArch: a stand-in package manager, a local fake buildbot
    sed -i 's|</systemList>|    <system>\n        <name>retrosys</name>\n        <extension>.rt</extension>\n        <command label="Fake Core">%EMULATOR_RETROARCH% -L %CORE_RETROARCH%/fake_libretro.so %ROM%</command>\n    </system>\n    <system>\n        <name>retro2</name>\n        <extension>.rt</extension>\n        <command label="Other Core">%EMULATOR_RETROARCH% -L %CORE_RETROARCH%/other_libretro.so %ROM%</command>\n    </system>\n    <system>\n        <name>retro3</name>\n        <extension>.rt</extension>\n        <command label="Bad Core">%EMULATOR_RETROARCH% -L %CORE_RETROARCH%/bad_libretro.so %ROM%</command>\n    </system>\n</systemList>|' "$W/eres/es_systems.xml"
    sed -i "s|</ruleList>|    <emulator name=\"RETROARCH\">\n        <rule type=\"systempath\">\n            <entry>curator-test-retroarch</entry>\n        </rule>\n    </emulator>\n    <core name=\"RETROARCH\">\n        <rule type=\"corepath\">\n            <entry>~/.config/retroarch/cores</entry>\n            <entry>$W/corepkg</entry>\n        </rule>\n    </core>\n</ruleList>|" "$W/eres/es_find_rules.xml"
    cat > "$W/pkgtool" <<PKGEOF
#!/usr/bin/env bash
case "\$1" in
    available) case "\$2" in retroarch|libretro-fake) exit 0 ;; esac; exit 1 ;;
    installed) grep -qx "\$2" "$W/pkgstate" 2>/dev/null ;;
    install) shift; for p in "\$@"; do echo "\$p" >> "$W/pkgstate"
        case "\$p" in
            retroarch) mkdir -p "$W/bin"; printf '#!/bin/sh\n' > "$W/bin/curator-test-retroarch"; chmod +x "$W/bin/curator-test-retroarch" ;;
            libretro-fake) mkdir -p "$W/corepkg"; : > "$W/corepkg/fake_libretro.so" ;;
        esac; done ;;
esac
PKGEOF
    chmod +x "$W/pkgtool"
    mkdir -p "$W/bb"; printf 'core bytes' > "$W/bb/other_libretro.so"; printf 'bad core' > "$W/bb/bad_libretro.so"
    python3 -I - "$W/bb" <<'PYEOF'
import sys, zipfile, os
d = sys.argv[1]
for n in ("other_libretro.so", "bad_libretro.so"):
    with zipfile.ZipFile(os.path.join(d, n + ".zip"), "w") as z: z.write(os.path.join(d, n), n)
PYEOF
    printf '2026-01-01 %s other_libretro.so.zip\n2026-01-01 00000000 bad_libretro.so.zip\n' "$(cksum -a crc32b "$W/bb/other_libretro.so" | awk '{ printf "%08x", $1 }')" > "$W/bb/.index-extended"
    mkdir -p "$W/ra"; : > "$W/ra/empty.html"
    rem() { PATH="$W/bin:$PATH" ESDE_PKG_TOOL="$W/pkgtool" ESDE_CORE_URL="file://$W/bb" ESDE_RETROARCH_URL="file://$W/ra" ESDE_RETROARCH_LIST="file://$W/ra/empty.html" em "$@"; }
    rem status --tsv retrosys > "$W/o"
    check "RetroArch: installable when the package manager has it" grep -Eq $'^EMU\tretrosys\tRETROARCH\tFake Core\tmissing\t-\tyes\tyes\t(appimage|package:retroarch)$' "$W/o"
    rem -n setup retrosys > "$W/o" 2>&1
    check "RetroArch dry run: one package install, with the core's package" has "$W/o" "would: run: $W/pkgtool install retroarch libretro-fake" && [ ! -e "$W/pkgstate" ]
    rem setup retrosys > "$W/o" 2>&1
    check "RetroArch: installed with its core's package" [ $? -eq 0 ] && [ -x "$W/bin/curator-test-retroarch" ] && [ -f "$W/corepkg/fake_libretro.so" ]
    check "RetroArch: packages recorded for uninstall" grep -q $'^package\tretroarch\tcustom$' "$(esde_manifest)" && grep -q $'^package\tlibretro-fake\tcustom$' "$(esde_manifest)"
    RAC="$XDG_CONFIG_HOME/retroarch/autoconfig"
    check "controllers: libretro's Linux profiles installed where RetroArch reads them" [ -f "$RAC/udev/Microsoft X-Box 360 pad.cfg" ] && [ -f "$RAC/sdl2/Some Pad.cfg" ]
    check "controllers: other systems' drivers and non-profiles left out" [ ! -e "$RAC/android" ] && [ ! -e "$RAC/udev/readme.txt" ]
    check "controllers: a file that isn't a plain profile skipped" [ ! -e "$RAC/udev/Bad.cfg" ] && has "$W/o" "Skipped 1 file"
    check "controllers: a connected pad with a profile reported mapped" has "$W/o" "Microsoft X-Box 360 pad - mapped (udev/Microsoft X-Box 360 pad.cfg: Xbox 360 Controller)"
    check "controllers: a pad without one, with how to map it" has "$W/o" "Weird Pad (USB 1234:5678) - no profile" && not has "$W/o" "AT Translated"
    check "controllers: profiles recorded for uninstall" grep -q $'^emufile\t'"$RAC/udev/Microsoft X-Box 360 pad.cfg"$'\t' "$(esde_manifest)"
    printf 'input_device = "Weird Pad"\ninput_b_btn = "1"\n' > "$RAC/udev/Weird Pad.cfg"
    printf 'input_device = "mine"\n' > "$RAC/sdl2/Some Pad.cfg"
    rem controllers > "$W/o" 2>&1
    check "controllers status: your own profile found (by name)" has "$W/o" "Weird Pad - mapped (udev/Weird Pad.cfg)"
    rem controllers setup > "$W/o" 2>&1
    check "controllers setup again: your changed profile kept" [ "$(cat "$RAC/sdl2/Some Pad.cfg")" = 'input_device = "mine"' ] && has "$W/o" "Kept"
    printf 'input_joypad_driver = "null"\ninput_autodetect_enable = "false"\n' > "$XDG_CONFIG_HOME/retroarch/retroarch.cfg"
    rem controllers > "$W/o" 2>&1
    check "controllers: settings that keep pads from working pointed out" has "$W/o" "autoconfiguration is off" && has "$W/o" 'joypad driver is "null"'
    rm -f "$XDG_CONFIG_HOME/retroarch/retroarch.cfg"
    rem setup retrosys > "$W/o" 2>&1
    check "RetroArch again: found, core found, nothing installed" has "$W/o" "Found RETROARCH" && has "$W/o" "Core fake_libretro.so:" && [ "$(wc -l < "$W/pkgstate")" -eq 2 ]
    rem setup retro2 > "$W/o" 2>&1
    check "a core with no package: from the buildbot, CRC32-checked" [ $? -eq 0 ] && has "$W/o" "checked: CRC32" && cmp -s "$HOME/.config/retroarch/cores/other_libretro.so" "$W/bb/other_libretro.so"
    check "... recorded for uninstall" grep -q $'^emufile\t'"$HOME/.config/retroarch/cores/other_libretro.so"$'\t' "$(esde_manifest)"
    rem setup retro3 > "$W/o" 2>&1
    check "a core whose CRC32 doesn't match: discarded" [ $? -ne 0 ] && has "$W/o" "CRC32 mismatch" && [ ! -e "$HOME/.config/retroarch/cores/bad_libretro.so" ]
    "$T/esde-uninstall.sh" -f > "$W/o" 2>&1
    check "uninstall: system packages left to you, with the command" has "$W/o" "system packages Curator installed with custom: retroarch libretro-fake"
    check "uninstall: the downloaded core deleted" [ ! -e "$HOME/.config/retroarch/cores/other_libretro.so" ]
    check "uninstall: packages forgotten" not grep -qs '^package' "$(esde_manifest)"
    check "uninstall: controller profiles deleted, yours kept" [ ! -e "$RAC/udev/Microsoft X-Box 360 pad.cfg" ] && [ -f "$RAC/udev/Weird Pad.cfg" ] && [ -f "$RAC/sdl2/Some Pad.cfg" ]
    rm -rf "$RAC"
    # RetroArch's AppImage from a local fake buildbot (needs bsdtar to make and unpack the .7z)
    if [ "$(uname -m)" = x86_64 ] && command -v bsdtar > /dev/null; then
        rm -f "$W/pkgstate"; rm -rf "$W/bin"
        sed -i 's|            <entry>~/.config/retroarch/cores</entry>|            <entry>~/Applications/RetroArch-Linux-x86_64.AppImage.home/.config/retroarch/cores</entry>\n            <entry>~/.config/retroarch/cores</entry>|' "$W/eres/es_find_rules.xml"
        sed -i 's|            <entry>curator-test-retroarch</entry>\n        </rule>|&|; s|<emulator name="RETROARCH">|<emulator name="RETROARCH">\n        <rule type="staticpath">\n            <entry>~/Applications/RetroArch-Linux*.AppImage</entry>\n        </rule>|' "$W/eres/es_find_rules.xml"
        mkra() {   # mkra <version> <content>
            rm -rf "$W/rasrc"; mkdir -p "$W/rasrc/RetroArch-Linux-x86_64/RetroArch-Linux-x86_64.AppImage.home/.config/retroarch/cores" "$W/ra/$1/linux/x86_64"
            { printf '\177ELF'; printf '%s' "$2"; } > "$W/rasrc/RetroArch-Linux-x86_64/RetroArch-Linux-x86_64.AppImage"
            printf 'asset %s' "$1" > "$W/rasrc/RetroArch-Linux-x86_64/RetroArch-Linux-x86_64.AppImage.home/.config/retroarch/asset-$1.txt"
            printf 'default config' > "$W/rasrc/RetroArch-Linux-x86_64/RetroArch-Linux-x86_64.AppImage.home/.config/retroarch/retroarch.cfg"
            rm -f "$W/ra/$1/linux/x86_64/RetroArch.7z"
            ( cd "$W/rasrc" && bsdtar -cf "$W/ra/$1/linux/x86_64/RetroArch.7z" --format 7zip RetroArch-Linux-x86_64 )
        }
        mkra 1.0.0 "first"
        printf '<a href="/stable/0.9.0/">0.9.0</a> <a href="/stable/1.0.0/">1.0.0</a>\n' > "$W/ra/list.html"
        rai() { ESDE_PKG_TOOL="$W/pkgtool" ESDE_CORE_URL="file://$W/bb" ESDE_RETROARCH_URL="file://$W/ra" ESDE_RETROARCH_LIST="file://$W/ra/list.html" em "$@"; }
        RA="$AP/RetroArch-Linux-x86_64.AppImage"
        rai -n setup retro2 > "$W/o" 2>&1
        check "RetroArch AppImage dry run: says HTTPS only, writes nothing" has "$W/o" "HTTPS only" && [ ! -e "$RA" ]
        rai setup retro2 > "$W/o" 2>&1
        check "RetroArch AppImage: the newest version unpacked into the app folder, no package" [ $? -eq 0 ] && [ -x "$RA" ] && [ -d "$RA.home" ] && [ ! -e "$W/pkgstate" ]
        check "RetroArch AppImage: recorded with its version and SHA-256" grep -q $'^emulator\t'"$RA"$'\tRETROARCH\tv1.0.0$' "$(esde_manifest)" && grep -q $'^seen\tRetroArch.7z:1.0.0:x86_64\t' "$(esde_manifest)"
        check "RetroArch AppImage: the core goes in its portable home" [ -f "$RA.home/.config/retroarch/cores/other_libretro.so" ]
        rai setup retro2 > "$W/o" 2>&1
        check "RetroArch AppImage again: up to date" has "$W/o" "Up to date: ~/Applications/RetroArch-Linux-x86_64.AppImage (v1.0.0)"
        printf 'my setting' > "$RA.home/.config/retroarch/retroarch.cfg"
        mkra 1.0.1 "second"; printf '<a href="/stable/1.0.0/">1.0.0</a> <a href="/stable/1.0.1/">1.0.1</a>\n' > "$W/ra/list.html"
        rai update > "$W/o" 2>&1
        check "RetroArch update: newer AppImage" [ "$(tail -c 6 "$RA")" = second ] && grep -q $'\tRETROARCH\tv1.0.1$' "$(esde_manifest)"
        check "RetroArch update: your settings kept, new assets added" [ "$(cat "$RA.home/.config/retroarch/retroarch.cfg")" = "my setting" ] && [ -f "$RA.home/.config/retroarch/asset-1.0.1.txt" ]
        rm -f "$RA"; sed -i '/^emulator\t.*RetroArch/d' "$(esde_manifest)"
        mkra 1.0.1 "tampered"
        rai setup retro2 > "$W/o" 2>&1
        check "RetroArch: a version that differs from the one seen before is refused" [ $? -ne 0 ] && has "$W/o" "differs from the one Curator got before" && [ ! -e "$RA" ]
        mkra 1.0.1 "second"
        rai setup retro2 > /dev/null 2>&1
        "$T/esde-uninstall.sh" -f > "$W/o" 2>&1
        check "uninstall: the RetroArch AppImage deleted, its home (settings, saves) kept" [ ! -e "$RA" ] && [ -d "$RA.home" ] && has "$W/o" "settings, saves and assets"
        rm -rf "$RA.home"
    else
        echo "  (RetroArch AppImage tests skipped: need x86_64 and bsdtar)"
    fi
    em setup fakesys > /dev/null 2>&1
    printf 'my own key' > "$W/eh/mine"; cp "$W/eh/mine" "$XDG_DATA_HOME/alpha/keys/key.bin"
    em setup fakesys > "$W/o" 2>&1
    check "your own copy of a file is kept" has "$W/o" "kept your own" && cmp -s "$W/eh/mine" "$XDG_DATA_HOME/alpha/keys/key.bin"
    "$T/esde-uninstall.sh" -f > "$W/o" 2>&1
    check "uninstall: downloaded emulators deleted" [ ! -e "$AP/Alpha-v1.1-x.AppImage" ] && [ ! -e "$AP/Beta-1-x.AppImage" ]
    check "uninstall: a copied file you changed is kept" [ -f "$XDG_DATA_HOME/alpha/keys/key.bin" ] && has "$W/o" "changed since Curator copied it"
    rm "$XDG_DATA_HOME/alpha/keys/key.bin"
    em setup fakesys > /dev/null 2>&1
    "$T/esde-uninstall.sh" -f > "$W/o" 2>&1
    check "uninstall: files Curator copied deleted" [ ! -e "$XDG_DATA_HOME/alpha/keys/key.bin" ]
    check "uninstall: the originals stay" [ -f "$W/keysrc/key.bin" ]
    # downloads that are archives or go in a subfolder; packages; Flatpaks
    sed -i 's|</systemList>|    <system>\n        <name>moresys</name>\n        <extension>.mo</extension>\n        <command label="Delta">%EMULATOR_DELTA% %ROM%</command>\n        <command label="Epsilon">%EMULATOR_EPSILON% %ROM%</command>\n        <command label="Zeta">%EMULATOR_ZETA% %ROM%</command>\n        <command label="Pkg">%EMULATOR_PKGEMU% %ROM%</command>\n        <command label="Flat">%EMULATOR_FLATEMU% %ROM%</command>\n        <command label="Eta">%EMULATOR_ETA% %ROM%</command>\n        <command label="Manual">%EMULATOR_MANUALEMU% %ROM%</command>\n        <command label="Theta">%EMULATOR_THETA% %ROM%</command>\n        <command label="Iota">%EMULATOR_IOTA% %ROM%</command>\n    </system>\n</systemList>|' "$W/eres/es_systems.xml"
    rule() { printf '    <emulator name="%s">\n        <rule type="%s">\n            <entry>%s</entry>\n        </rule>\n    </emulator>\n' "$@"; }
    { sed '/<\/ruleList>/d' "$W/eres/es_find_rules.xml"
      rule DELTA staticpath '~/Applications/Delta/delta'
      rule EPSILON staticpath '~/Applications/eps/eps.bin'
      rule ZETA staticpath '~/Applications/Zeta/zeta*.AppImage'
      rule PKGEMU systempath curator-test-pkgemu
      rule FLATEMU staticpath '~/.local/share/flatpak/exports/bin/org.example.Flat'
      rule ETA staticpath '~/Applications/Eta*.AppImage'
      rule MANUALEMU staticpath '~/Applications/manual/manual'
      printf '    <emulator name="THETA">\n        <!-- ES-DE looks only on the PATH -->\n        <rule type="systempath">\n            <entry>curator-test-theta</entry>\n        </rule>\n        <rule type="staticpath">\n            <entry>~/.local/share/flatpak/exports/bin/org.example.Theta</entry>\n        </rule>\n    </emulator>\n'
      rule IOTA staticpath '~/Applications/Iota/iota'
      echo '</ruleList>'; } > "$W/fr.xml" && mv "$W/fr.xml" "$W/eres/es_find_rules.xml"
    printf 'DELTA\t%s\tfile://%s/api/delta.json\t^Delta-[0-9]+\\.zip$\t-\t-\thttps://example.org\tpick:Delta/:^bin/delta$\t-\n' "$A" "$W" >> "$W/emus.tsv"
    printf 'EPSILON\t%s\tfile://%s/api/eps.json\t^eps-[0-9]+\\.tar\\.gz$\t-\t-\t-\tunpack:eps:eps.bin:Eps-x.AppImage\n' "$A" "$W" >> "$W/emus.tsv"
    printf 'ZETA\t%s\tfile://%s/api/zeta.json\t^zeta-[0-9]+\\.AppImage$\t-\t-\t-\tZeta/\t-\n' "$A" "$W" >> "$W/emus.tsv"
    printf 'ETA\t%s\tfile://%s/api/eta.json\t^eta-[0-9]+\\.appimage$\t-\t-\t-\tname:Eta-x.AppImage\t-\n' "$A" "$W" >> "$W/emus.tsv"
    printf 'THETA\t%s\tfile://%s/api/theta.json\t^Theta-[0-9]+\\.AppImage$\t-\t-\t-\t-\t-\n' "$A" "$W" >> "$W/emus.tsv"
    printf 'IOTA\t%s\tfile://%s/api/iota.json\t^iota-[0-9]+\\.zip$\t-\t-\t-\tunpack:Iota:iota\t-\n' "$A" "$W" >> "$W/emus.tsv"
    printf 'PKGEMU\t*\t-\t-\t-\t-\thttps://example.org/pkg\t-\tcustom=pkgemu-pkg\n' >> "$W/emus.tsv"
    printf 'MANUALEMU\t*\t-\t-\t-\t-\thttps://example.org/manual\t-\t-\n' >> "$W/emus.tsv"
    asset() {   # asset <json file> <tag> <file>
        printf '{"tag_name": "%s", "assets": [{"name": "%s", "browser_download_url": "file://%s", "size": %s, "digest": "sha256:%s"}]}\n' \
            "$2" "$(basename "$3")" "$3" "$(stat -c %s "$3")" "$(sha256sum "$3" | cut -d' ' -f1)" > "$1"
    }
    mkdir -p "$W/arc/d/bin" "$W/arc/e/eps-1/data"
    printf 'delta program' > "$W/arc/d/bin/delta"; printf 'readme' > "$W/arc/d/README"
    python3 -I -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], "w"); z.write(sys.argv[2] + "/bin/delta", "bin/delta"); z.write(sys.argv[2] + "/README", "README"); z.close()' "$W/api/Delta-1.zip" "$W/arc/d"
    asset "$W/api/delta.json" v1 "$W/api/Delta-1.zip"
    mkeps() {   # mkeps <n>
        rm -rf "$W/arc/e"; mkdir -p "$W/arc/e/eps-1/data"
        printf 'eps program %s' "$1" > "$W/arc/e/eps-1/Eps-x.AppImage"; printf 'data %s' "$1" > "$W/arc/e/eps-1/data/a.txt"
        tar -czf "$W/api/eps-$1.tar.gz" -C "$W/arc/e" eps-1
        asset "$W/api/eps.json" "v$1" "$W/api/eps-$1.tar.gz"
    }
    mkeps 1
    printf 'eta 1' > "$W/api/eta-1.appimage"; asset "$W/api/eta.json" v1 "$W/api/eta-1.appimage"
    printf 'zeta 1' > "$W/api/zeta-1.AppImage"; asset "$W/api/zeta.json" continuous "$W/api/zeta-1.AppImage"
    cat > "$W/pkgtool2" <<PKGEOF
#!/usr/bin/env bash
case "\$1" in
    available) [ "\$2" = pkgemu-pkg ] ;;
    installed) grep -qx "\$2" "$W/pkgstate2" 2>/dev/null ;;
    install) shift; for p in "\$@"; do echo "\$p" >> "$W/pkgstate2"; done
        mkdir -p "$W/bin2"; printf '#!/bin/sh\n' > "$W/bin2/curator-test-pkgemu"; chmod +x "$W/bin2/curator-test-pkgemu" ;;
esac
PKGEOF
    cat > "$W/flatpak" <<FPEOF
#!/usr/bin/env bash
# a stand-in for flatpak: state in $W/fp
mkdir -p "$W/fp/apps" "$W/fp/remotes"
ex="\$HOME/.local/share/flatpak/exports/bin"
case "\$1" in
    remotes) ls "$W/fp/remotes" ;;
    remote-add) touch "$W/fp/remotes/flathub" ;;
    remote-delete) rm -f "$W/fp/remotes/\$3" ;;
    install) id="\${@: -1}"; touch "$W/fp/apps/\$id"; mkdir -p "\$ex"; printf '#!/bin/sh\n' > "\$ex/\$id"; chmod +x "\$ex/\$id" ;;
    info) [ -e "$W/fp/apps/\$3" ] ;;
    uninstall) id="\${@: -1}"; rm -f "$W/fp/apps/\$id" "\$ex/\$id" ;;
    list) for a in "$W/fp/apps"/*; do [ -e "\$a" ] && echo flathub; done; true ;;
esac
FPEOF
    chmod +x "$W/pkgtool2" "$W/flatpak"
    mem() { PATH="$W/bin2:$PATH" ESDE_PKG_TOOL="$W/pkgtool2" ESDE_FLATPAK="$W/flatpak" em "$@"; }
    mem status --tsv moresys > "$W/o"
    check "status: an archive download is downloadable" grep -q $'\tDELTA\tDelta\tmissing\t-\tyes\tyes\tdownload$' "$W/o"
    check "status: a package-only emulator, with its package" grep -q $'\tPKGEMU\tPkg\tmissing\t-\tyes\tno\tpackage:pkgemu-pkg$' "$W/o"
    check "status: the Flatpak ES-DE's find rules name" grep -q $'\tFLATEMU\tFlat\tmissing\t-\tyes\tno\tflatpak:org.example.Flat$' "$W/o"
    check "status: nothing to install it with" grep -q $'\tMANUALEMU\tManual\tmissing\t-\tno\tno\t-$' "$W/o"
    mem -n setup --emulator delta moresys > "$W/o" 2>&1
    check "pick dry run: says where the program goes" has "$W/o" "save the program in it as" && [ ! -e "$AP/Delta" ]
    mem setup --emulator delta moresys > "$W/o" 2>&1
    check "pick: the one program taken out of the archive" [ $? -eq 0 ] && [ -x "$AP/Delta/delta" ] && [ ! -e "$AP/Delta/README" ] && has "$W/o" "checked: SHA-256 size"
    check "pick: its folder recorded for uninstall" grep -q $'^emudir\t'"$AP/Delta"$'\tDELTA$' "$(esde_manifest)"
    mkdir -p "$AP/eps"; printf 'mine' > "$AP/eps/mine.txt"
    mem setup --emulator epsilon moresys > "$W/o" 2>&1
    check "unpack: a folder that isn't Curator's is left alone" [ $? -ne 0 ] && has "$W/o" "isn't Curator's" && [ ! -e "$AP/eps/eps.bin" ]
    rm -rf "$AP/eps"
    mem setup --emulator epsilon moresys > "$W/o" 2>&1
    check "unpack: unpacked whole, top folder dropped, program renamed" [ $? -eq 0 ] && [ -x "$AP/eps/eps.bin" ] && [ -f "$AP/eps/data/a.txt" ] && [ ! -e "$AP/eps/eps-1" ]
    check "unpack: each file recorded" grep -q $'^emufile\t'"$AP/eps/data/a.txt"$'\t' "$(esde_manifest)"
    printf 'my change' > "$AP/eps/data/a.txt"
    mkeps 2
    mem update > "$W/o" 2>&1
    check "unpack update: the program replaced" [ "$(cat "$AP/eps/eps.bin")" = "eps program 2" ]
    check "unpack update: a file you changed is kept" [ "$(cat "$AP/eps/data/a.txt")" = "my change" ] && has "$W/o" "Kept 1 file"
    mem setup --emulator zeta moresys > "$W/o" 2>&1
    check "subfolder: saved in it as is" [ -x "$AP/Zeta/zeta-1.AppImage" ]
    mem setup --emulator zeta moresys > "$W/o" 2>&1
    check "same tag, same file: up to date" has "$W/o" "Up to date"
    printf 'zeta 1 rebuilt' > "$W/api/zeta-1.AppImage"; asset "$W/api/zeta.json" continuous "$W/api/zeta-1.AppImage"
    mem update > "$W/o" 2>&1
    check "same tag, new digest (continuous builds): updated" [ "$(cat "$AP/Zeta/zeta-1.AppImage")" = "zeta 1 rebuilt" ]
    mem setup --emulator eta moresys > "$W/o" 2>&1
    check "name: saved under the name ES-DE looks for" [ -x "$AP/Eta-x.AppImage" ] && [ ! -e "$AP/eta-1.appimage" ]
    # a program ES-DE looks for only on the PATH: a find rule for where it was put
    FR="$ESDE_APPDATA_DIR/custom_systems/es_find_rules.xml"
    printf 'theta 1' > "$W/api/Theta-1.AppImage"; asset "$W/api/theta.json" v1 "$W/api/Theta-1.AppImage"
    mem -n setup --emulator theta moresys > "$W/o" 2>&1
    check "find rule dry run: says it would add one" has "$W/o" "would: add THETA to" && [ ! -e "$FR" ]
    mem -n setup --emulator iota moresys > "$W/o" 2>&1
    check "find rule dry run: none where ES-DE looks already" not grep -q "would: add IOTA" "$W/o"
    mem setup --emulator theta moresys > "$W/o" 2>&1
    check "find rule: added where ES-DE's own rules don't look" [ $? -eq 0 ] && [ -x "$AP/Theta-1.AppImage" ] && has "$W/o" "adding THETA to"
    check "find rule: Curator's path first, then ES-DE's own rules" grep -q "<entry>$AP/Theta-1.AppImage</entry>" "$FR" && grep -q '<entry>curator-test-theta</entry>' "$FR" && grep -q 'org.example.Theta</entry>' "$FR"
    check "find rule: valid XML" python3 -I -c 'import sys, xml.etree.ElementTree as E; E.parse(sys.argv[1])' "$FR"
    mem status --tsv moresys > "$W/o"
    check "find rule: status sees Curator's copy" grep -q $'\tTHETA\tTheta\tcurator\t'"$AP/Theta-1.AppImage"$'\t' "$W/o"
    printf 'theta 2' > "$W/api/Theta-2.AppImage"; asset "$W/api/theta.json" v2 "$W/api/Theta-2.AppImage"
    mem update > "$W/o" 2>&1
    check "find rule: follows the update" [ ! -e "$AP/Theta-1.AppImage" ] && grep -q "<entry>$AP/Theta-2.AppImage</entry>" "$FR" && [ "$(grep -c '<emulator name="THETA">' "$FR")" -eq 1 ]
    sed -i 's|</ruleList>|    <emulator name="MINE">\n        <rule type="systempath">\n            <entry>mine</entry>\n        </rule>\n    </emulator>\n</ruleList>|' "$FR"
    # a .zip holding only a .tar.gz (Visual Pinball's releases)
    mkdir -p "$W/arc/i/lib"; printf 'iota program' > "$W/arc/i/iota"; printf 'lib' > "$W/arc/i/lib/libx.so.1"; ln -sf libx.so.1 "$W/arc/i/lib/libx.so"
    tar -czf "$W/arc/iota-1.tar.gz" -C "$W/arc/i" iota lib
    python3 -I -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], "w"); z.write(sys.argv[2], "iota-1.tar.gz"); z.close()' "$W/api/iota-1.zip" "$W/arc/iota-1.tar.gz"
    asset "$W/api/iota.json" v1 "$W/api/iota-1.zip"
    mem setup --emulator iota moresys > "$W/o" 2>&1
    check "an archive in an archive: both unpacked" [ $? -eq 0 ] && [ -x "$AP/Iota/iota" ] && [ -f "$AP/Iota/lib/libx.so.1" ] && [ -L "$AP/Iota/lib/libx.so" ] && [ ! -e "$AP/Iota/iota-1.tar.gz" ]
    check "... and no find rule needed for it" not grep -q '"IOTA"' "$FR"
    mem setup --emulator pkgemu moresys > "$W/o" 2>&1
    check "package: installed with the package manager" [ $? -eq 0 ] && [ -x "$W/bin2/curator-test-pkgemu" ] && grep -q $'^package\tpkgemu-pkg\tcustom$' "$(esde_manifest)"
    mem -n setup --emulator flatemu moresys > "$W/o" 2>&1
    check "flatpak dry run" has "$W/o" "would: run: flatpak install --user flathub org.example.Flat" && [ ! -e "$W/fp/apps/org.example.Flat" ]
    mem setup --emulator flatemu moresys > "$W/o" 2>&1
    check "flatpak: installed for the user, where ES-DE finds it" [ $? -eq 0 ] && [ -x "$HOME/.local/share/flatpak/exports/bin/org.example.Flat" ]
    check "flatpak: app and remote recorded" grep -q $'^flatpak\torg.example.Flat$' "$(esde_manifest)" && grep -q $'^flatpakremote\tflathub$' "$(esde_manifest)"
    mem setup --emulator manualemu moresys > "$W/o" 2>&1
    check "nothing to install it with: install it yourself, with its home page" [ $? -ne 0 ] && has "$W/o" "install it yourself (https://example.org/manual)"
    PATH="$W/bin2:$PATH" ESDE_FLATPAK="$W/flatpak" "$T/esde-uninstall.sh" -f > "$W/o" 2>&1
    check "uninstall: picked program and its folder gone" [ ! -e "$AP/Delta" ]
    check "uninstall: unpacked files gone, your changed file and its folder kept" [ ! -e "$AP/eps/eps.bin" ] && [ -f "$AP/eps/data/a.txt" ] && has "$W/o" "files of yours"
    check "uninstall: subfolder AppImage and its folder gone" [ ! -e "$AP/Zeta" ] && [ ! -e "$AP/Eta-x.AppImage" ]
    check "uninstall: the Flatpak and the remote removed" [ ! -e "$W/fp/apps/org.example.Flat" ] && [ ! -e "$W/fp/remotes/flathub" ]
    check "uninstall: nothing of these left recorded" not grep -qsE '^(emudir|flatpak|flatpakremote|customrule)'$'\t' "$(esde_manifest)"
    check "uninstall: Curator's find rule gone, your own kept" [ -f "$FR" ] && not grep -q '"THETA"' "$FR" && grep -q '"MINE"' "$FR" && has "$W/o" "remove Curator's find rule for THETA"
    rm -f "$FR"
    rm -rf "$AP/eps"
    mkdir -p "$AP"; printf 'mine' > "$AP/Alpha-own.AppImage"; chmod +x "$AP/Alpha-own.AppImage"
    em setup fakesys > "$W/o" 2>&1
    check "your own emulator is used as it is" has "$W/o" "yours: used as it is" && [ "$(ls "$AP")" = Alpha-own.AppImage ]
    check "... and still set up" [ -f "$XDG_DATA_HOME/alpha/keys/key.bin" ]
    mkdir -p "$ESDE_APPDATA_DIR/custom_systems"
    sed 's/%EMULATOR_ALPHA% -f %ROM%/%EMULATOR_GAMMA% %ROM%/; s/Alpha (Standalone)/My Gamma/' "$W/eres/es_systems.xml" > "$ESDE_APPDATA_DIR/custom_systems/es_systems.xml"
    em status --tsv fakesys > "$W/o"
    check "your own custom system's default wins, like in ES-DE" [ "$(grep ^SYSTEM "$W/o" | cut -f4)" = GAMMA ]
    "$T/esde-uninstall.sh" -f > /dev/null 2>&1
    check "uninstall: your own emulator stays" [ -f "$AP/Alpha-own.AppImage" ]
    echo "$PASS $FAIL" > "$W/counts"
)
read -r PASS FAIL < "$W/counts"
else
    echo "  (skipped: needs jq)"
fi

echo "== esde-scrape.sh"
if command -v jq >/dev/null && command -v python3 >/dev/null; then
(
    export XDG_CONFIG_HOME="$W/sc/cfg" XDG_CACHE_HOME="$W/sc/cache" XDG_DATA_HOME="$W/sc/data" ESDE_APPDATA_DIR="$W/sc/ES-DE" ESDE_RESOURCES_DIR="$W/sres"
    FX="$W/sc/fx"; R="$W/sc/roms"; H="$W/sc/ES-DE"
    mkdir -p "$FX/media" "$R/switch" "$R/plain" "$XDG_CONFIG_HOME/curator" "$W/sres"
    cat > "$W/sres/es_systems.xml" <<EOF
<systemList>
    <system><name>switch</name><extension>.nsp .NSP .xci</extension><platform>switch</platform></system>
    <system><name>plain</name><extension>.fk</extension><platform>snes</platform></system>
    <system><name>odd</name><extension>.x</extension><platform>nosuchplatform</platform></system>
</systemList>
EOF
    # a fake ScreenScraper: <endpoint>.php answers with the file of that
    # name (status from <name>.code, else 200; missing: 404); requests logged
    cat > "$W/sc/server.py" <<'PYEOF'
import http.server, os, sys
fx, log = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(log, 'a').write(self.path + '\n')
        name = self.path.split('?')[0].lstrip('/').replace('api2/', '')
        p = os.path.join(fx, name)
        if not os.path.isfile(p):
            self.send_response(404); self.end_headers(); self.wfile.write(b'Erreur : Jeu non trouvee !'); return
        code = int(open(p + '.code').read()) if os.path.exists(p + '.code') else 200
        data = open(p, 'rb').read()
        self.send_response(code); self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
    def log_message(self, *a): pass
s = http.server.HTTPServer(('127.0.0.1', 0), H)
open(sys.argv[3], 'w').write(str(s.server_address[1]))
s.serve_forever()
PYEOF
    python3 -I "$W/sc/server.py" "$FX" "$W/sc/requests.log" "$W/sc/port" & SRV=$!
    for _ in $(seq 50); do [ -s "$W/sc/port" ] && break; sleep 0.1; done
    export SS_API="http://127.0.0.1:$(cat "$W/sc/port")/api2"
    MB="http://127.0.0.1:$(cat "$W/sc/port")/api2"
    sc() { "$T/esde-scrape.sh" -r "$R" -H "$H" "$@"; }
    printf 'cover us' > "$FX/media/cover-us.png"; printf 'cover jp' > "$FX/media/cover-jp.png"; printf 'shot' > "$FX/media/shot.jpg"
    md5() { printf '%s' "$1" | md5sum | cut -d' ' -f1; }
    USER='"ssuser": {"id": "tester", "niveau": "1", "requeststoday": "5", "maxrequestsperday": "100", "maxrequestspermin": "60", "requestskotoday": "0", "maxrequestskoperday": "50", "maxdownloadspeed": "0", "maxthreads": "1"}'
    game() {   # game <id> <name> <system id>
        cat <<EOF
{"id": "$1", "noms": [{"region": "ss", "text": "$2"}, {"region": "us", "text": "$2"}], "systeme": {"id": "$3", "text": "Switch"},
 "synopsis": [{"langue": "fr", "text": "Le jeu"}, {"langue": "en", "text": "Line one & \"two\"\r\nLine <three>"}],
 "note": {"text": "17"}, "dates": [{"region": "eu", "text": "2020-05-06"}, {"region": "us", "text": "2020-01-02"}],
 "developpeur": {"id": "1", "text": "Dev Co"}, "editeur": {"id": "2", "text": "Pub & Co"}, "joueurs": {"text": "1-4"},
 "genres": [{"id": "9", "principale": "0", "noms": [{"langue": "en", "text": "Side"}]}, {"id": "8", "principale": "1", "noms": [{"langue": "fr", "text": "Course"}, {"langue": "en", "text": "Racing"}]}],
 "medias": [
  {"type": "box-2D", "region": "jp", "url": "$MB/media/cover-jp.png?devid=dvid&devpassword=dpw&softname=Curator&ssid=&sspassword=&jeuid=$1&media=box-2D(jp)", "format": "png", "md5": "$(md5 'cover jp')"},
  {"type": "box-2D", "region": "us", "url": "$MB/media/cover-us.png?devid=dvid&devpassword=dpw&softname=Curator&ssid=&sspassword=&jeuid=$1&media=box-2D(us)", "format": "png", "md5": "$(md5 'cover us')"},
  {"type": "ss", "region": "wor", "url": "$MB/media/shot.jpg?devid=dvid&devpassword=dpw&softname=Curator&jeuid=$1&media=ss(wor)", "format": "jpg", "md5": "$(md5 'shot')"},
  {"type": "sstitle", "region": "wor", "url": "$MB/media/shot.jpg?devid=dvid&devpassword=dpw&softname=Curator&jeuid=$1", "format": "jpg", "md5": "00000000000000000000000000000000"}]}
EOF
    }
    printf '{"response": {"jeux": [%s, %s, %s], %s}}' "$(game 7 'Alpha Game - Update' 225)" "$(game 8 'Alpha Game' 4)" "$(game 9 'Alpha Game' 225)" "$USER" > "$FX/jeuRecherche.php"
    printf '{"response": {"serveurs": {}}}' > "$FX/ssinfraInfos.php"
    printf '{"response": {%s}}' "$USER" > "$FX/ssuserInfos.php"
    printf '# Curator ES-DE entries: system=switch mode=merge source=x\nAlpha [0100000000AA0000].sh\t0100000000aa0000\tAlpha Game\nBeta [0100000000BB0000].sh\t0100000000bb0000\tZeta Unknown\n' > "$R/switch/.curator-entries"
    touch "$R/switch/Alpha [0100000000AA0000].sh" "$R/switch/Beta [0100000000BB0000].sh"
    CONF="$XDG_CONFIG_HOME/curator/screenscraper.conf"
    sc account > "$W/o" 2>&1
    check "no login: says where to set it" [ $? -ne 0 ] && has "$W/o" "No ScreenScraper developer credentials"
    printf 'DEVID=dvid\nDEVPASSWORD=dpw\nSSID=\nSSPASSWORD=\n' > "$CONF"; chmod 644 "$CONF"
    sc account > "$W/o" 2>&1
    check "account: developer credentials checked" has "$W/o" "Developer credentials: OK"
    check "the login file is made private" [ "$(stat -c %a "$CONF")" = 600 ]
    printf 'DEVID=dvid\nDEVPASSWORD=dpw\nSSID=tester\nSSPASSWORD=upw\n' > "$CONF"
    sc account > "$W/o" 2>&1
    check "account: user login and limits shown" has "$W/o" "Logged in as tester" && has "$W/o" "Requests today: 5 of 100"
    printf 'Erreur de login : Verifier les identifiants utilisateurs !' > "$FX/ssuserInfos.php.bad"
    mv "$FX/ssuserInfos.php" "$FX/ssuserInfos.php.ok"; cp "$FX/ssuserInfos.php.bad" "$FX/ssuserInfos.php"; echo 403 > "$FX/ssuserInfos.php.code"
    sc account > "$W/o" 2>&1
    check "a wrong user login is told apart from wrong developer credentials" has "$W/o" "refused your user name or password"
    mv "$FX/ssuserInfos.php.ok" "$FX/ssuserInfos.php"; rm "$FX/ssuserInfos.php.code"
    : > "$W/sc/requests.log"
    sc -n switch > "$W/o" 2>&1
    check "dry run: lists what would be looked up" has "$W/o" 'Alpha [0100000000AA0000].sh: would look up "Alpha Game"'
    check "dry run: nothing asked" [ ! -s "$W/sc/requests.log" ]
    check "dry run: nothing written" [ ! -e "$H/gamelists" ] && [ ! -e "$H/downloaded_media" ]
    sc --media covers,screenshots,titlescreens switch > "$W/o" 2>&1
    check "a game it can't match: reported, exit status not 0" [ $? -ne 0 ] && has "$W/o" "not matched: Beta [0100000000BB0000].sh"
    GL="$H/gamelists/switch/gamelist.xml"
    check "exact name on the right system picked (not the update, not another system)" has "$XDG_DATA_HOME/curator/es-de-scrape/switch/0100000000aa0000.json" '"id":"9"'
    check "gamelist: description, escaped, lines kept" has "$GL" "<desc>Line one &amp; &quot;two&quot;" && has "$GL" "Line &lt;three&gt;</desc>"
    check "gamelist: rating out of 1" has "$GL" "<rating>0.85</rating>"
    check "gamelist: release date of the preferred region" has "$GL" "<releasedate>20200102T000000</releasedate>"
    check "gamelist: developer, publisher, players" has "$GL" "<developer>Dev Co</developer>" && has "$GL" "<publisher>Pub &amp; Co</publisher>" && has "$GL" "<players>1-4</players>"
    check "gamelist: main genre in the preferred language" has "$GL" "<genre>Racing</genre>"
    MD="$H/downloaded_media/switch"
    check "media: the preferred region's cover" [ "$(cat "$MD/covers/Alpha [0100000000AA0000].png")" = "cover us" ]
    check "media: screenshot" [ -f "$MD/screenshots/Alpha [0100000000AA0000].jpg" ]
    check "media: a damaged download (MD5) isn't kept" [ ! -e "$MD/titlescreens/Alpha [0100000000AA0000].jpg" ] && has "$W/o" "MD5 mismatch"
    check "the login reaches ScreenScraper" grep -q 'devid=dvid&devpassword=dpw&softname=Curator&ssid=tester&sspassword=upw' "$W/sc/requests.log"
    check "media downloads carry the login too" grep -q '^/api2/media/cover-us.png?.*devpassword=dpw' "$W/sc/requests.log"
    check "... but never the output or the cache" not grep -rq 'dpw\|upw' "$W/o" "$XDG_CACHE_HOME"
    n="$(wc -l < "$W/sc/requests.log")"
    sc --media covers,screenshots switch > "$W/o" 2>&1
    check "second run: a game found before isn't asked about again" [ "$(grep -c 'jeuRecherche' "$W/sc/requests.log")" -eq 3 ] && has "$W/o" "1 found before"
    check "second run: media already there not downloaded again" [ "$(grep -c 'cover-us' "$W/sc/requests.log")" -eq 1 ]
    "$T/esde-gamelist.sh" -r "$R" -H "$H" set switch "./Alpha [0100000000AA0000].sh" developer "My Dev" > /dev/null
    sc --media none switch > /dev/null 2>&1
    check "your own field values are kept" has "$GL" "<developer>My Dev</developer>"
    sc --media none --overwrite switch > /dev/null 2>&1
    check "--overwrite replaces them" has "$GL" "<developer>Dev Co</developer>"
    printf '{"response": {"jeu": %s, %s}}' "$(game 12 'Zeta The Game' 225)" "$USER" > "$FX/jeuInfos.php"
    sc --media none --only "Beta [0100000000BB0000].sh" --id "Beta [0100000000BB0000].sh=12" switch > "$W/o" 2>&1
    check "--id picks the game for an unmatched entry" has "$W/o" "found: Zeta The Game (ScreenScraper game 12)" && grep -q 'jeuInfos.php?.*gameid=12' "$W/sc/requests.log"
    printf 'some rom' > "$R/plain/Some Game (USA) [!].fk"
    sc --media none plain > "$W/o" 2>&1
    check "plain file: identified by CRC, MD5, SHA-1 and size" grep -q "jeuInfos.php?.*systemeid=4&romtype=rom&romnom=Some%20Game%20%28USA%29%20%5B%21%5D.fk&romtaille=8&crc=$(printf '%08x' "$(printf 'some rom' | cksum -a crc32b | cut -d' ' -f1)")&md5=$(md5 'some rom')&sha1=$(printf 'some rom' | sha1sum | cut -d' ' -f1)" "$W/sc/requests.log"
    rm "$FX/jeuInfos.php"
    rm -rf "$XDG_DATA_HOME/curator/es-de-scrape/plain"
    sc --media none plain > "$W/o" 2>&1
    check "plain file not known by its hashes: searched by its cleaned-up name" grep -q 'jeuRecherche.php?.*systemeid=4&recherche=Some%20Game$' "$W/sc/requests.log"
    check "a ROM is read once: its checksums are kept" not has "$W/o" "reading the file"
    mkdir -p "$R/plain/moved"; mv "$R/plain/Some Game (USA) [!].fk" "$R/plain/moved/"
    rm -rf "$XDG_DATA_HOME/curator/es-de-scrape/plain"
    sc --media none plain > "$W/o" 2>&1
    check "... and known again after a move (same name, size and time)" not has "$W/o" "reading the file"
    mv "$XDG_DATA_HOME/curator/es-de-scrape" "$XDG_CACHE_HOME/curator/es-de-scrape"
    sc --media none plain > "$W/o" 2>&1
    check "what earlier versions kept in the cache moves to the data folder" [ -f "$XDG_DATA_HOME/curator/es-de-scrape/hashes.tsv" ] && [ ! -e "$XDG_CACHE_HOME/curator/es-de-scrape" ] && not has "$W/o" "reading the file"
    mkdir -p "$R/odd"; sc odd > "$W/o" 2>&1
    check "a platform ScreenScraper doesn't have: reported" has "$W/o" 'no system for ES-DE'"'"'s platform "nosuchplatform"'
    printf '{"response": {"jeux": [], "ssuser": {"requeststoday": "100", "maxrequestsperday": "100"}}}' > "$FX/jeuRecherche.php"
    rm -rf "$XDG_DATA_HOME/curator/es-de-scrape/switch"
    sc --media none switch > "$W/o" 2>&1
    n="$(grep -c jeuRecherche "$W/sc/requests.log")"
    check "daily limit reached: stops instead of asking more" has "$W/o" "daily limit of 100 requests is used up"
    echo 429 > "$FX/jeuRecherche.php.code"; echo 426 > "$FX/jeuRecherche.php.code"
    rm -rf "$XDG_DATA_HOME/curator/es-de-scrape/switch"
    sc --media none switch > "$W/o" 2>&1
    check "blacklisted scraper version: stops with a clear reason" has "$W/o" "blocked this version"
    rm "$FX/jeuRecherche.php.code"
    "$T/esde-uninstall.sh" -f > "$W/o" 2>&1
    check "uninstall: scraped media deleted" [ ! -e "$MD/covers/Alpha [0100000000AA0000].png" ] && [ ! -e "$MD/screenshots/Alpha [0100000000AA0000].jpg" ]
    check "uninstall: the games ScreenScraper identified are kept" [ -f "$XDG_DATA_HOME/curator/es-de-scrape/hashes.tsv" ] && has "$W/o" "the games ScreenScraper identified"
    "$T/esde-uninstall.sh" -f --purge > "$W/o" 2>&1
    check "uninstall --purge: ... deleted too" [ ! -e "$XDG_DATA_HOME/curator/es-de-scrape" ]
    check "uninstall: the login is kept (removed in the Scrape screen)" [ -f "$CONF" ]
    kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
    echo "$PASS $FAIL" > "$W/counts"
)
read -r PASS FAIL < "$W/counts"
else
    echo "  (skipped: needs jq and python3)"
fi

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
cat > "$W/rscan" <<EOF
GROUP	0100000000010000	Game [0100000000010000]	base v0, 2 files
FILE	0100000000010000	$G/game.nsp	Base v0
FILE	0100000000010000	$G/upd.nsp	Update v65536
EOF
: > "$G/upd.nsp"
"$T/esde-roms.sh" -H "$H" -r "$R" -c "$U/cache" --tool "$FT" switch="$G" > /dev/null 2>&1
mkdir -p "$U/cache/switch/0100000000010000"; printf 'big' > "$U/cache/switch/0100000000010000/merged.nsp"
echo "ES-DE list" > "$R/systems.txt"; mkdir -p "$R/gc"; echo info > "$R/gc/systeminfo.txt"
mkdir -p "$H/gamelists/switch"; echo '<gameList/>' > "$H/gamelists/switch/gamelist.xml"
check "manifest records the changes" [ "$(wc -l < "$M")" -ge 5 ]
"$T/esde-uninstall.sh" -n -H "$H" > "$W/o" 2>&1
check "uninstall dry run: entries still there" [ -f "$R/switch/Game [0100000000010000].sh" ]
check "uninstall dry run: cache still there" [ -f "$U/cache/switch/0100000000010000/merged.nsp" ]
check "uninstall dry run: emulator link still there" [ -L "$A/Eden-u.AppImage" ]
check "uninstall dry run says it would remove the ROM folder" has "$W/o" "would: remove the ROM folder"
check "uninstall dry run: manifest kept" [ -s "$M" ]
"$T/esde-uninstall.sh" -H "$H" > "$W/o" 2>&1
check "uninstall exits 0" [ $? -eq 0 ]
check "game entries removed" [ ! -e "$R/switch" ]
check "game files untouched" [ -f "$G/game.nsp" ] && [ -f "$G/upd.nsp" ]
check "merged games cache deleted" [ ! -e "$U/cache/switch" ]
check "custom systems file Curator created deleted" [ ! -e "$H/custom_systems/es_systems.xml" ]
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
# changed since: your files in the ROM folder and entries folder stay
"$T/esde-roms.sh" -H "$H" -r "$R" -c "$U/cache" --tool "$FT" switch="$G" > /dev/null 2>&1
: > "$R/my-notes.txt"; : > "$R/switch/my-game.nsp"
awk '/<\/systemList>/ { print "    <system>\n        <name>snes</name>\n    </system>" } { print }' "$H/custom_systems/es_systems.xml" > "$W/cs" && mv "$W/cs" "$H/custom_systems/es_systems.xml"
"$T/esde-uninstall.sh" -H "$H" > "$W/o" 2>&1
check "Curator's entries removed" [ -z "$(find "$R/switch" -name '*.sh')" ]
check "your file among them kept" [ -f "$R/switch/my-game.nsp" ]
check "ROM folder with your files kept" [ -f "$R/my-notes.txt" ]
check "custom systems: yours kept, Curator's removed" has "$H/custom_systems/es_systems.xml" "<name>snes</name>"
check "custom systems: Curator's entry gone" [ "$(esde_override_state "$H/custom_systems/es_systems.xml" switch)" = none ]
check "kept things reported" has "$W/o" "aren't Curator's"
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
