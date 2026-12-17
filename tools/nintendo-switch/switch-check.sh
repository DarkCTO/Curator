#!/usr/bin/env bash
# switch-check.sh - show everything inside a Nintendo Switch file (NSP, NSZ,
# XCI, XCZ): its titles (name, version, required firmware, contents), its
# tickets, and every NCA with its sections and the files in them. Flags
# problems: missing contents, missing tickets or keys, personalized
# tickets, damaged headers, a truncated gamecard image, and with -V any
# NCA whose SHA-256 doesn't match its name and content record.
#
# Inspired by NxFileViewer (https://github.com/Myster-Tee/NxFileViewer),
# reimplemented here (NxFileViewer itself is not used). Nothing is
# extracted: NCA headers and the needed parts of their sections are read
# in place.
#
# Usage: switch-check.sh [-k prod.keys] [-V] [--files] [-c <entry>]
#                        [--components] [--pure-bash] <file-or-dir> ...
#   -V            verify each NCA's SHA-256 against its name and its
#                 content record (reads the whole file; NCZs are
#                 decompressed on the fly)
#   --files       list the files inside RomFS sections too (PartitionFS
#                 sections and the Control NCA are always listed)
#   -c <entry>    show only one entry of the file (an NCA, ticket, ...),
#                 with its RomFS files
#   --components  print the file's entries as machine-readable lines,
#                 "COMPONENT<TAB>name<TAB>size<TAB>description" (for menus)
#
# Two implementations of the decrypting parts, like the other Switch
# tools: by default bin/smtool (nca-header, nca-read); with --pure-bash
# (alias --pure) lib/ncz.sh (bash + dd + xxd + openssl). Both give the
# same report. The engine is shared with switch-scan.sh (lib/check_ops.sh).
# Directories are checked one level deep. Exit status: 0 no problems,
# 2 problems found, 1 a file couldn't be read.
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TMPDIR="$SCRIPT_DIR/tmp"
mkdir -p "$TMPDIR"

source "$SCRIPT_DIR/lib/binfmt.sh"
source "$SCRIPT_DIR/lib/nca_header.sh"
source "$SCRIPT_DIR/lib/nca_content.sh"
source "$SCRIPT_DIR/lib/bktr.sh"
source "$SCRIPT_DIR/lib/ncz.sh"
source "$SCRIPT_DIR/lib/nsz_ops.sh"
source "$SCRIPT_DIR/lib/check_ops.sh"

SMTOOL="$SCRIPT_DIR/bin/smtool"
KEYS="$HOME/.switch/prod.keys"
PURE=0
VERIFY=0
FILES=0
ONLY=""
COMPONENTS=0
INPUTS=()

usage() {
    sed -n '/^# Usage:/,/^#   --components/p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -k) KEYS="$2"; shift 2 ;;
        -V) VERIFY=1; shift ;;
        --files) FILES=1; shift ;;
        -c) ONLY="$2"; shift 2 ;;
        --components) COMPONENTS=1; shift ;;
        --pure|--pure-bash) PURE=1; shift ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) INPUTS+=("$1"); shift ;;
    esac
done
[ "${#INPUTS[@]}" -gt 0 ] || usage
[ -f "$KEYS" ] || { echo "Keys file not found: $KEYS" >&2; exit 1; }
for t in xxd sha256sum; do command -v "$t" >/dev/null || { echo "$t not found in PATH" >&2; exit 1; }; done
if [ "$PURE" -eq 1 ]; then
    command -v openssl >/dev/null || { echo "openssl not found in PATH (needed by --pure-bash)" >&2; exit 1; }
elif [ ! -x "$SMTOOL" ] || ! { "$SMTOOL" 2>&1 || true; } | grep -q "nca-read"; then
    echo "$SMTOOL is missing or too old (no nca-read) - build it with 'make -C $SCRIPT_DIR/src/smtool'," >&2
    echo "or pass --pure-bash to use the slower bash implementation." >&2
    exit 1
fi
trap chk_cleanup EXIT

# ---------------------------------------------------------------- output helpers

PROBLEMS=()
problem() { PROBLEMS+=("$1"); }
# kv <indent> <label> <value> - an aligned "label  value" line.
kv() { printf '%*s%-18s %s\n' "$1" '' "$2" "$3"; }

