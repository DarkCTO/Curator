# lib/switch_ops.sh - the op_* dispatch wrappers and the NSP/XCI/NCA
# helpers built on them, shared by switch-merge.sh and switch-split.sh
# (moved out of switch-merge.sh unchanged). Each op_* calls the bash
# lib/*.sh implementation when PURE=1, else the matching bin/smtool
# subcommand. Expects SCRIPT_DIR and KEYS to be set, and lib/binfmt.sh,
# nca_header.sh, nca_content.sh, pfs0.sh, hfs0.sh, romfs.sh, bktr.sh,
# romfs_build.sh and nca_build.sh to be sourced first.

# PURE=1 (set via --pure) forces every op_* wrapper below to call the
# bash lib/*.sh functions above directly, never bin/smtool - a slower,
# zero-compiled-dependency fallback/novelty option for whenever that
# property matters more than speed (see README's "smtool" section for
# the measured ~100x speed difference this flag trades away). Default
# is the compiled path - PURE=0 - since the whole point of smtool is to
# make this project's normal, unflagged usage fast without giving up the
# bash implementation entirely.
PURE=0
SMTOOL="$SCRIPT_DIR/bin/smtool"

# read_kv_into_vars <command...>
# Runs command, reading its stdout as "KEY=value" lines (one per line,
# smtool's own multi-field output contract - see src/smtool/common.h)
# and `declare -g`ing each KEY as a real global variable - matching
# exactly how the equivalent lib/*.sh function already behaves today
# (parse_cnmt/parse_nacp/parse_tik/nca_section_info etc. all set plain,
# non-local globals for the caller to read immediately after the call,
# never their own local scope), so callers see the identical variable
# either way.
#
# Captures the command's output via a PLAIN command substitution first,
# NOT `while read ... done < <(...)` - a process substitution is not a
# pipeline, so $?/PIPESTATUS after the while loop reflects the loop/read
# machinery, never the substituted command's own real exit status
# (confirmed directly: a command returning 3 with this piped straight
# into `done < <(...)` left the wrapper itself exiting 0). This is the
# same *shape* of subshell-exit-status gotcha lib/bktr.sh's own
# _bktr_parse_bucket0_subsections comment already documents hitting and
# fixing the same way - capture first, iterate over the captured text
# second, so a failure surfaces as a real, checkable nonzero return here
# instead of silently looking like success.
read_kv_into_vars() {
    local output rc line key value
    output="$("$@")"
    rc=$?
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        key="${line%%=*}"
        value="${line#*=}"
        declare -g "$key=$value"
    done <<< "$output"
    return "$rc"
}

# op_parse_cnmt <path.cnmt>
# Sets the same CNMT_* globals parse_cnmt (lib/binfmt.sh) does, via
# either that function directly (--pure) or `smtool cnmt-info` (default).
op_parse_cnmt() {
    if [ "$PURE" -eq 1 ]; then
        parse_cnmt "$1"
    else
        read_kv_into_vars "$SMTOOL" cnmt-info "$1"
    fi
}

# op_parse_nacp <control.nacp>
# Sets NACP_NAME/NACP_DISPLAY_VERSION, same contract as parse_nacp.
op_parse_nacp() {
    if [ "$PURE" -eq 1 ]; then
        parse_nacp "$1"
    else
        read_kv_into_vars "$SMTOOL" nacp-info "$1"
    fi
}

# op_parse_tik <path.tik>
# Sets TIK_TITLEKEY/TIK_RIGHTS_ID, same contract as parse_tik.
op_parse_tik() {
    if [ "$PURE" -eq 1 ]; then
        parse_tik "$1"
    else
        read_kv_into_vars "$SMTOOL" tik-info "$1"
    fi
}

# op_pfs0_read_entries <pfs0_file>
# Prints "<name> <offset> <size>" lines, same contract as
# _pfs0_read_entries.
op_pfs0_read_entries() {
    if [ "$PURE" -eq 1 ]; then
        _pfs0_read_entries "$1"
    else
        "$SMTOOL" pfs0-list "$1"
    fi
}

# op_pfs0_extract <pfs0_file> <entry_name> <out_path>
op_pfs0_extract() {
    if [ "$PURE" -eq 1 ]; then
        pfs0_extract "$1" "$2" "$3"
    else
        "$SMTOOL" pfs0-extract "$1" "$2" "$3"
    fi
}

