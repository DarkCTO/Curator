#!/usr/bin/env bash
# Merge one or more Switch base-game NSPs, each with (optionally) its own
# update NSP and (optionally) any number of DLC NSPs, into one installable
# NSP per title (1G1R: one game, one ROM).
# Usage: switch-merge.sh [-o <output_dir>] [-k keys.dat] [<nsp-or-dir> ...]
#
# With no positional inputs, defaults to scanning the directory this script
# itself lives in, and to "<script dir>/merged" as the output directory -
# so plain `./switch-merge.sh` with no args just works.
#
# Base/update/DLC are auto-detected from each NSP's own cnmt content-meta
# Type field (Application/Patch/AddOnContent) - not from filenames - and
# grouped by base title ID, so a single directory containing multiple
# different games (each with their own base/update/DLC) can be merged in
# one run. Each group is merged independently; one group failing does not
# stop the others.
set -euo pipefail

# Prefer the vendored copy of hacpack in ./bin (relative to this script's
# own location, not the caller's cwd) over any system-wide install, so the
# project is self-contained and doesn't depend on whatever version happens
# to be on PATH. Falls back to PATH if ./bin doesn't have it (e.g. a fresh
# checkout without the binary vendored in yet). nstool and hactool are no
# longer required at all by the pipeline (see below) but both are left
# vendored/on PATH here too, harmlessly, in case they're ever useful for
# manual debugging (their human-readable dumps and hactool's own
# --basenca reconstruction were used throughout this project's own
# development to verify the pure-bash code against - see lib/bktr.sh's
# header comment for the BKTR-reconstruction verification specifically).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -d "$SCRIPT_DIR/bin" ]; then
    PATH="$SCRIPT_DIR/bin:$PATH"
fi

# Every mktemp/mktemp -d call in this script and every sourced lib/*.sh
# file (there's no single shared "scratch dir" variable threaded through
# all of them - each function makes its own as needed) honors $TMPDIR
# before falling back to /tmp, so setting it once here, before anything
# else runs, redirects the whole project's scratch usage into its own
# directory instead of system /tmp - a real, hardware-relevant reason:
# temp NCA/romfs/exefs intermediates for a single title can run into the
# hundreds of MB to low GB (a full Program NCA rebuild decrypts/rebuilds
# an entire romfs+exefs in scratch), so a project-local tmp dir on a
# partition sized for game dumps is both easier to keep an eye on and
# easier to bulk-clear than hunting through system /tmp.
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

# Pure-bash cnmt/NACP/ticket binary parsers (lib/binfmt.sh), NCA header
# AES-XTS decryption (lib/nca_header.sh), per-title NCA content-key
# derivation and AES-CTR content decryption (lib/nca_content.sh), PFS0/NSP
# container packing+unpacking (lib/pfs0.sh), RomFs file-table reading
# (lib/romfs.sh), and BKTR (patch-romfs) reconstruction (lib/bktr.sh) -
# together these eliminate the dependency on nstool AND hactool entirely
# (see extract_nsp/extract_cnmt_from_meta_nca/extract_nacp_from_control_nca
# below for the nstool replacements, and the BKTR-reconstruction branch of
# merge_group further down for the hactool replacement - every
# nstool/hactool call site this project ever had is now pure bash). See
# README's "The debugging story" and "Reduce dependency on vendored tools"
# roadmap entries for how these were derived and verified against nstool's/
# hacpack's/hactool's own output on real files (including several real
# bugs found and fixed along the way: bash silently drops embedded NUL
# bytes from string variables, which broke the PFS0 string table's null-
# terminated filenames until file writes were changed to stream NULs
# directly via printf instead of building a combined string first; a
# `while read ... done < <(...)` process substitution runs in a subshell,
# so a variable the piped function sets as a side effect is invisible back
# in the loop body - lib/pfs0.sh's data-offset lookup hit this and now
# returns its result via a dedicated function call instead of a global;
# GNU dd's count=/skip= flags do NOT accept a bash-style 0x... hex literal
# - lib/romfs.sh's header read silently got a `count=0` this way until the
# literal was wrapped in `$(( ))` first; and the BKTR relocation/
# subsection bucket-tree layout is NOT documented anywhere online, in this
# much detail, in switchbrew's wiki or elsewhere - lib/bktr.sh's struct
# offsets were derived directly from vendored bin/hactool's own C source
# instead of guessed, then verified against real files). NCA content-
# partition hash-tree verification and NCA *building* (Meta/Program -
# which needs to write hash trees, not just read them) still go through
# the vendored hacpack, since that involves hash-tree verification/
# construction where a subtly wrong from-scratch implementation would
# silently produce corrupted output rather than a clean error - not worth
# that risk for what's already working, tested tooling.
source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/pfs0.sh"
source "$SCRIPT_DIR/lib/hfs0.sh"
source "$SCRIPT_DIR/lib/romfs.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/romfs_build.sh"
source "$SCRIPT_DIR/lib/nca_build.sh"

# The op_* wrappers (PURE / bin/smtool dispatch) and the NSP/XCI/NCA
# helpers on top of them, shared with switch-split.sh.
source "$SCRIPT_DIR/lib/switch_ops.sh"

KEYS="$HOME/.switch/prod.keys"
OUT_DIR="$SCRIPT_DIR/merged"
INPUTS=()

usage() {
    echo "Usage: $0 [-o <output_dir>] [-k keys.dat] [--pure|--pure-bash] [--list] [<nsp-or-xci-or-dir> ...]" >&2
    echo "  --list  classify inputs and print the merge plan (one 'PLAN<TAB>type<TAB>base_id<TAB>version<TAB>source' line per title) without merging" >&2
    exit 1
}