hash_name() {
    case "$1" in
        0) echo Auto ;; 1) echo None ;; 2) echo HierarchicalSha256 ;; 3) echo HierarchicalIntegrity ;;
        4) echo AutoSha3 ;; 5) echo HierarchicalSha3256 ;; 6) echo HierarchicalIntegritySha3 ;;
        *) echo "Unknown($1)" ;;
    esac
}
crypt_name() {
    case "$1" in
        0) echo Auto ;; 1) echo None ;; 2) echo AES-XTS ;; 3) echo AES-CTR ;; 4) echo AES-CTR-EX ;;
        5) echo "AES-CTR (skip layer hash)" ;; 6) echo "AES-CTR-EX (skip layer hash)" ;;
        *) echo "Unknown($1)" ;;
    esac
}

# The content hashes found by -V, by content ID (first 32 hex of SHA-256
# is the ID; the full hash is compared with the content record).
declare -A HASHES=()

# ---------------------------------------------------------------- tickets

ticket_report() {
    local off="$1" size="$2" name="$3" hex sig sig_size body issuer tkt mk rid prop
    hex="$(_ncz_read_hex "$CHK_FILE" "$off" $(( size < 0x400 ? size : 0x400 )))"
    _hle sig "$hex" 0 4
    case "$sig" in
        65536|65539) sig_size=$((0x200)) ;;
        65537|65540) sig_size=$((0x100)) ;;
        65538|65541) sig_size=$((0x3C)) ;;
        *) echo "  $name"; kv 4 "Problem" "unknown signature type $sig"; problem "$name: unknown ticket signature type"; return ;;
    esac
    body=$(( (4 + sig_size + 0x3F) & ~0x3F ))
    _htext issuer "${hex:$(( body * 2 )):128}"
    _hle tkt "$hex" $(( body + 0x141 )) 1
    _hle mk "$hex" $(( body + 0x145 )) 1
    [ "$mk" -gt 0 ] && mk=$(( mk - 1 ))   # stored like the NCA's key generation field
    rid="${hex:$(( (body + 0x160) * 2 )):32}"
    echo "  $name"
    kv 4 "Rights ID" "$rid"
    kv 4 "Title ID" "${rid:0:16}"
    kv 4 "Key generation" "$mk (firmware $(chk_keygen_fw "$mk")+)"
    if [ "$tkt" -eq 0 ]; then
        kv 4 "Type" "common"
    else
        kv 4 "Type" "personalized (tied to one console: the title key can't be used here)"
        problem "$name: personalized ticket - its title key only works on the console it was bought on"
    fi
    if [ "${hex:$(( (body + 0x40) * 2 )):32}" = "00000000000000000000000000000000" ]; then
        kv 4 "Title key" "empty"; problem "$name: the ticket's title key is empty"
    else
        kv 4 "Title key" "present"
    fi
    kv 4 "Issuer" "$issuer"
}

# ---------------------------------------------------------------- NCAs

# fs_files_report <nca_off> <i> <indent> <romfs 0|1> - the files of section i.
fs_files_report() {
    local off="$1" i="$2" ind="$3" romfs="$4" f s n line total=0 cnt=0
    if ! chk_fs_readable; then
        if [ "$FS_CRYPT" -eq 4 ] && [ "$FS_BKTR" -eq 1 ]; then printf '%*s%s\n' "$ind" '' "(update patch data: readable only together with the base game)"
        elif [ "$FS_COMPRESSED" -eq 1 ]; then printf '%*s%s\n' "$ind" '' "(compressed section: contents not listed)"
        elif [ "$FS_SPARSE" -eq 1 ]; then printf '%*s%s\n' "$ind" '' "(sparse section: contents not listed)"
        fi
        return 0
    fi
    chk_fs_data "$i" || { printf '%*s%s\n' "$ind" '' "(unknown hash layout: contents not listed)"; return 0; }
    if [ "$FS_TYPE" -eq 1 ]; then
        if chk_pfs0_files "$off" "$i"; then
            for f in "${PFS_FILES[@]+"${PFS_FILES[@]}"}"; do
                _hsize s "${f%% *}"; printf '%*s%-40s %s\n' "$ind" '' "${f#* }" "$s"
            done
        else
            printf '%*s%s\n' "$ind" '' "(could not read the PartitionFS)"
            problem "$CUR_NCA: section $i: could not read its PartitionFS (damaged, or wrong title key)"
        fi
    elif [ "$romfs" -eq 1 ]; then
        if chk_romfs_open "$off" "$i"; then
            chk_romfs_list
            for line in "${RFS_LIST[@]+"${RFS_LIST[@]}"}"; do
                n="${line%%	*}"; total=$(( total + n )); cnt=$(( cnt + 1 ))
                _hsize s "$n"; printf '%*s%-40s %s\n' "$ind" '' "${line#*	}" "$s"
            done
            _hsize s "$total"; printf '%*s%s\n' "$ind" '' "$cnt files, $s"
        else
            printf '%*s%s\n' "$ind" '' "(could not read the RomFS)"
            problem "$CUR_NCA: section $i: could not read its RomFS (damaged, or wrong title key)"
        fi
    else
        printf '%*s%s\n' "$ind" '' "(RomFS: use --files to list its files)"
    fi
}