# op_pfs0_extract_all <pfs0_file> <out_dir>
op_pfs0_extract_all() {
    if [ "$PURE" -eq 1 ]; then
        pfs0_extract_all "$1" "$2"
    else
        "$SMTOOL" pfs0-extract-all "$1" "$2"
    fi
}

# op_hfs0_data_off <hfs0_file> <header_offset>
op_hfs0_data_off() {
    if [ "$PURE" -eq 1 ]; then
        _hfs0_data_off "$1" "$2"
    else
        "$SMTOOL" hfs0-data-off "$1" "$2"
    fi
}

# op_hfs0_read_entries <hfs0_file> <header_offset>
op_hfs0_read_entries() {
    if [ "$PURE" -eq 1 ]; then
        _hfs0_read_entries "$1" "$2"
    else
        "$SMTOOL" hfs0-list "$1" "$2"
    fi
}

# op_hfs0_extract_all <hfs0_file> <header_offset> <out_dir>
op_hfs0_extract_all() {
    if [ "$PURE" -eq 1 ]; then
        hfs0_extract_all "$1" "$2" "$3"
    else
        "$SMTOOL" hfs0-extract-all "$1" "$2" "$3"
    fi
}

# op_nca_rights_id <nca_path>
# Echoes the NCA's RightsId, or empty for standard crypto - same
# contract as nca_rights_id (lib/nca_header.sh). Uses $KEYS directly
# (set by CLI arg parsing further down) rather than taking it as a
# parameter, matching how nca_rights_id itself is already called
# everywhere in this file (always with "$KEYS", never a different key
# file per call site).
op_nca_rights_id() {
    if [ "$PURE" -eq 1 ]; then
        nca_rights_id "$1" "$KEYS"
    else
        "$SMTOOL" nca-rights-id "$1" --keys "$KEYS"
    fi
}

# op_nca_crypto_type <nca_path>
op_nca_crypto_type() {
    if [ "$PURE" -eq 1 ]; then
        nca_crypto_type "$1" "$KEYS"
    else
        "$SMTOOL" nca-crypto-type "$1" --keys "$KEYS"
    fi
}

# op_nca_content_key_standard <nca_path>
op_nca_content_key_standard() {
    if [ "$PURE" -eq 1 ]; then
        nca_content_key_standard "$1" "$KEYS"
    else
        "$SMTOOL" nca-content-key-standard "$1" --keys "$KEYS"
    fi
}

# op_nca_content_key_titlekey <titlekey_hex> <key_generation>
op_nca_content_key_titlekey() {
    if [ "$PURE" -eq 1 ]; then
        nca_content_key_titlekey "$1" "$2" "$KEYS"
    else
        "$SMTOOL" nca-content-key-titlekey "$1" "$2" --keys "$KEYS"
    fi
}

# op_nca_section_info <nca_path> <section_num>
# Sets the same NCA_SECTION_* globals nca_section_info (lib/nca_content.sh)
# does.
op_nca_section_info() {
    if [ "$PURE" -eq 1 ]; then
        nca_section_info "$1" "$KEYS" "$2"
    else
        read_kv_into_vars "$SMTOOL" nca-section-info "$1" --keys "$KEYS" --section "$2"
    fi
}

# op_nca_ctr_decrypt_section <nca_path> <key_hex> <ctr_hex> <byte_offset> <byte_size> <out_path>
# Same contract as nca_ctr_decrypt_section (lib/nca_content.sh) - decrypts
# byte_size bytes at byte_offset using AES-128-CTR with the given
# already-derived key/initial-counter, writing plaintext to out_path.
op_nca_ctr_decrypt_section() {
    if [ "$PURE" -eq 1 ]; then
        nca_ctr_decrypt_section "$1" "$2" "$3" "$4" "$5" "$6"
    else
        "$SMTOOL" decrypt-section "$1" --key-hex "$2" --ctr "$3" --offset "$4" --size "$5" -o "$6"
    fi
}

