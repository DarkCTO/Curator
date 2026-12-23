# lib/esde.sh - shared helpers for the ES-DE tool's scripts.
#
# ES-DE (EmulationStation Desktop Edition) keeps its data in ~/ES-DE (or
# $ESDE_APPDATA_DIR): settings/es_settings.xml, gamelists/<system>/
# gamelist.xml, downloaded_media/<system>/<type>/. Games live in a ROM
# folder (default ~/ROMs) with one subfolder per system, e.g. ~/ROMs/switch.

# esde_home - ES-DE's application data folder.
esde_home() { printf '%s' "${ESDE_APPDATA_DIR:-$HOME/ES-DE}"; }

# esde_expand <path> - expands a leading ~ (as ES-DE does in its settings).
esde_expand() {
    local p="$1"
    case "$p" in "~") p="$HOME" ;; "~/"*) p="$HOME/${p#"~/"}" ;; esac
    printf '%s' "$p"
}

# esde_tilde <path> - $HOME shown as ~ (how ES-DE writes paths itself).
esde_tilde() {
    local p="$1"
    [[ "$p" == "$HOME" || "$p" == "$HOME/"* ]] && p="~${p#"$HOME"}"
    printf '%s' "$p"
}

# xml_escape <text> - text safe inside an XML element or attribute.
xml_escape() {
    # replacements are quoted: bash 5.2 reads a bare & in them as the match
    local s="$1"
    s="${s//"&"/"&amp;"}"; s="${s//"<"/"&lt;"}"; s="${s//">"/"&gt;"}"
    s="${s//'"'/"&quot;"}"; s="${s//"'"/"&apos;"}"
    printf '%s' "$s"
}

# xml_unescape <text>
xml_unescape() {
    local s="$1"
    s="${s//"&lt;"/"<"}"; s="${s//"&gt;"/">"}"; s="${s//"&quot;"/'"'}"; s="${s//"&apos;"/"'"}"
    s="${s//"&amp;"/"&"}"
    printf '%s' "$s"
}

# esde_setting_get <settings file> <name> - a setting's value, if set.
esde_setting_get() {
    [ -f "$1" ] || return 1
    local line
    line="$(grep -m1 -E "<[a-z]+ name=\"$2\" value=\"" "$1")" || return 1
    line="${line#*value=\"}"
    xml_unescape "${line%%\"*}"
}

# esde_setting_set <settings file> <type> <name> <value> - writes one
# setting into es_settings.xml (a flat list of <type name=".." value=".."/>
# lines), replacing it if present and keeping everything else. Creates the
# file if needed; ES-DE fills in the remaining defaults on its next start.
esde_setting_set() {
    local file="$1" type="$2" name="$3" value line tmp
    value="$(xml_escape "$4")"
    line="<$type name=\"$name\" value=\"$value\" />"
    mkdir -p "$(dirname "$file")"
    if [ ! -s "$file" ]; then
        printf '<?xml version="1.0"?>\n%s\n' "$line" > "$file"
        return
    fi
    tmp="$(mktemp "$file.XXXXXX")"
    awk -v name="$name" -v line="$line" '
        index($0, "name=\"" name "\"") && !done { print line; done = 1; next }
        { print }
        END { if (!done) print line }' "$file" > "$tmp" && mv "$tmp" "$file"
}

# esde_rom_dir <settings file> - the ROM folder ES-DE uses (expanded).
esde_rom_dir() {
    local v
    v="$(esde_setting_get "$1" ROMDirectory 2>/dev/null)" || v=""
    [ -n "$v" ] || v="~/ROMs"
    esde_expand "$v"
}

# esde_running - ES-DE is running (it rewrites gamelists when it exits).
# Matches the program itself (process name es-de, also inside the AppImage)
# or an ES-DE AppImage being started, not command lines that mention it.
esde_running() {
    pgrep -x es-de >/dev/null 2>&1 || pgrep -f '^[^ ]*/ES-DE[^/ ]*\.AppImage( |$)' >/dev/null 2>&1
}

