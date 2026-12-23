#!/usr/bin/env bash
# disc.sh - compresses disc games: CD and DVD images to CHD, GameCube and
# Wii images to RVZ (what Dolphin plays), Wii U images to WUX (what Cemu
# plays). And back, byte for byte. Also the formats of games on real
# consoles: WBFS and CISO (Wii/GameCube USB loaders, Nintendont), CSO
# (PSP) and ZSO (PS2 with Open PS2 Loader, PSP), to and from.
#
# Usage: disc.sh compress [-n] [--keep] [--cd|--dvd] [-j <threads>] <file-or-folder>...
#        disc.sh decompress [-n] [--keep] <file-or-folder>...
#        disc.sh wbfs [-n] [--split] <file-or-folder>...
#        disc.sh ciso [-n] <file-or-folder>...
#        disc.sh cso [-n] [-j <threads>] <file-or-folder>...
#        disc.sh zso [-n] [-j <threads>] <file-or-folder>...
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
#                 .wbfs (+ .wbf1... pieces), Wii                       RVZ
#                 .ciso, GameCube or Wii                               RVZ
#                 .cso (or a .ciso that is one), PSP                   CHD (DVD)
#                 .zso, PS2 or PSP                       CHD (DVD, or CD as .iso)
#               --cd / --dvd: make every .iso a CD / DVD CHD (PS2 discs
#               are either; Redump's list says which).
#               The new file is read back and its tracks' checksums
#               compared with the original's; only then is the original
#               deleted (--keep: never). One already there is skipped.
#               A Wii image needs the Wii common key (16 bytes) in
#               ~/.config/curator/wii-keys.bin, or $CURATOR_WII_KEYS.
#               NKit images are skipped: they aren't the real disc.
#               A WBFS or GameCube/Wii CISO holds only the blocks the game
#               uses, so its RVZ (and the .iso decompress makes of it) is
#               that "scrubbed" disc, not the original; it plays the same.
#               A CSO or ZSO is lossless: its CHD is the exact disc.
#   decompress  every .chd/.rvz/.wux back to what it was: a CD CHD to .cue +
#               one .bin per track (Redump's names), a GD-ROM one to .gdi,
#               a DVD one, a CD one of one 2048-byte data track (made from
#               an .iso) and an RVZ to .iso, a WUX to .wud, a WBFS or CISO
#               to (a scrubbed) .iso, a CSO or ZSO to .iso. Checked the same way before the
#               compressed file is deleted (--keep: never).
#   wbfs        Wii .iso/.rvz images to .wbfs, for a USB loader on a Wii
#               (USB Loader GX, WiiFlow...): only the blocks the game uses
#               are kept. The originals are always kept: a WBFS isn't the
#               whole disc. Needs the Wii common key. --split: pieces of
#               4 GiB - 32 KiB (x.wbfs, x.wbf1...) for a FAT32 drive.
#   ciso        GameCube and Wii .iso/.rvz images to .ciso (Nintendont,
#               USB loaders): only the blocks the game uses, like WBFS.
#               Originals kept. A Wii disc needs the Wii common key.
#   cso         PSP .iso/.chd images to .cso (a PSP with custom firmware):
#               lossless, Deflate-compressed. Originals kept.
#   zso         PS2 and PSP .iso/.chd images to .zso (Open PS2 Loader on a
#               PS2, ARK firmware on a PSP; PCSX2 plays them too): lossless,
#               LZ4-compressed: bigger than a CSO, quicker to read. A CD
#               image must be one 2048-byte data track. Originals kept.
#   info        what a .chd/.rvz/.wux/.wbfs/.ciso/.cso/.zso/.iso/.wud holds
#   verify      reads a .chd/.rvz/.wux/.wbfs/.ciso/.cso/.zso all through
#               and checks its checksums (a WBFS or CISO has none: its
#               structure; a CSO or ZSO: every frame decompresses)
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
WBFSTOOL="$D_DIR/bin/wbfstool"
CSOTOOL="$D_DIR/bin/csotool"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
die() { echo "$1" >&2; exit 1; }
CD_MAX=$((360000 * 2048))   # an 80-minute CD of 2048-byte sectors