# --list: classify only, print a machine-readable plan, don't merge
# (used by the Curator TUI's "Scan & preview"). XCIs are classified by
# reading just their Meta NCAs instead of unpacking the whole secure
# partition, so previewing a gamecard dump doesn't copy gigabytes.
LIST_ONLY=0
CANDIDATE_XCIS=()

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT_DIR="$2"; shift 2 ;;
        -k) KEYS="$2"; shift 2 ;;
        --pure|--pure-bash) PURE=1; shift ;;
        --list) LIST_ONLY=1; shift ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done

# --pure forces every op_* wrapper above to call the bash lib/*.sh
# functions directly instead of bin/smtool. Without it, bin/smtool is
# required to exist and be executable - fail loudly here rather than
# let every op_* call site fail individually with a confusing "command
# not found" deep inside the merge pipeline.
if [ "$PURE" -eq 0 ] && [ ! -x "$SMTOOL" ]; then
    echo "$SMTOOL not found or not executable - build it with 'make -C src/smtool', or pass --pure to use the slower pure-bash implementation instead" >&2
    exit 1
fi

# With no positional inputs at all, default to scanning the directory this
# script itself lives in - so `./switch-merge.sh` with no args just works
# regardless of the caller's cwd, matching how ./bin is resolved above.
[ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
command -v xxd >/dev/null || { echo "xxd not found in PATH (needed by lib/binfmt.sh; ships with vim/vim-common)" >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl not found in PATH (needed by lib/nca_header.sh)" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Expand any directory inputs to the *.nsp/*.xci files directly inside them
# (non-recursive), pass individual .nsp file inputs through unchanged, and
# split each .xci (gamecard dump) input into one synthetic .nsp per title
# found on it (xci_split_to_nsps, above) - every input from this point on
# is a real or synthetic .nsp, so classify_nsp/extract_nsp/everything
# downstream needs no XCI-awareness at all.
CANDIDATE_NSPS=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        while IFS= read -r -d '' f; do
            CANDIDATE_NSPS+=("$f")
        done < <(find "$input" -maxdepth 1 -iname '*.nsp' -print0)
        while IFS= read -r -d '' f; do
            [ "$LIST_ONLY" -eq 1 ] && { CANDIDATE_XCIS+=("$f"); continue; }
            xci_nsps=()
            xci_split_to_nsps "$f" "$WORK" xci_nsps || { echo "  Skipping $f (XCI split failed)" >&2; continue; }
            CANDIDATE_NSPS+=("${xci_nsps[@]}")
        done < <(find "$input" -maxdepth 1 -iname '*.xci' -print0)
    elif [ -f "$input" ]; then
        case "$input" in
            *.xci|*.XCI)
                [ "$LIST_ONLY" -eq 1 ] && { CANDIDATE_XCIS+=("$input"); continue; }
                xci_nsps=()
                xci_split_to_nsps "$input" "$WORK" xci_nsps || { echo "  Skipping $input (XCI split failed)" >&2; continue; }
                CANDIDATE_NSPS+=("${xci_nsps[@]}")
                ;;
            *) CANDIDATE_NSPS+=("$input") ;;
        esac
    else
        echo "Input not found: $input" >&2
        exit 1
    fi
