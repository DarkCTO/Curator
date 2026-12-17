# lib/crypt_ops.sh - the engine shared by switch-decrypt.sh and
# switch-encrypt.sh: op_nca_crypt dispatch (PURE=1: lib/ncz.sh's
# ncz_nca_crypt, else bin/smtool nca-decrypt / nca-encrypt), whole-file
# processing for NSP and XCI, input collection and the batch loop.
#
# Decrypting or encrypting never changes an NCA's size, so every file keeps
# its offset: a container is streamed once, copying the bytes between NCAs
# as is and transforming each NCA, and its PFS0/HFS0 headers stay valid
# untouched. In an XCI only the secure partition (the game) is processed;
# the others hold system firmware and are copied as is. Because the HFS0
# hashes cover each file's first 0x200 bytes (part of the NCA header), a
# decrypted XCI's hashes no longer match until it is encrypted again.
#
# The calling script sets SCRIPT_DIR, SMTOOL, KEYS, OUT_DIR, PURE,
# ENCRYPT (0/1), COMPAT (0/1), VERIFY, OVERWRITE and INPUTS, and sources
# lib/binfmt.sh, nca_header.sh, nca_content.sh, bktr.sh and ncz.sh first.

crypt_check_tools() {
    if [ "$PURE" -eq 1 ]; then
        local tool
        for tool in xxd openssl sha256sum; do
            command -v "$tool" >/dev/null || { echo "$tool not found in PATH (needed by --pure-bash)" >&2; exit 1; }
        done
    elif [ ! -x "$SMTOOL" ] || ! { "$SMTOOL" 2>&1 || true; } | grep -q "nca-decrypt"; then
        echo "$SMTOOL is missing or too old (no nca-decrypt) - build it with 'make -C $SCRIPT_DIR/src/smtool'" >&2
        echo "(needs gcc and the OpenSSL + zstd development headers), or pass --pure-bash to use the slower bash implementation." >&2
        exit 1
    fi
}

# op_nca_info <container> <offset> - sets NCA_PLAIN, NCA_MAGIC_OK,
# NCA_CONTENT_TYPE, NCA_MKEY_REV, NCA_KAEK_INDEX, NCA_RIGHTS_ID.
op_nca_info() {
    if [ "$PURE" -eq 1 ]; then
        ncz_header_reset
        ncz_header_load "$1" "$2" 1 && ncz_nca_basic_info
    else
        local out key value
        out="$("$SMTOOL" ncz-nca-info "$1" "$2" --keys "$KEYS")" || return 1
        while IFS='=' read -r key value; do
            case "$key" in NCA_*) printf -v "$key" '%s' "$value" ;; esac
        done <<< "$out"
    fi
}

# op_nca_crypt <container> <offset> <nca_size> <titlekey_or_empty> <encrypt 0|1>
# The NCA, decrypted or encrypted (COMPAT applies), to stdout.
op_nca_crypt() {
    if [ "$PURE" -eq 1 ]; then
        ncz_nca_crypt "$1" "$2" "$3" "$4" "$5" "$COMPAT"
    else
        local -a args=("$1" "$2" "$3" --keys "$KEYS")
        [ -n "$4" ] && args+=(--titlekey "$4")
        [ "$COMPAT" -eq 1 ] && args+=(--compat)
        if [ "$5" -eq 1 ]; then "$SMTOOL" nca-encrypt "${args[@]}"
        else "$SMTOOL" nca-decrypt "${args[@]}"; fi
    fi
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

# crypt_collect <in> - fills CRYPT_NCAS with "<abs_offset> <size> <name>
# <titlekey or ->" for every NCA to process (an NSP's, or an XCI's secure
# partition's), sorted by offset. Titlekeys come from the same
# container's tickets.
crypt_collect() {
    local in="$1" line name off size pdata
    local -a found=()
    case "${in,,}" in
        *.nsp) ncz_pfs0_open "$in" ;;
        *.xci)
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
    ncz_load_tickets "$in" "$NCZ_DATA_OFF"
    for line in "${NCZ_ENTRIES[@]+"${NCZ_ENTRIES[@]}"}"; do
        read -r name off size <<< "$line"
        [[ "$name" == *.nca ]] && found+=("$(( NCZ_DATA_OFF + off )) $size $name")
    done
    CRYPT_NCAS=()
    [ "${#found[@]}" -gt 0 ] || return 0
    while read -r off size name; do
        op_nca_info "$in" "$off" || return 1
        CRYPT_NCAS+=("$off $size $name ${NCZ_TITLEKEYS[$NCA_RIGHTS_ID]:--} $NCA_PLAIN $NCA_MAGIC_OK $NCA_RIGHTS_ID")
    done < <(printf '%s\n' "${found[@]}" | sort -n -k1,1)
}

# _crypt_hash_ok <name> <sha256_32hex> - an NCA's name is the first half of
# its own SHA-256; names that aren't hashes can't be checked (returns 0).
_crypt_hash_ok() {
    [[ "${1%%.*}" =~ ^[0-9a-f]{32}$ ]] || return 0
    [ "$2" = "${1%%.*}" ]
}

