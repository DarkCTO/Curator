#!/usr/bin/env bash
# switch-compress.sh - compress Nintendo Switch NSP/XCI files to NSZ/XCZ,
# or decompress NSZ/XCZ back to NSP/XCI, one output file per input.
#
# Usage: switch-compress.sh [-D] [-o <output_dir>] [-k prod.keys] [-l <level>]
#                           [-B] [-s <exp>] [-L] [-K] [-V] [-w] [-t <threads>]
#                           [--pure-bash] [<file-or-dir> ...]
#
# Inspired by nsz (https://github.com/nicoboss/nsz), the same way
# switch-merge.sh is inspired by NSC_Builder: the NSZ/NCZ format and nsz's
# behaviour (which NCAs get compressed, delta fragments dropped unless -K,
# solid vs block layout, the XCZ container layout) are reimplemented here
# from scratch - nsz itself is never used. Output NSZs/XCZs are standard
# and open in nsz and every other NSZ-aware tool; any standard NSZ or XCZ
# (solid or block) decompresses here.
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
# XCI (gamecard image) -> XCZ compresses the NCAs of the secure partition
# (the game) and, like nsz, empties the other partitions unless -K. The
# card header and certificate area are kept. XCZ -> XCI rebuilds the
# gamecard layout with every HFS0 hash filled in.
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

  (default)        compress .nsp -> .nsz and .xci -> .xcz
  -D, --decompress decompress .nsz -> .nsp and .xcz -> .xci (solid or block)
  -o <dir>         output directory (default: compressed/ or decompressed/
                   next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -l <level>       zstd level 1-22 (default 18)
  -B, --block      block compression (independent 2^exp-byte blocks, allows
                   random access) instead of the default solid stream
  -s <exp>         block size exponent 14-32 for -B (default 20 = 1 MiB)
  -L, --long       zstd long-distance matching (slower, sometimes smaller)
  -K, --keep       keep delta-fragment NCAs and, for XCIs, the non-game
                   partitions (both dropped by default, as nsz does)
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
    IN_EXTS=(nsz xcz); [ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/decompressed"
else
    IN_EXTS=(nsp xci); [ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/compressed"
fi
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")

FILES=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        while IFS= read -r -d '' f; do FILES+=("$f"); done \
            < <(find "$input" -maxdepth 1 -type f \( -iname "*.${IN_EXTS[0]}" -o -iname "*.${IN_EXTS[1]}" \) -print0 | sort -z)
    elif [ -f "$input" ]; then
        case "${input,,}" in
            *."${IN_EXTS[0]}"|*."${IN_EXTS[1]}") FILES+=("$input") ;;
            *) echo "Skipping $input (expected .${IN_EXTS[0]} or .${IN_EXTS[1]})" >&2 ;;
        esac
    else
        echo "Input not found: $input" >&2
        exit 1
    fi
done
[ "${#FILES[@]}" -gt 0 ] || { echo "No .${IN_EXTS[0]}/.${IN_EXTS[1]} files found in given inputs" >&2; exit 1; }
mkdir -p "$OUT_DIR"

# out_name <input> - the output path: .nsp<->.nsz, .xci<->.xcz.
out_name() {
    local base="${1##*/}" ext
    case "${1,,}" in
        *.nsp) ext=nsz ;; *.nsz) ext=nsp ;;
        *.xci) ext=xcz ;; *.xcz) ext=xci ;;
    esac
    printf '%s/%s.%s' "$OUT_DIR" "${base%.*}" "$ext"
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

# nsz reserves this much for every XCZ HFS0 header (root and partitions).
XCZ_HDR_RESERVE=$((0x8000))

# ---------------------------------------------------------------- compress

