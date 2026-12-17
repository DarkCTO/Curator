#!/usr/bin/env bash
# lib/squashfs.sh - writes a SquashFS 4.0 filesystem image, from scratch.
#
#   squashfs_pack <out file> <spec file> [<mtime>]
#
# The spec lists what goes in, one entry per line, tab-separated:
#   d <path>                    a folder (parents are added as needed)
#   f <path> <source> <mode>    a file, copied from <source>; mode in octal
# Paths are inside the image, without a leading slash.
# With SQFS_APPEND=1 the image is added to the end of <out file> instead of
# replacing it (e.g. after an AppImage runtime); its positions stay
# relative to its own start, as SquashFS readers given an offset expect.
#
# Everything is stored uncompressed (data, inodes, directories, ids; no
# fragments, no xattrs), which every SquashFS reader supports and which
# costs nothing for content that doesn't compress anyway (encrypted Switch
# games). So the data part of the image is just the files one after the
# other, and building it is a plain copy; only the tables are worked out
# here. Files of any size (64-bit "extended" file inodes).
#
# Layout (see the SquashFS 4.0 format: superblock, data blocks, inode
# table, directory table, id table), all little-endian:
#   superblock (96 bytes)
#   file data, each file's 128 KiB blocks back to back
#   inode table      metadata blocks of up to 8 KiB, each with a 2-byte
#   directory table  header (length | 0x8000 = stored uncompressed)
#   id table         one metadata block holding uid/gid 0, then its
#                    64-bit position
# padded to a multiple of 4 KiB. Inodes are numbered and written children
# first (the root is last, as mksquashfs does).

SQFS_BLOCK=131072          # data block size (block_log 17)
SQFS_META=8192             # metadata block size

# _sq_le <bytes> <value> - appends <value> little-endian to stdout
_sq_le() {
    local n="$1" v="$2" i fmt=""
    for ((i = 0; i < n; i++)); do fmt+="\\x$(printf %02x $(( (v >> (8 * i)) & 255 )))"; done
    printf "$fmt"
}
# faster for the common sizes, without subshells per byte
_sq_u16() { local f; printf -v f '\\x%02x\\x%02x' $(( $1 & 255 )) $(( ($1 >> 8) & 255 )); printf "$f"; }
_sq_u32() { local f; printf -v f '\\x%02x\\x%02x\\x%02x\\x%02x' $(( $1 & 255 )) $(( ($1 >> 8) & 255 )) $(( ($1 >> 16) & 255 )) $(( ($1 >> 24) & 255 )); printf "$f"; }
_sq_u64() { _sq_u32 $(( $1 & 0xFFFFFFFF )); _sq_u32 $(( ($1 >> 32) & 0xFFFFFFFF )); }

# _sq_meta <stream file> - the stream as uncompressed metadata blocks
_sq_meta() {
    local f="$1" size off len
    size="$(stat -c %s "$f")"
    for ((off = 0; off < size; off += SQFS_META)); do
        len=$(( size - off < SQFS_META ? size - off : SQFS_META ))
        _sq_u16 $(( len | 0x8000 ))
        tail -c +$(( off + 1 )) "$f" | head -c "$len"
    done
}
# a position in a metadata stream as (block start in the table, offset)
_sq_mblock() { echo $(( ($1 / SQFS_META) * (SQFS_META + 2) )); }
_sq_moff()   { echo $(( $1 % SQFS_META )); }