done
[ $(( ${#CANDIDATE_NSPS[@]} + ${#CANDIDATE_XCIS[@]} )) -gt 0 ] || { echo "No .nsp/.xci files found in given inputs" >&2; exit 1; }

[ "$LIST_ONLY" -eq 1 ] || mkdir -p "$OUT_DIR"

# Classifies an NSP by its cnmt content-meta Type (Application/Patch/
# AddOnContent) and its base title ID, without extracting the whole file -
# just the Meta NCA (found by listing the NSP's own PFS0 entries via
# lib/pfs0.sh's _pfs0_read_entries) and its cnmt payload (extract_cnmt_from_
# meta_nca, pure bash - see its own comment above), parsed via
# lib/binfmt.sh's parse_cnmt. No nstool call anywhere in this function.
# Echoes "<Type> <base_title_id>" on success.
#
# The two non-Application cnmt shapes name the "base title ID" field
# differently from Application's own TitleId - see README's "Switch
# content format, from scratch" section for the full explanation:
#   - Application cnmt: `TitleId` field IS the base title ID.
#   - Patch/AddOnContent cnmt: `TitleId` is this content's own id; the base
#                              title ID is in the `ApplicationId` field.
classify_nsp() {
    local nsp="$1"
    local tag="$2"
    local meta_name="" meta_nca cnmt_file base_id
    local name off size
    while read -r name off size; do
        [[ "$name" == *.cnmt.nca ]] && { meta_name="$name"; break; }
    done < <(op_pfs0_read_entries "$nsp")
    [ -n "$meta_name" ] || { echo "Could not find Meta NCA in $nsp" >&2; return 1; }

    meta_nca="$WORK/classify_${tag}_meta.nca"
    op_pfs0_extract "$nsp" "$meta_name" "$meta_nca"

    cnmt_file="$WORK/classify_${tag}.cnmt"
    extract_cnmt_from_meta_nca "$meta_nca" "$cnmt_file" || return 1
    [ -s "$cnmt_file" ] || { echo "Could not find .cnmt inside Meta NCA of $nsp" >&2; return 1; }

    op_parse_cnmt "$cnmt_file"
    [ -n "$CNMT_TYPE_NAME" ] || { echo "Could not determine content-meta type of $nsp" >&2; return 1; }

    if [ "$CNMT_TYPE_NAME" = "Application" ]; then
        base_id="$CNMT_TITLE_ID"
    else
        base_id="$CNMT_APPLICATION_ID"
    fi
    [ -n "$base_id" ] || { echo "Could not determine base title id of $nsp" >&2; return 1; }

    echo "$CNMT_TYPE_NAME $base_id $CNMT_VERSION"
}

# --list mode: print one tab-separated line per input title and exit
# without merging:
#   ENTRY<TAB><type><TAB><base_id><TAB><version><TAB><source>
#   ERROR<TAB><source><TAB><message>
# <type> is the cnmt type (Application/Patch/AddOnContent), <base_id> is
# lowercase, <version> is the cnmt version integer. Choosing which base/
# update would win (highest version) is left to the caller, mirroring the
# grouping loop below.
if [ "$LIST_ONLY" -eq 1 ]; then
    # Classifies each title on an XCI by extracting only its Meta NCAs from
    # the secure partition (byte-range copy), not the whole partition.
    xci_list_titles() {
        local xci_path="$1" tag="$2"
        local header_hex root_off_hex root_off root_data_off secure_off="" sec_data_off
        local name off size n=0 meta cnmt label base_id
        header_hex="$(dd if="$xci_path" bs=1 skip=$((0x100)) count=4 2>/dev/null | xxd -p | tr -d '\n')"
        [ "$header_hex" = "48454144" ] || { echo "not an XCI (bad HEAD magic)"; return 1; }
        root_off_hex="$(dd if="$xci_path" bs=1 skip=$((0x130)) count=8 2>/dev/null | xxd -p | tr -d '\n')"
        root_off="$((16#$(_pfs0_reverse_hex "$root_off_hex")))"
        root_data_off="$(op_hfs0_data_off "$xci_path" "$root_off")" || { echo "could not read root partition"; return 1; }
        while read -r name off size <&3; do
            [ "$name" = "secure" ] && secure_off=$(( root_data_off + off ))
        done 3< <(op_hfs0_read_entries "$xci_path" "$root_off")
        [ -n "$secure_off" ] || { echo "no 'secure' partition found"; return 1; }
        sec_data_off="$(op_hfs0_data_off "$xci_path" "$secure_off")" || { echo "could not read secure partition"; return 1; }
        while read -r name off size <&3; do
            [[ "$name" == *.cnmt.nca ]] || continue
            n=$((n + 1))
            label="$xci_path"
            meta="$WORK/list_${tag}_${n}.cnmt.nca"
            cnmt="$WORK/list_${tag}_${n}.cnmt"
            dd if="$xci_path" of="$meta" bs=1M iflag=skip_bytes,count_bytes \
               skip=$(( sec_data_off + off )) count="$size" status=none
            if ! extract_cnmt_from_meta_nca "$meta" "$cnmt" 2>/dev/null || [ ! -s "$cnmt" ]; then
                printf 'ERROR\t%s\t%s\n' "$label" "could not read cnmt from $name"
                continue
            fi
            op_parse_cnmt "$cnmt"
            if [ "$CNMT_TYPE_NAME" = "Application" ]; then base_id="$CNMT_TITLE_ID"; else base_id="$CNMT_APPLICATION_ID"; fi
            printf 'ENTRY\t%s\t%s\t%s\t%s\n' "$CNMT_TYPE_NAME" "${base_id,,}" "$CNMT_VERSION" "$label"
        done 3< <(op_hfs0_read_entries "$xci_path" "$secure_off")
        [ "$n" -gt 0 ] || { echo "no *.cnmt.nca in secure partition"; return 1; }
    }

    idx=0
    for nsp in "${CANDIDATE_NSPS[@]+"${CANDIDATE_NSPS[@]}"}"; do
        idx=$((idx + 1))
        if classify_out="$(classify_nsp "$nsp" "$idx" 2>"$WORK/list_err")"; then
            read -r nsp_type base_id nsp_version <<< "$classify_out"
            printf 'ENTRY\t%s\t%s\t%s\t%s\n' "$nsp_type" "${base_id,,}" "$nsp_version" "$nsp"
        else
            printf 'ERROR\t%s\t%s\n' "$nsp" "$(tail -n1 "$WORK/list_err")"
        fi
    done
    for xci in "${CANDIDATE_XCIS[@]+"${CANDIDATE_XCIS[@]}"}"; do
        idx=$((idx + 1))
        # stdout: ENTRY/ERROR lines, plus a plain message on fatal failure.
        xci_rc=0
        xci_out="$(xci_list_titles "$xci" "$idx")" || xci_rc=$?
        grep -E $'^(ENTRY|ERROR)\t' <<< "$xci_out" || true
        if [ "$xci_rc" -ne 0 ]; then
            printf 'ERROR\t%s\t%s\n' "$xci" "$(grep -vE $'^(ENTRY|ERROR)\t' <<< "$xci_out" | tail -n1)"
        fi
    done
    exit 0
fi

echo "==> Classifying ${#CANDIDATE_NSPS[@]} input NSP(s)"
declare -A GROUP_BASE=()
declare -A GROUP_BASE_VERSION=()
declare -A GROUP_UPDATE=()
declare -A GROUP_UPDATE_VERSION=()
declare -A GROUP_DLCS=()   # newline-separated list per group, since bash has no nested arrays
GROUP_ORDER=()             # preserves first-seen order of title ids

idx=0
for nsp in "${CANDIDATE_NSPS[@]}"; do
    idx=$((idx + 1))
    classify_out="$(classify_nsp "$nsp" "$idx")" || { echo "  Skipping $nsp (classification failed)" >&2; continue; }
    read -r nsp_type base_id nsp_version <<< "$classify_out"
    base_id="${base_id,,}"

    if [ -z "${GROUP_DLCS[$base_id]+x}" ]; then
        GROUP_ORDER+=("$base_id")
        GROUP_DLCS[$base_id]=""
    fi

    case "$nsp_type" in
        Application)
            # Keep the HIGHEST-version Application if more than one is
            # given for the same title - same reasoning as Patch below
            # (a real title dump can legitimately include more than one
            # base dump at different versions; picking whichever happened
            # to be classified first, rather than the newest, would be a
            # silent correctness bug, not just a cosmetic one).
            if [ -z "${GROUP_BASE[$base_id]+x}" ] || [ "$nsp_version" -gt "${GROUP_BASE_VERSION[$base_id]}" ]; then
                [ -n "${GROUP_BASE[$base_id]+x}" ] && echo "  Multiple base (Application) NSPs found for title $base_id: keeping '$nsp' (v$nsp_version) over '${GROUP_BASE[$base_id]}' (v${GROUP_BASE_VERSION[$base_id]})" >&2
                GROUP_BASE[$base_id]="$nsp"
                GROUP_BASE_VERSION[$base_id]="$nsp_version"
            else
                echo "  Multiple base (Application) NSPs found for title $base_id: keeping '${GROUP_BASE[$base_id]}' (v${GROUP_BASE_VERSION[$base_id]}) over '$nsp' (v$nsp_version)" >&2
            fi
            ;;
        Patch)
            # Keep the HIGHEST-version Patch, not just the first one seen -
            # `find`'s own directory-listing order (what CANDIDATE_NSPS is
            # built from) is filesystem-dependent, not sorted by anything
            # meaningful, so "first seen" could easily be the OLDER update
            # if a newer one happens to sort first. A real title with two
            # real update dumps at different versions is exactly the case
            # this matters for - silently merging an old update instead of
            # the latest would look like a successful merge with no error
            # at all, just wrong/outdated content.
            if [ -z "${GROUP_UPDATE[$base_id]+x}" ] || [ "$nsp_version" -gt "${GROUP_UPDATE_VERSION[$base_id]}" ]; then
                [ -n "${GROUP_UPDATE[$base_id]+x}" ] && echo "  Multiple update (Patch) NSPs found for title $base_id: keeping '$nsp' (v$nsp_version) over '${GROUP_UPDATE[$base_id]}' (v${GROUP_UPDATE_VERSION[$base_id]})" >&2
                GROUP_UPDATE[$base_id]="$nsp"
                GROUP_UPDATE_VERSION[$base_id]="$nsp_version"
            else
                echo "  Multiple update (Patch) NSPs found for title $base_id: keeping '${GROUP_UPDATE[$base_id]}' (v${GROUP_UPDATE_VERSION[$base_id]}) over '$nsp' (v$nsp_version)" >&2
            fi
            ;;
        AddOnContent)
            GROUP_DLCS[$base_id]="${GROUP_DLCS[$base_id]}"$'\n'"$nsp"
            ;;
        *)
            echo "  Unrecognized content-meta type '$nsp_type' for $nsp - skipping" >&2
            ;;
    esac