# compress_entries <in> <tag> - copies every entry of the container opened
# by ncz_cont_open into the output container started by ncz_contw_begin,
# replacing each compressible NCA - Program or PublicData, larger than
# 0x4000, with contiguous sections - by an NCZ. Delta fragments are
# dropped unless -K. Shared by NSP and XCI (each XCI partition).
compress_entries() {
    local in="$1" tag="$2" line name off size abs secfile ncz_name tk
    local -a entries=("${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}")
    local data_off="$NCZ_DATA_OFF"
    ncz_load_tickets "$in" "$data_off"
    secfile="$(mktemp)"
    for line in "${entries[@]+"${entries[@]}"}"; do
        read -r name off size <<< "$line"
        abs=$(( data_off + off ))
        if [[ "$name" == *.nca && "$name" != *.cnmt.nca ]]; then
            op_ncz_nca_info "$in" "$abs" || { rm -f "$secfile"; return 1; }
            if [ "$NCA_MAGIC_OK" -ne 1 ]; then
                echo "==> [$tag] $name: not an NCA3 (or wrong keys) - copying as-is"
            elif [ "$NCA_CONTENT_TYPE" -eq 4 ] && [ "$KEEP" -eq 0 ]; then
                echo "==> [$tag] $name: delta fragment - dropped (use -K to keep)"
                continue
            elif { [ "$NCA_CONTENT_TYPE" -eq 0 ] || [ "$NCA_CONTENT_TYPE" -eq 5 ]; } && [ "$size" -gt "$NCZ_INCOMPRESSIBLE" ]; then
                tk="${NCZ_TITLEKEYS[$NCA_RIGHTS_ID]:-}"
                if [[ "$NCA_RIGHTS_ID" =~ [1-9a-f] ]] && [ -z "$tk" ]; then
                    echo "==> [$tag] $name: no ticket for rights ID $NCA_RIGHTS_ID - copying uncompressed"
                else
                    op_ncz_sections "$in" "$abs" "$size" "$tk" "$secfile" || { rm -f "$secfile"; return 1; }
                    if [ "$NCZ_PACKED" -eq 1 ] && [ -s "$secfile" ]; then
                        ncz_name="${name%a}z"
                        echo "==> [$tag] $name: compressing $(human "$size")..."
                        ncz_contw_mark
                        op_ncz_compress "$in" "$abs" "$size" "$secfile" >> "$NCZW_OUT" \
                            || { rm -f "$secfile"; echo "compression failed for $name" >&2; return 1; }
                        ncz_contw_commit "$ncz_name"
                        echo "==> [$tag] $ncz_name: $(human "$size") -> $(human "${NCZW_SIZES[-1]}") ($(( NCZW_SIZES[-1] * 100 / size ))%)"
                        continue
                    fi
                    echo "==> [$tag] $name: sections not contiguous - copying uncompressed"
                fi
            fi
        fi
        ncz_contw_mark
        _ncz_raw "$in" "$abs" "$size" >> "$NCZW_OUT"
        ncz_contw_commit "$name"
    done
    rm -f "$secfile"
}

# compress_nsp <in.nsp> <out.nsz> <tag> - nsz's NSZ layout: the original
# header size and string table, files back to back.
compress_nsp() {
    local in="$1" out="$2" tag="$3" part="$2.part"
    ncz_pfs0_open "$in"
    ncz_pfs0w_begin "$part" "$NCZ_FIRST_FILE"
    compress_entries "$in" "$tag"
    ncz_contw_finish "$NCZ_STRTAB"
    if [ "$VERIFY" -eq 1 ]; then
        verify_file "$part" "$tag" || { echo "verification failed - output discarded" >&2; return 1; }
    fi
    mv "$part" "$out"
}

# compress_xci <in.xci> <out.xcz> <tag> - nsz's XCZ layout: everything up
# to the root HFS0 copied (the card header, and the certificate area nsz
# zeroes - kept here so nothing is lost), then the root HFS0 with 0x8000
# bytes held for its header, then each partition as an HFS0 with 0x8000
# bytes held for its header, files back to back, padded to 0x200. Hashes
# are left zero, as nsz does. Only the secure partition (the game) is
# kept unless -K; the others (update = system firmware, normal, logo)
# become empty.
compress_xci() {
    local in="$1" out="$2" tag="$3" part="$2.part"
    local root pdata line pname poff psize pstart reserve size
    local -a parts r_names=() r_offs=() r_sizes=()
    ncz_xci_root "$in"
    root="$NCZ_XCI_ROOT"
    ncz_cont_open "$in" "$root"
    [ "$NCZ_KIND" = hfs0 ] || { echo "no root HFS0 at $root in $in" >&2; return 1; }
    parts=("${NCZ_ENTRIES[@]}"); pdata="$NCZ_DATA_OFF"
    _ncz_raw "$in" 0 "$root" > "$part"
    head -c "$XCZ_HDR_RESERVE" /dev/zero >> "$part"
    for line in "${parts[@]}"; do
        read -r pname poff psize <<< "$line"
        ncz_cont_open "$in" $(( pdata + poff ))
        [ "$NCZ_KIND" = hfs0 ] || { echo "partition $pname is not an HFS0" >&2; return 1; }
        reserve=$(( NCZ_HDR_LEN > XCZ_HDR_RESERVE ? NCZ_HDR_LEN : XCZ_HDR_RESERVE ))
        pstart="$(stat -c%s "$part")"
        ncz_contw_begin "$part" hfs0 "$pstart" "$reserve"
        if [ "$KEEP" -eq 1 ] || [ "$pname" = secure ]; then
            compress_entries "$in" "$tag:$pname"
        elif [ "${#NCZ_ENTRIES[@]}" -gt 0 ]; then
            echo "==> [$tag] $pname partition (${#NCZ_ENTRIES[@]} file(s), $(human "$psize")): dropped (use -K to keep)"
        fi
        ncz_contw_finish exact
        size=$(( $(stat -c%s "$part") - pstart ))
        size=$(( (size + 0x1FF) & ~0x1FF ))
        truncate -s $(( pstart + size )) "$part"
        r_names+=("$pname"); r_offs+=("$pstart"); r_sizes+=("$size")
    done
    NCZW_OUT="$part"; NCZW_KIND=hfs0; NCZW_BASE="$root"; NCZW_HDR_SIZE="$XCZ_HDR_RESERVE"
    NCZW_NAMES=("${r_names[@]}"); NCZW_OFFS=("${r_offs[@]}"); NCZW_SIZES=("${r_sizes[@]}")
    NCZW_HSIZES=(); NCZW_HASHES=()
    for line in "${r_names[@]}"; do NCZW_HSIZES+=(0); NCZW_HASHES+=(""); done
    ncz_contw_finish exact
    if [ "$VERIFY" -eq 1 ]; then
        verify_file "$part" "$tag" || { echo "verification failed - output discarded" >&2; return 1; }
    fi
    mv "$part" "$out"
}

