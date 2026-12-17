#!/usr/bin/env bash
# switch-compress.sh - compress Nintendo Switch NSP/XCI files to NSZ/XCZ,
# or decompress them back, one output file per input.
#
# Usage: switch-compress.sh [-D] [-o <output_dir>] [-k prod.keys] [-l <level>]
#                           [-L] [-K] [-V] [-w] [-t <threads>] [--pure-bash]
#                           [<file-or-dir> ...]
#
# Default path: a thin wrapper around nsz (https://github.com/nicoboss/nsz),
# the standard NSZ tool - fast and multithreaded, installed separately
# (Arch: pacman -S nsz; elsewhere: pipx install nsz).
#
# --pure-bash (alias --pure): this project's own implementation in
# lib/ncz.sh - bash + dd + xxd + openssl + the zstd CLI, no Python and no
# nsz. Much slower, same idea as switch-merge.sh --pure: simplicity and
# zero compiled/Python dependencies over speed. Produces nsz-compatible
# solid NSZ files and decompresses any NSZ (solid or block). NSP/NSZ only;
# XCI/XCZ need the default nsz path.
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

KEYS="$HOME/.switch/prod.keys"
OUT_DIR=""
LEVEL=18          # nsz's default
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
Usage: $0 [-D] [-o <output_dir>] [-k prod.keys] [-l <level>] [-L] [-K] [-V] [-w]
          [-t <threads>] [--pure-bash] [<file-or-dir> ...]

  (default)        compress .nsp -> .nsz and .xci -> .xcz
  -D, --decompress decompress .nsz -> .nsp and .xcz -> .xci
  -o <dir>         output directory (default: compressed/ or decompressed/
                   next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -l <level>       zstd level 1-22 (default 18, as in nsz)
  -L, --long       zstd long-distance matching (slower, sometimes smaller)
  -K, --keep       keep delta-fragment NCAs, which nsz drops by default
  -V, --verify     after compressing, decompress and check every NCA's hash
  -w, --overwrite  replace existing output files (default: skip them)
  -t <n>           compression threads (default: nsz's own default / all cores)
  --pure-bash      use this project's bash implementation instead of nsz
                   (slow; NSP/NSZ only). --pure is an alias.
EOF
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -l|--level) LEVEL="$2"; shift 2 ;;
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
[ -z "$THREADS" ] || [[ "$THREADS" =~ ^[0-9]+$ ]] || { echo "Threads must be a number, got: $THREADS" >&2; exit 1; }
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }

if [ "$PURE" -eq 1 ]; then
    for tool in xxd openssl zstd; do
        command -v "$tool" >/dev/null || { echo "$tool not found in PATH (needed by --pure-bash)" >&2; exit 1; }
    done
else
    command -v nsz >/dev/null || {
        echo "nsz not found in PATH. Install it (Arch: sudo pacman -S nsz; elsewhere: pipx install nsz)," >&2
        echo "or pass --pure-bash to use the slower built-in bash implementation." >&2
        exit 1
    }
fi

if [ "$DECOMPRESS" -eq 1 ]; then
    EXTS=(nsz xcz); [ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/decompressed"
else
    EXTS=(nsp xci); [ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/compressed"
fi
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")

has_ext() {
    local f="${1,,}" e
    for e in "${EXTS[@]}"; do [[ "$f" == *."$e" ]] && return 0; done
    return 1
}

FILES=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        while IFS= read -r -d '' f; do
            has_ext "$f" && FILES+=("$f")
        done < <(find "$input" -maxdepth 1 -type f -print0 | sort -z)
    elif [ -f "$input" ]; then
        if has_ext "$input"; then FILES+=("$input")
        else echo "Skipping $input (expected .${EXTS[0]} or .${EXTS[1]})" >&2; fi
    else
        echo "Input not found: $input" >&2
        exit 1
    fi
done
[ "${#FILES[@]}" -gt 0 ] || { echo "No .${EXTS[0]}/.${EXTS[1]} files found in given inputs" >&2; exit 1; }
mkdir -p "$OUT_DIR"

out_name() {
    local base="${1##*/}" ext="${1##*.}"
    case "${ext,,}" in
        nsp) ext=nsz ;; xci) ext=xcz ;; nsz) ext=nsp ;; xcz) ext=xci ;;
    esac
    printf '%s/%s.%s' "$OUT_DIR" "${base%.*}" "$ext"
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

# ---------------------------------------------------------------- nsz path