# nca_report <off> <size> <name> <romfs_files 0|1>
nca_report() {
    local off="$1" size="$2" name="$3" romfs="$4" ncz=0 t mk k1 k2 kaek kind rid tk
    local v x s line i want got hdrsize magic blk ns ctype
    CUR_NCA="$name"
    [[ "$name" == *.ncz ]] && ncz=1
    if ! op_nca_header "$CHK_FILE" "$off"; then
        echo "  $name"; kv 4 "Problem" "could not read the header"
        problem "$name: could not read the NCA header"; return
    fi
    _hle ctype "$CHK_HDR" $((0x205)) 1
    _hsize s "$size"
    if [ "$CHK_HDR_OK" -ne 1 ]; then
        echo "  $name  $s"
        kv 4 "Header" "doesn't decrypt to an NCA3 header (wrong header_key, or damaged)"
        problem "$name: the NCA header doesn't decrypt (wrong header_key, or damaged)"; return
    fi
    echo "  $name  $(chk_nca_type_name "$ctype")  $s"
    [ "$ctype" -eq 2 ] && romfs=1     # a Control NCA's RomFS is small: always listed
    _hle hdrsize "$CHK_HDR" $((0x208)) 8
    if [ "$ncz" -eq 1 ]; then
        _hle ns "$(_ncz_read_hex "$CHK_FILE" $(( off + 0x4008 )) 8)" 0 8
        blk="solid"
        [ "$(_ncz_read_hex "$CHK_FILE" $(( off + 0x4010 + ns * 0x40 )) 8)" = "4e435a424c4f434b" ] && blk="block"
        _hsize x "$hdrsize"
        kv 4 "Stored as" "NCZ ($blk compression), $s of $x ($(( size * 100 / (hdrsize > 0 ? hdrsize : 1) ))%)"
    fi
    if [ "$CHK_HDR_PLAIN" -eq 1 ]; then kv 4 "Header" "in the clear (decrypted with switch-decrypt)"
    else kv 4 "Header" "encrypted (NCA3)"; fi
    _hle v "$CHK_HDR" $((0x204)) 1
    case "$v" in 0) x=Download ;; 1) x=Gamecard ;; *) x="Unknown($v)" ;; esac
    kv 4 "Distribution" "$x"
    _hbe x "$CHK_HDR" $((0x210)) 8; kv 4 "Title ID" "$x"
    _hle v "$CHK_HDR" $((0x21C)) 4
    kv 4 "SDK version" "$(( (v >> 24) & 255 )).$(( (v >> 16) & 255 )).$(( (v >> 8) & 255 )).$(( v & 255 ))"
    _hle k1 "$CHK_HDR" $((0x206)) 1; _hle k2 "$CHK_HDR" $((0x220)) 1
    mk=$(( k1 > k2 ? k1 : k2 )); [ "$mk" -gt 0 ] && mk=$(( mk - 1 ))
    _hle kaek "$CHK_HDR" $((0x207)) 1
    case "$kaek" in 0) kind=application ;; 1) kind=ocean ;; 2) kind=system ;; *) kind="unknown($kaek)" ;; esac
    kv 4 "Key generation" "$mk (firmware $(chk_keygen_fw "$mk")+)"
    rid="${CHK_HDR:$(( 0x230 * 2 )):32}"
    if [ "$rid" != "00000000000000000000000000000000" ]; then
        tk="${NCZ_TITLEKEYS[$rid]:-}"
        if [ -n "$tk" ]; then kv 4 "Encryption" "title key (rights ID $rid), ticket in this file"
        elif [ "$CHK_HDR_PLAIN" -eq 1 ]; then kv 4 "Encryption" "title key (rights ID $rid), no ticket in this file"
        else
            kv 4 "Encryption" "title key (rights ID $rid), NO TICKET in this file"
            problem "$name: no ticket for rights ID $rid - it can't be decrypted or installed without one"
        fi
        k1="titlekek_$(printf '%02x' "$mk")"
    else
        kv 4 "Encryption" "key area ($kind)"
        k1="key_area_key_${kind}_$(printf '%02x' "$mk")"
    fi
    if [ "$CHK_HDR_PLAIN" -eq 0 ] && [ -z "$(_ncz_key "$k1")" ]; then
        kv 4 "Keys" "missing $k1 in $(basename "$KEYS")"
        problem "$name: $k1 is missing from your keys file (keys older than this game?)"
    else
        kv 4 "Keys" "OK"
    fi
    if [ "$ncz" -eq 0 ] && [ "$hdrsize" -ne "$size" ]; then
        kv 4 "Size" "the header says $hdrsize bytes, the file holds $size"
        problem "$name: size mismatch (header $hdrsize, file $size) - truncated or damaged"
    fi
    # hash
    if [ "$VERIFY" -eq 1 ]; then
        if [ "$CHK_HDR_PLAIN" -eq 1 ]; then
            kv 4 "Hash" "not checked (decrypted: the hash matches once encrypted again)"
        else
            if [ "$ncz" -eq 1 ]; then got="$(op_ncz_decompress "$CHK_FILE" "$off" "$size" | sha256sum | cut -c1-64)"
            else got="$(_ncz_raw "$CHK_FILE" "$off" "$size" | sha256sum | cut -c1-64)"; fi
            HASHES[${name%%.*}]="$got"
            if [[ "${name%%.*}" =~ ^[0-9a-f]{32}$ ]]; then
                if [ "${got:0:32}" = "${name%%.*}" ]; then kv 4 "Hash" "OK (matches its name)"
                else kv 4 "Hash" "MISMATCH (SHA-256 $got)"; problem "$name: SHA-256 doesn't match its name - damaged"; fi
            else
                kv 4 "Hash" "$got (the name isn't a hash, nothing to compare)"
            fi
        fi
    fi
    # sections
    echo "    Sections"
    for (( i = 0; i < 4; i++ )); do
        chk_fs "$i"
        [ "$FS_PRESENT" -eq 1 ] || continue
        _hsize s "$FS_SIZE"
        if [ "$FS_TYPE" -eq 0 ]; then t=RomFS; elif [ "$FS_TYPE" -eq 1 ]; then t=PartitionFS; else t="Type($FS_TYPE)"; fi
        printf '      %d  %-12s %-22s %-11s at 0x%x, %s\n' "$i" "$t" "$(hash_name "$FS_HASH")" "$(crypt_name "$FS_CRYPT")" "$FS_OFF" "$s"
        x=""
        [ "$FS_CRYPT" -eq 4 ] && [ "$FS_BKTR" -eq 1 ] && x+="update patch (BKTR); "
        [ "$FS_SPARSE" -eq 1 ] && x+="sparse; "
        [ "$FS_COMPRESSED" -eq 1 ] && x+="compressed; "
        [ -n "$FS_TAG" ] && x+="decrypted with --compat (was $(crypt_name "$FS_TAG")); "
        want="${CHK_HDR:$(( (0x280 + i * 0x20) * 2 )):64}"
        got="$(printf '%s' "${CHK_HDR:$(( (0x400 + i * 0x200) * 2 )):1024}" | xxd -r -p | sha256sum | cut -c1-64)"
        if [ "$want" = "$got" ]; then x+="header hash OK"
        else x+="HEADER HASH MISMATCH"; problem "$name: section $i's fs header hash doesn't match - damaged or edited"; fi
        printf '         %s\n' "$x"
        if [ "$ncz" -eq 1 ]; then
            [ "$FS_OFF" -lt $((0x4000)) ] || { printf '         %s\n' "(inside the NCZ's compressed data: contents not listed)"; continue; }
        fi
        if [ "$ncz" -eq 0 ]; then fs_files_report "$off" "$i" 9 "$romfs"; fi
    done
}

