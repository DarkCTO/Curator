#!/usr/bin/env bash
# play_test.sh - tests for esde-play.sh with a fake ES-DE system list,
# fake emulators (scripts that record how they were started) and a fake
# game tool. Everything happens in a temp folder; HOME and XDG_* too.
set -uo pipefail
T="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
P="$T/esde-play.sh"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_CACHE_HOME="$W/cache" XDG_DATA_HOME="$W/data"
export ESDE_APPDATA_DIR="$W/ES-DE" ESDE_RESOURCES_DIR="$W/res" ESDE_PLAY_LOG_DIR="$W/logs"
mkdir -p "$HOME" "$W/res" "$W/bin" "$W/apps" "$W/cores" "$W/games/sub" "$ESDE_APPDATA_DIR/settings"
export PATH="$W/bin:$PATH"
pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
has() { grep -qF -- "$2" <<< "$1" && ok || bad "$3: expected \"$2\" in: $1"; }

cat > "$W/res/es_systems.xml" <<'EOF'
<?xml version="1.0"?>
<systemList>
    <system>
        <name>fake</name>
        <fullname>Fake System</fullname>
        <path>%ROMPATH%/fake</path>
        <extension>.bin .BIN .cue .CUE .zip .ZIP</extension>
        <command label="Core A">%EMULATOR_RETROARCH% -L %CORE_RETROARCH%/a_libretro.so %ROM%</command>
        <command label="Standalone B">%STARTDIR%=~/.bdir %EMULATOR_BEMU% %INJECT%=%BASENAME%.commands -rompath %GAMEDIR%\;%ROMPATH%/fake &quot;%ROM%&quot;</command>
        <command label="Wine C">%PRECOMMAND_WINE% %EMULATOR_CEMU% "%ROMRAWWIN%"</command>
        <command>PLACEHOLDER %ROM%</command>
        <platform>fake</platform>
    </system>
</systemList>
EOF
cat > "$W/res/es_find_rules.xml" <<EOF
<?xml version="1.0"?>
<ruleList>
    <emulator name="RETROARCH">
        <rule type="systempath">
            <entry>fake-retroarch</entry>
        </rule>
    </emulator>
    <emulator name="BEMU">
        <rule type="staticpath">
            <entry>$W/apps/BEmu*.AppImage</entry>
        </rule>
    </emulator>
    <core name="RETROARCH">
        <rule type="corepath">
            <entry>$W/cores</entry>
        </rule>
    </core>
</ruleList>
EOF
printf '<?xml version="1.0"?>\n<string name="ROMDirectory" value="%s" />\n' "$W/roms" > "$ESDE_APPDATA_DIR/settings/es_settings.xml"
# fake emulators: record their arguments (one per line) and where they ran
for e in "$W/bin/fake-retroarch" "$W/apps/BEmu-1.0.AppImage"; do
    printf '#!/usr/bin/env bash\n{ echo "emu=%s"; echo "pwd=$PWD"; printf "arg=%%s\\n" "$@"; } > "%s/ran"\nexit "${FAKE_RC:-0}"\n' "$(basename "$e")" "$W" > "$e"
    chmod +x "$e"
done
echo "x" > "$W/games/sub/Game (World).bin"
echo "x" > "$W/games/sub/Game (World).cue"
printf -- '-fullscreen\n-joy 1\n' > "$W/games/sub/Game (World).commands"
ran() { cat "$W/ran" 2>/dev/null; }

# --list: what's there, what's used
out="$(bash "$P" --list fake 2>&1)"
has "$out" $'1\tCore A\tmissing\tthe RetroArch core a_libretro.so isn\'t installed; ES-DE\'s default' "list core missing"
has "$out" $'2\tStandalone B\tready\t*' "list B used"
has "$out" $'3\tWine C\tmissing\tneeds Wine or Proton' "list wine"
has "$out" $'4\tcommand 4\tmissing\tno emulator set for it' "list placeholder"

# plays B (A's core is missing): STARTDIR, INJECT, \; and quotes; the .cue
rm -f "$W/ran"
out="$(bash "$P" fake "$W/games/sub/Game (World).bin" "$W/games/sub/Game (World).cue" 2>&1)"; r=$?
[ "$r" -eq 0 ] && ok || bad "play exit $r: $out"
has "$out" "Note: Core A (ES-DE's default): the RetroArch core a_libretro.so isn't installed, so Standalone B is used." "note"
has "$(ran)" "emu=BEmu-1.0.AppImage" "B ran"
has "$(ran)" "pwd=$HOME/.bdir" "startdir"
has "$(ran)" $'arg=-fullscreen\narg=-joy\narg=1\narg=-rompath' "inject"
has "$(ran)" "arg=$W/games/sub;$W/roms/fake" "gamedir;rompath"
has "$(ran)" "arg=$W/games/sub/Game (World).cue" "the cue, one argument"
ls "$W/logs"/play-*.log > /dev/null 2>&1 && ok || bad "play log"