# build <tool> - make bin/<tool> from src/<tool> when it's missing or older
build() {
    local t="$1" bin="$D_DIR/bin/$1" src="$D_DIR/src/$1"
    local -a dirs=("$src"); [ "$t" = wbfstool ] && dirs+=("$D_DIR/src/rvztool")   # (it shares rvztool's Wii code)
    if [ -x "$bin" ] && [ -z "$(find "${dirs[@]}" -newer "$bin" \( -name '*.c' -o -name '*.h' -o -name Makefile \) 2>/dev/null | head -n1)" ]; then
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

# wbfs_pieces <x.wbfs> - it and its pieces (x.wbf1, x.wbf2...)
wbfs_pieces() {
    local i; printf '%s\n' "$1"
    for i in 1 2 3 4 5 6 7 8 9; do [ -f "${1%?}$i" ] && printf '%s\n' "${1%?}$i" || break; done
}
# ciso_kind <file.ciso> - psp (a PSP CSO: header size 0x18 or 0 where a
# GameCube/Wii CISO has its block size) or nintendo
ciso_kind() {
    case "$(od -An -tx1 -j4 -N4 "$1" 2>/dev/null | tr -d ' \n')" in 18000000|00000000) echo psp ;; *) echo nintendo ;; esac
}
# cso_chd <src.cso|.zso> <out.chd> - through a temporary .iso next to it; a
# DVD CHD, or a CD one for a disc no bigger than a CD that isn't a PSP's
# (--cd/--dvd decide)
cso_chd() {
    local tmp="$2.tmp.iso" rc=0 k
    if "$CSOTOOL" decompress "$1" "$tmp"; then
        k="$(iso_kind "$tmp")"; [ "$k" = cd ] || k=dvd
        "$CHDTOOL" "create-$k" "${JOBS[@]}" "$tmp" "$2" || rc=1
    else rc=1; fi
    rm -f "$tmp" "$tmp.part"
    return $rc
}
# same_disc <a> <tool a> <b> <tool b> - the same size, CRC32 and SHA-1 (each
# tool's hash; chdtool's is one "track" line)
disc_sums() {
    "$2" hash "$1" | awk -F'\t' '$1 == "track" { print $3, $4, $5; exit } $1 == "size" { s = $2 } $1 == "crc32" { c = $2 } $1 == "sha1" { print s, c, $2 }'
}
same_disc() {
    local a b
    a="$(disc_sums "$1" "$2")" && b="$(disc_sums "$3" "$4")" && [ -n "$a" ] && [ "$a" = "$b" ]
}
# wbfs_rvz <src.wbfs|.ciso> <out.rvz> - through a temporary .iso next to it
wbfs_rvz() {
    local tmp="$2.tmp.iso" rc=0
    "$WBFSTOOL" extract "$1" "$tmp" && "$RVZTOOL" compress "${JOBS[@]}" "$tmp" "$2" || rc=1
    rm -f "$tmp" "$tmp.part"
    return $rc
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
        *.wbfs) kind=wbfs; mapfile -t parts < <(wbfs_pieces "$src") ;;
        *.ciso) if [ "$(ciso_kind "$src")" = psp ]; then kind=cso; else kind=ciso; fi ;;
        *.cso|*.zso) kind=cso ;;
        *) return ;;
    esac
    case "${src,,}" in *.nkit.*) echo "$src: an NKit image (not the real disc; restore it with NKit first), skipped"; SKIPPED=$((SKIPPED + 1)); return ;; esac
    case "$kind" in rvz|wux) out="${src%.*}.$kind" ;; wbfs|ciso) out="${src%.*}.rvz" ;; *) out="${src%.*}.chd" ;; esac
    for f in "${parts[@]}"; do
        [ -f "$f" ] || { echo "$src"; fail "it names $(basename "$f"), which isn't there"; return; }
        sizes=$((sizes + $(fsize "$f")))
    done
    if [ -e "$out" ]; then echo "$(basename "$out") is there already, skipped"; SKIPPED=$((SKIPPED + 1)); return; fi
    local what
    case "$kind" in cd) what="CHD (CD)" ;; gd) what="CHD (GD-ROM)" ;; dvd) what="CHD (DVD)" ;; rvz) what="RVZ" ;; wux) what="WUX" ;; wbfs) what="RVZ (of the WBFS's scrubbed disc)" ;; ciso) what="RVZ (of the CISO's scrubbed disc)" ;; cso) what="CHD"; [[ "${src,,}" == *.zso ]] || what="CHD (DVD)" ;; esac
    echo "$src"
    echo "  -> $(basename "$out"): $what, from $((${#parts[@]})) file(s), $(human "$sizes")"
    [ "$DRY" -eq 1 ] && return
    case "$kind" in
        cd|gd) tool="$CHDTOOL"; cmd=("$CHDTOOL" create-cd "${JOBS[@]}" "$src" "$out") ;;
        dvd)   tool="$CHDTOOL"; cmd=("$CHDTOOL" create-dvd "${JOBS[@]}" "$src" "$out") ;;
        rvz)   tool="$RVZTOOL"; cmd=("$RVZTOOL" compress "${JOBS[@]}" "$src" "$out") ;;
        wux)   tool="$WUXTOOL"; cmd=("$WUXTOOL" compress "$src" "$out") ;;
        wbfs|ciso) tool=""; cmd=(wbfs_rvz "$src" "$out") ;;
        cso)   tool=""; cmd=(cso_chd "$src" "$out") ;;
    esac
    "${cmd[@]}" || { rm -f "$out" "$out.part"; fail "couldn't make $(basename "$out")"; return; }
    local same=0
    case "$kind" in
        wbfs|ciso) same_disc "$src" "$WBFSTOOL" "$out" "$RVZTOOL" && same=1 ;;
        cso) same_disc "$src" "$CSOTOOL" "$out" "$CHDTOOL" && same=1 ;;
        *) same_hashes "$tool" "$src" "$out" && same=1 ;;
    esac
    if [ "$same" -eq 0 ]; then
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
    mapfile -t list < <(find_images '\.(cue|gdi|iso|gcm|wud|wbfs|ciso|cso|zso)$' "$@")
    # an image a .cue or .gdi names isn't compressed on its own
    declare -A owned=()
    for f in "${list[@]}"; do
        case "${f,,}" in
            *.cue) while IFS= read -r n; do owned["$(readlink -f "$n")"]=1; done < <(cue_files "$f") ;;
            *.gdi) while IFS= read -r n; do owned["$(readlink -f "$n")"]=1; done < <(gdi_files "$f") ;;
        esac
    done
    for f in "${list[@]}"; do [ -n "${owned[$(readlink -f "$f")]:-}" ] || srcs+=("$f"); done
    [ "${#srcs[@]}" -gt 0 ] || { echo "No disc images (.cue, .gdi, .iso, .gcm, .wud, .wbfs, .ciso, .cso, .zso) there."; return 0; }
    for f in "${srcs[@]}"; do
        if [[ "${f,,}" == *.wud ]]; then build wuxtool
        elif [[ "${f,,}" =~ \.(wbfs|ciso|cso|zso)$ ]]; then build wbfstool; build rvztool; build csotool; build chdtool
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
        *.wbfs)
            tool="$WBFSTOOL"; out="${src%.*}.iso"
            cmd=("$WBFSTOOL" extract "$src" "$out") ;;
        *.ciso|*.cso|*.zso)
            tool="$WBFSTOOL"; out="${src%.*}.iso"
            [[ "${src,,}" =~ \.[cz]so$ ]] || [ "$(ciso_kind "$src")" = psp ] && tool="$CSOTOOL"
            cmd=("$tool" "$([ "$tool" = "$CSOTOOL" ] && echo decompress || echo extract)" "$src" "$out") ;;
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
    if [ "$KEEP" -eq 0 ]; then
        if [[ "${src,,}" == *.wbfs ]]; then mapfile -t outs < <(wbfs_pieces "$src"); rm -f -- "${outs[@]}"
        else rm -f -- "$src"; fi && echo "  $(basename "$src") is deleted"
    fi
    DONE=$((DONE + 1))
}

