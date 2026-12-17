# tests/xci_builder.sh - builds SYNTHETIC gamecard images (.xci) for the
# tests, written independently of lib/ncz.sh's container writer so the two
# check each other. Source it; needs xxd and sha256sum.
#
# Layout written (the one switch-compress.sh -D rebuilds):
#   0x0000  card header, 0x200 bytes: random "signature", "HEAD" magic at
#           0x100, root HFS0 offset (0x130), root header size (0x138) and
#           SHA-256 of the root header (0x140)
#   0x7000  random 0x200-byte "certificate", zeros everywhere else
#   0xF000  root HFS0 whose entries are the partition HFS0s
# Every HFS0 header is padded to a multiple of 0x200; files follow back to
# back; each file entry hashes the file's first 0x200 bytes, each root
# entry hashes its partition's header.

_xb_le() {
    local be r="" i
    be="$(printf "%0$(( $2 * 2 ))x" "$1")"
    for (( i = ${#be} - 2; i >= 0; i -= 2 )); do r+="${be:i:2}"; done
    printf '%s' "$r"
}

# _xb_set <varname> <byte_offset> <hex> - overwrite bytes in a hex string.
_xb_set() {
    local -n _xb_ref="$1"
    local o=$(( $2 * 2 ))
    _xb_ref="${_xb_ref:0:o}$3${_xb_ref:$(( o + ${#3} ))}"
}

# xb_hfs0 <out> <file>... - an HFS0 of the given files (entry names are
# their basenames). If the array XB_HASHED is set, entry i hashes its first
# XB_HASHED[i] bytes instead of 0x200. Sets XB_HDR_LEN.
xb_hfs0() {
    local out="$1"; shift
    local n=$# f b i=0 names_len=0 fixed strtab off=0 noff=0 size hs
    for f; do b="${f##*/}"; names_len=$(( names_len + ${#b} + 1 )); done
    fixed=$(( 0x10 + n * 0x40 + names_len ))
    strtab=$(( names_len + ( (fixed + 0x1FF) & ~0x1FF ) - fixed ))
    XB_HDR_LEN=$(( 0x10 + n * 0x40 + strtab ))
    {
        printf '48465330%s%s00000000' "$(_xb_le "$n" 4)" "$(_xb_le "$strtab" 4)"
        for f; do
            size="$(stat -c%s "$f")"
            hs="${XB_HASHED[i]:-$(( size < 0x200 ? size : 0x200 ))}"
            printf '%s%s%s%s%016d%s' "$(_xb_le "$off" 8)" "$(_xb_le "$size" 8)" \
                "$(_xb_le "$noff" 4)" "$(_xb_le "$hs" 4)" 0 "$(head -c "$hs" "$f" | sha256sum | cut -c1-64)"
            b="${f##*/}"; off=$(( off + size )); noff=$(( noff + ${#b} + 1 )); i=$(( i + 1 ))
        done
        for f; do printf '%s' "${f##*/}" | xxd -p | tr -d '\n'; printf '00'; done
        if [ "$strtab" -gt "$names_len" ]; then printf "%0$(( (strtab - names_len) * 2 ))d" 0; fi
    } | tr -d '\n' | xxd -r -p > "$out"
    [ "$n" -eq 0 ] || cat "$@" >> "$out"
}

# xb_xci <out.xci> <workdir> <partition_dir>... - one partition per
# directory, named after the directory (update, normal, secure, ...),
# holding every file in it (sorted). Directories may be empty.
xb_xci() {
    local out="$1" w="$2"; shift 2
    local d p hdr i=0 rlen rhash
    local -a parts=() hashed=() files
    mkdir -p "$w/xb_parts"
    for d; do
        p="$w/xb_parts/${d##*/}"
        files=()
        while IFS= read -r -d '' f; do files+=("$f"); done < <(find "$d" -maxdepth 1 -type f -print0 | sort -z)
        unset XB_HASHED
        xb_hfs0 "$p" "${files[@]+"${files[@]}"}"
        parts+=("$p"); hashed+=("$XB_HDR_LEN")
    done
    XB_HASHED=("${hashed[@]}")
    xb_hfs0 "$w/xb_root" "${parts[@]}"
    unset XB_HASHED
    rlen="$XB_HDR_LEN"
    rhash="$(head -c "$rlen" "$w/xb_root" | sha256sum | cut -c1-64)"
    hdr="$(head -c 256 /dev/urandom | xxd -p | tr -d '\n')$(printf '%0512d' 0)"   # "signature" + 0x100 zeros
    _xb_set hdr 0x100 48454144                                           # "HEAD"
    _xb_set hdr 0x104 "$(_xb_le 0x80 4)"                                 # secure area start (media units)
    _xb_set hdr 0x108 ffffffff                                           # backup area start
    _xb_set hdr 0x10D e0                                                 # card size
    _xb_set hdr 0x110 0102030405060708                                   # package id
    _xb_set hdr 0x118 "$(_xb_le $(( (0xF000 + $(stat -c%s "$w/xb_root")) / 0x200 - 1 )) 8)"   # valid data end
    _xb_set hdr 0x130 "$(_xb_le 0xF000 8)$(_xb_le "$rlen" 8)$rhash"      # root HFS0 offset, size, hash
    {
        printf '%s' "$hdr" | xxd -r -p
        head -c $(( 0x7000 - 0x200 )) /dev/zero
        head -c $((0x200)) /dev/urandom
        head -c $(( 0xF000 - 0x7200 )) /dev/zero
        cat "$w/xb_root"
    } > "$out"
    rm -rf "$w/xb_parts" "$w/xb_root"
}