# crypt_file <in> <out> <tag> - decrypts or encrypts every NCA of <in>.
# Encrypting checks each NCA's hash against its name as it is written (a
# mismatch fails the file); decrypting with -V re-encrypts each NCA from
# the output and checks the same.
crypt_file() {
    local in="$1" out="$2" tag="$3" part="$2.part" line off size name tk plain magic rid
    local pos=0 total want hash done_n=0 bad=0 verb
    if [ "$ENCRYPT" -eq 1 ]; then want=1; verb=encrypt; else want=0; verb=decrypt; fi
    total="$(stat -c%s "$in")"
    crypt_collect "$in" || return 1
    [ "${#CRYPT_NCAS[@]}" -gt 0 ] || { echo "no NCAs found in $in" >&2; return 1; }
    : > "$part"
    for line in "${CRYPT_NCAS[@]}"; do
        read -r off size name tk plain magic rid <<< "$line"
        [ "$tk" = "-" ] && tk=""
        if [ "$off" -gt "$pos" ]; then _ncz_raw "$in" "$pos" $(( off - pos )) >> "$part"; fi
        if [ "$magic" -ne 1 ]; then
            echo "==> [$tag] $name: not an NCA3 (or wrong keys) - copied as is"
            _ncz_raw "$in" "$off" "$size" >> "$part"
        elif [ "$plain" -ne "$ENCRYPT" ]; then
            echo "==> [$tag] $name: already ${verb}ed - copied as is"
            _ncz_raw "$in" "$off" "$size" >> "$part"
        elif [[ "$rid" =~ [1-9a-f] ]] && [ -z "$tk" ]; then
            if [ "$ENCRYPT" -eq 1 ]; then
                echo "no ticket for rights ID $rid in $in - can't encrypt $name" >&2
                return 1
            fi
            echo "==> [$tag] $name: no ticket for rights ID $rid - left encrypted"
            _ncz_raw "$in" "$off" "$size" >> "$part"
        elif [ "$ENCRYPT" -eq 1 ]; then
            hash="$(op_nca_crypt "$in" "$off" "$size" "$tk" 1 | tee -a "$part" | sha256sum | cut -c1-32)" \
                || { echo "encryption failed for $name" >&2; return 1; }
            if ! _crypt_hash_ok "$name" "$hash"; then
                echo "==> [$tag] HASH MISMATCH for $name: the result isn't the original NCA" >&2
                if [ "$COMPAT" -eq 0 ]; then
                    echo "    (if another tool decrypted it and marked sections unencrypted, try --compat)" >&2
                else
                    echo "    (--compat had to guess its original crypto settings, and guessed wrong)" >&2
                fi
                return 1
            fi
            echo "==> [$tag] $name: encrypted, $(human "$size"), hash OK"
            done_n=$(( done_n + 1 ))
        else
            op_nca_crypt "$in" "$off" "$size" "$tk" 0 >> "$part" || { echo "decryption failed for $name" >&2; return 1; }
            echo "==> [$tag] $name: decrypted, $(human "$size")"
            done_n=$(( done_n + 1 ))
        fi
        pos=$(( off + size ))
        [ "$(stat -c%s "$part")" -eq "$pos" ] || { echo "output size went wrong after $name" >&2; return 1; }
    done
    if [ "$total" -gt "$pos" ]; then _ncz_raw "$in" "$pos" $(( total - pos )) >> "$part"; fi

    if [ "$ENCRYPT" -eq 0 ] && [ "$VERIFY" -eq 1 ]; then
        for line in "${CRYPT_NCAS[@]}"; do
            read -r off size name tk plain magic rid <<< "$line"
            [ "$tk" = "-" ] && tk=""
            [ "$magic" -eq 1 ] && [ "$plain" -eq 0 ] || continue
            [[ "$rid" =~ [1-9a-f] ]] && [ -z "$tk" ] && continue
            hash="$(op_nca_crypt "$part" "$off" "$size" "$tk" 1 | sha256sum | cut -c1-32)"
            if _crypt_hash_ok "$name" "$hash"; then echo "==> [$tag] verified $name (re-encrypts to the original)"
            else echo "==> [$tag] VERIFY FAILED for $name: re-encrypting doesn't give the original" >&2; bad=1; fi
        done
        [ "$bad" -eq 0 ] || { echo "verification failed - output discarded" >&2; return 1; }
    fi
    echo "==> [$tag] ${done_n} NCA(s) ${verb}ed"
    mv "$part" "$out"
}