squashfs_pack() {
    local out="$1" spec="$2" mtime="${3:-0}"
    local -A TYPE=() SRC=() MODE=() SIZE=() KIDS=() INO=() IREF=() IPOS=() DSTART=()
    local kind p src mode q par tmp
    TYPE[.]=d; MODE[.]=755     # the root is "."
    # read the spec; add parent folders
    while IFS=$'\t' read -r kind p src mode; do
        [ -n "$kind" ] || continue
        p="${p#/}"; p="${p%/}"
        [ -n "$p" ] && [ "$p" != . ] || continue
        case "$p" in */../*|../*|*/..|..|*//*|./*|*/./*|*/.) echo "squashfs: bad path: $p" >&2; return 1 ;; esac
        q="$p"
        while [[ "$q" == */* ]]; do
            par="${q%/*}"
            [ -n "${TYPE[$par]:-}" ] || { TYPE[$par]=d; MODE[$par]=755; }
            q="$par"
        done
        if [ -n "${TYPE[$p]:-}" ]; then
            [ "${TYPE[$p]}" = d ] && [ "$kind" = d ] && continue
            echo "squashfs: listed twice: $p" >&2; return 1
        fi
        case "$kind" in
            d) TYPE[$p]=d; MODE[$p]="${src:-755}" ;;
            f) [ -f "$src" ] || { echo "squashfs: not a file: $src" >&2; return 1; }
               TYPE[$p]=f; SRC[$p]="$src"; MODE[$p]="${mode:-644}"; SIZE[$p]="$(stat -L -c %s "$src")" ;;
            *) echo "squashfs: unknown entry type: $kind" >&2; return 1 ;;
        esac
    done < "$spec"
    # children of each folder, in byte order (what readers look up by)
    for p in "${!TYPE[@]}"; do
        [ "$p" != . ] || continue
        par=.; [[ "$p" == */* ]] && par="${p%/*}"
        KIDS[$par]+="${p##*/}"$'\n'
    done
    for p in "${!TYPE[@]}"; do
        [ "${TYPE[$p]}" = d ] || continue
        KIDS[$p]="$(printf '%s' "${KIDS[$p]:-}" | LC_ALL=C sort)"
    done

    # pass 1: inode numbers (children first) and the order files are stored
    local -a ORDER=() FILES=()
    local next=1
    _sq_number() {   # _sq_number <dir path>
        local d="$1" name c
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            c="$name"; [ "$d" = . ] || c="$d/$name"
            if [ "${TYPE[$c]}" = d ]; then _sq_number "$c"
            else INO[$c]=$next; next=$((next + 1)); ORDER+=("$c"); FILES+=("$c"); fi
        done <<< "${KIDS[$d]:-}"
        INO[$d]=$next; next=$((next + 1)); ORDER+=("$d")
    }
    _sq_number .
    local count=$((next - 1))

    # where each file's data goes
    local pos=96 n
    for p in "${FILES[@]+"${FILES[@]}"}"; do DSTART[$p]=$pos; pos=$(( pos + SIZE[$p] )); done
    local data_end=$pos

    tmp="$(mktemp -d)"
    : > "$tmp/inodes"; : > "$tmp/dirs"
    local ipos=0 dpos=0
    # pass 2: inodes and directory listings, in the same order
    for p in "${ORDER[@]}"; do
        if [ "${TYPE[$p]}" = f ]; then
            local size="${SIZE[$p]}" blocks full last
            blocks=$(( (size + SQFS_BLOCK - 1) / SQFS_BLOCK ))
            IPOS[$p]=$ipos
            {
                _sq_u16 9; _sq_u16 $((8#${MODE[$p]})); _sq_u16 0; _sq_u16 0; _sq_u32 "$mtime"; _sq_u32 "${INO[$p]}"
                _sq_u64 "${DSTART[$p]}"; _sq_u64 "$size"; _sq_u64 0
                _sq_u32 1; _sq_u32 0xFFFFFFFF; _sq_u32 0; _sq_u32 0xFFFFFFFF
                if [ "$blocks" -gt 0 ]; then
                    full=$(( size / SQFS_BLOCK )); last=$(( size % SQFS_BLOCK ))
                    # each block's size, with bit 24 = stored uncompressed
                    if [ "$full" -gt 0 ]; then
                        local one; one="$(_sq_u32 $(( SQFS_BLOCK | 0x1000000 )) | od -An -tx1 | tr -d ' \n')"
                        yes "$one" | head -n "$full" | tr -d '\n' | xxd -r -p
                    fi
                    [ "$last" -eq 0 ] || _sq_u32 $(( last | 0x1000000 ))
                fi
            } >> "$tmp/inodes"
            ipos=$(( ipos + 56 + 4 * blocks ))
            continue
        fi
        # a folder: its listing first (children's inodes are written already)
        local lstart=$dpos lsize=0 name c start cnt ctype hdr_at
        local -a group=()
        _sq_flush() {   # writes the entries collected in "group"
            [ "${#group[@]}" -gt 0 ] || return 0
            local g first="${group[0]}"
            {
                _sq_u32 $(( ${#group[@]} - 1 )); _sq_u32 "$(_sq_mblock "${IPOS[$first]}")"; _sq_u32 "${INO[$first]}"
                for g in "${group[@]}"; do
                    local nm="${g##*/}"
                    _sq_u16 "$(_sq_moff "${IPOS[$g]}")"; _sq_u16 $(( (INO[$g] - INO[$first]) & 0xFFFF ))
                    _sq_u16 "$([ "${TYPE[$g]}" = d ] && echo 1 || echo 2)"; _sq_u16 $(( ${#nm} - 1 ))
                    printf '%s' "$nm"
                done
            } >> "$tmp/dirs"
            for g in "${group[@]}"; do local nm2="${g##*/}"; lsize=$(( lsize + 8 + ${#nm2} )); done
            lsize=$(( lsize + 12 ))
            group=()
        }
        local subdirs=0
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            c="$name"; [ "$p" = . ] || c="$p/$name"
            [ "${TYPE[$c]}" = d ] && subdirs=$((subdirs + 1))
            if [ "${#group[@]}" -gt 0 ]; then
                local f0="${group[0]}"
                if [ "${#group[@]}" -ge 256 ] || [ "$(_sq_mblock "${IPOS[$c]}")" -ne "$(_sq_mblock "${IPOS[$f0]}")" ] \
                    || [ $(( INO[$c] - INO[$f0] )) -gt 32767 ] || [ $(( INO[$c] - INO[$f0] )) -lt -32768 ]; then
                    _sq_flush
                fi
            fi
            group+=("$c")
        done <<< "${KIDS[$p]:-}"
        _sq_flush
        dpos=$(( dpos + lsize ))
        [ $(( lsize + 3 )) -le 65535 ] || { echo "squashfs: folder too big: $p" >&2; rm -rf "$tmp"; return 1; }
        local parent
        if [ "$p" = . ]; then parent=$(( count + 1 )); else par=.; [[ "$p" == */* ]] && par="${p%/*}"; parent="${INO[$par]}"; fi
        IPOS[$p]=$ipos
        {
            _sq_u16 1; _sq_u16 $((8#${MODE[$p]})); _sq_u16 0; _sq_u16 0; _sq_u32 "$mtime"; _sq_u32 "${INO[$p]}"
            _sq_u32 "$(_sq_mblock "$lstart")"; _sq_u32 $(( 2 + subdirs )); _sq_u16 $(( lsize + 3 )); _sq_u16 "$(_sq_moff "$lstart")"
            _sq_u32 "$parent"
        } >> "$tmp/inodes"
        ipos=$(( ipos + 32 ))
    done

    # the image: superblock, data, tables
    local itab dtab idblk idtab end root_ref base=0
    if [ "${SQFS_APPEND:-0}" = 1 ] && [ -f "$out" ]; then base="$(stat -c %s "$out")"; fi
    _sq_meta "$tmp/inodes" > "$tmp/itab"
    _sq_meta "$tmp/dirs" > "$tmp/dtab"
    itab=$data_end
    dtab=$(( itab + $(stat -c %s "$tmp/itab") ))
    idblk=$(( dtab + $(stat -c %s "$tmp/dtab") ))
    idtab=$(( idblk + 2 + 4 ))
    end=$(( idtab + 8 ))
    root_ref=$(( ($(_sq_mblock "${IPOS[.]}") << 16) | $(_sq_moff "${IPOS[.]}") ))
    {
        printf 'hsqs'
        _sq_u32 "$count"; _sq_u32 "$mtime"; _sq_u32 $SQFS_BLOCK; _sq_u32 0
        _sq_u16 1                      # compression id (gzip; nothing is compressed)
        _sq_u16 17                     # block_log
        _sq_u16 $(( 0x0001 | 0x0002 | 0x0008 | 0x0010 | 0x0100 | 0x0200 | 0x0800 ))
        _sq_u16 1; _sq_u16 4; _sq_u16 0
        _sq_u64 "$root_ref"; _sq_u64 "$end"; _sq_u64 "$idtab"; _sq_u64 0xFFFFFFFFFFFFFFFF
        _sq_u64 "$itab"; _sq_u64 "$dtab"; _sq_u64 0xFFFFFFFFFFFFFFFF; _sq_u64 0xFFFFFFFFFFFFFFFF
    } > "$tmp/super" || { rm -rf "$tmp"; return 1; }
    if [ "$base" -gt 0 ]; then cat "$tmp/super" >> "$out"; else cat "$tmp/super" > "$out"; fi || { rm -rf "$tmp"; return 1; }
    for p in "${FILES[@]+"${FILES[@]}"}"; do cat "${SRC[$p]}" >> "$out" || { rm -rf "$tmp"; return 1; }; done
    [ "$(stat -c %s "$out")" -eq $(( base + data_end )) ] || { echo "squashfs: a file changed while it was being copied" >&2; rm -rf "$tmp"; return 1; }
    {
        cat "$tmp/itab" "$tmp/dtab"
        _sq_u16 $(( 4 | 0x8000 )); _sq_u32 0      # id table: one id, 0
        _sq_u64 "$idblk"
        n=$(( (4096 - end % 4096) % 4096 ))
        [ "$n" -eq 0 ] || head -c "$n" /dev/zero
    } >> "$out"
    rm -rf "$tmp"
}