# ---------------------------------------------------------------- manifest
# Everything the install and ROM folder scripts change is recorded here, so
# esde-uninstall.sh can undo exactly that and nothing else. One change per
# line, tab-separated:
#   appimage <path>                      ES-DE AppImage we downloaded
#   link     <path> <source>             emulator AppImage we linked
#   moved    <path> <original path>      emulator AppImage we moved
#   romdir   <path>                      ROM folder we created
#   romlink  <path> <target>             whole-folder system link (made
#                                        by older versions)
#   romsys   <path>                      system folder of game entries
#   customsys <file>:<system>            our <system> in custom es_systems.xml
#   customfile <file>                    custom es_systems.xml we created
#   cache    <path>                      merged games cache
#   seen     <file:version:arch> <sha256> a download with no published
#                                        checksum, as first fetched
#   package  <name> <package manager>    system package we installed
#                                        (uninstall says how to remove it)
#   emudir   <dir> <NAME>                folder we made for an emulator
#                                        (removed once empty)
#   flatpak  <app id>                    Flatpak we installed (--user)
#   flatpakremote <name>                 Flatpak remote we added (--user)
#   setting  <file> <name> <old value>   setting we changed (old value "-"
#                                        when it wasn't set); first change
#                                        only, so uninstall restores it
esde_manifest() { printf '%s/curator/es-de-installed.tsv' "${XDG_CONFIG_HOME:-$HOME/.config}"; }

# manifest_add <kind> <path> [<extra>...] - records a change, replacing an
# earlier record of the same kind and path (a setting keeps its first one).
manifest_add() {
    local m kind="$1" path="$2" tmp line
    m="$(esde_manifest)"
    mkdir -p "$(dirname "$m")"
    line="$kind"$'\t'"$path"
    shift 2
    local x; for x in "$@"; do line+=$'\t'"$x"; done
    if [ "$kind" = setting ] && [ -f "$m" ] \
        && awk -F'\t' -v p="$path" -v n="$1" '$1 == "setting" && $2 == p && $3 == n { f = 1 } END { exit !f }' "$m"; then
        return 0
    fi
    manifest_remove "$kind" "$path"
    printf '%s\n' "$line" >> "$m"
}

# manifest_remove <kind> <path> - forgets a record.
manifest_remove() {
    local m tmp
    m="$(esde_manifest)"
    [ -f "$m" ] || return 0
    tmp="$(mktemp "$m.XXXXXX")"
    awk -F'\t' -v k="$1" -v p="$2" '!($1 == k && $2 == p)' "$m" > "$tmp" && mv "$tmp" "$m"
}

# esde_setting_remove <settings file> <name> - removes a setting line.
esde_setting_remove() {
    [ -f "$1" ] || return 0
    local tmp
    tmp="$(mktemp "$1.XXXXXX")"
    grep -v -F "name=\"$2\"" "$1" > "$tmp"; mv "$tmp" "$1"
}

# ---------------------------------------------------------------- systems

# esde_find_tool <system> - the tui.sh of the Curator game tool for an ES-DE
# system (its header says "# curator-esde-system: <system>").
esde_find_tool() {
    local root t
    for root in "${CURATOR_ROOT:-}/tools" "$ESDE_TOOL_DIR/.."; do
        [ -d "$root" ] || continue
        for t in "$root"/*/tui.sh; do
            [ -f "$t" ] || continue
            if grep -qE "^# curator-esde-system:.*\\b$1\\b" "$t" && grep -q '^# curator-tool-games: *yes' "$t"; then
                readlink -f "$t"; return 0
            fi
        done
    done
    return 1
}

# esde_is_base <file summary> - a file that can be started on its own: not
# an update or DLC (Switch); for tools without those, every file.
esde_is_base() { [[ "$1" != Update* && "$1" != DLC* ]]; }

# esde_is_titleid <id> - a 16-digit title ID (Switch), shown in entry names
esde_is_titleid() { [[ "$1" =~ ^[0-9A-Fa-f]{16}$ ]]; }

# esde_system_subdir <folder> <system> - the system's own folder inside a
# main games folder: a subfolder named after the ES-DE system (its <name> in
# es_systems.xml: nes, snes, switch, ...; any case), directly inside or one
# level further down (e.g. ROMS/nes, ROMS/Nintendo/nes). Fails when there's
# none; the folder itself counts when it's named after the system.
esde_system_subdir() {
    local root="${1%/}" sys="$2" d depth
    [ -d "$root" ] || return 1
    [ "$(basename "$root" | tr 'A-Z' 'a-z')" = "$sys" ] && { printf '%s' "$root"; return 0; }
    for depth in 1 2; do
        d="$(find -L "$root" -mindepth "$depth" -maxdepth "$depth" -type d -iname "$sys" ! -path '*/.*' -print 2>/dev/null | LC_ALL=C sort | head -n1)"
        [ -n "$d" ] && { printf '%s' "$d"; return 0; }
    done
    return 1
}