# with the core: A, ES-DE's default
touch "$W/cores/a_libretro.so"
rm -f "$W/ran"
out="$(bash "$P" fake "$W/games/sub/Game (World).bin" 2>&1)"
has "$(ran)" "emu=fake-retroarch" "A ran"
has "$(ran)" $'arg=-L\narg='"$W/cores/a_libretro.so"$'\narg='"$W/games/sub/Game (World).bin" "A args"
grep -q Note <<< "$out" && bad "no note expected: $out" || ok

# the emulator picked in ES-DE wins
mkdir -p "$ESDE_APPDATA_DIR/gamelists/fake"
printf '<?xml version="1.0"?>\n<alternativeEmulator>\n\t<label>Standalone B</label>\n</alternativeEmulator>\n<gameList>\n</gameList>\n' > "$ESDE_APPDATA_DIR/gamelists/fake/gamelist.xml"
out="$(bash "$P" --list fake)"
has "$out" $'2\tStandalone B\tready\t*' "picked in ES-DE"
out="$(bash "$P" -n fake "$W/games/sub/Game (World).bin")"
has "$out" "With: Standalone B" "dry run uses the pick"
has "$out" "Command: $W/apps/BEmu-1.0.AppImage -fullscreen" "dry run command"

# --emulator: by number, by label; refused ones
out="$(bash "$P" -n --emulator 1 fake "$W/games/sub/Game (World).bin")"
has "$out" "With: Core A" "--emulator 1"
out="$(bash "$P" -n --emulator "Core A" fake "$W/games/sub/Game (World).bin")"
has "$out" "With: Core A" "--emulator label"
out="$(bash "$P" -n --emulator 3 fake "$W/games/sub/Game (World).bin" 2>&1)"; r=$?
[ "$r" -ne 0 ] && ok || bad "wine command should be refused"
has "$out" "Can't use Wine C: needs Wine or Proton" "wine refused"
out="$(bash "$P" -n --emulator Nope fake "$W/games/sub/Game (World).bin" 2>&1)"
has "$out" "has no emulator command \"Nope\"" "unknown label"

# the emulator's exit status comes back
rm -f "$ESDE_APPDATA_DIR/gamelists/fake/gamelist.xml"
out="$(FAKE_RC=3 bash "$P" fake "$W/games/sub/Game (World).bin" 2>&1)"; r=$?
[ "$r" -eq 3 ] && ok || bad "exit status $r"
has "$out" "The emulator exited with status 3" "exit message"

# nothing installed
rm -f "$W/cores/a_libretro.so" "$W/apps/BEmu-1.0.AppImage"
out="$(bash "$P" fake "$W/games/sub/Game (World).bin" 2>&1)"; r=$?
[ "$r" -ne 0 ] && ok || bad "no emulator should fail"
has "$out" "No emulator for fake is installed" "no emulator"
out="$(bash "$P" nosys "$W/games/sub/Game (World).bin" 2>&1)"
has "$out" "ES-DE has no system called \"nosys\"" "unknown system"

# a game tool that makes a playable file (like the Switch merge)
touch "$W/cores/a_libretro.so"
echo merged > "$W/merged.zip"
cat > "$W/tool.sh" <<EOF
#!/usr/bin/env bash
case "\$1" in
    --playable)
        shift; [ "\$1" = -n ] && { printf 'ready\t%s\n' "$W/merged.zip"; exit 0; }
        echo "$W/merged.zip" ;;
esac
EOF
rm -f "$W/ran"
out="$(bash "$P" --tool "$W/tool.sh" fake "$W/games/sub/Game (World).bin" 2>&1)"
has "$(ran)" "arg=$W/merged.zip" "playable file from the tool"
out="$(bash "$P" -n --tool "$W/tool.sh" fake "$W/games/sub/Game (World).bin" 2>&1)"
has "$out" "Would play: $W/merged.zip" "dry run asks the tool"

# a Curator launcher (an eXo game) runs itself
printf '#!/usr/bin/env bash\n# curator-launcher: exo\tP\tA\necho "launcher ran $*" > "%s/ran"\n' "$W" > "$W/games/Launch (1993).sh"
rm -f "$W/ran"
out="$(bash "$P" fake "$W/games/Launch (1993).sh" 2>&1)"
has "$(cat "$W/ran" 2>/dev/null)" "launcher ran" "a Curator launcher is run as it is"
out="$(bash "$P" -n fake "$W/games/Launch (1993).sh" 2>&1)"
has "$out" "Would run: bash $W/games/Launch (1993).sh" "dry run of a launcher"

echo "play: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