# ---------------------------------------------------------------- titles

title_report() {
    local i="$1" c ctype id csize chash loc st s line n p l names="" same=1 first=""
    CNMT_HEX="${T_CNMT[i]}"; chk_parse_cnmt
    echo "  ${T_TYPE[i]}  ${T_TID[i]}  $(chk_version_label "${T_TYPE[i]}" "${T_VER[i]}")"
    if [ -n "${T_NACP[i]}" ]; then
        NACP_HEX="${T_NACP[i]}"; chk_parse_nacp
        kv 4 "Name" "$NP_NAME"
        [ -n "$NP_PUB" ] && kv 4 "Publisher" "$NP_PUB"
        [ -n "$NP_DVER" ] && kv 4 "Display version" "$NP_DVER"
    fi
    for line in "${CN_EXT[@]+"${CN_EXT[@]}"}"; do kv 4 "${line%%	*}" "${line#*	}"; done
    kv 4 "Meta NCA" "${T_META[i]}"
    echo "    Contents"
    for c in "${CN_CONTENTS[@]+"${CN_CONTENTS[@]}"}"; do
        read -r ctype id csize chash <<< "$c"
        _hsize s "$csize"
        if loc="$(chk_entry "$id.nca")"; then
            st="present"
            if [ "${loc#* }" -ne "$csize" ]; then st="SIZE DIFFERS (file holds ${loc#* } bytes)"; problem "$id.nca: size differs from its content record"; fi
        elif chk_entry "$id.ncz" >/dev/null; then st="present (NCZ)"
        elif [ "$ctype" = DeltaFragment ]; then st="not included (optional delta fragment)"
        else st="MISSING"; problem "${T_TYPE[i]} ${T_TID[i]}: $ctype content $id is missing"; fi
        if [ -n "${HASHES[$id]:-}" ]; then
            if [ "${HASHES[$id]}" = "$chash" ]; then st+=", record hash OK"
            else st+=", RECORD HASH MISMATCH"; problem "$id: SHA-256 doesn't match its content record"; fi
        fi
        printf '      %-17s %s  %-10s %s\n' "$ctype" "$id" "$s" "$st"
    done
    if [ -n "${T_NACP[i]}" ] && [ "${#NP_NAMES[@]}" -gt 0 ]; then
        for line in "${NP_NAMES[@]}"; do
            l="${line%%	*}"; n="${line#*	}"; n="${n%%	*}"
            names+="${names:+, }$l"
            if [ -z "$first" ]; then first="$n"; elif [ "$n" != "$first" ]; then same=0; fi
        done
        kv 4 "Languages" "$names"
        if [ "$same" -eq 0 ]; then
            for line in "${NP_NAMES[@]}"; do
                l="${line%%	*}"; n="${line#*	}"; p="${n#*	}"; n="${n%%	*}"
                printf '      %-22s %s%s\n' "$l" "$n" "${p:+ ($p)}"
            done
        fi
    fi
}