# crypt_collect_inputs - fills FILES from INPUTS (.nsp/.xci files, or
# directories scanned one level deep) and creates OUT_DIR.
crypt_collect_inputs() {
    local input f
    [ "${#INPUTS[@]}" -gt 0 ] || INPUTS=("$SCRIPT_DIR")
    FILES=()
    for input in "${INPUTS[@]}"; do
        if [ -d "$input" ]; then
            while IFS= read -r -d '' f; do FILES+=("$f"); done \
                < <(find "$input" -maxdepth 1 -type f \( -iname '*.nsp' -o -iname '*.xci' \) -print0 | sort -z)
        elif [ -f "$input" ]; then
            case "${input,,}" in
                *.nsp|*.xci) FILES+=("$input") ;;
                *.nsz|*.xcz) echo "Skipping $input (compressed - decompress it with switch-decompress.sh first)" >&2 ;;
                *) echo "Skipping $input (expected .nsp or .xci)" >&2 ;;
            esac
        else
            echo "Input not found: $input" >&2
            exit 1
        fi
    done
    [ "${#FILES[@]}" -gt 0 ] || { echo "No .nsp/.xci files found in given inputs" >&2; exit 1; }
    [ "${DRY:-0}" -eq 1 ] || mkdir -p "$OUT_DIR"
}

# crypt_preview <in> <out> <tag> - the dry run for one file: how many NCAs
# would change, how many are already in the wanted state, and which lack
# a ticket.
crypt_preview() {
    local in="$1" out="$2" tag="$3" line off size name tk plain magic rid
    local change=0 same=0 noticket=0 bad=0 want verb
    if [ "$ENCRYPT" -eq 1 ]; then want=0; verb=encrypt; else want=1; verb=decrypt; fi
    if ! crypt_collect "$in" 2>/dev/null; then echo "==> [$tag] Can't read this file"; return 0; fi
    for line in "${CRYPT_NCAS[@]+"${CRYPT_NCAS[@]}"}"; do
        read -r off size name tk plain magic rid <<< "$line"
        if [ "$magic" -ne 1 ]; then bad=$((bad + 1))
        elif [ "$plain" -eq "$want" ]; then same=$((same + 1))
        elif [[ "$rid" =~ [1-9a-f] ]] && [ "$tk" = "-" ]; then noticket=$((noticket + 1))
        else change=$((change + 1)); fi
    done
    echo "==> [$tag] Would $verb $change of ${#CRYPT_NCAS[@]} NCA(s) -> $out"
    [ "$same" -eq 0 ] || echo "      $same already ${verb}ed: copied unchanged"
    if [ "$noticket" -gt 0 ]; then
        if [ "$ENCRYPT" -eq 1 ]; then echo "      $noticket without a ticket: encrypting this file will FAIL"
        else echo "      $noticket without a ticket: left encrypted"; fi
    fi
    [ "$bad" -eq 0 ] || echo "      $bad unreadable (not NCA3, or wrong keys): copied unchanged"
    return 0
}

# crypt_run_batch - processes every file in FILES, each in its own
# subshell so one failure doesn't stop the rest; prints the summary.
crypt_run_batch() {
    local action mode in out tag start rc t
    if [ "$ENCRYPT" -eq 1 ]; then action="Encrypting"; else action="Decrypting"; fi
    if [ "$PURE" -eq 1 ]; then mode="pure bash"; else mode="smtool"; fi
    echo "==> $action ${#FILES[@]} file(s) with $mode$([ "$COMPAT" -eq 1 ] && echo ", --compat") -> $OUT_DIR"
    OK=(); FAILED=(); SKIPPED=()
    for in in "${FILES[@]}"; do
        out="$OUT_DIR/${in##*/}"
        tag="${in##*/}"
        if [ "$(readlink -f "$in")" = "$(readlink -f "$out")" ]; then
            echo "==> [$tag] Skipping: the output would replace the input (choose another -o)"
            SKIPPED+=("$tag"); continue
        fi
        if [ -e "$out" ] && [ "$OVERWRITE" -eq 0 ]; then
            echo "==> [$tag] Skipping: $out already exists (use -w to overwrite)"
            SKIPPED+=("$tag"); continue
        fi
        if [ "${DRY:-0}" -eq 1 ]; then
            crypt_preview "$in" "$out" "$tag"
            OK+=("$tag"); continue
        fi
        start=$SECONDS
        # Per-file isolation, same pattern as switch-merge.sh (see README
        # "The debugging story" for why it isn't `if ( set -e; ... )`).
        set +e
        ( set -e; crypt_file "$in" "$out" "$tag" )
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then
            echo "==> [$tag] Done in $(( SECONDS - start ))s: $(human "$(stat -c%s "$out")") $out"
            OK+=("$tag")
        else
            rm -f "$out.part"
            echo "==> [$tag] Failed - see errors above" >&2
            FAILED+=("$tag")
        fi
    done
    echo
    if [ "${DRY:-0}" -eq 1 ]; then echo "==> Batch summary (dry run, nothing written): ${#OK[@]} would be written, ${#SKIPPED[@]} skipped"
    else echo "==> Batch summary: ${#OK[@]} succeeded, ${#FAILED[@]} failed, ${#SKIPPED[@]} skipped"; fi
    for t in "${OK[@]+"${OK[@]}"}"; do if [ "${DRY:-0}" -eq 1 ]; then echo "  WOULD $t"; else echo "  OK   $t"; fi; done
    for t in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $t"; done
    for t in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do echo "  SKIP $t"; done
    [ "${#FAILED[@]}" -eq 0 ]
}
