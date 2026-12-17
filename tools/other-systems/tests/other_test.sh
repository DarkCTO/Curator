#!/usr/bin/env bash
# tests/other_test.sh - tests other-scan.sh and tui.sh's non-interactive
# calls on a synthetic games folder (empty files, no game data).
set -uo pipefail
T="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/data" XDG_CACHE_HOME="$W/cache"; mkdir -p "$HOME"
unset CURATOR_ROOT CURATOR_GAMES_DIR
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }
not() { ! "$@"; }

G="$W/games"
mkdir -p "$G/NES" "$G/Sony/psx/FF7" "$G/psx" "$G/gba/.trash" "$G/switch" "$G/notasystem" "$G/dreamcast"
: > "$G/NES/Adventure Island (USA).zip"; : > "$G/NES/readme.txt"; head -c 2048 /dev/zero > "$G/NES/Zelda (USA).nes"
: > "$G/Sony/psx/FF7/d1.bin"; : > "$G/Sony/psx/FF7/d1 (Track 2).bin"; : > "$G/Sony/psx/FF7/d2.bin"
printf 'FILE "d1.bin" BINARY\r\n  TRACK 01 MODE2/2352\r\nFILE "d1 (Track 2).bin" BINARY\r\n' > "$G/Sony/psx/FF7/d1.cue"
printf 'FILE d2.bin BINARY\n' > "$G/Sony/psx/FF7/d2.cue"
printf '# discs\nFF7/d1.cue\nFF7/d2.cue\n' > "$G/Sony/psx/Final Fantasy VII.m3u"
: > "$G/Sony/psx/Crash.chd"
: > "$G/gba/.trash/old.gba"
: > "$G/switch/game.nsp"; : > "$G/notasystem/x.nes"
printf '3\n1 0 4 2352 track01.bin 0\n2 600 0 2352 "track 02.raw" 0\n3 45000 4 2352 track03.bin 0\n' > "$G/dreamcast/Game.gdi"
: > "$G/dreamcast/track01.bin"; : > "$G/dreamcast/track 02.raw"; : > "$G/dreamcast/track03.bin"

"$T/other-scan.sh" --systems "$G" > "$W/sys" 2>&1
check "systems: found by folder name, any case, up to two levels deep" \
    [ "$(cut -f1,3 "$W/sys" | sort | tr '\t\n' ': ')" = "dreamcast:1 nes:2 psx:2 switch:1 " ]
not_listed() { ! grep -qF "$(printf '\t%s/psx\t' "$G")" "$W/sys" && ! grep -q '^gba' "$W/sys"; }
check "systems: folders without games aren't listed" not_listed
check "systems: full name from ES-DE's list" has "$W/sys" "Nintendo Entertainment System"

"$T/other-scan.sh" --skip switch,dreamcast "$G" > "$W/scan" 2>&1
check "--skip: those systems left out" not grep -q 'switch/\|dreamcast/' "$W/scan"
check "scan: one GROUP and one FILE per game" [ "$(grep -c '^GROUP' "$W/scan")" -eq 4 ] && [ "$(grep -c '^FILE' "$W/scan")" -eq 4 ]
check "scan: the id is system/path, the name the file name" \
    grep -qxF "$(printf 'GROUP\tnes/Zelda (USA).nes\tZelda (USA)\tNintendo Entertainment System, nes, 2.0KB')" "$W/scan"
check "scan: other extensions aren't games" not has "$W/scan" "readme.txt"
check "scan: a .m3u's discs and a .cue's tracks belong to it" \
    [ "$(grep '^GROUP' "$W/scan" | grep -c 'psx/')" -eq 2 ] && has "$W/scan" "psx/Final Fantasy VII.m3u" && has "$W/scan" "psx/Crash.chd"
"$T/other-scan.sh" --only dreamcast "$G" > "$W/dc" 2>&1
check "scan: a .gdi's tracks belong to it (quoted names too)" [ "$(grep -c '^GROUP' "$W/dc")" -eq 1 ] && has "$W/dc" "dreamcast/Game.gdi"
check "--only: just that system" not grep -q 'nes/' "$W/dc"

# tui.sh: the claimed systems come from the other tools' headers
mkdir -p "$W/cur/tools/fake"; cp -r "$T" "$W/cur/tools/other-systems"
printf '#!/usr/bin/env bash\n# curator-tool-games: yes\n# curator-esde-system: nes\n' > "$W/cur/tools/fake/tui.sh"
CURATOR_ROOT="$W/cur" bash "$W/cur/tools/other-systems/tui.sh" --systems "$G" > "$W/t" 2>&1
check "tui --systems: systems another tool handles are left to it" not grep -q '^nes' "$W/t"
check "tui --systems: the rest are listed" grep -q '^psx' "$W/t"
CURATOR_ROOT="$W/cur" CURATOR_GAMES_DIR="$G" bash "$W/cur/tools/other-systems/tui.sh" --games-dir psx > "$W/t" 2>&1
check "tui --games-dir <system>: that system's folder" [ "$(cat "$W/t")" = "$G/Sony/psx" ]
CURATOR_GAMES_DIR="$G" bash "$T/tui.sh" --scan "$G" > "$W/t" 2>&1
check "tui --scan: the repo's own tools claim switch" not has "$W/t" "game.nsp"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