cmd_decompress() {
    local f; local -a list=()
    mapfile -t list < <(find_images '\.(chd|rvz|wux|wbfs|ciso|cso|zso)$' "$@")
    [ "${#list[@]}" -gt 0 ] || { echo "No .chd, .rvz, .wux, .wbfs, .ciso, .cso or .zso files there."; return 0; }
    for f in "${list[@]}"; do
        case "${f,,}" in *.rvz) build rvztool ;; *.wux) build wuxtool ;; *.wbfs) build wbfstool ;; *.ciso|*.cso|*.zso) build wbfstool; build csotool ;; *) build chdtool ;; esac
        decompress_one "$f"
    done
}

# ---------------------------------------------------------------- wbfs

wbfs_one() {
    local src="$1" out="${1%.*}.wbfs" tmp="" in="$1" rc=0
    local -a opts=(); [ "$SPLIT" -eq 1 ] && opts+=(--split)
    case "${src,,}" in
        *.nkit.*) echo "$src: an NKit image, skipped"; SKIPPED=$((SKIPPED + 1)); return ;;
        *.rvz) "$RVZTOOL" info "$src" 2>/dev/null | grep -q '^platform	wii' || { echo "$src: not a Wii disc (WBFS holds Wii discs only), skipped"; SKIPPED=$((SKIPPED + 1)); return; } ;;
        *) [ "$(be32 "$src" 24)" = 5d1c9ea3 ] || { echo "$src: not a Wii disc (WBFS holds Wii discs only), skipped"; SKIPPED=$((SKIPPED + 1)); return; } ;;
    esac
    if [ -e "$out" ]; then echo "$(basename "$out") is there already, skipped"; SKIPPED=$((SKIPPED + 1)); return; fi
    echo "$src"
    echo "  -> $(basename "$out")$([ "$SPLIT" -eq 1 ] && echo " (in 4 GiB pieces)")"
    [ "$DRY" -eq 1 ] && return
    if [[ "${src,,}" == *.rvz ]]; then
        tmp="$out.tmp.iso"; in="$tmp"
        "$RVZTOOL" decompress "$src" "$tmp" || { rm -f "$tmp" "$tmp.part"; fail "couldn't decompress it"; return; }
    fi
    "$WBFSTOOL" create "${opts[@]+"${opts[@]}"}" "$in" "$out" || rc=1
    [ -n "$tmp" ] && rm -f "$tmp"
    if [ "$rc" -ne 0 ]; then rm -f "$out" "$out.part" "${out%?}"[1-9].part; fail "couldn't make $(basename "$out")"; return; fi
    local sz=0 f; while IFS= read -r f; do sz=$((sz + $(fsize "$f"))); done < <(wbfs_pieces "$out")
    echo "  ok: $(human "$sz"), every kept block read back the same (the original is kept)"
    DONE=$((DONE + 1))
}

