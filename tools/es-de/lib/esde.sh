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