# esde_safe_name <name> - a game name usable as a file name.
esde_safe_name() {
    local s="$1"
    s="${s//:/ -}"; s="${s//\// }"; s="${s//\\/ }"
    s="$(printf '%s' "$s" | tr -d '*?"<>|' | tr -d '\000-\037')"
    s="${s#.}"
    printf '%s' "${s:-game}"
}

# esde_override <system> - the <system> block that makes ES-DE run Curator's
# launchers for a system (merge mode); fails for systems without one. The
# commands keep ES-DE's own emulators as alternatives for plain files.
CURATOR_OVERRIDE_MARK='<!-- curator: written by the Curator ES-DE tool; uninstalling removes it -->'
esde_override() {
    case "$1" in
        switch) cat <<EOT
    <system>
        $CURATOR_OVERRIDE_MARK
        <name>switch</name>
        <fullname>Nintendo Switch</fullname>
        <path>%ROMPATH%/switch</path>
        <extension>.sh .SH .nca .NCA .nro .NRO .nso .NSO .nsp .NSP .xci .XCI</extension>
        <command label="Eden (Standalone, game merged by Curator)">%EMULATOR_OS-SHELL% %ROM% eden</command>
        <command label="Ryujinx (Standalone, game merged by Curator)">%EMULATOR_OS-SHELL% %ROM% ryujinx</command>
        <command label="Eden (Standalone)">%EMULATOR_EDEN% -f -g %ROM%</command>
        <command label="Ryujinx (Standalone)">%EMULATOR_RYUJINX% %ROM%</command>
        <platform>switch</platform>
        <theme>switch</theme>
    </system>
EOT
        ;;
        *) return 1 ;;
    esac
}

# esde_launcher_override <system> - the custom_systems block for a system
# whose game tool makes launchers ("# curator-esde-launchers: yes": each
# game is a script that starts itself, e.g. an eXo game in rust-dos):
# ES-DE runs the script.
esde_launcher_override() {
    local full="$1" platform="$1"
    case "$1" in
        windows3x) full="Microsoft Windows 3.x" ;;
        windows)   full="Microsoft Windows"; platform=pcwindows ;;
        dos)       full="DOS (PC)" ;;
    esac
    cat <<EOT
    <system>
        $CURATOR_OVERRIDE_MARK
        <name>$1</name>
        <fullname>$full</fullname>
        <path>%ROMPATH%/$1</path>
        <extension>.sh .SH</extension>
        <command label="Curator launcher">%EMULATOR_OS-SHELL% %ROM%</command>
        <platform>$platform</platform>
        <theme>$1</theme>
    </system>
EOT
}

# esde_override_state <file> <system> - "curator" (our block is there),
# "other" (a system block of someone else), or "none".
esde_override_state() {
    [ -f "$1" ] || { echo none; return; }
    awk -v sys="$2" -v mark="$CURATOR_OVERRIDE_MARK" '
        /<system>/ { insys = 1; ours = 0; name = "" }
        insys && index($0, mark) { ours = 1 }
        insys && match($0, /<name>[^<]*<\/name>/) { name = substr($0, RSTART + 6, RLENGTH - 13) }
        /<\/system>/ { if (name == sys) { state = ours ? "curator" : "other"; if (!ours) found_other = 1 } insys = 0 }
        END { print (found_other ? "other" : (state ? state : "none")) }' "$1"
}

