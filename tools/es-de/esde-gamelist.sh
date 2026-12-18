#!/usr/bin/env bash
# esde-gamelist.sh - manages ES-DE's gamelist.xml files.
#
# Usage: esde-gamelist.sh [options] sync  <system>
#        esde-gamelist.sh [options] list  <system>
#        esde-gamelist.sh [options] clean <system>
#        esde-gamelist.sh [options] set   <system> <path> <tag> [<value>]
#        esde-gamelist.sh [options] apply <system> <ops file>
#
#   sync   names the games in the system's gamelist. For a folder of
#          Curator entries (esde-roms.sh) the names come from its index,
#          and entries for files that are gone are dropped. For any other
#          folder, it fills the gamelist from a Curator scan of it
#          (the Curator tool whose tui.sh says "# curator-esde-system:
#          <system>", e.g. nintendo-switch for switch). Each game gets its
#          real name; for a game in its own folder ("Name [TITLEID]", see
#          switch-group.sh) the folder gets the name and a folder link to
#          the game file, so it launches straight from the list. Files ES-DE
#          shouldn't launch on their own (updates, DLC, an older copy of a
#          base game) are hidden. Your own edits (favorites, ratings,
#          descriptions, scraped data...) are kept; names already set are
#          kept unless --names is given.
#   list   prints the entries: kind<TAB>path<TAB>name<TAB>hidden<TAB>favorite
#          (the last two are "hidden"/"favorite" or "-")
#   clean  removes entries whose file or folder no longer exists
#   set    sets one tag of an entry (no value: removes the tag). Entries
#          that don't exist yet are created as <game> (or <folder> if the
#          path is a folder).
#   apply  applies a file of operations (one per line, see "the engine"
#          below), as esde-scrape.sh does to write scraped data.
#
# Options:
#   -n          dry run: show what would change, write nothing
#   -r <dir>    ROM folder (default: ES-DE's ROMDirectory setting, ~/ROMs)
#   -H <dir>    ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   --from <f>  sync from a saved scan (Curator's --scan output) instead
#               of running the tool
#   --names     sync overwrites names that are already set
#
# Before writing, the old gamelist is kept as gamelist.xml.bak. ES-DE
# rewrites gamelists itself when it exits, so quit ES-DE before changing
# them (the script refuses while it's running unless -f is given).
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

DRY=0; FORCE=0; NAMES=0; ROM_DIR=""; HOME_DIR="$(esde_home)"; FROM=""
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -f|--force) FORCE=1; shift ;;
        -r) ROM_DIR="$2"; shift 2 ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        --from) FROM="$2"; shift 2 ;;
        --names) NAMES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ "${#ARGS[@]}" -ge 2 ] || { usage >&2; exit 1; }