# ---------------------------------------------------------------- gamecard

xci_report() {
    local h="$CHK_XCI_HDR" v cs pkg end want line pname poff psize pcount s fw got
    echo "Gamecard"
    _hle v "$h" $((0x0D)) 1
    case "$v" in
        250) cs="1 GB" ;; 248) cs="2 GB" ;; 240) cs="4 GB" ;; 224) cs="8 GB" ;;
        225) cs="16 GB" ;; 226) cs="32 GB" ;; *) cs="unknown (0x$(printf '%02x' "$v"))" ;;
    esac
    kv 2 "Card size" "$cs"
    _hbe pkg "$h" $((0x10)) 8; kv 2 "Package ID" "$pkg"
    _hle end "$h" $((0x18)) 8
    want=$(( (end + 1) * 0x200 ))
    if [ "$CHK_FMT" = XCZ ]; then
        kv 2 "Image" "compressed (XCZ)"
    elif [ "$CHK_SIZE" -lt "$want" ]; then
        kv 2 "Image" "TRUNCATED: $CHK_SIZE bytes, the data runs to $want"
        problem "the gamecard image is truncated ($CHK_SIZE of $want bytes)"
    elif [ "$CHK_SIZE" -eq "$want" ]; then
        kv 2 "Image" "trimmed (ends with the data, $want bytes)"
    else
        kv 2 "Image" "full size ($CHK_SIZE bytes, data ends at $want)"
    fi
    if [ "$CHK_FMT" = XCI ]; then
        got="$(_ncz_raw "$CHK_FILE" "$NCZ_XCI_ROOT" "$NCZ_XCI_ROOT_SIZE" | sha256sum | cut -c1-64)"
        if [ "$got" = "$NCZ_XCI_ROOT_HASH" ]; then kv 2 "Root partition" "header hash OK"
        else kv 2 "Root partition" "HEADER HASH MISMATCH"; problem "the root partition header doesn't match the card header's hash"; fi
    fi
    fw="$(chk_firmware)"
    [ -n "$fw" ] && kv 2 "Firmware on card" "$fw"
    echo "  Partitions"
    for line in "${CHK_PARTS[@]+"${CHK_PARTS[@]}"}"; do
        read -r pname poff psize pcount <<< "$line"
        _hsize s "$psize"
        if [ "$pcount" -lt 0 ]; then printf '    %-8s %s, not a readable HFS0\n' "$pname" "$s"
        else printf '    %-8s %s, %d files\n' "$pname" "$s" "$pcount"; fi
    done
}