# esde_override_write <file> <system> [<block>] - adds or replaces our
# block (esde_override's, or the one given).
esde_override_write() {
    local file="$1" sys="$2" block="${3:-}" tmp
    [ -n "$block" ] || block="$(esde_override "$sys")" || return 1
    mkdir -p "$(dirname "$file")"
    if [ ! -s "$file" ]; then
        printf '<?xml version="1.0"?>\n<systemList>\n%s\n</systemList>\n' "$block" > "$file"
        return
    fi
    esde_override_remove "$file" "$sys"
    tmp="$(mktemp "$file.XXXXXX")"
    BLOCK="$block" awk '/<\/systemList>/ && !done { print ENVIRON["BLOCK"]; done = 1 } { print }' "$file" > "$tmp" && mv "$tmp" "$file"
}

# esde_override_remove <file> <system> - removes our block, keeps the rest.
esde_override_remove() {
    [ -f "$1" ] || return 0
    local tmp
    tmp="$(mktemp "$1.XXXXXX")"
    awk -v sys="$2" -v mark="$CURATOR_OVERRIDE_MARK" '
        /<system>/ { buf = $0; insys = 1; ours = 0; name = ""; next }
        insys { buf = buf "\n" $0
                if (index($0, mark)) ours = 1
                if (match($0, /<name>[^<]*<\/name>/)) name = substr($0, RSTART + 6, RLENGTH - 13)
                if ($0 ~ /<\/system>/) { if (!(ours && name == sys)) print buf; insys = 0 }
                next }
        { print }' "$1" > "$tmp" && mv "$tmp" "$1"
}

# esde_override_empty <file> - the file holds no <system> (or, for a find
# rules file, <emulator>) at all any more.
esde_override_empty() { ! grep -q '<system>\|<emulator ' "$1" 2>/dev/null; }

# ---------------------------------------------------------------- custom find rules
#
# An emulator Curator puts where ES-DE's own find rules don't look (e.g. an
# AppImage of a program ES-DE only looks for on the PATH) gets an entry in
# ES-DE's custom_systems/es_find_rules.xml. ES-DE uses that entry instead of
# its own for the emulator, so the entry is Curator's path first, then a
# copy of ES-DE's own rules for it.

# esde_findrule_state <file> <NAME> - none, curator or other (your own entry)
esde_findrule_state() {
    [ -f "$1" ] || { echo none; return; }
    awk -v n="$2" -v mark="$CURATOR_OVERRIDE_MARK" '
        match($0, /<emulator name="[^"]*"/) { cur = substr($0, RSTART + 16, RLENGTH - 17); ours = 0 }
        cur == n && index($0, mark) { ours = 1 }
        cur != "" && /<\/emulator>/ { if (cur == n) { if (ours) st = "curator"; else other = 1 } cur = "" }
        END { print (other ? "other" : (st ? st : "none")) }' "$1"
}

# esde_findrule_write <file> <NAME> <path> <ES-DE's es_find_rules.xml> -
# adds or replaces Curator's entry for NAME
esde_findrule_write() {
    local file="$1" name="$2" path tmp block own
    path="$(xml_escape "$3")"
    own="$(awk -v n="$name" '
        match($0, /<emulator name="[^"]*"/) { cur = substr($0, RSTART + 16, RLENGTH - 17); next }
        /<\/emulator>/ { cur = ""; next }
        cur == n { print }' "$4")"
    block="    <emulator name=\"$name\">
        $CURATOR_OVERRIDE_MARK
        <rule type=\"staticpath\">
            <entry>$path</entry>
        </rule>${own:+
$own}
    </emulator>"
    mkdir -p "$(dirname "$file")"
    if [ ! -s "$file" ]; then
        printf '<?xml version="1.0"?>\n<ruleList>\n%s\n</ruleList>\n' "$block" > "$file"
        return
    fi
    esde_findrule_remove "$file" "$name"
    tmp="$(mktemp "$file.XXXXXX")"
    BLOCK="$block" awk '/<\/ruleList>/ && !done { print ENVIRON["BLOCK"]; done = 1 } { print }' "$file" > "$tmp" && mv "$tmp" "$file"
}