CMD="${ARGS[0]}"; SYS="${ARGS[1]}"
[[ "$SYS" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "Not a system name: $SYS" >&2; exit 1; }
HOME_DIR="$(esde_expand "$HOME_DIR")"
[ -n "$ROM_DIR" ] || ROM_DIR="$(esde_rom_dir "$HOME_DIR/settings/es_settings.xml")"
ROM_DIR="$(esde_expand "$ROM_DIR")"; ROM_DIR="${ROM_DIR%/}"
SYS_DIR="$ROM_DIR/$SYS"
GAMELIST="$HOME_DIR/gamelists/$SYS/gamelist.xml"

# ---------------------------------------------------------------- the engine
# gl_apply <gamelist> <ops file> - prints the gamelist with the operations
# applied. Existing entries, their tags and their order are kept as they
# are (unknown tags and top-level elements included); new tags go at the
# end of an entry, new entries at the end of the list. Ops, one per line,
# tab-separated, values unescaped:
#   SET <kind> <path> <tag> <value>       set a tag (creating the entry)
#   INIT <kind> <path> <tag> <value>      set a tag only if it isn't set
#   DEL <path> <tag>                      remove a tag
#   DROP <path>                           remove the entry
#   SETE, INITE                           like SET and INIT, with \n, \t and
#                                         \\ in the value for a newline, tab
#                                         and backslash (multi-line text)
# An existing entry keeps its kind (game/folder).
GL_AWK='
function esc(s) { gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s)
                  gsub(/"/, "\\&quot;", s); gsub(/\x27/, "\\&apos;", s); return s }
function unesc(s) { gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s); gsub(/&quot;/, "\"", s)
                    gsub(/&apos;/, "\x27", s); gsub(/&amp;/, "\\&", s); return s }
function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
# reading the ops
function unbs(s,   out, i, c, d) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\" && i < length(s)) {
            d = substr(s, ++i, 1)
            out = out (d == "n" ? "\n" : d == "t" ? "\t" : d)
        } else out = out c
    }
    return out
}
FNR == NR {
    n = split($0, f, "\t")
    if (f[1] == "SETE" || f[1] == "INITE") { f[1] = substr(f[1], 1, length(f[1]) - 1); f[5] = unbs(f[5]) }
    if (f[1] == "SET" || f[1] == "INIT") {
        p = f[3]
        if (!(p in opkind)) { opkind[p] = f[2]; oporder[++nop] = p }
        key = p SUBSEP f[4]
        if (f[1] == "SET" || !(key in setv)) { setv[key] = f[5]; if (!(key in setmode)) tagorder[p, ++ntag[p]] = f[4] }
        setmode[key] = (f[1] == "SET" || setmode[key] == "SET") ? "SET" : "INIT"
    } else if (f[1] == "DEL") { del[f[2] SUBSEP f[3]] = 1 }
    else if (f[1] == "DROP") { drop[f[2]] = 1 }
    next
}
# reading the gamelist: blocks of <game>/<folder>, everything else kept
{
    line = $0; t = trim(line)
    if (inentry) {
        if (t == "</" kind ">") { flush(); inentry = 0; next }
        if (intag) { tl[nt] = tl[nt] "\n" line; if (index(t, "</" tn[nt] ">")) intag = 0; next }
        if (match(t, /^<[A-Za-z_][A-Za-z0-9_]*/)) {
            nt++; tn[nt] = substr(t, 2, RLENGTH - 1); tl[nt] = line
            if (!(t ~ /\/>$/) && !index(t, "</" tn[nt] ">")) intag = 1
            if (tn[nt] == "path") { v = t; sub(/^<path>/, "", v); sub(/<\/path>$/, "", v); path = unesc(v) }
        } else if (t != "") { nt++; tn[nt] = ""; tl[nt] = line }
        next
    }
    if (t == "<game>" || t == "<folder>") { inentry = 1; kind = substr(t, 2, length(t) - 2); nt = 0; path = ""; indent = line; sub(/<.*/, "", indent); next }
    if (t == "</gameList>") { sawend = 1; addnew(); print line; next }
    if (t == "<gameList/>" || t == "<gameList />") { print "<gameList>"; sawend = 1; addnew(); print "</gameList>"; next }
    print line
}
function flush(   i, k, tag, done, p) {
    p = path
    if (p in drop) { delete opkind[p]; return }
    print indent "<" kind ">"
    for (i = 1; i <= nt; i++) {
        tag = tn[i]; k = p SUBSEP tag
        if (tag != "" && (k in del)) continue
        if (tag != "" && (k in setv)) {
            if (!(k in done)) { done[k] = 1; if (setmode[k] == "SET") { print indent "\t<" tag ">" esc(setv[k]) "</" tag ">"; continue } }
            else continue
        }
        print tl[i]
    }
    for (i = 1; i <= ntag[p]; i++) {
        tag = tagorder[p, i]; k = p SUBSEP tag
        if ((k in done) || (k in del)) continue
        if (has(tag)) continue
        print indent "\t<" tag ">" esc(setv[k]) "</" tag ">"
    }
    print indent "</" kind ">"
    seen[p] = 1
    delete done
}
function has(tag,   i) { for (i = 1; i <= nt; i++) if (tn[i] == tag) return 1; return 0 }
function addnew(   i, j, p, tag) {
    for (i = 1; i <= nop; i++) {
        p = oporder[i]
        if ((p in seen) || (p in drop) || !(p in opkind)) continue
        print "\t<" opkind[p] ">"
        print "\t\t<path>" esc(p) "</path>"
        for (j = 1; j <= ntag[p]; j++) {
            tag = tagorder[p, j]
            if (tag == "path" || ((p SUBSEP tag) in del)) continue
            print "\t\t<" tag ">" esc(setv[p, tag]) "</" tag ">"
        }
        print "\t</" opkind[p] ">"
    }
    added = 1
}
END { if (!sawend) { print "<gameList>"; addnew(); print "</gameList>" } }
'

