#!/usr/bin/env bash
# switch-split.sh - split Nintendo Switch NSP/NSZ/XCI/XCZ files that hold
# more than one title into one NSP (or NSZ) per title. The reverse of
# switch-merge.sh.
#
# Usage: switch-split.sh [-o <output_dir>] [-k prod.keys] [-n] [-w]
#                        [--pure-bash] [<file-or-dir> ...]
#
# Every title in a file has its own content meta (a *.cnmt.nca) listing the
# NCAs that belong to it. For each one, the output gets that Meta NCA, every
# NCA it lists, its .cnmt.xml if present, and the ticket and certificate
# for its rights ID (named after the title ID). Files are copied byte for
# byte, never re-encrypted or rebuilt, so:
#   - a file that bundles a base game, its update and DLC side by side
#     (common for XCIs and "multi-content" NSPs) comes apart into exactly
#     the separate base, update and DLC files;
#   - a switch-merge.sh output splits into the game (base with the update
#     already applied - merging rebuilt the base and update into one
#     title, so the original base and update files no longer exist and
#     can't be recovered by any tool) and each DLC;
#   - an NSZ or XCZ splits into NSZs, keeping the compressed NCZs as they
#     are (no need to decompress first);
#   - an XCI or XCZ with a single title becomes an NSP/NSZ (only its
#     secure partition - the game - is used).
# An NSP/NSZ that holds just one title is skipped: there's nothing to split.
#
# Output names: "<name> [<TitleID>][v<version>].nsp", where <name> is the
# input's file name up to its first '[' (Name [TitleID][...] is the usual
# naming, and what switch-merge.sh writes).
#
# Two implementations, like switch-merge.sh: by default the NCA steps
# (reading each Meta NCA's content list) go through bin/smtool; with
# --pure-bash (alias --pure) they use lib/*.sh only. Copying and container
# handling (lib/ncz.sh) are shared. Both write identical files.
#
# With no inputs, scans the directory this script lives in. Directories are
# scanned one level deep.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/pfs0.sh"
source "$SCRIPT_DIR/lib/hfs0.sh"
source "$SCRIPT_DIR/lib/romfs.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/romfs_build.sh"
source "$SCRIPT_DIR/lib/nca_build.sh"
source "$SCRIPT_DIR/lib/switch_ops.sh"
source "$SCRIPT_DIR/lib/ncz.sh"

KEYS="$HOME/.switch/prod.keys"
OUT_DIR=""
DRY_RUN=0
OVERWRITE=0
INPUTS=()

usage() {
    cat >&2 <<EOF
Usage: $0 [-o <output_dir>] [-k prod.keys] [-n] [-w] [--pure-bash] [<file-or-dir> ...]

  split .nsp/.nsz/.xci/.xcz files holding several titles (base, update,
  DLC) into one .nsp (or .nsz) per title

  -o <dir>         output directory (default: split/ next to this script)
  -k <file>        keys file (default: ~/.switch/prod.keys)
  -n, --dry-run    only show what would be written
  -w, --overwrite  replace existing output files (default: skip them)
  --pure-bash      use the bash implementation instead of bin/smtool (slower,
                   no compiled helper needed). --pure is an alias.
EOF
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -w|--overwrite) OVERWRITE=1; shift ;;
        --pure-bash|--pure) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
for tool in xxd openssl; do
    command -v "$tool" >/dev/null || { echo "$tool not found in PATH" >&2; exit 1; }
done
if [ "$PURE" -eq 0 ] && [ ! -x "$SMTOOL" ]; then
    echo "$SMTOOL not found - build it with 'make -C $SCRIPT_DIR/src/smtool', or pass --pure-bash to use the slower bash implementation" >&2
    exit 1
fi
[ -n "$OUT_DIR" ] || OUT_DIR="$SCRIPT_DIR/split"
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")

FILES=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        while IFS= read -r -d '' f; do FILES+=("$f"); done \
            < <(find "$input" -maxdepth 1 -type f \( -iname '*.nsp' -o -iname '*.nsz' -o -iname '*.xci' -o -iname '*.xcz' \) -print0 | sort -z)
    elif [ -f "$input" ]; then
        case "${input,,}" in
            *.nsp|*.nsz|*.xci|*.xcz) FILES+=("$input") ;;
            *) echo "Skipping $input (expected .nsp, .nsz, .xci or .xcz)" >&2 ;;
        esac
    else
        echo "Input not found: $input" >&2
        exit 1
    fi