# esde_findrule_remove <file> <NAME> - removes Curator's entry, keeps the rest
esde_findrule_remove() {
    [ -f "$1" ] || return 0
    local tmp
    tmp="$(mktemp "$1.XXXXXX")"
    awk -v n="$2" -v mark="$CURATOR_OVERRIDE_MARK" '
        match($0, /<emulator name="[^"]*"/) { buf = $0; cur = substr($0, RSTART + 16, RLENGTH - 17); ours = 0; inemu = 1
                                              if ($0 ~ /<\/emulator>/) { print buf; inemu = 0 }
                                              next }
        inemu { buf = buf "\n" $0
                if (index($0, mark)) ours = 1
                if ($0 ~ /<\/emulator>/) { if (!(ours && cur == n)) print buf; inemu = 0 }
                next }
        { print }' "$1" > "$tmp" && mv "$tmp" "$1"
}

# ---------------------------------------------------------------- settings

# esde_conf_get <key> - a value from the ES-DE tool's settings file
# (${XDG_CONFIG_HOME:-~/.config}/curator/es-de.conf), empty if unset.
esde_conf_get() {
    local f="${XDG_CONFIG_HOME:-$HOME/.config}/curator/es-de.conf" key value
    [ -f "$f" ] || return 0
    while IFS='=' read -r key value; do
        [ "$key" = "$1" ] && { printf '%s' "$value"; return 0; }
    done < "$f"
}

# esde_cache_root - the merged games cache (all systems).
esde_cache_root() {
    local c; c="$(esde_conf_get CACHE_DIR)"
    if [ -n "$c" ]; then esde_expand "$c"; else printf '%s/curator/es-de' "${XDG_CACHE_HOME:-$HOME/.cache}"; fi
}

# esde_size_bytes <size> - "100G", "1.5T", "500M", "12345" -> bytes; fails
# on anything else. Empty means no limit (0).
esde_size_bytes() {
    local s="${1// /}"
    [ -n "$s" ] || { echo 0; return 0; }
    s="${s%[bB]}"; s="${s%[iI]}"
    [[ "$s" =~ ^[0-9]+(\.[0-9]+)?[KkMmGgTt]?$ ]] || return 1
    numfmt --from=iec "${s^^}" 2>/dev/null
}

# ---------------------------------------------------------------- ES-DE's system lists

