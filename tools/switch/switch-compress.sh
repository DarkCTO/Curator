#!/usr/bin/env bash
# switch-compress.sh - compress Nintendo Switch NSP files to NSZ, or
# decompress NSZ back to NSP, one output file per input.
#
# Usage: switch-compress.sh [-D] [-o <output_dir>] [-k prod.keys] [-l <level>]
#                           [-B] [-s <exp>] [-L] [-K] [-V] [-w] [-t <threads>]
#                           [--pure-bash] [<file-or-dir> ...]
#
# Inspired by nsz (https://github.com/nicoboss/nsz), the same way
# switch-merge.sh is inspired by NSC_Builder: the NSZ/NCZ format and nsz's
# behaviour (which NCAs get compressed, delta fragments dropped unless -K,
# solid vs block layout) are reimplemented here from scratch - nsz itself
# is never used. Output NSZs are standard and open in nsz and every other
# NSZ-aware tool; any standard NSZ (solid or block) decompresses here.
#
# Two implementations, selected exactly like switch-merge.sh's --pure:
#   default      bin/smtool (this project's C helper, src/smtool/ncz.c,
#                libcrypto + libzstd), fast and multithreaded. Build once
#                with `make -C src/smtool`.
#   --pure-bash  lib/ncz.sh: bash + dd + xxd + openssl + the zstd CLI, no
#   (--pure)     compiled helper. Much slower, same output byte for byte.
# Every heavy step goes through an op_* wrapper below that dispatches to
# one or the other, so both paths share all of the container logic.
#
# XCI/XCZ (gamecard images) aren't supported yet. To compress a gamecard
# dump today, turn it into an NSP with switch-merge.sh first.
#
# With no inputs, scans the directory this script lives in (like
# switch-merge.sh). Directories are scanned one level deep.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/ncz.sh"

SMTOOL="$SCRIPT_DIR/bin/smtool"
KEYS="$HOME/.switch/prod.keys"
OUT_DIR=""
LEVEL=18          # nsz's default level
BLOCK=0
BLOCK_EXP=20      # nsz's default block size, 2^20 = 1 MiB
LONG=0
DECOMPRESS=0
KEEP=0
VERIFY=0
OVERWRITE=0
THREADS=""
PURE=0
INPUTS=()

usage() {
    cat >&2 <<EOF
Usage: $0 [-D] [-o <output_dir>] [-k prod.keys] [-l <level>] [-B] [-s <exp>]
          [-L] [-K] [-V] [-w] [-t <threads>] [--pure-bash] [<file-or-dir> ...]

  (default)        compress .nsp -> .nsz
  -D, --decompress decompress .nsz -> .nsp (solid or block NSZs)
  -o <dir>         output directory (default: compressed/ or decompressed/
                   next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -l <level>       zstd level 1-22 (default 18)
  -B, --block      block compression (independent 2^exp-byte blocks, allows
                   random access) instead of the default solid stream
  -s <exp>         block size exponent 14-32 for -B (default 20 = 1 MiB)
  -L, --long       zstd long-distance matching (slower, sometimes smaller)
  -K, --keep       keep delta-fragment NCAs (dropped by default, as nsz does)
  -V, --verify     after compressing, decompress and check every NCA's hash
  -w, --overwrite  replace existing output files (default: skip them)
  -t <n>           compression threads (default: all cores)
  --pure-bash      use the bash implementation instead of bin/smtool (slow,
                   no compiled helper needed). --pure is an alias.
EOF
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -l|--level) LEVEL="$2"; shift 2 ;;
        -B|--block) BLOCK=1; shift ;;
        -s|--bs) BLOCK_EXP="$2"; shift 2 ;;
        -L|--long) LONG=1; shift ;;
        -D|--decompress) DECOMPRESS=1; shift ;;
        -K|--keep) KEEP=1; shift ;;
        -V|--verify) VERIFY=1; shift ;;
        -w|--overwrite) OVERWRITE=1; shift ;;
        -t|--threads) THREADS="$2"; shift 2 ;;
        --pure-bash|--pure) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[[ "$LEVEL" =~ ^[0-9]+$ ]] && [ "$LEVEL" -ge 1 ] && [ "$LEVEL" -le 22 ] || { echo "Level must be 1-22, got: $LEVEL" >&2; exit 1; }