# op_nca_hierarchical_sha256_data_layer <nca_path> <section_num>
# Echoes "<data_layer_offset> <data_layer_size>", same contract as
# nca_hierarchical_sha256_data_layer. The compiled path needs the NCA's
# header decrypted first (bin/smtool's own design: decrypt once, read
# fields from the result - see nca-header-decrypt's own comment) - done
# here via a throwaway temp file rather than exposing that as a separate
# step to callers, since every other op_* wrapper's contract is "just
# give me the field", not "manage your own decrypted-header lifetime".
op_nca_hierarchical_sha256_data_layer() {
    if [ "$PURE" -eq 1 ]; then
        nca_hierarchical_sha256_data_layer "$1" "$KEYS" "$2"
    else
        local hdr_tmp
        hdr_tmp="$(mktemp)"
        "$SMTOOL" nca-header-decrypt "$1" --keys "$KEYS" -o "$hdr_tmp" || { rm -f "$hdr_tmp"; return 1; }
        "$SMTOOL" nca-hierarchical-sha256-layer "$hdr_tmp" --section "$2"
        local rc=$?
        rm -f "$hdr_tmp"
        return $rc
    fi
}

# op_nca_hierarchical_integrity_data_layer <nca_path> <section_num>
# Same idea as op_nca_hierarchical_sha256_data_layer, for the IVFC/
# HierarchicalIntegrity shape (nca_hierarchical_integrity_data_layer).
op_nca_hierarchical_integrity_data_layer() {
    if [ "$PURE" -eq 1 ]; then
        nca_hierarchical_integrity_data_layer "$1" "$KEYS" "$2"
    else
        local hdr_tmp
        hdr_tmp="$(mktemp)"
        "$SMTOOL" nca-header-decrypt "$1" --keys "$KEYS" -o "$hdr_tmp" || { rm -f "$hdr_tmp"; return 1; }
        "$SMTOOL" nca-hierarchical-integrity-layer "$hdr_tmp" --section "$2"
        local rc=$?
        rm -f "$hdr_tmp"
        return $rc
    fi
}

# op_bktr_reconstruct <update_nca> <update_key_hex> <update_section_num> <base_romfs_decrypted_path> <out_path>
# Same contract as bktr_reconstruct (lib/bktr.sh) - reconstructs the
# update's full virtual romfs by walking the relocation/subsection
# bucket-tree. update_nca/update_section_num identify the update's own
# Program NCA and which section is the BKTR-delta romfs;
# base_romfs_decrypted_path must be the base Program NCA's own romfs
# SECTION already decrypted to plaintext (same contract as the bash
# function - see that file's own header comment).
op_bktr_reconstruct() {
    if [ "$PURE" -eq 1 ]; then
        bktr_reconstruct "$1" "$KEYS" "$2" "$3" "$4" "$5"
    else
        "$SMTOOL" bktr-reconstruct "$1" --keys "$KEYS" --key-hex "$2" --section "$3" --base-romfs "$4" -o "$5"
    fi
}

# op_romfs_extract <romfs_file> <entry_name> <out_path>
op_romfs_extract() {
    if [ "$PURE" -eq 1 ]; then
        romfs_extract "$1" "$2" "$3"
    else
        "$SMTOOL" romfs-extract "$1" "$2" "$3"
    fi
}

# op_romfs_extract_all <romfs_file> <out_dir>
op_romfs_extract_all() {
    if [ "$PURE" -eq 1 ]; then
        romfs_extract_all "$1" "$2"
    else
        "$SMTOOL" romfs-extract-all "$1" "$2"
    fi
}

# op_nca_build_meta <out_nca> <title_id_hex> <title_version_decimal>
#   <program_nca_or_empty> <control_nca_or_empty> <legal_nca_or_empty>
#   <data_nca_or_empty> <digest_hex_or_empty>
# Same contract as nca_build_meta (lib/nca_build.sh) - builds a complete
# Meta NCA. Pass empty string for any NCA path that isn't present, and
# empty digest_hex for the first (draft) pass.
op_nca_build_meta() {
    if [ "$PURE" -eq 1 ]; then
        nca_build_meta "$1" "$KEYS" "$2" "$3" "$4" "$5" "$6" "$7" "$8"
    else
        local -a smtool_args=("$1" "$2" "$3" --keys "$KEYS")
        [ -n "$4" ] && smtool_args+=(--program "$4")
        [ -n "$5" ] && smtool_args+=(--control "$5")
        [ -n "$6" ] && smtool_args+=(--legal "$6")
        [ -n "$7" ] && smtool_args+=(--data "$7")
        [ -n "$8" ] && smtool_args+=(--digest "$8")
        "$SMTOOL" build-meta-nca "${smtool_args[@]}"
    fi
}