ciso_one() {
    local src="$1" out="${1%.*}.ciso" tmp="" in="$1" rc=0 m
    case "${src,,}" in
        *.nkit.*) echo "$src: an NKit image, skipped"; SKIPPED=$((SKIPPED + 1)); return ;;
        *.rvz) m="$("$RVZTOOL" info "$src" 2>/dev/null | sed -n 's/^platform\t//p')" ;;
        *) case "$(be32 "$src" 24)$(be32 "$src" 28)" in 5d1c9ea3*) m=wii ;; *c2339f3d) m=gamecube ;; *) m="" ;; esac ;;
    esac
    case "$m" in wii|gamecube) ;; *) echo "$src: not a GameCube or Wii disc, skipped"; SKIPPED=$((SKIPPED + 1)); return ;; esac
    if [ -e "$out" ]; then echo "$(basename "$out") is there already, skipped"; SKIPPED=$((SKIPPED + 1)); return; fi
    echo "$src"
    echo "  -> $(basename "$out") ($m)"
    [ "$DRY" -eq 1 ] && return
    if [[ "${src,,}" == *.rvz ]]; then
        tmp="$out.tmp.iso"; in="$tmp"
        "$RVZTOOL" decompress "$src" "$tmp" || { rm -f "$tmp" "$tmp.part"; fail "couldn't decompress it"; return; }
    fi
    "$WBFSTOOL" create-ciso "$in" "$out" || rc=1
    [ -n "$tmp" ] && rm -f "$tmp"
    if [ "$rc" -ne 0 ]; then rm -f "$out" "$out.part"; fail "couldn't make $(basename "$out")"; return; fi
    echo "  ok: $(human "$(fsize "$out")"), every kept block read back the same (the original is kept)"
    DONE=$((DONE + 1))
}

cmd_ciso() {
    local f; local -a list=()
    mapfile -t list < <(find_images '\.(iso|gcm|rvz)$' "$@")
    [ "${#list[@]}" -gt 0 ] || { echo "No .iso, .gcm or .rvz files there."; return 0; }
    build wbfstool; build rvztool
    for f in "${list[@]}"; do ciso_one "$f"; done
}