done

echo "==> Found ${#GROUP_ORDER[@]} title group(s)"

# Merges one title's base/update/DLC into a single installable NSP. Runs in
# its own subshell (called with `( merge_group ... )`) so a hard failure in
# one group - this function still relies on `exit` deep inside helpers below
# for simplicity - only ends that subshell, not the whole batch.
merge_group() {
    local BASE_NSP="$1" UPDATE_NSP="$2" title_id="$3"
    shift 3
    local DLC_NSPS=("$@")
    local GROUP_WORK="$WORK/group_${title_id}"
    mkdir -p "$GROUP_WORK"

    echo "==> [$title_id] Base: $(basename "$BASE_NSP")"
    [ -n "$UPDATE_NSP" ] && echo "==> [$title_id] Update: $(basename "$UPDATE_NSP")"
    for dlc in "${DLC_NSPS[@]+"${DLC_NSPS[@]}"}"; do
        echo "==> [$title_id] DLC: $(basename "$dlc")"
    done

    local PRIMARY_DIR="$GROUP_WORK/primary"
    local CNMT_DIR="$GROUP_WORK/primary_cnmt"
    local MERGE_DIR="$GROUP_WORK/merge_ncas"
    mkdir -p "$PRIMARY_DIR" "$CNMT_DIR" "$MERGE_DIR"

    local copy_nca_from
    copy_nca_from() {
        local dir="$1" id="$2"
        local src
        src="$(find "$dir" -maxdepth 1 -iname "${id}.nca" | head -n1)"
        [ -n "$src" ] || { echo "[$title_id] Could not locate NCA file for id $id in $dir" >&2; exit 1; }
        cp "$src" "$MERGE_DIR/"
    }

    # The "primary" source is whichever of update/base carries the
    # highest-versioned Program/Control/LegalInformation NCAs to build the
    # merged Meta NCA from. See README's "Switch content format, from
    # scratch" and "The debugging story" sections for the full explanation
    # of why this needs BKTR-delta reconstruction for some titles' updates.
    local PRIMARY_LABEL
    if [ -n "$UPDATE_NSP" ]; then
        echo "==> [$title_id] Extracting update NSP contents"
        extract_nsp "$UPDATE_NSP" "$PRIMARY_DIR"
        PRIMARY_LABEL="update"
    else
        echo "==> [$title_id] No update given; using base NSP as primary source"
        extract_nsp "$BASE_NSP" "$PRIMARY_DIR"
        PRIMARY_LABEL="base"
    fi

    local META_NCA
    META_NCA="$(find "$PRIMARY_DIR" -maxdepth 1 -name '*.cnmt.nca' | head -n1)"
    [ -n "$META_NCA" ] || { echo "[$title_id] Could not find Meta NCA in $PRIMARY_LABEL NSP" >&2; exit 1; }

    echo "==> [$title_id] Extracting $PRIMARY_LABEL cnmt"
    local CNMT_FILE="$CNMT_DIR/primary.cnmt"
    extract_cnmt_from_meta_nca "$META_NCA" "$CNMT_FILE" || exit 1
    [ -s "$CNMT_FILE" ] || { echo "[$title_id] Could not find .cnmt inside $PRIMARY_LABEL Meta NCA" >&2; exit 1; }

    op_parse_cnmt "$CNMT_FILE"

    local BASE_TITLE_ID
    if [ -n "$UPDATE_NSP" ]; then
        BASE_TITLE_ID="$CNMT_APPLICATION_ID"
    else
        BASE_TITLE_ID="$CNMT_TITLE_ID"
    fi
    local VERSION_DEC="$CNMT_VERSION"
    [ -n "$BASE_TITLE_ID" ] || { echo "[$title_id] Could not determine base title id from $PRIMARY_LABEL cnmt" >&2; exit 1; }
    [ -n "$VERSION_DEC" ] || { echo "[$title_id] Could not determine title version from $PRIMARY_LABEL cnmt" >&2; exit 1; }
    local VERSION_HEX
    VERSION_HEX="$(printf '%08x' "$VERSION_DEC")"

    local PROGRAM_NCA="$CNMT_PROGRAM_ID" CONTROL_NCA="$CNMT_CONTROL_ID" LEGAL_NCA="$CNMT_LEGALINFORMATION_ID"

    [ -n "$PROGRAM_NCA" ] || { echo "[$title_id] $PRIMARY_LABEL cnmt has no Program content" >&2; exit 1; }

    echo "==> [$title_id] Base title id: $BASE_TITLE_ID  version: 0x$VERSION_HEX  (source: $PRIMARY_LABEL)"

    # Does the primary source's Program NCA carry a RightsId (titlekey
    # crypto)? If so, and it's an update, its romfs partition is almost
    # always a BKTR delta against the base's romfs (Enc. Type "AesCtrEx"),
    # not a self-contained full replacement. Packing that delta NCA
    # standalone under the base title ID produces a Program NCA the
    # console/CFW recognizes as patch-formatted and refuses to run as an
    # application - see README for the full story.
    local PRIMARY_PROGRAM_SRC PROGRAM_RIGHTS_ID PROGRAM_PATH
    PRIMARY_PROGRAM_SRC="$(find "$PRIMARY_DIR" -maxdepth 1 -iname "${PROGRAM_NCA}.nca" | head -n1)"
    PROGRAM_RIGHTS_ID="$(op_nca_rights_id "$PRIMARY_PROGRAM_SRC")"

    if [ -n "$PROGRAM_RIGHTS_ID" ] && [ -n "$UPDATE_NSP" ]; then
        echo "==> [$title_id] Update Program NCA is titlekey-crypto (RightsId $PROGRAM_RIGHTS_ID) - reconstructing full romfs/exefs against base"

        local BASE_DIR="$GROUP_WORK/base_for_reconstruct"
        mkdir -p "$BASE_DIR"
        extract_nsp "$BASE_NSP" "$BASE_DIR"

        local BASE_CNMT_NCA BASE_CNMT_FILE BASE_PROGRAM_NCA_ID BASE_PROGRAM_SRC
        BASE_CNMT_NCA="$(find "$BASE_DIR" -maxdepth 1 -name '*.cnmt.nca' | head -n1)"
        BASE_CNMT_FILE="$GROUP_WORK/base.cnmt"
        extract_cnmt_from_meta_nca "$BASE_CNMT_NCA" "$BASE_CNMT_FILE" || exit 1
        op_parse_cnmt "$BASE_CNMT_FILE"
        BASE_PROGRAM_NCA_ID="$CNMT_PROGRAM_ID"
        BASE_PROGRAM_SRC="$(find "$BASE_DIR" -maxdepth 1 -iname "${BASE_PROGRAM_NCA_ID}.nca" | head -n1)"

        # Pull each side's raw (still ticket-encrypted) titlekey via
        # parse_tik (lib/binfmt.sh, pure bash, no nstool call). This feeds
        # nca_content_key_titlekey (lib/nca_content.sh) below to derive the
        # actual AES-CTR content key - not the same as the raw
        # ticket-encrypted value itself, and not the same as nstool's own
        # verbose-dump "AES-CTR Key" either (that one needs the ticket
        # already resolved, which is exactly what this step is for).
        local extract_ticket_titlekey
        extract_ticket_titlekey() {
            local dir="$1"
            local tik
            tik="$(find "$dir" -maxdepth 1 -iname '*.tik' | head -n1)"
            [ -n "$tik" ] || { echo "[$title_id] No ticket found in $dir" >&2; exit 1; }
            op_parse_tik "$tik"
            echo "$TIK_TITLEKEY"
        }
        local BASE_TITLEKEY UPDATE_TITLEKEY
        BASE_TITLEKEY="$(extract_ticket_titlekey "$BASE_DIR")"
        UPDATE_TITLEKEY="$(extract_ticket_titlekey "$PRIMARY_DIR")"
        [ -n "$BASE_TITLEKEY" ] || { echo "[$title_id] Could not extract base titlekey" >&2; exit 1; }
        [ -n "$UPDATE_TITLEKEY" ] || { echo "[$title_id] Could not extract update titlekey" >&2; exit 1; }

        # Find each side's romfs section number (BKTR/CtrEx on the update,
        # plain AesCtr on the base - see lib/bktr.sh's header comment for
        # why the base doesn't need any BKTR-aware handling, just an
        # ordinary section decrypt) and the update's own exefs section
        # number (also plain AesCtr - only the romfs half is ever a BKTR
        # delta, confirmed on both this project's test titles).
        local sec base_romfs_section=-1 update_romfs_section=-1 update_exefs_section=-1
        for sec in 0 1 2 3; do
            op_nca_section_info "$BASE_PROGRAM_SRC" "$sec"
            [ "$NCA_SECTION_PRESENT" = "1" ] && [ "$NCA_SECTION_CRYPT_TYPE" = "3" ] && base_romfs_section="$sec"
        done
        for sec in 0 1 2 3; do
            op_nca_section_info "$PRIMARY_PROGRAM_SRC" "$sec"
            if [ "$NCA_SECTION_PRESENT" = "1" ]; then
                [ "$NCA_SECTION_CRYPT_TYPE" = "4" ] && update_romfs_section="$sec"
                [ "$NCA_SECTION_CRYPT_TYPE" = "3" ] && update_exefs_section="$sec"
            fi
        done
        [ "$base_romfs_section" -ge 0 ] || { echo "[$title_id] Could not find base Program NCA's romfs section" >&2; exit 1; }
        [ "$update_romfs_section" -ge 0 ] || { echo "[$title_id] Could not find update Program NCA's BKTR romfs section" >&2; exit 1; }
        [ "$update_exefs_section" -ge 0 ] || { echo "[$title_id] Could not find update Program NCA's exefs section" >&2; exit 1; }

        # Decrypt the base's own romfs section directly - no need for
        # hactool --plaintext's non-standard intermediate NCA container at
        # all, lib/bktr.sh's bktr_reconstruct only needs the base's raw
        # decrypted romfs section bytes (see that file's own header
        # comment on why hactool's --basenca input is just indexed by
        # plain byte offset once decrypted, nothing NCA-container-specific
        # about it).
        local BASE_ROMFS_DECRYPTED="$GROUP_WORK/base_romfs_decrypted.bin"
        op_nca_section_info "$BASE_PROGRAM_SRC" "$base_romfs_section"
        local base_key
        base_key="$(op_nca_content_key_titlekey "$BASE_TITLEKEY" "$(op_nca_crypto_type "$BASE_PROGRAM_SRC")")"
        op_nca_ctr_decrypt_section "$BASE_PROGRAM_SRC" "$base_key" "$NCA_SECTION_CTR" "$NCA_SECTION_OFFSET" "$NCA_SECTION_SIZE" "$BASE_ROMFS_DECRYPTED" || exit 1

        # Reconstruct the update's full virtual romfs (lib/bktr.sh, pure
        # bash - see that file's header comment for the relocation/
        # subsection bucket-tree walk this replaces hactool --basenca
        # with), then extract both it and the update's own (non-BKTR)
        # exefs section into real directory trees, since hacpack's
        # --exefsdir/--romfsdir below want directories, not raw blobs.
        local update_key
        update_key="$(op_nca_content_key_titlekey "$UPDATE_TITLEKEY" "$(op_nca_crypto_type "$PRIMARY_PROGRAM_SRC")")"
        local RECON_ROMFS_BLOB="$GROUP_WORK/recon_romfs_blob.bin"
        op_bktr_reconstruct "$PRIMARY_PROGRAM_SRC" "$update_key" "$update_romfs_section" "$BASE_ROMFS_DECRYPTED" "$RECON_ROMFS_BLOB" || exit 1
        rm -f "$BASE_ROMFS_DECRYPTED"

        local RECON_EXEFS="$GROUP_WORK/recon_exefs"
        local RECON_ROMFS="$GROUP_WORK/recon_romfs"
        read -r romfs_data_off romfs_data_size <<< "$(op_nca_hierarchical_integrity_data_layer "$PRIMARY_PROGRAM_SRC" "$update_romfs_section")"
        local RECON_ROMFS_DATA="$GROUP_WORK/recon_romfs_data.bin"
        tail -c +$((romfs_data_off + 1)) "$RECON_ROMFS_BLOB" | head -c "$romfs_data_size" > "$RECON_ROMFS_DATA"
        rm -f "$RECON_ROMFS_BLOB"
        op_romfs_extract_all "$RECON_ROMFS_DATA" "$RECON_ROMFS"
        rm -f "$RECON_ROMFS_DATA"

        op_nca_section_info "$PRIMARY_PROGRAM_SRC" "$update_exefs_section"
        local EXEFS_SECTION_BIN="$GROUP_WORK/exefs_section.bin"
        op_nca_ctr_decrypt_section "$PRIMARY_PROGRAM_SRC" "$update_key" "$NCA_SECTION_CTR" "$NCA_SECTION_OFFSET" "$NCA_SECTION_SIZE" "$EXEFS_SECTION_BIN" || exit 1
        read -r exefs_data_off exefs_data_size <<< "$(op_nca_hierarchical_sha256_data_layer "$PRIMARY_PROGRAM_SRC" "$update_exefs_section")"
        local EXEFS_PFS0="$GROUP_WORK/exefs_pfs0.bin"
        tail -c +$((exefs_data_off + 1)) "$EXEFS_SECTION_BIN" | head -c "$exefs_data_size" > "$EXEFS_PFS0"
        rm -f "$EXEFS_SECTION_BIN"

        # Keep the exefs' own original container order (lib/pfs0.sh's
        # _pfs0_read_entries) rather than extracting to a directory and
        # re-scanning it - filesystem readdir() order isn't guaranteed to
        # reproduce the original PFS0 order, and lib/nca_build.sh's
        # nca_build_program needs the real order explicitly (see that
        # function's own comment for why). Specifically the REVERSE of
        # the PFS0 entry table's own order - confirmed by directly
        # comparing against nstool -x's own on-disk write order for the
        # same real file (nstool -x writes files in the reverse of their
        # PFS0 table order, an nstool-internal quirk, not anything
        # meaningful about the format itself - but this project's own
        # prior verified reference outputs were all built via nstool -x
        # extraction, so matching that exact order is what byte-for-byte
        # continuity with those references actually requires).
        op_pfs0_extract_all "$EXEFS_PFS0" "$RECON_EXEFS"
        local EXEFS_FILES=()
        local exefs_name exefs_off exefs_size
        while read -r exefs_name exefs_off exefs_size; do
            EXEFS_FILES=("$RECON_EXEFS/$exefs_name" "${EXEFS_FILES[@]}")
        done < <(op_pfs0_read_entries "$EXEFS_PFS0")
        rm -f "$EXEFS_PFS0"

        echo "==> [$title_id] Rebuilding standalone (non-titlekey) Program NCA from reconstructed content"
        local REBUILT_PROGRAM_NCA="$GROUP_WORK/rebuilt_program.nca"
        op_nca_build_program "$REBUILT_PROGRAM_NCA" "$BASE_TITLE_ID" EXEFS_FILES "$RECON_ROMFS" || exit 1

        local REBUILT_PROGRAM_ID
        REBUILT_PROGRAM_ID="$(_nca_build_content_id_from_nca "$REBUILT_PROGRAM_NCA")"
        cp "$REBUILT_PROGRAM_NCA" "$MERGE_DIR/${REBUILT_PROGRAM_ID}.nca"
        PROGRAM_PATH="$MERGE_DIR/${REBUILT_PROGRAM_ID}.nca"
    else
        copy_nca_from "$PRIMARY_DIR" "$PROGRAM_NCA"
        PROGRAM_PATH="$MERGE_DIR/${PROGRAM_NCA}.nca"

        # If the primary source's NCAs are titlekey-crypto but there's no
        # BKTR delta concern (e.g. base-only, no update given), the console
        # still needs the matching ticket/cert to derive the titlekey at
        # install time. Carry them into the output PFS0 alongside the NCAs;
        # harmless if the NCAs are standard-crypto.
        for f in "$PRIMARY_DIR"/*.tik "$PRIMARY_DIR"/*.cert; do
            [ -e "$f" ] || continue
            cp "$f" "$MERGE_DIR/"
        done
    fi

    local CONTROL_NCA_PATH="" LEGAL_NCA_PATH=""
    if [ -n "$CONTROL_NCA" ]; then
        copy_nca_from "$PRIMARY_DIR" "$CONTROL_NCA"
        CONTROL_NCA_PATH="$MERGE_DIR/${CONTROL_NCA}.nca"
    fi
    if [ -n "$LEGAL_NCA" ]; then
        copy_nca_from "$PRIMARY_DIR" "$LEGAL_NCA"
        LEGAL_NCA_PATH="$MERGE_DIR/${LEGAL_NCA}.nca"
    fi

    echo "==> [$title_id] Building merged Meta NCA (application, base title id)"
    # The cnmt's trailing 32-byte digest covers the cnmt's own bytes,
    # which aren't known ahead of a build, so build once with a
    # placeholder digest, hash the resulting cnmt body, then rebuild
    # passing the real digest. See README's "The debugging story".
    local DRAFT_META_NCA="$GROUP_WORK/draft_meta.nca"
    op_nca_build_meta "$DRAFT_META_NCA" "$BASE_TITLE_ID" "$VERSION_DEC" "$PROGRAM_PATH" "$CONTROL_NCA_PATH" "$LEGAL_NCA_PATH" "" "" || exit 1

    local DRAFT_CNMT_FILE="$GROUP_WORK/draft.cnmt"
    extract_cnmt_from_meta_nca "$DRAFT_META_NCA" "$DRAFT_CNMT_FILE" || exit 1
    [ -s "$DRAFT_CNMT_FILE" ] || { echo "[$title_id] Could not find .cnmt inside rebuilt Meta NCA" >&2; exit 1; }

    local CNMT_SIZE DIGEST
    CNMT_SIZE="$(stat -c%s "$DRAFT_CNMT_FILE")"
    DIGEST="$(head -c "$((CNMT_SIZE - 32))" "$DRAFT_CNMT_FILE" | sha256sum | cut -d' ' -f1)"

    local FINAL_META_NCA="$GROUP_WORK/final_meta.nca"
    op_nca_build_meta "$FINAL_META_NCA" "$BASE_TITLE_ID" "$VERSION_DEC" "$PROGRAM_PATH" "$CONTROL_NCA_PATH" "$LEGAL_NCA_PATH" "" "$DIGEST" || exit 1
    local FINAL_META_ID
    FINAL_META_ID="$(_nca_build_content_id_from_nca "$FINAL_META_NCA")"
    cp "$FINAL_META_NCA" "$MERGE_DIR/${FINAL_META_ID}.cnmt.nca"

    # DLC titles install as separate sibling titles (type AddOnContent)
    # that merely reference the base ApplicationId - unlike the update,
    # their NCAs are NOT rewritten or merged into the base's Meta NCA. We
    # just copy each DLC's own Meta NCA and content NCA(s) into the output
    # directory as-is.
    local DLC_COUNT=0
    local dlc_nsp DLC_DIR DLC_META
    for dlc_nsp in "${DLC_NSPS[@]+"${DLC_NSPS[@]}"}"; do
        DLC_COUNT=$((DLC_COUNT + 1))
        DLC_DIR="$GROUP_WORK/dlc_$DLC_COUNT"
        mkdir -p "$DLC_DIR"

        echo "==> [$title_id] Extracting DLC NSP: $(basename "$dlc_nsp")"
        extract_nsp "$dlc_nsp" "$DLC_DIR"

        DLC_META="$(find "$DLC_DIR" -maxdepth 1 -name '*.cnmt.nca' | head -n1)"
        [ -n "$DLC_META" ] || { echo "[$title_id] Could not find Meta NCA in DLC NSP: $dlc_nsp" >&2; exit 1; }

        echo "==> [$title_id] Copying DLC NCAs into merged output"
        for f in "$DLC_DIR"/*.nca; do
            cp "$f" "$MERGE_DIR/"
        done
        for f in "$DLC_DIR"/*.tik "$DLC_DIR"/*.cert; do
            [ -e "$f" ] || continue
            cp "$f" "$MERGE_DIR/"
        done
    done

    echo "==> [$title_id] Packing merged NSP"
    local PACKED_NSP="$OUT_DIR/${BASE_TITLE_ID,,}.nsp"
    local merge_files=()
    while IFS= read -r -d '' f; do
        merge_files+=("$f")
    done < <(find "$MERGE_DIR" -maxdepth 1 -type f -print0 | sort -z)
    pfs0_pack "$PACKED_NSP" "${merge_files[@]}"
    local RESULT

    # Rename to "<Name> [<TitleId>][<DisplayVersion>][<DLC count>].nsp"
    # using the game name and human-readable version from the Control
    # NCA's NACP - the cnmt's own Version field is an internal integer
    # (e.g. v65536), not the "1.2.12"-style string players actually see.
    if [ -n "$CONTROL_NCA" ] && [ -f "$PACKED_NSP" ]; then
        local NACP_FILE="$GROUP_WORK/control.nacp"
        extract_nacp_from_control_nca "$MERGE_DIR/${CONTROL_NCA}.nca" "$NACP_FILE" || NACP_FILE=""

        local GAME_NAME="" DISPLAY_VERSION=""
        if [ -n "$NACP_FILE" ] && [ -s "$NACP_FILE" ]; then
            op_parse_nacp "$NACP_FILE"
            GAME_NAME="$NACP_NAME"
            DISPLAY_VERSION="$NACP_DISPLAY_VERSION"
        fi

        # A dump's NACP name table can itself be corrupted/truncated (not
        # a parsing bug on this project's side - confirmed against a real
        # file whose name field decoded to a single non-UTF-8 byte in
        # every case checked, byte-for-byte identical to nstool's own
        # extraction of the same NCA) - detect via is_name_garbled (empty,
        # OR not valid UTF-8, checked with iconv rather than a printable-
        # ASCII-only check so real accented/CJK names aren't
        # false-positived as "garbled") and offer to type the real name
        # in by hand, ONLY when stdin is a real terminal - a
        # non-interactive run (script/cron/CI) falls back to today's
        # existing behavior (bare title-ID filename) instead of hanging
        # forever waiting for input that will never come.
        if is_name_garbled "$GAME_NAME" && [ -t 0 ]; then
            echo "[$title_id] This NSP's NACP name looks corrupted or empty (got: '${GAME_NAME}')." >&2
            local TYPED_NAME
            read -r -p "  Enter the correct game name, or leave blank to skip: " TYPED_NAME
            [ -n "$TYPED_NAME" ] && GAME_NAME="$TYPED_NAME"
        fi

        if [ -n "$GAME_NAME" ] && [ -n "$DISPLAY_VERSION" ]; then
            local SAFE_NAME
            SAFE_NAME="$(echo "$GAME_NAME" | tr -d '/\\:*?"<>|')"
            RESULT="$OUT_DIR/${SAFE_NAME} [${BASE_TITLE_ID^^}][${DISPLAY_VERSION}][${DLC_COUNT}].nsp"
            mv "$PACKED_NSP" "$RESULT"
        else
            echo "[$title_id] Could not read game name/version from NACP; leaving output as-is" >&2
            RESULT="$PACKED_NSP"
        fi
    else
        RESULT="$PACKED_NSP"
    fi

    if [ -f "$RESULT" ]; then
        echo "==> [$title_id] Done: $RESULT"
    else
        echo "==> [$title_id] Done: check $OUT_DIR for output NSP"
    fi
}

SUCCESS_TITLES=()
FAILED_TITLES=()

for title_id in "${GROUP_ORDER[@]}"; do
    base_nsp="${GROUP_BASE[$title_id]:-}"
    if [ -z "$base_nsp" ]; then
        echo "==> [$title_id] Skipping: no base (Application) NSP found for this title" >&2
        FAILED_TITLES+=("$title_id (no base NSP)")
        continue
    fi
    update_nsp="${GROUP_UPDATE[$title_id]:-}"

    dlc_list=()
    if [ -n "${GROUP_DLCS[$title_id]}" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] && dlc_list+=("$line")
        done <<< "${GROUP_DLCS[$title_id]}"
    fi

    # Run in a subshell so a hard failure deep inside merge_group (which
    # relies on plain `exit 1` in several helpers) only ends this group,
    # not the whole batch. Bash disables `set -e` semantics for any command
    # whose exit status is directly tested (if/while/&&/||/!) - and that
    # exemption reaches through into a subshell's own `set -e` too - so the
    # subshell must be called as a bare, untested statement (with the
    # script's own -e toggled off around it) for its internal -e to work,
    # and its exit code captured via $? immediately after.
    set +e
    ( set -e; merge_group "$base_nsp" "$update_nsp" "$title_id" "${dlc_list[@]+"${dlc_list[@]}"}" )
    group_rc=$?
    set -e
    if [ "$group_rc" -eq 0 ]; then
        SUCCESS_TITLES+=("$title_id")
    else
        echo "==> [$title_id] Merge failed - see errors above" >&2
        FAILED_TITLES+=("$title_id (merge failed)")
    fi
done

echo
echo "==> Batch summary: ${#SUCCESS_TITLES[@]} succeeded, ${#FAILED_TITLES[@]} failed"
for t in "${SUCCESS_TITLES[@]+"${SUCCESS_TITLES[@]}"}"; do
    echo "  OK   $t"
done
for t in "${FAILED_TITLES[@]+"${FAILED_TITLES[@]}"}"; do
    echo "  FAIL $t"
done

[ "${#FAILED_TITLES[@]}" -eq 0 ]