gl_apply() {
    local gl="$1" ops="$2"
    if [ -s "$gl" ]; then
        awk "$GL_AWK" "$ops" "$gl"
    else
        printf '<?xml version="1.0"?>\n'
        awk "$GL_AWK" "$ops" /dev/null
    fi
}

# gl_list <gamelist> - kind<TAB>path<TAB>name<TAB>hidden<TAB>favorite
gl_list() {
    [ -s "$1" ] || return 0
    awk '
        function unesc(s) { gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s); gsub(/&quot;/, "\"", s)
                            gsub(/&apos;/, "\x27", s); gsub(/&amp;/, "\\&", s); return s }
        function val(t, tag) { sub("^[ \t]*<" tag ">", "", t); sub("</" tag ">[ \t\r]*$", "", t); return unesc(t) }
        /^[ \t]*<(game|folder)>[ \t\r]*$/ { k = $0; gsub(/[ \t\r<>]/, "", k); p = n = h = f = ""; next }
        /^[ \t]*<path>.*<\/path>/ { p = val($0, "path") }
        /^[ \t]*<name>.*<\/name>/ { n = val($0, "name") }
        /^[ \t]*<hidden>/ { h = val($0, "hidden") }
        /^[ \t]*<favorite>/ { f = val($0, "favorite") }
        /^[ \t]*<\/(game|folder)>/ { printf "%s\t%s\t%s\t%s\t%s\n", k, p, n, (h == "true" ? "hidden" : "-"), (f == "true" ? "favorite" : "-") }
    ' "$1"
}

# write_gamelist <ops file> <what> - applies the ops (or shows the diff in a
# dry run), keeping a backup.
write_gamelist() {
    local ops="$1" tmp
    tmp="$(mktemp)"
    gl_apply "$GAMELIST" "$ops" > "$tmp"
    if [ -f "$GAMELIST" ] && cmp -s "$tmp" "$GAMELIST"; then
        echo "Gamelist unchanged: $(esde_tilde "$GAMELIST")"
        rm -f "$tmp"; return 0
    fi
    if [ "$DRY" -eq 1 ]; then
        echo "Dry run: $(esde_tilde "$GAMELIST") would change like this:"
        local old=/dev/null
        [ -f "$GAMELIST" ] && old="$GAMELIST"
        diff -u "$old" "$tmp" | tail -n +3 | grep -E '^[-+]' | sed 's/^/  /'
        rm -f "$tmp"; return 0
    fi
    if command -v xmllint >/dev/null 2>&1 && ! xmllint --noout "$tmp" 2>/dev/null; then
        echo "Refusing to write: the new gamelist isn't valid XML (kept in $tmp)." >&2
        return 1
    fi
    mkdir -p "$(dirname "$GAMELIST")"
    [ -f "$GAMELIST" ] && cp -p "$GAMELIST" "$GAMELIST.bak"
    mv "$tmp" "$GAMELIST"
    echo "Gamelist written: $(esde_tilde "$GAMELIST")$([ -f "$GAMELIST.bak" ] && echo " (previous one kept as gamelist.xml.bak)")"
}

check_not_running() {
    [ "$DRY" -eq 1 ] || [ "$FORCE" -eq 1 ] || ! esde_running || {
        echo "ES-DE is running: quit it first (it rewrites gamelists when it exits), or pass -f." >&2
        exit 1
    }
}

# ---------------------------------------------------------------- commands