# ---------------------------------------------------------------- per file

# describe_entry <name> <off> - a one-line description for --components.
describe_entry() {
    local name="$1" off="$2" ct
    case "$name" in
        *.tik)  echo "Ticket" ;;
        *.cert) echo "Certificate" ;;
        *.xml)  echo "XML" ;;
        *.nca|*.ncz)
            if op_nca_header "$CHK_FILE" "$off" 2>/dev/null && [ "$CHK_HDR_OK" -eq 1 ]; then
                _hle ct "$CHK_HDR" $((0x205)) 1
                if [[ "$name" == *.ncz ]]; then echo "$(chk_nca_type_name "$ct") NCA (NCZ)"
                else echo "$(chk_nca_type_name "$ct") NCA"; fi
            else echo "NCA (header doesn't decrypt)"; fi ;;
        *) echo "File" ;;
    esac
}

check_file() {
    local f="$1" line off size name i s n_nca=0 n_tik=0 n_cert=0 other=() found=0
    PROBLEMS=(); HASHES=()
    if ! chk_open "$f"; then echo "$f: could not read it as a Switch file" >&2; return 1; fi
    _chk_tmp

    if [ "$COMPONENTS" -eq 1 ]; then
        for line in "${CHK_E[@]+"${CHK_E[@]}"}"; do
            read -r off size name <<< "$line"
            printf 'COMPONENT\t%s\t%s\t%s\n' "$name" "$size" "$(describe_entry "$name" "$off")"
        done
        return 0
    fi

    if [ -n "$ONLY" ]; then
        for line in "${CHK_E[@]+"${CHK_E[@]}"}"; do
            read -r off size name <<< "$line"
            [ "$name" = "$ONLY" ] || continue
            found=1
            echo "${f##*/}: $name"
            case "$name" in
                *.tik) ticket_report "$off" "$size" "$name" ;;
                *.nca|*.ncz)
                    nca_report "$off" "$size" "$name" 1
                    if [[ "$name" == *.cnmt.nca ]]; then
                        chk_titles 1
                        for (( i = 0; i < ${#T_TID[@]}; i++ )); do
                            [ "${T_META[i]}" = "$name" ] || continue
                            echo; echo "Title"; title_report "$i"
                        done
                    fi ;;
                *) _hsize s "$size"; echo "  $name  $s" ;;
            esac
        done
        [ "$found" -eq 1 ] || { echo "$f: no entry named $ONLY" >&2; return 1; }
        print_problems
        return 0
    fi

    _hsize s "$CHK_SIZE"
    echo "${f##*/}"
    kv 2 "Path" "$f"
    case "$CHK_FMT" in
        NSP) kv 2 "Format" "NSP (PFS0), $s, ${#CHK_E[@]} entries" ;;
        NSZ) kv 2 "Format" "NSZ (PFS0 with compressed NCAs), $s, ${#CHK_E[@]} entries" ;;
        XCI) kv 2 "Format" "XCI (gamecard image), $s, ${#CHK_E[@]} entries in the secure partition" ;;
        XCZ) kv 2 "Format" "XCZ (gamecard image with compressed NCAs), $s, ${#CHK_E[@]} entries in the secure partition" ;;
    esac
    echo

    case "$CHK_FMT" in XCI|XCZ) xci_report; echo ;; esac

    # NCAs first, so -V hashes are known when the content records are shown.
    local nca_out
    nca_out="$(
        for line in "${CHK_E[@]+"${CHK_E[@]}"}"; do
            read -r off size name <<< "$line"
            case "$name" in *.nca|*.ncz) nca_report "$off" "$size" "$name" "$FILES"; echo ;; esac
        done
        declare -p HASHES PROBLEMS | sed 's/^declare -\([aA]\)/declare -g\1/' > "$CHK_TMP/state"
    )"
    source "$CHK_TMP/state"

    echo "Titles"
    chk_titles 1
    for (( i = 0; i < ${#T_TID[@]}; i++ )); do title_report "$i"; echo; done
    [ "${#T_TID[@]}" -gt 0 ] || { echo "  (none found)"; echo; problem "no readable title (Meta NCA) in this file"; }
    for line in "${CHK_ERRORS[@]+"${CHK_ERRORS[@]}"}"; do problem "$line"; done

    echo "Tickets"
    for line in "${CHK_E[@]+"${CHK_E[@]}"}"; do
        read -r off size name <<< "$line"
        case "$name" in
            *.tik) ticket_report "$off" "$size" "$name"; n_tik=$(( n_tik + 1 )) ;;
            *.cert) n_cert=$(( n_cert + 1 )) ;;
            *.nca|*.ncz) n_nca=$(( n_nca + 1 )) ;;
            *) _hsize s "$size"; other+=("$name  $s") ;;
        esac
    done
    [ "$n_tik" -gt 0 ] || echo "  (none: fine for gamecard images and standard-crypto files)"
    [ "$n_cert" -eq 0 ] || kv 2 "Certificates" "$n_cert"
    echo

    echo "Content (NCAs)"
    printf '%s\n' "$nca_out"
    if [ "${#other[@]}" -gt 0 ]; then
        echo "Other files"
        printf '  %s\n' "${other[@]}"
        echo
    fi
    print_problems
}