# is_psp <iso> - a PSP disc (UMD): "PSP GAME" in its volume descriptor
is_psp() { [ "$(dd if="$1" bs=1 skip=$((0x8008)) count=8 2>/dev/null)" = "PSP GAME" ]; }
# le32_at <file> <offset> - a little-endian u32, in decimal
le32_at() { od -An -tu4 --endian=little -j "$2" -N4 "$1" 2>/dev/null | tr -d ' '; }
# is_ps2 <iso> - a PS2 disc: "PLAYSTATION" in its volume descriptor and a
# SYSTEM.CNF in the root folder that boots with BOOT2 (a PS1 one says BOOT)
is_ps2() {
    local f="$1" lba len cnf
    [ "$(dd if="$f" bs=1 skip=$((0x8008)) count=11 2>/dev/null)" = PLAYSTATION ] || return 1
    lba="$(le32_at "$f" $((0x8000 + 156 + 2)))"; len="$(le32_at "$f" $((0x8000 + 156 + 10)))"
    [ -n "$lba" ] && [ -n "$len" ] && [ "$len" -le 1048576 ] || return 1
    # the root folder's record for SYSTEM.CNF;1: its extent is 31 bytes before the name
    local off; off="$(dd if="$f" bs=2048 skip="$lba" count=$(((len + 2047) / 2048)) 2>/dev/null | grep -aob 'SYSTEM.CNF;1' | head -1 | cut -d: -f1)"
    [ -n "$off" ] || return 1
    cnf="$(le32_at "$f" $((lba * 2048 + off - 31)))"
    [ -n "$cnf" ] && dd if="$f" bs=2048 skip="$cnf" count=1 2>/dev/null | grep -aq 'BOOT2'
}

# cso_one <file> cso|zso - a PSP (CSO) or PS2/PSP (ZSO) disc to .cso/.zso
cso_one() {
    local src="$1" fmt="$2" out="${1%.*}.$2" tmp="" in="$1" rc=0 k
    local what="PSP"; [ "$fmt" = zso ] && what="PS2 or PSP"
    if [[ "${src,,}" == *.chd ]]; then
        k="$("$CHDTOOL" info "$src" 2>/dev/null | awk -F'\t' '$1 == "kind" { print $2 }')"
        [ "$k" = dvd ] || { [ "$fmt" = zso ] && [ "$k" = cd ]; } ||
            { echo "$src: not a $([ "$fmt" = zso ] && echo "DVD/CD" || echo "DVD/UMD") CHD, skipped"; SKIPPED=$((SKIPPED + 1)); return; }
    elif ! is_psp "$src" && ! { [ "$fmt" = zso ] && is_ps2 "$src"; }; then
        echo "$src: not a $what disc, skipped"; SKIPPED=$((SKIPPED + 1)); return
    fi
    if [ -e "$out" ]; then echo "$(basename "$out") is there already, skipped"; SKIPPED=$((SKIPPED + 1)); return; fi
    echo "$src"
    echo "  -> $(basename "$out")"
    [ "$DRY" -eq 1 ] && return
    if [[ "${src,,}" == *.chd ]]; then
        tmp="$out.tmp.iso"; in="$tmp"
        if ! "$CHDTOOL" extract "$src" "$tmp" 2> /dev/null; then
            rm -f "$tmp" "$tmp.part"
            if [ "$k" = cd ]; then echo "  not one 2048-byte data track (a PS2 CD as .cue/.bin can't be a .zso), skipped"; SKIPPED=$((SKIPPED + 1)); else fail "couldn't extract it"; fi
            return
        fi
        is_psp "$tmp" || { [ "$fmt" = zso ] && is_ps2 "$tmp"; } || { rm -f "$tmp"; echo "  not a $what disc, skipped"; SKIPPED=$((SKIPPED + 1)); return; }
    fi
    "$CSOTOOL" compress "${JOBS[@]}" "$in" "$out" || rc=1
    [ -n "$tmp" ] && rm -f "$tmp"
    if [ "$rc" -ne 0 ]; then rm -f "$out" "$out.part"; fail "couldn't make $(basename "$out")"; return; fi
    local t="$CSOTOOL"; [[ "${src,,}" == *.chd ]] && t="$CHDTOOL"
    if ! same_disc "$out" "$CSOTOOL" "$src" "$t"; then rm -f "$out"; fail "$(basename "$out") didn't read back the same; removed"; return; fi
    echo "  ok: $(human "$(fsize "$out")"), checked (the original is kept)"
    DONE=$((DONE + 1))
}