# sync_managed - a folder esde-roms.sh made: its index (.curator-entries)
# lists each entry with the game's title ID and name. Entries for files that
# are gone (games removed, or the other mode's entries) are dropped.
sync_managed() {
    local ops entry id name n=0 dropped=0 kind p
    ops="$(mktemp)"
    while IFS=$'\t' read -r entry id name; do
        case "$entry" in "#"*|"") continue ;; esac
        [ "$NAMES" -eq 1 ] && op=SET || op=INIT
        printf '%s\tgame\t./%s\tname\t%s\n' "$op" "$entry" "$name" >> "$ops"
        printf 'DEL\t./%s\thidden\n' "$entry" >> "$ops"
        n=$((n + 1))
    done < "$SYS_DIR/.curator-entries"
    while IFS=$'\t' read -r kind p _; do
        [ -n "$p" ] || continue
        case "$p" in /*) f="$p" ;; *) f="$SYS_DIR/${p#./}" ;; esac
        [ -e "$f" ] || { printf 'DROP\t%s\n' "$p" >> "$ops"; dropped=$((dropped + 1)); }
    done < <(gl_list "$GAMELIST")
    echo "$n game(s) in Curator's $SYS entries$([ "$dropped" -eq 0 ] || echo "; $dropped old entr$([ "$dropped" -eq 1 ] && echo y || echo ies) for files that are gone removed")"
    write_gamelist "$ops"; local rc=$?
    rm -f "$ops"; return "$rc"
}

cmd_sync() {
    [ -f "$SYS_DIR/.curator-entries" ] && { sync_managed; return; }
    local real scan tool ops kind a b c rel id gid f s prim dir n_games=0 n_hidden=0 n_folders=0 n_skipped=0
    [ -e "$SYS_DIR" ] || { echo "No $SYS folder in the ROM folder: $SYS_DIR (set it up with esde-roms.sh)" >&2; return 1; }
    real="$(readlink -f "$SYS_DIR")"
    scan="$(mktemp)"; ops="$(mktemp)"
    if [ -n "$FROM" ]; then
        cp "$FROM" "$scan"
    else
        tool="$(esde_find_tool "$SYS")" || {
            echo "No Curator tool knows the $SYS system (a tui.sh with \"# curator-esde-system: $SYS\")." >&2
            rm -f "$scan" "$ops"; return 1; }
        echo "==> Scanning $(esde_tilde "$SYS_DIR") with $(basename "$(dirname "$tool")")"
        bash "$tool" --scan "$real" > "$scan" || { echo "The scan failed." >&2; rm -f "$scan" "$ops"; return 1; }
    fi

    declare -A NAME=() FILES=() FSUM=()
    local -a ORDER=()
    while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
            GROUP) ORDER+=("$a"); NAME[$a]="$(sed -E 's/ \[[0-9A-Fa-f]{16}\]$//' <<< "$b")" ;;
            FILE)  esde_filtered "$b" "$real" && continue   # filtered out: not for front ends
                   FILES[$a]+="$b"$'\n'; FSUM[$b]="$c" ;;
            ERROR) echo "  Unreadable: $a" >&2 ;;
        esac
    done < "$scan"

    # relative path inside the system folder, or fail if outside it
    relpath() {
        local p="$1"
        p="$(readlink -f "$p" 2>/dev/null || printf '%s' "$p")"
        case "$p" in "$real"/*) printf './%s' "${p#"$real"/}" ;; *) return 1 ;; esac
    }
    local nameop=INIT
    [ "$NAMES" -eq 1 ] && nameop=SET
    for id in "${ORDER[@]}"; do
        [ -n "${FILES[$id]:-}" ] || continue   # all its files filtered out
        local -a files=() bases=()
        mapfile -t files < <(printf '%s' "${FILES[$id]}")
        prim=""
        # the file to launch: a merged file (base + update) first, then the
        # newest base version, then the first base found
        for f in "${files[@]}"; do esde_is_base "${FSUM[$f]}" && bases+=("$f"); done
        for f in "${bases[@]+"${bases[@]}"}"; do [[ "${FSUM[$f]}" == *Update* ]] && { prim="$f"; break; }; done
        if [ -z "$prim" ] && [ "${#bases[@]}" -gt 0 ]; then
            if [[ "${FSUM[${bases[0]}]}" == Base\ v* ]]; then
                prim="$(for f in "${bases[@]}"; do v="${FSUM[$f]#Base v}"; printf '%s\t%s\n' "${v%%[ +]*}" "$f"; done \
                        | sort -t$'\t' -k1,1nr | head -n1 | cut -f2)"
            else
                prim="${bases[0]}"   # the tool lists a game's best file first
            fi
        fi
        for f in "${files[@]}"; do
            rel="$(relpath "$f")" || { n_skipped=$((n_skipped + 1)); continue; }
            case "${f,,}" in *.nsz|*.xcz) echo "  Note: ES-DE's $SYS system doesn't list compressed files: ${rel#./}" ;; esac
            if [ "$f" = "$prim" ]; then
                printf '%s\tgame\t%s\tname\t%s\n' "$nameop" "$rel" "${NAME[$id]}" >> "$ops"
                printf 'DEL\t%s\thidden\n' "$rel" >> "$ops"
                n_games=$((n_games + 1))
                dir="$(dirname "$rel")"
                if [ "$dir" != "." ] && [[ "$(basename "$dir")" =~ \[[0-9A-Fa-f]{16}\]$ ]]; then
                    printf '%s\tfolder\t%s\tname\t%s\n' "$nameop" "$dir" "${NAME[$id]}" >> "$ops"
                    printf 'SET\tfolder\t%s\tfolderlink\t%s\n' "$dir" "${rel#"$dir"/}" >> "$ops"
                    n_folders=$((n_folders + 1))
                fi
            else
                s="${FSUM[$f]}"
                [[ "$s" == DLC* ]] && s="DLC"
                printf 'INIT\tgame\t%s\tname\t%s (%s)\n' "$rel" "${NAME[$id]}" "$s" >> "$ops"
                printf 'SET\tgame\t%s\thidden\ttrue\n' "$rel" >> "$ops"
                n_hidden=$((n_hidden + 1))
            fi
        done
    done
    echo "${#ORDER[@]} game(s): $n_games to launch, $n_folders game folder(s) linked, $n_hidden file(s) hidden (updates, DLC, extra copies)"
    [ "$n_skipped" -eq 0 ] || echo "$n_skipped file(s) outside $(esde_tilde "$SYS_DIR") skipped"
    write_gamelist "$ops"; local rc=$?
    rm -f "$scan" "$ops"
    return "$rc"
}

cmd_clean() {
    local ops kind p n=0
    ops="$(mktemp)"
    while IFS=$'\t' read -r kind p _; do
        [ -n "$p" ] || continue
        case "$p" in /*) f="$p" ;; *) f="$SYS_DIR/${p#./}" ;; esac
        if [ ! -e "$f" ]; then
            printf 'DROP\t%s\n' "$p" >> "$ops"; n=$((n + 1))
            echo "  $([ "$DRY" -eq 1 ] && echo "would remove" || echo removing): $p"
        fi
    done < <(gl_list "$GAMELIST")
    echo "$n entr$([ "$n" -eq 1 ] && echo y || echo ies) for missing files"
    [ "$n" -eq 0 ] || write_gamelist "$ops"
    local rc=$?; rm -f "$ops"; return "$rc"
}

cmd_set() {
    local p="${ARGS[2]:-}" tag="${ARGS[3]:-}" kind=game ops
    [ -n "$p" ] && [ -n "$tag" ] || { usage >&2; return 1; }
    [[ "$tag" =~ ^[a-z]+$ ]] && [ "$tag" != path ] || { echo "Not a tag that can be set: $tag" >&2; return 1; }
    [[ "$p" == ./* || "$p" == /* ]] || p="./$p"
    case "$p" in /*) [ -d "$p" ] && kind=folder ;; *) [ -d "$SYS_DIR/${p#./}" ] && kind=folder ;; esac
    ops="$(mktemp)"
    if [ "${#ARGS[@]}" -ge 5 ]; then printf 'SET\t%s\t%s\t%s\t%s\n' "$kind" "$p" "$tag" "${ARGS[4]}" > "$ops"
    else printf 'DEL\t%s\t%s\n' "$p" "$tag" > "$ops"; fi
    write_gamelist "$ops"; local rc=$?; rm -f "$ops"; return "$rc"
}

cmd_apply() {
    local ops="${ARGS[2]:-}"
    [ -f "$ops" ] || { echo "No such operations file: ${ops:-(none given)}" >&2; return 1; }
    write_gamelist "$ops"
}

case "$CMD" in
    sync)  check_not_running; cmd_sync ;;
    apply) check_not_running; cmd_apply ;;
    list)  gl_list "$GAMELIST" ;;
    clean) check_not_running; cmd_clean ;;
    set)   check_not_running; cmd_set ;;
    *) echo "Unknown command: $CMD" >&2; usage >&2; exit 1 ;;
esac
