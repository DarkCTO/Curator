#!/usr/bin/env bash
# tests/exo_test.sh - the eXo converter on a made-up collection laid out
# like eXoWin3x (no game data: the "games" are a few bytes), with a fake
# rust-dos that says how it was started. HOME and XDG_* point to a temp
# folder.
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/xdg" XDG_CACHE_HOME="$W/cache" XDG_STATE_HOME="$W/state"
mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR RUSTDOS
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }
not() { ! "$@"; }
command -v python3 > /dev/null || { echo "SKIP: python3 is needed to build the test zips"; exit 0; }
CONV="$T/exo-convert.sh"; SCAN="$T/exo-scan.sh"
cd "$W"

# the collection: three games, one launcher spelling its zip differently,
# one game without a zip; the configurations only in Content/'s zip
C="$W/eXoWin3x"; mkdir -p "$C/eXo/eXoWin3x" "$C/Content" "$W/meta"
M="$W/meta/eXo/eXoWin3x/!win3x"
mkgame() {   # mkgame <folder> <launcher stem> [<zip name>]
    mkdir -p "$M/$1/Extras"
    printf '@echo off\ncd ..\ncd ..\ncd ..\ndosbox -conf ".\\eXoWin3x\\!win3x\\%s\\dosbox.conf"\n' "$1" > "$M/$1/$2.bat"
    printf '[autoexec]\nmount c .\\eXoWin3x\\%s\\\nc:\ngame.exe\nexit\n' "$1" > "$M/$1/dosbox.conf"
    printf 'install\n' > "$M/$1/install.bat"
    printf 'manual\n' > "$M/$1/Extras/Manual.txt"
    [ -n "${3-x}" ] && printf 'game %s\n' "$1" > "$W/g.bin" && python3 -I - "$C/eXo/eXoWin3x/${3:-$2}.zip" "$W/g.bin" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z: z.write(sys.argv[2], "GAME.EXE")
EOF
}
mkgame AlphaG "Alpha Game (1992)"
mkgame BetaG "Beta, The Game (1994)"
mkgame Dino "I can be a Dino (1997)" "I Can be a Dino (1997)"
mkgame NoZip "No Zip Here (1995)" ""
( cd "$W/meta" && python3 -I -c '
import os, zipfile
with zipfile.ZipFile("../eXoWin3x/Content/!Win3Xmetadata.zip", "w") as z:
    for d, _, fs in os.walk("eXo"):
        z.write(d)
        for f in fs: z.write(os.path.join(d, f))' )
printf 'x\n' > "$W/other.bin"; python3 -I - "$C/Content/XOWin3xMetadata.zip" "$W/other.bin" <<'EOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z: z.write(sys.argv[2], "Images/x.png")
EOF
G="$W/games"; mkdir -p "$G/windows3x"
printf '#!/bin/sh\necho mine\n' > "$G/windows3x/My Own.sh"
printf 'keep\n' > "$G/windows3x/notes.txt"
snapshot() { (cd "$C" && find . -printf '%p %s %T@\n' | sort); }
before="$(snapshot)"

echo "== convert"
"$CONV" -n "$C" "$G" > o 2>&1
check "dry run: says what it would do, changes nothing" has o "3 game(s): 3 to add" && [ ! -e "$G/windows3x/eXoWin3x" ] && [ ! -e "$G/windows3x/Alpha Game (1992).sh" ]
"$CONV" "$C" "$G" > o 2>&1; rc=$?
check "converted: one launcher per game with a zip" [ -x "$G/windows3x/Alpha Game (1992).sh" ] && [ -x "$G/windows3x/Beta, The Game (1994).sh" ] && [ -x "$G/windows3x/I can be a Dino (1997).sh" ]
check "a game without its zip: skipped, said so" [ ! -e "$G/windows3x/No Zip Here (1995).sh" ] && has o "no game zip for NoZip"
check "the configurations and extras, from Content/'s zip" [ -f "$G/windows3x/eXoWin3x/eXo/eXoWin3x/!win3x/AlphaG/dosbox.conf" ] && [ -f "$G/windows3x/eXoWin3x/eXo/eXoWin3x/!win3x/AlphaG/Extras/Manual.txt" ]
check "the game zips are links to the collection" [ "$(readlink "$G/windows3x/eXoWin3x/eXo/eXoWin3x/Alpha Game (1992).zip")" = "$C/eXo/eXoWin3x/Alpha Game (1992).zip" ]
check "a zip spelled differently: linked under the launcher's spelling" [ "$(readlink "$G/windows3x/eXoWin3x/eXo/eXoWin3x/I can be a Dino (1997).zip")" = "$C/eXo/eXoWin3x/I Can be a Dino (1997).zip" ]
check "ES-DE skips the converter's folder" [ -f "$G/windows3x/eXoWin3x/noload.txt" ]
check "the collection isn't changed" [ "$(snapshot)" = "$before" ]
check "your own files are left alone" [ "$(cat "$G/windows3x/My Own.sh")" = $'#!/bin/sh\necho mine' ] && [ -f "$G/windows3x/notes.txt" ]

echo "== the launchers"
printf '#!/bin/sh\necho "cwd=$(pwd)"; for a in "$@"; do echo "arg=$a"; done\n' > "$W/fake-rust-dos"; chmod +x "$W/fake-rust-dos"
RUSTDOS="$W/fake-rust-dos" bash "$G/windows3x/Alpha Game (1992).sh" --fullscreen > o 2>&1
check "rust-dos --import with eXo's configuration, from eXo/" has o "arg=--import" && has o "arg=$G/windows3x/eXoWin3x/eXo/eXoWin3x/!win3x/AlphaG/dosbox.conf" && has o "cwd=$G/windows3x/eXoWin3x/eXo"
check "the launcher's own options go to rust-dos" has o "arg=--fullscreen"
mkdir -p "$W/linkroms"; ln -s "$G/windows3x/Alpha Game (1992).sh" "$W/linkroms/Alpha.sh"
RUSTDOS="$W/fake-rust-dos" bash "$W/linkroms/Alpha.sh" > o 2>&1
check "started through a link (an ES-DE entry): still finds its game" has o "!win3x/AlphaG/dosbox.conf"
mkdir -p "$XDG_CONFIG_HOME/curator"; printf 'RUSTDOS=%s\n' "$W/fake-rust-dos" > "$XDG_CONFIG_HOME/curator/exo.conf"
bash "$G/windows3x/Alpha Game (1992).sh" > o 2>&1
check "rust-dos from the converter's settings" has o "arg=--import"
rm "$XDG_CONFIG_HOME/curator/exo.conf"
PATH="/usr/bin:/bin" bash "$G/windows3x/Alpha Game (1992).sh" > o 2>&1
check "no rust-dos: a clear message" [ $? -ne 0 ] && has o "rust-dos isn't installed"

echo "== scan"
"$SCAN" --curator "$G" > s 2>&1
check "one game per launcher, the id carries the system" [ "$(grep -c '^GROUP' s)" -eq 3 ] && grep -qxF "$(printf 'GROUP\twindows3x/eXoWin3x/AlphaG\tAlpha Game (1992)\teXoWin3x, played with rust-dos, extras')" s
check "the launcher first, then the game zip, then the extras" \
    [ "$(awk -F'\t' '$1 == "FILE" && $2 == "windows3x/eXoWin3x/AlphaG" { print $4 }' s | cut -c1-15 | paste -sd'|')" = "launcher (rust-|game zip in the|extra" ]
check "other files aren't games" not has s "My Own" && not has s notes.txt
"$SCAN" --curator "$G/windows3x" > s2 2>&1
check "a system folder scans the same" cmp -s s s2
bash "$T/tui.sh" --scan "$G" > s3 2>&1
check "tui.sh --scan is the scan" cmp -s s s3

echo "== again"
rm "$C/eXo/eXoWin3x/Beta, The Game (1994).zip"; before="$(snapshot)"
"$CONV" "$C" "$G" > o 2>&1
check "a game gone from the collection: its launcher and link removed" [ ! -e "$G/windows3x/Beta, The Game (1994).sh" ] && [ ! -L "$G/windows3x/eXoWin3x/eXo/eXoWin3x/Beta, The Game (1994).zip" ] && has o "1 removed"
check "the others kept" [ -x "$G/windows3x/Alpha Game (1992).sh" ] && has o "2 updated"
check "the collection still isn't changed" [ "$(snapshot)" = "$before" ]
mkdir -p "$W/g2/windows3x/eXoWin3x"; printf 'mine\n' > "$W/g2/windows3x/eXoWin3x/x"
"$CONV" "$C" "$W/g2" > o 2>&1
check "a folder in the way that isn't the converter's: left alone" [ $? -ne 0 ] && [ "$(ls "$W/g2/windows3x/eXoWin3x")" = x ] && has o "isn't the converter's"

echo "== a set-up collection"
mkdir -p "$W/c2/eXo/eXoWin3x"; cp -r "$W/meta/eXo/eXoWin3x/!win3x" "$W/c2/eXo/eXoWin3x/"; cp "$C/eXo/eXoWin3x/Alpha Game (1992).zip" "$W/c2/eXo/eXoWin3x/"
"$CONV" "$W/c2" "$W/g3" > o 2>&1
check "configurations read from eXo/eXoWin3x/!win3x when it's there" [ -x "$W/g3/windows3x/Alpha Game (1992).sh" ] && has o "configurations from !win3x"

echo "== remove"
"$CONV" -n --remove "$G" > o 2>&1
check "dry run" [ -e "$G/windows3x/Alpha Game (1992).sh" ] && has o "would: removed 2 launcher(s)"
"$CONV" --remove "$G" > o 2>&1
check "launchers and the converter's folder gone" [ ! -e "$G/windows3x/Alpha Game (1992).sh" ] && [ ! -e "$G/windows3x/eXoWin3x" ]
check "your own files kept, the collection untouched" [ -f "$G/windows3x/My Own.sh" ] && [ -f "$G/windows3x/notes.txt" ] && [ "$(snapshot)" = "$before" ]
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