run_nsz() {
    local in="$1" out="$2"
    local -a args=(--keys "$KEYS" -o "$OUT_DIR")
    if [ "$DECOMPRESS" -eq 1 ]; then
        args=(-D "${args[@]}")
    else
        args=(-C "${args[@]}" -l "$LEVEL")
        [ "$LONG" -eq 1 ] && args+=(-L)
        [ "$KEEP" -eq 1 ] && args+=(-K)
    fi
    [ "$VERIFY" -eq 1 ] && args+=(-V)
    [ "$OVERWRITE" -eq 1 ] && args+=(-w)
    [ -n "$THREADS" ] && args+=(-t "$THREADS")
    nsz "${args[@]}" "$in"
    # nsz can exit 0 after a per-file failure; the output file is the real signal.
    [ -s "$out" ] || { echo "nsz did not produce $out" >&2; return 1; }
}

# ---------------------------------------------------------------- pure-bash path

pure_compress_nsp() {
    local in="$1" out="$2" tag="$3"
    local part="$out.part" line name off size abs key secfile ncz_name
    ncz_pfs0_open "$in"
    ncz_load_tickets "$in" "$NCZ_DATA_OFF"
    ncz_pfs0w_begin "$part" "$NCZ_FIRST_FILE"
    secfile="$(mktemp)"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r name off size <<< "$line"
        abs=$(( NCZ_DATA_OFF + off ))
        if [[ "$name" == *.nca && "$name" != *.cnmt.nca ]]; then
            ncz_header_reset
            ncz_header_load "$in" "$abs" 1
            ncz_nca_basic_info
            if [ "$NCA_MAGIC_OK" -ne 1 ]; then
                echo "==> [$tag] $name: not an NCA3 (or wrong keys) - copying as-is"
            elif [ "$NCA_CONTENT_TYPE" -eq 4 ] && [ "$KEEP" -eq 0 ]; then
                echo "==> [$tag] $name: delta fragment - dropped (use -K to keep)"
                continue
            elif { [ "$NCA_CONTENT_TYPE" -eq 0 ] || [ "$NCA_CONTENT_TYPE" -eq 5 ]; } && [ "$size" -gt "$NCZ_INCOMPRESSIBLE" ]; then
                key="$(ncz_nca_key "${NCZ_TITLEKEYS[$NCA_RIGHTS_ID]:-}")" || { rm -f "$secfile"; return 1; }
                ncz_header_load "$in" "$abs" 2 3 4 5
                ncz_sections "$in" "$abs" "$size" "$key" > "$secfile" || { rm -f "$secfile"; return 1; }
                if [ "$NCZ_PACKED" -eq 1 ] && [ -s "$secfile" ]; then
                    ncz_name="${name%a}z"
                    echo "==> [$tag] $name: compressing ($(human "$size"))..."
                    ncz_pfs0w_mark
                    ncz_compress "$in" "$abs" "$size" "$secfile" "$LEVEL" "$LONG" "${THREADS:-0}" >> "$NCZW_OUT" \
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
        pure_verify "$part" "$tag" || { echo "verification failed - output kept as $part for inspection" >&2; return 1; }
    fi
    mv "$part" "$out"
}

# Decompresses every .ncz inside an NSZ in a stream and checks each NCA's
# SHA-256 against its file name (an NCA's name is the first 16 bytes of
# its own SHA-256).
pure_verify() {
    local f="$1" tag="$2" line name off size hash bad=0
    ncz_pfs0_open "$f"
    for line in "${NCZ_ENTRIES[@]}"; do
        read -r name off size <<< "$line"
        [[ "$name" == *.ncz ]] || continue
        hash="$(ncz_decompress "$f" $(( NCZ_DATA_OFF + off )) "$size" | sha256sum | cut -c1-32)"
        if [ "$hash" = "${name%%.*}" ]; then echo "==> [$tag] verified ${name%z}a"
        else echo "==> [$tag] HASH MISMATCH for $name (got $hash)" >&2; bad=1; fi
    done
    [ "$bad" -eq 0 ]
}

pure_decompress_nsz() {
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
            hash="$(ncz_decompress "$in" "$abs" "$size" | tee -a "$NCZW_OUT" | sha256sum | cut -c1-32)" \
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

run_pure() {
    local in="$1" out="$2" tag="$3"
    case "${in,,}" in
        *.nsp) pure_compress_nsp "$in" "$out" "$tag" ;;
        *.nsz) pure_decompress_nsz "$in" "$out" "$tag" ;;
        *) echo "--pure-bash supports .nsp/.nsz only; run without --pure-bash for .xci/.xcz" >&2; return 1 ;;
    esac
}

# ---------------------------------------------------------------- main loop

if [ "$DECOMPRESS" -eq 1 ]; then action="Decompressing"; else action="Compressing"; fi
if [ "$PURE" -eq 1 ]; then mode="pure bash"; else mode="nsz"; fi
echo "==> $action ${#FILES[@]} file(s) with $mode -> $OUT_DIR"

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
    set +e
    (
        set -e
        if [ "$PURE" -eq 1 ]; then run_pure "$in" "$out" "$tag"; else run_nsz "$in" "$out"; fi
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
