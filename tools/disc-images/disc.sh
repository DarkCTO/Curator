#!/usr/bin/env bash
# disc.sh - compresses disc games: CD and DVD images to CHD, GameCube and
# Wii images to RVZ (what Dolphin plays), Wii U images to WUX (what Cemu
# plays). And back, byte for byte.
#
# Usage: disc.sh compress [-n] [--keep] [--cd|--dvd] [-j <threads>] <file-or-folder>...
#        disc.sh decompress [-n] [--keep] <file-or-folder>...
#        disc.sh info <file>
#        disc.sh verify <file-or-folder>...
#
#   compress    every disc image given or found in the folders (subfolders
#               too) becomes one file next to it, with the same name:
#                 .cue + its .bin tracks   CHD (CD)
#                 .gdi + its tracks        CHD (GD-ROM, Dreamcast)
#                 .iso / .gcm, GameCube or Wii (by its magic word)   RVZ
#                 .iso, PSP or larger than a CD (80 minutes)         CHD (DVD)
#                 .iso, any other                                     CHD (CD)
#                 .wud (Wii U)                                         WUX
#               --cd / --dvd: make every .iso a CD / DVD CHD (PS2 discs
#               are either; Redump's list says which).
#               The new file is read back and its tracks' checksums
#               compared with the original's; only then is the original
#               deleted (--keep: never). One already there is skipped.
#               A Wii image needs the Wii common key (16 bytes) in
#               ~/.config/curator/wii-keys.bin, or $CURATOR_WII_KEYS.
#               NKit images are skipped: they aren't the real disc.
#   decompress  every .chd/.rvz/.wux back to what it was: a CD CHD to .cue +
#               one .bin per track (Redump's names), a GD-ROM one to .gdi,
#               a DVD one, a CD one of one 2048-byte data track (made from
#               an .iso) and an RVZ to .iso, a WUX to .wud. Checked the same way before
#               the compressed file is deleted (--keep: never).
#   info        what a .chd/.rvz/.wux/.iso/.wud holds
#   verify      reads a .chd/.rvz/.wux all through and checks its checksums
#   -n          say what would be done, do nothing
#   -j          threads (default: all)
#
# Exit status: 0 done; 1 bad use, or some file failed (said which).
set -uo pipefail
export LC_ALL=C
D_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CHDTOOL="$D_DIR/bin/chdtool"
RVZTOOL="$D_DIR/bin/rvztool"
WUXTOOL="$D_DIR/bin/wuxtool"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
die() { echo "$1" >&2; exit 1; }
CD_MAX=$((360000 * 2048))   # an 80-minute CD of 2048-byte sectors

# build <tool> - make bin/<tool> from src/<tool> when it's missing or older
build() {
    local t="$1" bin="$D_DIR/bin/$1" src="$D_DIR/src/$1"
    if [ -x "$bin" ] && [ -z "$(find "$src" -newer "$bin" \( -name '*.c' -o -name '*.h' -o -name Makefile \) 2>/dev/null | head -n1)" ]; then
        return 0
    fi
    command -v make > /dev/null && command -v cc > /dev/null || die "Building $t needs make and a C compiler (gcc or clang)."
    echo "Building $t..." >&2
    make -s -C "$src" >&2 || die "Building $t failed. It needs the development files of zlib, xz (liblzma), zstd, flac and openssl."
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
fsize() { stat -c %s "$1" 2>/dev/null || echo 0; }

# be32 <file> <offset> - a big-endian 32-bit word, as 8 hex digits
be32() { od -An -tx1 -j "$2" -N4 "$1" 2>/dev/null | tr -d ' \n'; }

# iso_kind <file> - rvz (GameCube/Wii), dvd or cd
iso_kind() {
    local f="$1"
    if [ "$(be32 "$f" 28)" = c2339f3d ] || [ "$(be32 "$f" 24)" = 5d1c9ea3 ]; then echo rvz; return; fi
    case "$FORCE" in cd|dvd) echo "$FORCE"; return ;; esac
    if [ "$(dd if="$f" bs=1 skip=$((0x8008)) count=8 2>/dev/null)" = "PSP GAME" ] || [ "$(fsize "$f")" -gt "$CD_MAX" ]; then
        echo dvd
    else
        echo cd
    fi
}