done
[ "${#FILES[@]}" -gt 0 ] || { echo "No .nsp/.nsz/.xci/.xcz files found in given inputs" >&2; exit 1; }
[ "$DRY_RUN" -eq 1 ] || mkdir -p "$OUT_DIR"

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

# cnmt_contents <file.cnmt> - one "<content_id> <content_type>" line per
# content record (PackagedContentInfo, 0x38 bytes each after the extended
# header: ContentId at +0x20, ContentType at +0x36 - lib/binfmt.sh's
# parse_cnmt layout, but every record, not just the first of each type).
cnmt_contents() {
    local hex ext count i e
    hex="$(hex_of_file "$1")"
    ext="$(int_of_hex "$(hex_field_le "$hex" 14 2)")"
    count="$(int_of_hex "$(hex_field_le "$hex" 16 2)")"
    for (( i = 0; i < count; i++ )); do
        e=$(( 0x20 + ext + i * 0x38 ))
        echo "$(hex_field_raw "$hex" $(( e + 0x20 )) 16) $(int_of_hex "$(hex_field_le "$hex" $(( e + 0x36 )) 1)")"
    done
}

# write_pfs0 <out> <src> <name>... - writes a PFS0 of the named entries of
# <src> (looked up in ENTRY_AT: name -> "abs_offset size"), copied byte for
# byte in the order given. The string table is padded to a multiple of 0x20,
# like lib/pfs0.sh's pfs0_pack (and so switch-merge.sh's outputs).
write_pfs0() {
    local out="$1" src="$2" name names_len strtab abs size
    shift 2
    names_len="$(ncz_cont_names_len "$@")"
    strtab=$(( (names_len + 0x1F) & ~0x1F ))
    ncz_contw_begin "$out" pfs0 0 $(( 0x10 + $# * 0x18 + strtab ))
    for name; do
        read -r abs size <<< "${ENTRY_AT[$name]}"
        ncz_contw_mark
        _ncz_raw "$src" "$abs" "$size" >> "$NCZW_OUT"
        ncz_contw_commit "$name"
    done
    ncz_contw_finish "$strtab"
}

# split_file <in> <tag> - one output per title in <in>. Returns 0 when it
# wrote (or, with -n, planned) every title, 3 when there was nothing to
# split, 1 on error. Appends written paths to $CREATED_LOG.
split_file() {
    local in="$1" tag="$2" line name off size data_off pdata kind
    local -a order=() metas=() files
    declare -gA ENTRY_AT=()
    local -A claimed=()

    case "${in,,}" in
        *.nsp|*.nsz)
            kind=nsp
            ncz_pfs0_open "$in"
            ;;
        *.xci|*.xcz)
            kind=xci
            ncz_xci_root "$in"
            ncz_cont_open "$in" "$NCZ_XCI_ROOT"
            pdata="$NCZ_DATA_OFF"; off=""
            for line in "${NCZ_ENTRIES[@]}"; do
                read -r name off size <<< "$line"
                [ "$name" = secure ] && break
                off=""
            done
            [ -n "$off" ] || { echo "no secure partition in $in" >&2; return 1; }
            ncz_cont_open "$in" $(( pdata + off ))
            ;;
    esac
    data_off="$NCZ_DATA_OFF"
    for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
        read -r name off size <<< "$line"
        ENTRY_AT[$name]="$(( data_off + off )) $size"
        order+=("$name")
        [[ "$name" == *.cnmt.nca ]] && metas+=("$name")
    done
    [ "${#metas[@]}" -gt 0 ] || { echo "no content meta (*.cnmt.nca) in $in - not a game file?" >&2; return 1; }
    if [ "${#metas[@]}" -eq 1 ] && [ "$kind" = nsp ]; then
        echo "==> [$tag] only one title - nothing to split"
        return 3
    fi
    echo "==> [$tag] ${#metas[@]} title(s)"

    local prefix work meta abs cid ctype found ext tid out ncz want total i
    prefix="${in##*/}"; prefix="${prefix%.*}"; prefix="${prefix%%\[*}"; prefix="${prefix%"${prefix##*[![:space:]]}"}"
    work="$(mktemp -d)"
    for meta in "${metas[@]}"; do
        read -r abs size <<< "${ENTRY_AT[$meta]}"
        _ncz_raw "$in" "$abs" "$size" > "$work/meta.nca"
        extract_cnmt_from_meta_nca "$work/meta.nca" "$work/meta.cnmt" || { rm -rf "$work"; echo "can't read the content meta in $meta" >&2; return 1; }
        op_parse_cnmt "$work/meta.cnmt"
        tid="${CNMT_TITLE_ID,,}"

        local -A want_set=()
        want_set[$meta]=1
        [ -n "${ENTRY_AT[${meta%.nca}.xml]:-}" ] && want_set[${meta%.nca}.xml]=1
        while read -r cid ctype; do
            found=""
            for ext in nca ncz; do
                if [ -n "${ENTRY_AT[$cid.$ext]:-}" ]; then want_set[$cid.$ext]=1; found=1; fi
            done
            [ -n "$found" ] && continue
            if [ "$ctype" -eq 6 ]; then
                echo "==> [$tag] $tid: delta fragment $cid.nca isn't in the file (compression drops these) - skipped"
            else
                rm -rf "$work"
                echo "$tid: $(cnmt_content_type_name "$ctype") NCA $cid is missing from $in" >&2
                return 1
            fi
        done < <(cnmt_contents "$work/meta.cnmt")
        for name in "${order[@]}"; do
            case "$name" in
                *.tik|*.cert) [ "${name:0:16}" = "$tid" ] && want_set[$name]=1 ;;
            esac
        done

        # Keep the input's own entry order.
        files=(); ncz=0; total=0
        for name in "${order[@]}"; do
            [ -n "${want_set[$name]:-}" ] || continue
            files+=("$name"); claimed[$name]=1
            [[ "$name" == *.ncz ]] && ncz=1
            read -r abs size <<< "${ENTRY_AT[$name]}"; total=$(( total + size ))
        done
        unset want_set
        ext=nsp; [ "$ncz" -eq 1 ] && ext=nsz
        out="$OUT_DIR/${prefix:+$prefix }[${tid^^}][v$CNMT_VERSION].$ext"
        echo "==> [$tag] $CNMT_TYPE_NAME ${tid^^} v$CNMT_VERSION: ${#files[@]} file(s), $(human "$total") -> ${out##*/}"
        if [ "$DRY_RUN" -eq 1 ]; then
            continue
        elif [ -e "$out" ] && [ "$OVERWRITE" -eq 0 ]; then
            echo "==> [$tag] Skipping: $out already exists (use -w to overwrite)"
            continue
        fi
        write_pfs0 "$out.part" "$in" "${files[@]}" || { rm -rf "$work"; rm -f "$out.part"; return 1; }
        mv "$out.part" "$out"
        echo "$out" >> "$CREATED_LOG"
    done
    rm -rf "$work"

    for name in "${order[@]}"; do
        [ -n "${claimed[$name]:-}" ] || echo "==> [$tag] note: $name isn't part of any title - left out"
    done
    return 0
}