[[ "$BLOCK_EXP" =~ ^[0-9]+$ ]] && [ "$BLOCK_EXP" -ge 14 ] && [ "$BLOCK_EXP" -le 32 ] || { echo "Block size exponent must be 14-32, got: $BLOCK_EXP" >&2; exit 1; }
[ -z "$THREADS" ] || { [[ "$THREADS" =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ]; } || { echo "Threads must be a positive number, got: $THREADS" >&2; exit 1; }
[ -n "$THREADS" ] || THREADS="$(nproc 2>/dev/null || echo 1)"
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
[ "$BLOCK" -eq 1 ] || BLOCK_EXP=0

if [ "$PURE" -eq 1 ]; then
    for tool in xxd openssl zstd; do
        command -v "$tool" >/dev/null || { echo "$tool not found in PATH (needed by --pure-bash)" >&2; exit 1; }
    done
else
    if [ ! -x "$SMTOOL" ] || ! { "$SMTOOL" 2>&1 || true; } | grep -q "ncz-compress"; then
        echo "$SMTOOL is missing or too old (no NCZ support) - build it with 'make -C $SCRIPT_DIR/src/smtool'" >&2
        echo "(needs gcc and the OpenSSL + zstd development headers), or pass --pure-bash to use the slower bash implementation." >&2
        exit 1
    fi
fi

# ---------------------------------------------------------------- op_* dispatch
# Same pattern as switch-merge.sh: PURE=1 calls lib/ncz.sh, otherwise the
# matching bin/smtool subcommand. Both produce identical results.

# op_ncz_nca_info <container> <offset> - sets NCA_MAGIC_OK, NCA_CONTENT_TYPE,
# NCA_MKEY_REV, NCA_KAEK_INDEX, NCA_RIGHTS_ID.
op_ncz_nca_info() {
    if [ "$PURE" -eq 1 ]; then
        ncz_header_reset
        ncz_header_load "$1" "$2" 1 && ncz_nca_basic_info
    else
        local out line
        out="$("$SMTOOL" ncz-nca-info "$1" "$2" --keys "$KEYS")" || return 1
        while IFS='=' read -r line value; do
            case "$line" in NCA_*) printf -v "$line" '%s' "$value" ;; esac
        done <<< "$out"
    fi
}

# op_ncz_sections <container> <offset> <nca_size> <titlekey_or_empty> <out_file>
# Writes the NCZ section list to <out_file> and sets NCZ_PACKED.
op_ncz_sections() {
    local src="$1" base="$2" size="$3" tk="$4" out="$5"
    if [ "$PURE" -eq 1 ]; then
        local key
        key="$(ncz_nca_key "$tk")" || return 1
        ncz_header_load "$src" "$base" 2 3 4 5 || return 1
        ncz_sections "$src" "$base" "$size" "$key" > "$out"
    else
        local -a args=(ncz-sections "$src" "$base" "$size" --keys "$KEYS")
        [ -n "$tk" ] && args+=(--titlekey "$tk")
        "$SMTOOL" "${args[@]}" > "$out" || return 1
        NCZ_PACKED="$(sed -n 's/^PACKED=//p' "$out")"
        sed -i '/^PACKED=/d' "$out"
    fi
}

# op_ncz_compress <container> <offset> <nca_size> <sections_file> - NCZ to stdout.
op_ncz_compress() {
    if [ "$PURE" -eq 1 ]; then
        ncz_compress "$1" "$2" "$3" "$4" "$LEVEL" "$LONG" "$THREADS" "$BLOCK_EXP"
    else
        local -a args=(ncz-compress "$1" "$2" "$3" "$4" --level "$LEVEL" --threads "$THREADS")
        [ "$LONG" -eq 1 ] && args+=(--long)
        [ "$BLOCK_EXP" -gt 0 ] && args+=(--block "$BLOCK_EXP")
        "$SMTOOL" "${args[@]}"
    fi
}

# op_ncz_decompress <container> <offset> <ncz_size> - original NCA to stdout.
op_ncz_decompress() {
    if [ "$PURE" -eq 1 ]; then ncz_decompress "$1" "$2" "$3"
    else "$SMTOOL" ncz-decompress "$1" "$2" "$3"; fi
}

# ---------------------------------------------------------------- inputs