# cue_files <cue> / gdi_files <gdi> - the track files they name, as paths
cue_files() {
    local dir; dir="$(dirname "$1")"
    tr -d '\r' < "$1" | sed -n 's/^[[:space:]]*FILE[[:space:]]\{1,\}"\(.*\)"[[:space:]]\{1,\}[A-Za-z0-9]*[[:space:]]*$/\1/p; t; s/^[[:space:]]*FILE[[:space:]]\{1,\}\([^[:space:]]\{1,\}\)[[:space:]].*/\1/p' |
        while IFS= read -r n; do printf '%s/%s\n' "$dir" "$n"; done
}
gdi_files() {
    local dir; dir="$(dirname "$1")"
    tr -d '\r' < "$1" | tail -n +2 | sed -n 's/^[[:space:]]*[0-9]\{1,\}[[:space:]]\{1,\}[0-9]\{1,\}[[:space:]]\{1,\}[0-9][[:space:]]\{1,\}[0-9]\{1,\}[[:space:]]\{1,\}\("[^"]*"\|[^[:space:]]*\).*/\1/p' |
        sed 's/^"\(.*\)"$/\1/' | while IFS= read -r n; do printf '%s/%s\n' "$dir" "$n"; done
}

# find_images <regex> <paths...> - files (given, or in the folders) whose
# lowercased name matches
find_images() {
    local re="$1" p f; shift
    for p in "$@"; do
        if [ -d "$p" ]; then
            while IFS= read -r -d '' f; do [[ "${f,,}" =~ $re ]] && printf '%s\n' "$f"; done < <(find "$p" -type f ! -name '.*' ! -name '*.part' -print0 | sort -z)
        elif [ -f "$p" ]; then printf '%s\n' "$p"
        else echo "Not found: $p" >&2; FAILED=$((FAILED + 1)); fi
    done
}

# same_hashes <tool> <a> <b> - the tool's per-track checksums agree
same_hashes() {
    local ha hb
    ha="$("$1" hash "$2")" || return 1
    hb="$("$1" hash "$3")" || return 1
    [ -n "$ha" ] && [ "$ha" = "$hb" ]
}

DONE=0; SKIPPED=0; FAILED=0; SAVED=0
fail() { echo "  FAILED: $1"; FAILED=$((FAILED + 1)); }

# ---------------------------------------------------------------- compress

compress_one() {
    local src="$1" kind out tool sizes=0 f
    local -a parts=("$src") cmd=()
    case "${src,,}" in
        *.cue) kind=cd; mapfile -t -O 1 parts < <(cue_files "$src") ;;
        *.gdi) kind=gd; mapfile -t -O 1 parts < <(gdi_files "$src") ;;
        *.iso|*.gcm) kind="$(iso_kind "$src")" ;;
        *.wud) kind=wux ;;
        *) return ;;
    esac
    case "${src,,}" in *.nkit.*) echo "$src: an NKit image (not the real disc; restore it with NKit first), skipped"; SKIPPED=$((SKIPPED + 1)); return ;; esac
    case "$kind" in rvz|wux) out="${src%.*}.$kind" ;; *) out="${src%.*}.chd" ;; esac
    for f in "${parts[@]}"; do
        [ -f "$f" ] || { echo "$src"; fail "it names $(basename "$f"), which isn't there"; return; }
        sizes=$((sizes + $(fsize "$f")))
    done
    if [ -e "$out" ]; then echo "$(basename "$out") is there already, skipped"; SKIPPED=$((SKIPPED + 1)); return; fi
    local what
    case "$kind" in cd) what="CHD (CD)" ;; gd) what="CHD (GD-ROM)" ;; dvd) what="CHD (DVD)" ;; rvz) what="RVZ" ;; wux) what="WUX" ;; esac
    echo "$src"
    echo "  -> $(basename "$out"): $what, from $((${#parts[@]})) file(s), $(human "$sizes")"
    [ "$DRY" -eq 1 ] && return
    case "$kind" in
        cd|gd) tool="$CHDTOOL"; cmd=("$CHDTOOL" create-cd "${JOBS[@]}" "$src" "$out") ;;
        dvd)   tool="$CHDTOOL"; cmd=("$CHDTOOL" create-dvd "${JOBS[@]}" "$src" "$out") ;;
        rvz)   tool="$RVZTOOL"; cmd=("$RVZTOOL" compress "${JOBS[@]}" "$src" "$out") ;;
        wux)   tool="$WUXTOOL"; cmd=("$WUXTOOL" compress "$src" "$out") ;;
    esac
    "${cmd[@]}" || { rm -f "$out" "$out.part"; fail "couldn't make $(basename "$out")"; return; }
    if ! same_hashes "$tool" "$src" "$out"; then
        rm -f "$out"; fail "$(basename "$out") didn't read back the same; removed, the original kept"; return
    fi
    local osz; osz="$(fsize "$out")"
    echo "  ok: $(human "$osz") ($(( osz * 100 / (sizes > 0 ? sizes : 1) ))%), checked"
    SAVED=$((SAVED + sizes - osz))
    if [ "$KEEP" -eq 0 ]; then rm -f -- "${parts[@]}" && echo "  the original is deleted"; fi
    DONE=$((DONE + 1))
}