# op_nca_build_program <out_nca> <title_id_hex> <exefs_files_array_name> <romfs_dir>
# Same contract as nca_build_program (lib/nca_build.sh) - exefs_files_array_name
# is the NAME of an already-populated bash array variable (nameref, same
# convention nca_build_program itself uses), in the exefs' own original
# container order.
op_nca_build_program() {
    local out_nca="$1" title_id_hex="$2" exefs_array_name="$3" romfs_dir="$4"
    if [ "$PURE" -eq 1 ]; then
        nca_build_program "$out_nca" "$KEYS" "$title_id_hex" "$exefs_array_name" "$romfs_dir"
    else
        local -n _exefs_files_ref="$exefs_array_name"
        local -a smtool_args=("$out_nca" "$title_id_hex" --keys "$KEYS" --romfs-dir "$romfs_dir")
        local f
        for f in "${_exefs_files_ref[@]}"; do
            smtool_args+=(--exefs "$f")
        done
        "$SMTOOL" build-program-nca "${smtool_args[@]}"
    fi
}

# extract_nsp <nsp_path> <out_dir>
# Splits an NSP (a plain, unencrypted PFS0 container) into its component
# NCA/tik/cert files - the pure-bash replacement for `nstool -x <out_dir>
# <nsp_path>`. No decryption needed at this level.
extract_nsp() {
    op_pfs0_extract_all "$1" "$2"
}

# is_name_garbled <name>
# True (0) if a NACP-derived game name is empty, OR not valid UTF-8 -
# both cases mean the dump's own NACP name table is corrupted/truncated,
# not that this project's own NACP parser did anything wrong (confirmed
# against a real dump whose name field decoded to a single stray
# non-UTF-8 byte, byte-for-byte identical to nstool's own extraction of
# the same NCA - the corruption is in the file, not the read). Checked
# via `iconv -f utf-8 -t utf-8`, which correctly distinguishes real
# corruption from a legitimate accented/CJK name - a printable-ASCII-only
# check would wrongly flag every non-English game name as "garbled" too.
is_name_garbled() {
    local name="$1"
    [ -z "$name" ] && return 0
    printf '%s' "$name" | iconv -f utf-8 -t utf-8 >/dev/null 2>&1
    [ $? -ne 0 ]
}