if [ "$DECOMPRESS" -eq 1 ]; then
    IN_EXT=nsz; [ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/decompressed"
else
    IN_EXT=nsp; [ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/compressed"
fi
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")

FILES=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        while IFS= read -r -d '' f; do FILES+=("$f"); done \
            < <(find "$input" -maxdepth 1 -type f -iname "*.$IN_EXT" -print0 | sort -z)
        if [ "$DECOMPRESS" -eq 0 ] && [ -n "$(find "$input" -maxdepth 1 -type f -iname '*.xci' -print -quit)" ]; then
            echo "Note: .xci files in $input are skipped (XCI/XCZ not supported yet; switch-merge.sh can turn them into NSPs)." >&2
        fi
    elif [ -f "$input" ]; then
        if [[ "${input,,}" == *."$IN_EXT" ]]; then FILES+=("$input")
        else echo "Skipping $input (expected .$IN_EXT)" >&2; fi
    else
        echo "Input not found: $input" >&2
        exit 1
    fi
done
[ "${#FILES[@]}" -gt 0 ] || { echo "No .$IN_EXT files found in given inputs" >&2; exit 1; }
mkdir -p "$OUT_DIR"

out_name() {
    local base="${1##*/}"
    if [ "$DECOMPRESS" -eq 1 ]; then printf '%s/%s.nsp' "$OUT_DIR" "${base%.*}"
    else printf '%s/%s.nsz' "$OUT_DIR" "${base%.*}"; fi
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

# ---------------------------------------------------------------- compress / decompress

# compress_nsp <in.nsp> <out.nsz> <tag>
# Copies the NSP's PFS0 container entry by entry (nsz's layout: same
# header size and string table, files back to back), replacing each
# compressible NCA - Program or PublicData, larger than 0x4000, with
# contiguous sections - by an NCZ. Delta fragments are dropped unless -K.
compress_nsp() {
    local in="$1" out="$2" tag="$3"
    local part="$out.part" line name off size abs secfile ncz_name tk
    ncz_pfs0_open "$in"
    ncz_load_tickets "$in" "$NCZ_DATA_OFF"
    ncz_pfs0w_begin "$part" "$NCZ_FIRST_FILE"
    secfile="$(mktemp)"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r name off size <<< "$line"
        abs=$(( NCZ_DATA_OFF + off ))
        if [[ "$name" == *.nca && "$name" != *.cnmt.nca ]]; then
            op_ncz_nca_info "$in" "$abs" || { rm -f "$secfile"; return 1; }
            if [ "$NCA_MAGIC_OK" -ne 1 ]; then
                echo "==> [$tag] $name: not an NCA3 (or wrong keys) - copying as-is"
            elif [ "$NCA_CONTENT_TYPE" -eq 4 ] && [ "$KEEP" -eq 0 ]; then
                echo "==> [$tag] $name: delta fragment - dropped (use -K to keep)"
                continue
            elif { [ "$NCA_CONTENT_TYPE" -eq 0 ] || [ "$NCA_CONTENT_TYPE" -eq 5 ]; } && [ "$size" -gt "$NCZ_INCOMPRESSIBLE" ]; then
                tk="${NCZ_TITLEKEYS[$NCA_RIGHTS_ID]:-}"
                op_ncz_sections "$in" "$abs" "$size" "$tk" "$secfile" || { rm -f "$secfile"; return 1; }
                if [ "$NCZ_PACKED" -eq 1 ] && [ -s "$secfile" ]; then
                    ncz_name="${name%a}z"
                    echo "==> [$tag] $name: compressing $(human "$size")..."
                    ncz_pfs0w_mark
                    op_ncz_compress "$in" "$abs" "$size" "$secfile" >> "$NCZW_OUT" \
                        || { rm -f "$secfile"; echo "compression failed for $name" >&2; return 1; }
                    ncz_pfs0w_commit "$ncz_name"
                    echo "==> [$tag] $ncz_name: $(human "$size") -> $(human "${NCZW_SIZES[-1]}") ($(( NCZW_SIZES[-1] * 100 / size ))%)"
                    continue
                fi
                echo "==> [$tag] $name: sections not contiguous - copying uncompressed"
            fi
        fi
        ncz_pfs0w_mark
        _ncz_raw "$in" "$abs" "$size" >> "$NCZW_OUT"
        ncz_pfs0w_commit "$name"
    done
    rm -f "$secfile"
    ncz_pfs0w_finish "$NCZ_STRTAB"
    if [ "$VERIFY" -eq 1 ]; then
        verify_nsz "$part" "$tag" || { echo "verification failed - output discarded" >&2; return 1; }
    fi
    mv "$part" "$out"
}

# verify_nsz <file.nsz> <tag> - decompresses every .ncz in a stream and
# checks the NCA's SHA-256 against its file name (an NCA is named after
# the first 16 bytes of its own SHA-256).
verify_nsz() {
    local f="$1" tag="$2" line name off size hash bad=0
    ncz_pfs0_open "$f"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r name off size <<< "$line"
        [[ "$name" == *.ncz ]] || continue
        hash="$(op_ncz_decompress "$f" $(( NCZ_DATA_OFF + off )) "$size" | sha256sum | cut -c1-32)"
        if [ "$hash" = "${name%%.*}" ]; then echo "==> [$tag] verified ${name%z}a"
        else echo "==> [$tag] HASH MISMATCH for $name (got $hash)" >&2; bad=1; fi
    done
    [ "$bad" -eq 0 ]
}

# decompress_nsz <in.nsz> <out.nsp> <tag> - the reverse: every .ncz back
# to its original .nca (hash-checked on the way), everything else copied.
decompress_nsz() {
    local in="$1" out="$2" tag="$3"
    local part="$out.part" line name off size abs hash nca_name
    ncz_pfs0_open "$in"
    ncz_pfs0w_begin "$part" "$NCZ_FIRST_FILE"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r name off size <<< "$line"
        abs=$(( NCZ_DATA_OFF + off ))
        ncz_pfs0w_mark
        if [[ "$name" == *.ncz ]]; then
            nca_name="${name%z}a"
            echo "==> [$tag] $name: decompressing..."
            hash="$(op_ncz_decompress "$in" "$abs" "$size" | tee -a "$NCZW_OUT" | sha256sum | cut -c1-32)" \
                || { echo "decompression failed for $name" >&2; return 1; }
            ncz_pfs0w_commit "$nca_name"
            if [[ "${name%%.*}" =~ ^[0-9a-f]{32}$ ]] && [ "$hash" != "${name%%.*}" ]; then
                echo "==> [$tag] HASH MISMATCH for $nca_name (got $hash)" >&2
                return 1
            fi
            echo "==> [$tag] $nca_name: $(human "${NCZW_SIZES[-1]}"), hash OK"
        else
            _ncz_raw "$in" "$abs" "$size" >> "$NCZW_OUT"
            ncz_pfs0w_commit "$name"
        fi
    done
    ncz_pfs0w_finish "$NCZ_STRTAB"
    mv "$part" "$out"
}

# ---------------------------------------------------------------- main loop

if [ "$DECOMPRESS" -eq 1 ]; then action="Decompressing"; else action="Compressing"; fi
if [ "$PURE" -eq 1 ]; then mode="pure bash"; else mode="smtool"; fi
details=""
if [ "$DECOMPRESS" -eq 0 ]; then
    details=", level $LEVEL"
    [ "$BLOCK" -eq 1 ] && details+=", block 2^$BLOCK_EXP" || details+=", solid"
    [ "$LONG" -eq 1 ] && details+=", long"
fi
echo "==> $action ${#FILES[@]} file(s) with $mode ($THREADS thread(s)$details) -> $OUT_DIR"

OK=(); FAILED=(); SKIPPED=()
for in in "${FILES[@]}"; do
    out="$(out_name "$in")"
    tag="${in##*/}"
    if [ -e "$out" ] && [ "$OVERWRITE" -eq 0 ]; then
        echo "==> [$tag] Skipping: $out already exists (use -w to overwrite)"
        SKIPPED+=("$tag")
        continue
    fi
    start=$SECONDS
    # Same per-file isolation as switch-merge.sh's merge_group: a bare
    # subshell statement with the outer errexit toggled around it (see
    # README "The debugging story" for why `if ( set -e; ... )` won't do).
    set +e
    (
        set -e
        if [ "$DECOMPRESS" -eq 1 ]; then decompress_nsz "$in" "$out" "$tag"
        else compress_nsp "$in" "$out" "$tag"; fi
    )
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        in_size="$(stat -c%s "$in")"; out_size="$(stat -c%s "$out")"
        echo "==> [$tag] Done in $(( SECONDS - start ))s: $(human "$in_size") -> $(human "$out_size") ($(( out_size * 100 / in_size ))%) $out"
        OK+=("$tag")
    else
        rm -f "$out.part"
        echo "==> [$tag] Failed - see errors above" >&2
        FAILED+=("$tag")
    fi
done

echo
echo "==> Batch summary: ${#OK[@]} succeeded, ${#FAILED[@]} failed, ${#SKIPPED[@]} skipped"
for t in "${OK[@]+"${OK[@]}"}"; do echo "  OK   $t"; done
for t in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $t"; done
for t in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do echo "  SKIP $t"; done

[ "${#FAILED[@]}" -eq 0 ]