cmd_compress() {
    local f; local -a list=() srcs=()
    mapfile -t list < <(find_images '\.(cue|gdi|iso|gcm|wud)$' "$@")
    # an image a .cue or .gdi names isn't compressed on its own
    declare -A owned=()
    for f in "${list[@]}"; do
        case "${f,,}" in
            *.cue) while IFS= read -r n; do owned["$(readlink -f "$n")"]=1; done < <(cue_files "$f") ;;
            *.gdi) while IFS= read -r n; do owned["$(readlink -f "$n")"]=1; done < <(gdi_files "$f") ;;
        esac
    done
    for f in "${list[@]}"; do [ -n "${owned[$(readlink -f "$f")]:-}" ] || srcs+=("$f"); done
    [ "${#srcs[@]}" -gt 0 ] || { echo "No disc images (.cue, .gdi, .iso, .gcm, .wud) there."; return 0; }
    for f in "${srcs[@]}"; do
        if [[ "${f,,}" == *.wud ]]; then build wuxtool
        elif [[ "${f,,}" =~ \.(iso|gcm)$ ]] && [ "$(iso_kind "$f")" = rvz ]; then build rvztool; else build chdtool; fi
        compress_one "$f"
    done
}

# ---------------------------------------------------------------- decompress

decompress_one() {
    local src="$1" kind out tool
    local -a outs=() cmd=()
    case "${src,,}" in
        *.chd)
            tool="$CHDTOOL"
            kind="$("$CHDTOOL" info "$src" 2>/dev/null | awk -F'\t' '$1 == "kind" { k = $2 } $1 == "tracks" { n = $2 } $1 == "track" { t = $3 } END { print (k == "cd" && n == 1 && t == "MODE1") ? "cdiso" : k }')"
            case "$kind" in
                cdiso) out="${src%.*}.iso" ;;   # one 2048-byte data track: it was an .iso
                cd) out="${src%.*}.cue" ;;
                gdrom) out="${src%.*}.gdi" ;;
                dvd) out="${src%.*}.iso" ;;
                *) echo "$src"; fail "not a CD, GD-ROM or DVD CHD (hard disk and LaserDisc ones aren't handled)"; return ;;
            esac
            cmd=("$CHDTOOL" extract "$src" "$out") ;;
        *.rvz)
            tool="$RVZTOOL"; out="${src%.*}.iso"
            cmd=("$RVZTOOL" decompress "$src" "$out") ;;
        *.wux)
            tool="$WUXTOOL"; out="${src%.*}.wud"
            cmd=("$WUXTOOL" decompress "$src" "$out") ;;
        *) return ;;
    esac
    if [ -e "$out" ]; then echo "$(basename "$out") is there already, skipped"; SKIPPED=$((SKIPPED + 1)); return; fi
    echo "$src"
    echo "  -> $(basename "$out")"
    [ "$DRY" -eq 1 ] && return
    if ! "${cmd[@]}"; then rm -f "$out" "$out.part"; fail "couldn't extract it"; return; fi
    outs=("$out")
    case "$out" in
        *.cue) mapfile -t -O 1 outs < <(cue_files "$out") ;;
        *.gdi) mapfile -t -O 1 outs < <(gdi_files "$out") ;;
    esac
    if ! same_hashes "$tool" "$src" "$out"; then
        rm -f -- "${outs[@]}"; fail "what came out didn't check out; removed, $(basename "$src") kept"; return
    fi
    local sz=0 f; for f in "${outs[@]}"; do sz=$((sz + $(fsize "$f"))); done
    echo "  ok: ${#outs[@]} file(s), $(human "$sz"), checked"
    if [ "$KEEP" -eq 0 ]; then rm -f -- "$src" && echo "  $(basename "$src") is deleted"; fi
    DONE=$((DONE + 1))
}