# xci_split_to_nsps <xci_path> <work_dir> <out_var_name>
# Splits an XCI (gamecard dump) into one synthetic .nsp per title found in
# its "secure" HFS0 partition, writing paths to the array named by
# out_var_name (bash has no way to return an array directly). Everything
# downstream (classify_nsp, extract_nsp, ...) treats each synthetic NSP
# exactly like a real one - no XCI-awareness needed past this function.
#
# An XCI's card image holds up to five HFS0 partitions - root (a small
# index HFS0 whose entries just point at the other four), update (a
# SYSTEM firmware bundle, unrelated to any per-title update/Patch - not
# read here), normal/logo (icon/branding assets, not game content - not
# read here), and secure (every real title's own NCAs, flattened
# together with no other file-level grouping). A cartridge can legitimately
# carry more than one independent title's NCAs side by side in one secure
# partition (confirmed against a real dump: two separate Application-type
# cnmts under two different title IDs, not a base+update pair for the same
# game - a Patch cnmt is equally possible here in principle, just not seen
# in any sample available while building this), so this function can't
# assume "one secure partition = one title" the way a real NSP always is.
# Instead it finds every *.cnmt.nca in the secure partition, parses each
# one's own cnmt to learn exactly which sibling NCAs belong to IT (the
# same Program/Control/LegalInformation/Data content-ID fields
# parse_cnmt already extracts for every other input path), and packs one
# synthetic NSP per Meta NCA containing just that title's own files - so a
# multi-title cartridge still classifies and groups correctly downstream.
#
# XCI card content has never been seen using titlekey/RightsId crypto in
# any real dump checked while building this (no .tik/.cert anywhere on the
# card - a physical cartridge has no eShop ticket to carry), so no ticket
# handling is attempted here; a titlekey-crypto NCA on the card would just
# fail downstream the same way one would from a malformed NSP, not
# silently mishandled.
xci_split_to_nsps() {
    local xci_path="$1" work_dir="$2" out_var_name="$3"

    # Each XCI gets its own scratch subdirectory. Every name below
    # (xci_secure/, xci_<n>.cnmt, xci_<n>.nsp) restarts at 1 per call, so
    # with a shared work_dir a second XCI in the same batch overwrote the
    # first one's synthetic NSPs - whose paths the caller had already
    # queued - and mixed both cards' NCAs in one secure/ folder.
    work_dir="$(mktemp -d "$work_dir/xci.XXXXXX")" || return 1

    local header_hex
    header_hex="$(dd if="$xci_path" bs=1 skip=$((0x100)) count=4 2>/dev/null | xxd -p | tr -d '\n')"
    [ "$header_hex" = "48454144" ] || { echo "xci_split_to_nsps: not an XCI (bad HEAD magic) in $xci_path" >&2; return 1; }

    # PartitionFsHeaderAddress (u64 at 0x130) - absolute offset of the root
    # HFS0 header. Read as hex text and byte-reversed the same way every
    # other little-endian field in this project is (see lib/pfs0.sh's
    # _pfs0_reverse_hex) rather than trusting dd's own count=/skip= with a
    # literal, which silently misparses a bash 0x... literal (see
    # lib/romfs.sh's header-read bug in README's "Reduce dependency on
    # vendored tools, sixth piece").
    local root_off_hex root_off
    root_off_hex="$(dd if="$xci_path" bs=1 skip=$((0x130)) count=8 2>/dev/null | xxd -p | tr -d '\n')"
    root_off="$((16#$(_pfs0_reverse_hex "$root_off_hex")))"

    local root_dir="$work_dir/xci_root"
    mkdir -p "$root_dir"
    local root_data_off
    root_data_off="$(op_hfs0_data_off "$xci_path" "$root_off")" || return 1

    local secure_off="" name off size
    while read -r name off size; do
        [ "$name" = "secure" ] && secure_off=$(( root_data_off + off ))
    done < <(op_hfs0_read_entries "$xci_path" "$root_off")
    [ -n "$secure_off" ] || { echo "xci_split_to_nsps: no 'secure' partition found in $xci_path" >&2; return 1; }

    local secure_dir="$work_dir/xci_secure"
    op_hfs0_extract_all "$xci_path" "$secure_off" "$secure_dir" || return 1

    local -a synthetic_nsps=()
    local meta_nca title_tag=0
    for meta_nca in "$secure_dir"/*.cnmt.nca; do
        [ -e "$meta_nca" ] || continue
        title_tag=$((title_tag + 1))

        local cnmt_file="$work_dir/xci_${title_tag}.cnmt"
        extract_cnmt_from_meta_nca "$meta_nca" "$cnmt_file" || { echo "  Skipping $meta_nca (cnmt extraction failed)" >&2; continue; }
        op_parse_cnmt "$cnmt_file"

        local -a title_files=("$meta_nca")
        local content_id
        for content_id in "$CNMT_PROGRAM_ID" "$CNMT_CONTROL_ID" "$CNMT_LEGALINFORMATION_ID" "$CNMT_DATA_ID"; do
            [ -n "$content_id" ] || continue
            [ -f "$secure_dir/$content_id.nca" ] && title_files+=("$secure_dir/$content_id.nca")
        done

        local synthetic_nsp="$work_dir/xci_${title_tag}.nsp"
        pfs0_pack "$synthetic_nsp" "${title_files[@]}"
        synthetic_nsps+=("$synthetic_nsp")
    done
    # The synthetic NSPs hold copies of everything needed from the
    # extracted partition, so drop it now: with per-XCI scratch dirs, a
    # batch would otherwise keep every card's full secure partition on
    # disk twice until exit.
    rm -rf "$secure_dir"
    [ "${#synthetic_nsps[@]}" -gt 0 ] || { echo "xci_split_to_nsps: no *.cnmt.nca found in $xci_path's secure partition" >&2; return 1; }

    local -n out_ref="$out_var_name"
    out_ref=("${synthetic_nsps[@]}")
}

# extract_cnmt_from_meta_nca <meta_nca_path> <out_path>
# Decrypts a Meta NCA's PartitionFs section (standard crypto - every real
# Meta NCA seen so far has no RightsId, confirmed across every base/
# update/DLC Meta NCA in this project's test titles) and extracts its
# single .cnmt file to out_path - the pure-bash replacement for `nstool -t
# nca -x <dir> <meta_nca_path>` at this project's cnmt-reading call sites.
# Does NOT handle a titlekey-crypto Meta NCA (would need parse_tik +
# nca_content_key_titlekey instead of nca_content_key_standard) since none
# has ever been seen in practice - fails loudly via nca_rights_id's
# nonempty result rather than silently guessing.
extract_cnmt_from_meta_nca() {
    local meta_nca="$1" out_path="$2"
    local rights_id
    rights_id="$(op_nca_rights_id "$meta_nca")"
    [ -z "$rights_id" ] || { echo "extract_cnmt_from_meta_nca: $meta_nca is titlekey-crypto (RightsId $rights_id) - unsupported, no Meta NCA like this has been seen before" >&2; return 1; }

    op_nca_section_info "$meta_nca" 0
    local key section_bin data_off data_size
    key="$(op_nca_content_key_standard "$meta_nca")" || return 1
    section_bin="$(mktemp)"
    op_nca_ctr_decrypt_section "$meta_nca" "$key" "$NCA_SECTION_CTR" "$NCA_SECTION_OFFSET" "$NCA_SECTION_SIZE" "$section_bin" || { rm -f "$section_bin"; return 1; }
    read -r data_off data_size <<< "$(op_nca_hierarchical_sha256_data_layer "$meta_nca" 0)"

    local pfs0_bin="$section_bin.pfs0"
    tail -c +$((data_off + 1)) "$section_bin" | head -c "$data_size" > "$pfs0_bin"
    rm -f "$section_bin"

    local name off size
    while read -r name off size; do
        if [[ "$name" == *.cnmt ]]; then
            op_pfs0_extract "$pfs0_bin" "$name" "$out_path"
            rm -f "$pfs0_bin"
            return 0
        fi
    done < <(op_pfs0_read_entries "$pfs0_bin")
    rm -f "$pfs0_bin"
    echo "extract_cnmt_from_meta_nca: no .cnmt entry found in $meta_nca" >&2
    return 1
}

# extract_nacp_from_control_nca <control_nca_path> <out_path>
# Decrypts a Control NCA's RomFs section (standard crypto - same as every
# other content NCA this project reads without a ticket) and extracts its
# control.nacp file to out_path - the pure-bash replacement for `nstool -x
# <dir> <control_nca_path>` at this project's one remaining nstool call
# site. Uses lib/romfs.sh's flat-lookup RomFs reader, which only searches
# the root directory - fine here, since every real Control NCA's RomFs
# seen so far has every file (icons + control.nacp) directly in the root,
# no subdirectories.
extract_nacp_from_control_nca() {
    local control_nca="$1" out_path="$2"
    local rights_id
    rights_id="$(op_nca_rights_id "$control_nca")"
    [ -z "$rights_id" ] || { echo "extract_nacp_from_control_nca: $control_nca is titlekey-crypto (RightsId $rights_id) - unsupported, no Control NCA like this has been seen before" >&2; return 1; }

    op_nca_section_info "$control_nca" 0
    local key section_bin data_off data_size
    key="$(op_nca_content_key_standard "$control_nca")" || return 1
    section_bin="$(mktemp)"
    op_nca_ctr_decrypt_section "$control_nca" "$key" "$NCA_SECTION_CTR" "$NCA_SECTION_OFFSET" "$NCA_SECTION_SIZE" "$section_bin" || { rm -f "$section_bin"; return 1; }
    read -r data_off data_size <<< "$(op_nca_hierarchical_integrity_data_layer "$control_nca" 0)"

    local romfs_bin="$section_bin.romfs"
    tail -c +$((data_off + 1)) "$section_bin" | head -c "$data_size" > "$romfs_bin"
    rm -f "$section_bin"

    op_romfs_extract "$romfs_bin" "control.nacp" "$out_path"
    local rc=$?
    rm -f "$romfs_bin"
    return $rc
}