# ---------------------------------------------------------------- verify

# verify_entries <file> <tag> - decompresses every .ncz of the container
# opened by ncz_cont_open and checks the NCA's SHA-256 against its file
# name (an NCA is named after the first 16 bytes of its own SHA-256).
verify_entries() {
    local f="$1" tag="$2" line name off size hash bad=0
    local -a entries=("${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}")
    local data_off="$NCZ_DATA_OFF"
    for line in "${entries[@]+"${entries[@]}"}"; do
        read -r name off size <<< "$line"
        [[ "$name" == *.ncz ]] || continue
        hash="$(op_ncz_decompress "$f" $(( data_off + off )) "$size" | sha256sum | cut -c1-32)"
        if [ "$hash" = "${name%%.*}" ]; then echo "==> [$tag] verified ${name%z}a"
        else echo "==> [$tag] HASH MISMATCH for $name (got $hash)" >&2; bad=1; fi
    done
    [ "$bad" -eq 0 ]
}

# verify_file <file.nsz|file.xcz> <tag> - verify_entries over the NSZ, or
# over every partition of the XCZ.
verify_file() {
    local f="$1" tag="$2" line pname poff psize pdata bad=0
    local -a parts
    if [ "$(_ncz_read_hex "$f" 0 4)" = "50465330" ]; then
        ncz_pfs0_open "$f" && verify_entries "$f" "$tag"
        return
    fi
    ncz_xci_root "$f" && ncz_cont_open "$f" "$NCZ_XCI_ROOT" || return 1
    parts=("${NCZ_ENTRIES[@]}"); pdata="$NCZ_DATA_OFF"
    for line in "${parts[@]}"; do
        read -r pname poff psize <<< "$line"
        ncz_cont_open "$f" $(( pdata + poff )) || return 1
        verify_entries "$f" "$tag:$pname" || bad=1
    done
    [ "$bad" -eq 0 ]
}

# ---------------------------------------------------------------- decompress

# decompress_entries <in> <tag> - the reverse of compress_entries: every
# .ncz back to its original .nca (hash-checked on the way), everything
# else copied.
decompress_entries() {
    local in="$1" tag="$2" line name off size abs hash nca_name
    local -a entries=("${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}")
    local data_off="$NCZ_DATA_OFF"
    for line in "${entries[@]+"${entries[@]}"}"; do
        read -r name off size <<< "$line"
        abs=$(( data_off + off ))
        ncz_contw_mark
        if [[ "$name" == *.ncz ]]; then
            nca_name="${name%z}a"
            echo "==> [$tag] $name: decompressing..."
            hash="$(op_ncz_decompress "$in" "$abs" "$size" | tee -a "$NCZW_OUT" | sha256sum | cut -c1-32)" \
                || { echo "decompression failed for $name" >&2; return 1; }
            ncz_contw_commit "$nca_name"
            if [[ "${name%%.*}" =~ ^[0-9a-f]{32}$ ]] && [ "$hash" != "${name%%.*}" ]; then
                echo "==> [$tag] HASH MISMATCH for $nca_name (got $hash)" >&2
                return 1
            fi
            echo "==> [$tag] $nca_name: $(human "${NCZW_SIZES[-1]}"), hash OK"
        else
            _ncz_raw "$in" "$abs" "$size" >> "$NCZW_OUT"
            ncz_contw_commit "$name"
        fi
    done
}