cmd_decompress() {
    local f; local -a list=()
    mapfile -t list < <(find_images '\.(chd|rvz|wux)$' "$@")
    [ "${#list[@]}" -gt 0 ] || { echo "No .chd, .rvz or .wux files there."; return 0; }
    for f in "${list[@]}"; do
        case "${f,,}" in *.rvz) build rvztool ;; *.wux) build wuxtool ;; *) build chdtool ;; esac
        decompress_one "$f"
    done
}

# ---------------------------------------------------------------- main

summary() {
    local verb="$1"
    echo
    if [ "$DRY" -eq 1 ]; then echo "Nothing done (-n)."; return; fi
    printf '%d %s, %d skipped, %d failed' "$DONE" "$verb" "$SKIPPED" "$FAILED"
    [ "$SAVED" -gt 0 ] && printf ', %s saved' "$(human "$SAVED")"
    echo
}

[ $# -gt 0 ] || { usage; exit 1; }
CMD="$1"; shift
DRY=0; KEEP=0; FORCE=""; JOBS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1 ;;
        --keep) KEEP=1 ;;
        --cd) FORCE=cd ;;
        --dvd) FORCE=dvd ;;
        -j) [ $# -ge 2 ] || die "-j needs a number"; JOBS=(-j "$2"); shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; break ;;
        -*) die "Unknown option: $1" ;;
        *) break ;;
    esac
    shift
done
case "$CMD" in
    compress|decompress)
        [ $# -gt 0 ] || die "Which files or folders?"
        "cmd_$CMD" "$@"
        if [ "$CMD" = compress ]; then summary compressed; else summary decompressed; fi
        [ "$FAILED" -eq 0 ] ;;
    info)
        [ $# -eq 1 ] || die "info takes one file"
        case "${1,,}" in
            *.rvz|*.gcm) build rvztool; exec "$RVZTOOL" info "$1" ;;
            *.wux|*.wud) build wuxtool; exec "$WUXTOOL" info "$1" ;;
            *.iso) if [ "$(iso_kind "$1")" = rvz ]; then build rvztool; exec "$RVZTOOL" info "$1"; fi
                   build chdtool; echo "kind	$(iso_kind "$1")"; exec "$CHDTOOL" hash "$1" ;;
            *.cue|*.gdi) build chdtool; exec "$CHDTOOL" hash "$1" ;;
            *) build chdtool; exec "$CHDTOOL" info "$1" ;;
        esac ;;
    verify)
        [ $# -gt 0 ] || die "Which files or folders?"
        mapfile -t list < <(find_images '\.(chd|rvz|wux)$' "$@")
        for f in "${list[@]}"; do
            case "${f,,}" in
                *.rvz) build rvztool; t="$RVZTOOL" ;;
                *.wux) build wuxtool; t="$WUXTOOL" ;;
                *) build chdtool; t="$CHDTOOL" ;;
            esac
            if "$t" verify "$f" > /dev/null; then echo "ok      $f"; DONE=$((DONE + 1)); else echo "BROKEN  $f"; FAILED=$((FAILED + 1)); fi
        done
        echo; echo "$DONE ok, $FAILED broken"
        [ "$FAILED" -eq 0 ] ;;
    -h|--help|help) usage ;;
    *) die "Unknown command: $CMD (compress, decompress, info, verify)" ;;
esac