print_problems() {
    if [ "${#PROBLEMS[@]}" -eq 0 ]; then
        echo "Status: OK, no problems found$([ "$VERIFY" -eq 1 ] && echo " (hashes verified)")"
    else
        echo "Status: ${#PROBLEMS[@]} problem(s)"
        printf '  - %s\n' "${PROBLEMS[@]}"
    fi
}

FILES_IN=()
for input in "${INPUTS[@]}"; do
    if [ -d "$input" ]; then
        while IFS= read -r -d '' f; do FILES_IN+=("$f"); done < <(find "$input" -maxdepth 1 -type f \
            \( -iname '*.nsp' -o -iname '*.nsz' -o -iname '*.xci' -o -iname '*.xcz' \) -print0 | sort -z)
    elif [ -f "$input" ]; then
        FILES_IN+=("$input")
    else
        echo "Input not found: $input" >&2; exit 1
    fi
done
[ "${#FILES_IN[@]}" -gt 0 ] || { echo "No .nsp/.nsz/.xci/.xcz files found" >&2; exit 1; }

rc=0; first=1
for f in "${FILES_IN[@]}"; do
    [ "$first" -eq 1 ] || { echo; echo "----------------------------------------------------------------"; echo; }
    first=0
    if ! check_file "$f"; then rc=1; continue; fi
    [ "${#PROBLEMS[@]}" -eq 0 ] || [ "$rc" -ne 0 ] || rc=2
done
exit "$rc"