# decompress_nsz <in.nsz> <out.nsp> <tag> - same header size and string
# table as the NSZ, which nsz kept from the original NSP.
decompress_nsz() {
    local in="$1" out="$2" tag="$3" part="$2.part"
    ncz_pfs0_open "$in"
    ncz_pfs0w_begin "$part" "$NCZ_FIRST_FILE"
    decompress_entries "$in" "$tag"
    ncz_contw_finish "$NCZ_STRTAB"
    mv "$part" "$out"
}

# decompress_xcz <in.xcz> <out.xci> <tag> - rebuilds a gamecard image
# layout: everything up to the root HFS0 copied; root header sized as the
# card header records (field 0x138); each partition right after it, its
# header padded to 0x200, files back to back; every HFS0 hash filled in
# (files: first 0x200 bytes; partitions: the partition header). The card
# header holds the SHA-256 of the original root header, so a match proves
# the rebuilt layout is the original one. It can't match when the XCZ
# dropped partitions (made without -K), which is expected and harmless.
decompress_xcz() {
    local in="$1" out="$2" tag="$3" part="$2.part"
    local root pdata line pname poff psize pstart names_len strtab rstrtab rlen plen n e
    local -a parts r_names=() r_offs=() r_sizes=() r_hsizes=() r_hashes=() names
    NCZW_HASH=1
    ncz_xci_root "$in"
    root="$NCZ_XCI_ROOT"
    ncz_cont_open "$in" "$root"
    [ "$NCZ_KIND" = hfs0 ] || { echo "no root HFS0 at $root in $in" >&2; return 1; }
    parts=("${NCZ_ENTRIES[@]}"); pdata="$NCZ_DATA_OFF"
    n="${#parts[@]}"; names=()
    for line in "${parts[@]}"; do names+=("${line%% *}"); done
    names_len="$(ncz_cont_names_len "${names[@]}")"
    rstrtab=$(( NCZ_XCI_ROOT_SIZE - 0x10 - n * 0x40 ))
    if [ "$rstrtab" -lt "$names_len" ]; then rstrtab="$(ncz_cont_strtab hfs0 "$n" "$names_len" align)"; fi
    rlen=$(( 0x10 + n * 0x40 + rstrtab ))
    _ncz_raw "$in" 0 "$root" > "$part"
    head -c "$rlen" /dev/zero >> "$part"
    for line in "${parts[@]}"; do
        read -r pname poff psize <<< "$line"
        ncz_cont_open "$in" $(( pdata + poff ))
        [ "$NCZ_KIND" = hfs0 ] || { echo "partition $pname is not an HFS0" >&2; return 1; }
        names=()
        for e in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do names+=("${e%% *}"); done   # .ncz and .nca names are the same length
        names_len="$(ncz_cont_names_len "${names[@]+"${names[@]}"}")"
        strtab="$(ncz_cont_strtab hfs0 "${#NCZ_ENTRIES[@]}" "$names_len" align)"
        plen=$(( 0x10 + ${#NCZ_ENTRIES[@]} * 0x40 + strtab ))
        pstart="$(stat -c%s "$part")"
        ncz_contw_begin "$part" hfs0 "$pstart" "$plen"
        decompress_entries "$in" "$tag:$pname"
        ncz_contw_finish align
        r_names+=("$pname"); r_offs+=("$pstart"); r_sizes+=($(( $(stat -c%s "$part") - pstart )))
        r_hsizes+=("$plen"); r_hashes+=("$(_ncz_raw "$part" "$pstart" "$plen" | sha256sum | cut -c1-64)")
    done
    NCZW_OUT="$part"; NCZW_KIND=hfs0; NCZW_BASE="$root"; NCZW_HDR_SIZE="$rlen"
    NCZW_NAMES=("${r_names[@]}"); NCZW_OFFS=("${r_offs[@]}"); NCZW_SIZES=("${r_sizes[@]}")
    NCZW_HSIZES=("${r_hsizes[@]}"); NCZW_HASHES=("${r_hashes[@]}")
    ncz_contw_finish "$rstrtab"
    if [ "$rlen" -eq "$NCZ_XCI_ROOT_SIZE" ] \
        && [ "$(_ncz_raw "$part" "$root" "$rlen" | sha256sum | cut -c1-64)" = "$NCZ_XCI_ROOT_HASH" ]; then
        echo "==> [$tag] partition layout matches the card header's hash - same layout as the original card"
    else
        echo "==> [$tag] note: partition layout differs from the original card (normal when partitions were dropped); every NCA's hash checked out"
    fi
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
        case "${in,,}" in
            *.nsp) compress_nsp "$in" "$out" "$tag" ;;
            *.xci) compress_xci "$in" "$out" "$tag" ;;
            *.nsz) decompress_nsz "$in" "$out" "$tag" ;;
            *.xcz) decompress_xcz "$in" "$out" "$tag" ;;
        esac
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