# Uses APP_DIR (where ES-DE*.AppImage is), ESDE_APP (a given ES-DE
# AppImage), DRY (1: don't keep anything) and TMPD (a scratch folder).
# esde_resources - sets RES to a folder holding ES-DE's es_systems.xml and
# es_find_rules.xml for Linux, from the installed ES-DE if there is one.
esde_resources() {
    local app key dir f version rel=usr/share/es-de/resources/systems/linux
    local RELEASE_URL="${ESDE_RELEASE_URL:-https://gitlab.com/es-de/emulationstation-de/-/raw/master/latest_release.json}"
    local SOURCES_URL="https://gitlab.com/es-de/emulationstation-de/-/raw"
    local RES_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/curator/es-de-resources"
    local APP_DIR="${APP_DIR:-$HOME/Applications}" ESDE_APP="${ESDE_APP:-}" DRY="${DRY:-0}"
    : "${TMPD:?esde_resources needs TMPD (a scratch folder)}"
    if [ -n "${ESDE_RESOURCES_DIR:-}" ]; then RES="$ESDE_RESOURCES_DIR"; RES_FROM="$RES"; return 0; fi
    app="$ESDE_APP"
    if [ -z "$app" ]; then
        for f in "$APP_DIR"/ES-DE*.AppImage; do [ -f "$f" ] && { app="$f"; break; }; done
    fi
    if [ -n "$app" ] && [ -f "$app" ]; then
        app="$(readlink -f "$app")"
        key="$(stat -c '%s-%Y' "$app")"
        dir="$RES_ROOT/$key"; [ "$DRY" -eq 1 ] && dir="$TMPD/res"
        if [ ! -s "$dir/es_systems.xml" ] || [ ! -s "$dir/es_find_rules.xml" ]; then
            mkdir -p "$TMPD/x" "$dir"
            ( cd "$TMPD/x" && for f in es_systems.xml es_find_rules.xml; do
                  timeout 120 "$app" --appimage-extract "$rel/$f" > /dev/null 2>&1
              done )
            for f in es_systems.xml es_find_rules.xml; do
                find "$TMPD/x" -name "$f" -type f -exec cp {} "$dir/$f" \; -quit
            done
            rm -rf "$TMPD/x"
        fi
        if [ -s "$dir/es_systems.xml" ] && [ -s "$dir/es_find_rules.xml" ]; then
            RES="$dir"; RES_FROM="$(esde_tilde "$app")"
            [ "$DRY" -eq 1 ] || manifest_add resources "$RES_ROOT"
            return 0
        fi
        echo "Couldn't read ES-DE's system list from $(esde_tilde "$app"): using ES-DE's sources instead." >&2
    fi
    if [ -d "/$rel" ] && [ -s "/$rel/es_systems.xml" ]; then RES="/$rel"; RES_FROM="/$rel"; return 0; fi
    command -v curl >/dev/null && command -v jq >/dev/null || { echo "curl and jq are needed to read ES-DE's system list." >&2; return 1; }
    version="$(curl -fsSL "$RELEASE_URL" | jq -r '.stable.version // empty')"
    [[ "$version" =~ ^[0-9][0-9A-Za-z.-]*$ ]] || { echo "Couldn't find ES-DE's latest version ($RELEASE_URL)." >&2; return 1; }
    dir="$RES_ROOT/v$version"; [ "$DRY" -eq 1 ] && dir="$TMPD/res"
    mkdir -p "$dir"
    for f in es_systems.xml es_find_rules.xml; do
        [ -s "$dir/$f" ] && continue
        curl -fsSL -o "$dir/$f.part" "$SOURCES_URL/v$version/resources/systems/linux/$f" && mv "$dir/$f.part" "$dir/$f" \
            || { rm -f "$dir/$f.part"; echo "Couldn't download ES-DE's $f." >&2; return 1; }
    done
    RES="$dir"; RES_FROM="ES-DE $version's sources"
    [ "$DRY" -eq 1 ] || manifest_add resources "$RES_ROOT"
}

# ---------------------------------------------------------------- ES-DE's systems and emulators
# These read ES-DE's es_systems.xml and es_find_rules.xml: they need RES
# (the folder holding them, see esde_resources) and HOME_DIR (ES-DE's data
# folder, for your custom_systems/ files).