# ---------------------------------------------------------------- main loop

if [ "$PURE" -eq 1 ]; then mode="pure bash"; else mode="smtool"; fi
if [ "$DRY_RUN" -eq 1 ]; then echo "==> Dry run: ${#FILES[@]} file(s) ($mode), nothing will be written"
else echo "==> Splitting ${#FILES[@]} file(s) with $mode -> $OUT_DIR"; fi

CREATED_LOG="$(mktemp)"
OK=(); FAILED=(); SKIPPED=()
for in in "${FILES[@]}"; do
    tag="${in##*/}"
    start=$SECONDS
    # Per-file isolation, same pattern as switch-merge.sh (see README "The
    # debugging story" for why it isn't `if ( set -e; ... )`).
    set +e
    ( set -e; split_file "$in" "$tag" )
    rc=$?
    set -e
    case "$rc" in
        0) echo "==> [$tag] Done in $(( SECONDS - start ))s"; OK+=("$tag") ;;
        3) SKIPPED+=("$tag") ;;
        *) echo "==> [$tag] Failed - see errors above" >&2; FAILED+=("$tag") ;;
    esac
done

echo
echo "==> Batch summary: ${#OK[@]} succeeded, ${#FAILED[@]} failed, ${#SKIPPED[@]} skipped"
for t in "${OK[@]+"${OK[@]}"}"; do echo "  OK   $t"; done
for t in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $t"; done
for t in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do echo "  SKIP $t (one title)"; done
if [ -s "$CREATED_LOG" ]; then
    echo "Created:"
    while IFS= read -r f; do echo "  ${f##*/}"; done < "$CREATED_LOG"
fi
rm -f "$CREATED_LOG"

[ "${#FAILED[@]}" -eq 0 ]