cmd_cso() {
    local f; local -a list=()
    mapfile -t list < <(find_images '\.(iso|chd)$' "$@")
    [ "${#list[@]}" -gt 0 ] || { echo "No .iso or .chd files there."; return 0; }
    build csotool; build chdtool
    for f in "${list[@]}"; do cso_one "$f" cso; done
}
cmd_zso() {
    local f; local -a list=()
    mapfile -t list < <(find_images '\.(iso|chd)$' "$@")
    [ "${#list[@]}" -gt 0 ] || { echo "No .iso or .chd files there."; return 0; }
    build csotool; build chdtool
    for f in "${list[@]}"; do cso_one "$f" zso; done
}

cmd_wbfs() {
    local f; local -a list=()
    mapfile -t list < <(find_images '\.(iso|rvz)$' "$@")
    [ "${#list[@]}" -gt 0 ] || { echo "No .iso or .rvz files there."; return 0; }
    build wbfstool; build rvztool
    for f in "${list[@]}"; do wbfs_one "$f"; done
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
DRY=0; KEEP=0; FORCE=""; JOBS=(); SPLIT=0
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1 ;;
        --keep) KEEP=1 ;;
        --cd) FORCE=cd ;;
        --dvd) FORCE=dvd ;;
        --split) SPLIT=1 ;;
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
    wbfs|ciso|cso|zso)
        [ $# -gt 0 ] || die "Which files or folders?"
        "cmd_$CMD" "$@"
        summary made
        [ "$FAILED" -eq 0 ] ;;
    info)
        [ $# -eq 1 ] || die "info takes one file"
        case "${1,,}" in
            *.rvz|*.gcm) build rvztool; exec "$RVZTOOL" info "$1" ;;
            *.wux|*.wud) build wuxtool; exec "$WUXTOOL" info "$1" ;;
            *.wbfs) build wbfstool; exec "$WBFSTOOL" info "$1" ;;
            *.cso|*.zso) build csotool; exec "$CSOTOOL" info "$1" ;;
            *.ciso) if [ "$(ciso_kind "$1")" = psp ]; then build csotool; exec "$CSOTOOL" info "$1"; fi
                    build wbfstool; exec "$WBFSTOOL" info "$1" ;;
            *.iso) if [ "$(iso_kind "$1")" = rvz ]; then build rvztool; exec "$RVZTOOL" info "$1"; fi
                   build chdtool; echo "kind	$(iso_kind "$1")"; exec "$CHDTOOL" hash "$1" ;;
            *.cue|*.gdi) build chdtool; exec "$CHDTOOL" hash "$1" ;;
            *) build chdtool; exec "$CHDTOOL" info "$1" ;;
        esac ;;
    verify)
        [ $# -gt 0 ] || die "Which files or folders?"
        mapfile -t list < <(find_images '\.(chd|rvz|wux|wbfs|ciso|cso|zso)$' "$@")
        for f in "${list[@]}"; do
            case "${f,,}" in
                *.rvz) build rvztool; t="$RVZTOOL" ;;
                *.wbfs) build wbfstool; t="$WBFSTOOL" ;;
                *.cso|*.zso) build csotool; t="$CSOTOOL" ;;
                *.ciso) if [ "$(ciso_kind "$f")" = psp ]; then build csotool; t="$CSOTOOL"; else build wbfstool; t="$WBFSTOOL"; fi ;;
                *.wux) build wuxtool; t="$WUXTOOL" ;;
                *) build chdtool; t="$CHDTOOL" ;;
            esac
            if "$t" verify "$f" > /dev/null; then echo "ok      $f"; DONE=$((DONE + 1)); else echo "BROKEN  $f"; FAILED=$((FAILED + 1)); fi
        done
        echo; echo "$DONE ok, $FAILED broken"
        [ "$FAILED" -eq 0 ] ;;
    -h|--help|help) usage ;;
    *) die "Unknown command: $CMD (compress, decompress, wbfs, ciso, cso, zso, info, verify)" ;;
esac
