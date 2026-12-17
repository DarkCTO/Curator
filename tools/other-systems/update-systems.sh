#!/usr/bin/env bash
# update-systems.sh - rebuilds systems.tsv from ES-DE's system list for
# Linux (es_systems.xml, from ES-DE's sources; MIT licence).
#
# Usage: update-systems.sh [<es_systems.xml>]
#
# systems.tsv has one line per ES-DE system:
#   name<TAB>full name<TAB>extensions (lowercase, space-separated, with dots)
# Without a file, the newest es_systems.xml is downloaded from ES-DE's
# master branch.
set -uo pipefail
DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
URL="${ESDE_SYSTEMS_URL:-https://gitlab.com/es-de/emulationstation-de/-/raw/master/resources/systems/linux/es_systems.xml}"
TMP="$(mktemp)"; trap 'rm -f "$TMP"' EXIT
if [ $# -gt 0 ]; then cp "$1" "$TMP" || exit 1
else curl -fsSL -m 60 -o "$TMP" "$URL" || { echo "Couldn't download $URL" >&2; exit 1; }; fi
command -v xmllint > /dev/null || { echo "xmllint is needed (libxml2)." >&2; exit 1; }
n="$(xmllint --xpath 'count(/systemList/system)' "$TMP")" || exit 1
[ "$n" -gt 0 ] || { echo "No systems in that file." >&2; exit 1; }
{
    for ((i = 1; i <= n; i++)); do
        name="$(xmllint --xpath "string(/systemList/system[$i]/name)" "$TMP")"
        full="$(xmllint --xpath "string(/systemList/system[$i]/fullname)" "$TMP")"
        ext="$(xmllint --xpath "string(/systemList/system[$i]/extension)" "$TMP" | tr 'A-Z' 'a-z' | tr -s ' \t\n' '\n' | grep -v '^$' | awk '!s[$0]++' | paste -sd' ')"
        [[ "$name" =~ ^[a-z0-9_-]+$ ]] || continue
        printf '%s\t%s\t%s\n' "$name" "${full//$'\t'/ }" "$ext"
    done
} > "$DIR/systems.tsv.part" && mv "$DIR/systems.tsv.part" "$DIR/systems.tsv"
echo "systems.tsv: $(wc -l < "$DIR/systems.tsv") systems"