# system_info <system> - "EXT<TAB><extensions>" and one
# "CMD<TAB><label><TAB><emulator name or -><TAB><RetroArch core file or ->"
# per command, default first.
# A system of your own in custom_systems/es_systems.xml wins, like in ES-DE.
system_info() {
    local file="$RES/es_systems.xml" custom="$HOME_DIR/custom_systems/es_systems.xml"
    [ "$(esde_override_state "$custom" "$1")" = other ] && file="$custom"
    awk -v sys="$1" '
        /<system>/ { ins = 1; name = ""; n = 0; ext = "" }
        ins && match($0, /<name>[^<]*<\/name>/) { name = substr($0, RSTART + 6, RLENGTH - 13) }
        ins && match($0, /<extension>[^<]*<\/extension>/) { ext = substr($0, RSTART + 11, RLENGTH - 23) }
        ins && /<command/ {
            l = ""; if (match($0, /label="[^"]*"/)) l = substr($0, RSTART + 7, RLENGTH - 8)
            e = "-"; if (match($0, /%EMULATOR_[A-Za-z0-9_-]+%/)) e = substr($0, RSTART + 10, RLENGTH - 11)
            if (e == "OS-SHELL") e = "-"
            c = "-"; if (match($0, /%CORE_RETROARCH%\/[^ "<]+/)) c = substr($0, RSTART + 17, RLENGTH - 17)
            n++; lab[n] = l; emu[n] = e; core[n] = c }
        /<\/system>/ { if (name == sys && !done) { print "EXT\t" ext; for (i = 1; i <= n; i++) print "CMD\t" lab[i] "\t" emu[i] "\t" core[i]; done = 1 } ins = 0 }
    ' "$file"
}

# find_emulator <NAME> - where ES-DE would find the emulator (its find
# rules: your custom_systems/es_find_rules.xml first, then ES-DE's).
find_emulator() {
    local type entry f
    local -a hits
    while IFS=$'\t' read -r type entry; do
        entry="$(xml_unescape "$entry")"
        case "$entry" in *%*) continue ;; esac
        case "$type" in
            systempath) command -v "$entry" 2>/dev/null && return 0 ;;
            staticpath)
                entry="${entry/#\~/$HOME}"
                shopt -s nullglob; hits=($entry); shopt -u nullglob
                for f in "${hits[@]}"; do [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }; done ;;
        esac
    done < <(for f in "$HOME_DIR/custom_systems/es_find_rules.xml" "$RES/es_find_rules.xml"; do
                 [ -f "$f" ] || continue
                 awk -v n="$1" '
                     match($0, /<emulator name="[^"]*"/) { cur = substr($0, RSTART + 16, RLENGTH - 17) }
                     cur == n && match($0, /<rule type="[^"]*"/) { t = substr($0, RSTART + 12, RLENGTH - 13) }
                     cur == n && match($0, /<entry>[^<]*<\/entry>/) { print t "\t" substr($0, RSTART + 7, RLENGTH - 15) }
                     /<\/emulator>/ { cur = "" }' "$f"
             done)
    return 1
}

# core_dirs - where ES-DE looks for RetroArch cores (its find rules)
core_dirs() {
    local f
    for f in "$HOME_DIR/custom_systems/es_find_rules.xml" "$RES/es_find_rules.xml"; do
        [ -f "$f" ] || continue
        awk '/<core name="RETROARCH">/ { c = 1 } c && match($0, /<entry>[^<]*<\/entry>/) { print substr($0, RSTART + 7, RLENGTH - 15) } /<\/core>/ { c = 0 }' "$f"
    done | while IFS= read -r d; do d="$(xml_unescape "$d")"; printf '%s\n' "${d/#\~/$HOME}"; done
}

find_core() {   # find_core <file> - the core's path, if ES-DE would find it
    local d
    while IFS= read -r d; do [ -f "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }; done < <(core_dirs)
    return 1
}

# esde_system_commands <system> - "label<TAB>command" for each of the
# system's commands in ES-DE's es_systems.xml (default first; your own
# custom_systems/es_systems.xml entry wins, like in ES-DE). Needs RES and
# HOME_DIR, like system_info.
esde_system_commands() {
    local file="$RES/es_systems.xml" custom="$HOME_DIR/custom_systems/es_systems.xml"
    [ "$(esde_override_state "$custom" "$1")" = other ] && file="$custom"
    awk -v sys="$1" '
        /<system>/ { ins = 1; name = ""; n = 0 }
        ins && match($0, /<name>[^<]*<\/name>/) { name = substr($0, RSTART + 6, RLENGTH - 13) }
        ins && match($0, /<command[^>]*>[^<]*<\/command>/) {
            c = substr($0, RSTART, RLENGTH); l = ""
            if (match(c, /label="[^"]*"/)) l = substr(c, RSTART + 7, RLENGTH - 8)
            sub(/^<command[^>]*>/, "", c); sub(/<\/command>$/, "", c)
            n++; lab[n] = l; cmd[n] = c }
        /<\/system>/ { if (name == sys && !done) { for (i = 1; i <= n; i++) print lab[i] "\t" cmd[i]; done = 1 } ins = 0 }
    ' "$file"
}

# esde_filtered <path> <games folder> - the file is filtered out: in a
# folder named "filtered" below the games folder (a game tool's filter moved
# it there). Front ends leave it out; Curator still lists it.
esde_filtered() {
    local r="${1#"${2%/}"/}"
    [ "$r" != "$1" ] || r="$1"
    [[ "/$r" == */filtered/* ]]
}
