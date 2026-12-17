#!/usr/bin/env bash
# switch-playable.sh - one playable file for a game: prints its path.
#
# Usage: switch-playable.sh -c <cache dir> [-k prod.keys] [--pure-bash]
#                           [-n] <file>...
#
# Given all of one game's files (base, updates, DLC; as switch-scan.sh
# groups them), prints the path of a single file an emulator can boot:
#   - just one .nsp/.xci file: that file, as it is;
#   - several: their merge (switch-merge.sh: the newest base and update and
#     every DLC in one NSP), made once in <cache dir>/<title ID>/ and reused
#     until the game's files change (paths, sizes or dates). An outdated
#     merge is replaced.
# The game's own files are only read, never changed or moved.
# Compressed .nsz/.xcz files can't be merged and are left out (with a
# warning); decompress them with switch-decompress.sh to include them.
#
#   -c <dir>      cache folder for merged files (required)
#   -n            merge nothing; print what launching needs instead:
#                   ready<TAB><path>            playable now (one file, or a
#                                               merge already in the cache)
#                   merge<TAB><bytes><TAB><dir>  a merge is needed: about
#                                               <bytes> (the inputs' size)
#                                               in <dir>
#   -k, --pure-bash   as for switch-merge.sh
#
# Exit status: 0 and the path on stdout; 1 on errors (messages on stderr).
set -uo pipefail

SWITCH_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
KEYS="$HOME/.switch/prod.keys"
CACHE=""; DRY=0
MERGE_ARGS=()
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
FILES=()
while [ $# -gt 0 ]; do
    case "$1" in
        -c) CACHE="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -n|--dry-run) DRY=1; shift ;;
        --pure|--pure-bash) MERGE_ARGS+=(--pure-bash); shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 1 ;;
        *) FILES+=("$1"); shift ;;
    esac
done
[ -n "$CACHE" ] && [ "${#FILES[@]}" -gt 0 ] || { usage >&2; exit 1; }
say() { echo "$*" >&2; }

INPUTS=()
for f in "${FILES[@]}"; do
    [ -f "$f" ] || { say "Missing: $f"; exit 1; }
    case "${f,,}" in
        *.nsp|*.xci) INPUTS+=("$(readlink -f "$f")") ;;
        *.nsz|*.xcz) say "Left out (compressed, can't be merged): $(basename "$f")" ;;
        *) say "Left out (not a game file): $(basename "$f")" ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || { say "No .nsp or .xci file to play."; exit 1; }
if [ "${#INPUTS[@]}" -eq 1 ]; then
    if [ "$DRY" -eq 1 ]; then printf 'ready\t%s\n' "${INPUTS[0]}"; else printf '%s\n' "${INPUTS[0]}"; fi
    exit 0
fi

# the game's title ID, from the files' own metadata
tid="$(bash "$SWITCH_DIR/switch-scan.sh" --curator --no-names -k "$KEYS" "${MERGE_ARGS[@]}" "${INPUTS[@]}" 2>/dev/null \
       | awk -F'\t' '$1 == "GROUP" { print $2 }')"
case "$(printf '%s\n' "$tid" | grep -c .)" in
    1) ;;
    0) say "Couldn't read these files' titles."; exit 1 ;;
    *) say "These files belong to more than one game:"; say "$tid"; exit 1 ;;
esac
[[ "$tid" =~ ^[0-9a-f]{16}$ ]] || { say "Unexpected title ID: $tid"; exit 1; }

dir="$CACHE/$tid"
sig="$(for f in "${INPUTS[@]}"; do stat -c '%n	%s	%Y' "$f"; done | sort)"
if [ -f "$dir/sources.txt" ] && [ "$(cat "$dir/sources.txt")" = "$sig" ]; then
    for m in "$dir"/*.nsp; do
        [ -f "$m" ] || continue
        if [ "$DRY" -eq 1 ]; then printf 'ready\t%s\n' "$m"; else printf '%s\n' "$m"; fi
        exit 0
    done
fi

need=0
for f in "${INPUTS[@]}"; do need=$(( need + $(stat -c %s "$f") )); done
if [ "$DRY" -eq 1 ]; then
    say "Would merge ${#INPUTS[@]} files (about $(numfmt --to=iec "$need")) into $dir"
    printf 'merge\t%s\t%s\n' "$need" "$dir"
    exit 0
fi
mkdir -p "$dir" || { say "Can't create $dir"; exit 1; }
free=$(( $(df --output=avail -B1 "$dir" | tail -n1) ))
if [ "$free" -lt $(( need + 1073741824 )) ]; then
    say "Not enough space in $CACHE for the merge: needs about $(numfmt --to=iec "$need"), $(numfmt --to=iec "$free") free."
    exit 1
fi

# one merge at a time per game (two launches at once wait for each other)
exec 9> "$dir/.lock"
flock 9
if [ -f "$dir/sources.txt" ] && [ "$(cat "$dir/sources.txt")" = "$sig" ]; then
    for m in "$dir"/*.nsp; do [ -f "$m" ] && { printf '%s\n' "$m"; exit 0; }; done
fi
rm -f "$dir"/*.nsp "$dir/sources.txt"
tmp="$(mktemp -d "$dir/.merge.XXXXXX")"
say "Merging ${#INPUTS[@]} files of $tid (first launch only)..."
if ! bash "$SWITCH_DIR/switch-merge.sh" -o "$tmp" -k "$KEYS" "${MERGE_ARGS[@]}" "${INPUTS[@]}" > "$dir/merge.log" 2>&1; then
    say "The merge failed; see $dir/merge.log"; rm -rf "$tmp"; exit 1
fi
out=""
for m in "$tmp"/*.nsp; do [ -f "$m" ] && { out="$m"; break; }; done
[ -n "$out" ] || { say "The merge made no file; see $dir/merge.log"; rm -rf "$tmp"; exit 1; }
mv "$out" "$dir/" && rm -rf "$tmp"
printf '%s\n' "$sig" > "$dir/sources.txt"
printf '%s\n' "$dir/$(basename "$out")"
