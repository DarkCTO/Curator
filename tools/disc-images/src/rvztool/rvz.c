/* rvz.c - writing and reading RVZ files.
 *
 * Layout (all big-endian): header 1 (0x48), header 2 (0xDC), partition
 * entries, raw data entries and group entries (both zstd-compressed),
 * then the groups. A group is one chunk of disc data: zstd-compressed (we
 * always compress; stored groups are read), optionally "RVZ packed" (runs of padding replaced by the
 * 68-byte seed of the generator that makes them). Wii partition data is
 * stored decrypted and without its 0x400-byte hash blocks; the hashes are
 * recomputed when reading, and "hash exceptions" record where the disc's
 * own hashes differ. Behaviour follows Dolphin's writer so that files
 * read the same in Dolphin. */
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <lzma.h>
#include <openssl/evp.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include <zstd.h>

#define H1_SIZE 0x48u
#define H2_SIZE 0xDCu
#define PART_ENTRY_SIZE 0x30u
#define RAW_ENTRY_SIZE 0x18u
#define GROUP_ENTRY_SIZE 0x0Cu
#define RVZ_VERSION 0x01000000u
#define RVZ_VERSION_WRITE_COMPAT 0x00030000u
#define RVZ_VERSION_READ_COMPAT 0x00030000u

enum { COMP_NONE = 0, COMP_PURGE, COMP_BZIP2, COMP_LZMA, COMP_LZMA2, COMP_ZSTD };
static const char *comp_name[] = {"none", "purge", "bzip2", "lzma", "lzma2", "zstd"};

/* ================================================================ disc */

typedef struct {
    u8 key[16];
    u64 part_off, data_start, data_end;
    u32 first_sector[2], n_sectors[2], group_index[2], n_groups[2];
    fst_t fst;
} part_t;

typedef struct {
    u64 off, size; /* as stored (the first starts at 0x80) */
    u32 group_index, n_groups;
} raw_t;

typedef struct {
    int is_part, index, pdi;
} dentry_t;

static u64 file_size_fd(int fd)
{
    struct stat st;
    if (fstat(fd, &st) != 0) die("can't stat input: %s", strerror(errno));
    return (u64)st.st_size;
}

/* reads decrypted partition data (offset in the decrypted space) */
static int read_part_dec(int fd, const u8 key[16], u64 data_start, u64 off, u64 len, u8 *out)
{
    u8 *enc = xmalloc(BLOCK_TOTAL_SIZE), *dec = xmalloc(BLOCK_DATA_SIZE);
    int rc = 0;
    while (len) {
        u64 blk = off / BLOCK_DATA_SIZE, in = off % BLOCK_DATA_SIZE, n = min64(len, BLOCK_DATA_SIZE - in);
        if (pread_all(fd, enc, BLOCK_TOTAL_SIZE, data_start + blk * BLOCK_TOTAL_SIZE)) { rc = -1; break; }
        wii_decrypt_block(key, enc, dec, NULL);
        memcpy(out, dec + in, n);
        out += n;
        off += n;
        len -= n;
    }
    free(enc);
    free(dec);
    return rc;
}

static void title(const u8 *hdr, char *out, size_t n)
{
    size_t i = 0;
    for (; i + 1 < n && i < 0x60 && hdr[0x20 + i]; i++) {
        u8 c = hdr[0x20 + i];
        out[i] = (c < 0x20 || c == 0x7F) ? '?' : (char)c;
    }
    out[i] = 0;
}

static int platform_of(const u8 *hdr)
{
    if (be32(hdr + 0x18) == WII_MAGIC) return 2;
    if (be32(hdr + 0x1C) == GC_MAGIC) return 1;
    return 0;
}

/* ================================================================ writer */

typedef struct {
    int has;
    u8 key[16];
    u64 size;
    int encrypted;
    u8 value;
} reuse_t;

typedef struct {
    buf_t exc, main;
    u32 packed;
    int compressed;
    reuse_t rid;
} outent_t;

typedef struct {
    const dentry_t *de;
    u8 *data;
    u64 size, dop;
    u32 gidx;
    outent_t *ents;
    size_t nents;
} unit_t;

typedef struct {
    u64 end, start;
    u8 seed[SEED_BYTES];
} junk_t;

typedef struct {
    int level, compression;
    u32 chunk;
    u64 cpwg, elpc; /* chunks per Wii group, exception lists per chunk */
    part_t *parts;
    const fst_t *disc_fst; /* GameCube: the disc's file table */
} wctx_t;

static int all_same(const u8 *p, size_t n)
{
    for (size_t i = 1; i < n; i++)
        if (p[i] != p[0]) return 0;
    return 1;
}

/* RVZ packing: find padding the generator reproduces, then write each chunk
 * as runs of data and of junk (size with the top bit set + seed) */
static void rvz_pack(const u8 *in, outent_t *out, u64 bytes_per_chunk, size_t chunks, u64 total, u64 data_offset,
                     int multipart, int allow_junk_reuse, int compression, const fst_t *fs)
{
    junk_t *junk = NULL;
    size_t nj = 0, cap = 0;
    u64 pos = 0;
    while (pos < total) {
        u64 zeroes = 0;
        while (pos + zeroes < total && in[pos + zeroes] == 0) zeroes++;
        if (!compression && zeroes > SEED_BYTES) {
            if (nj == cap) junk = realloc(junk, (cap = cap ? cap * 2 : 64) * sizeof *junk);
            if (!nj || junk[nj - 1].end < pos + zeroes) {
                junk[nj].end = pos + zeroes;
                junk[nj].start = pos;
                memset(junk[nj].seed, 0, SEED_BYTES);
                nj++;
            }
        }
        pos += zeroes;
        data_offset += zeroes;
        u64 btr = min64(align_up(data_offset + 1, BLOCK_TOTAL_SIZE) - data_offset, total - pos);
        u8 seed[SEED_BYTES];
        size_t got = btr ? lfg_get_seed(in + pos, (size_t)btr, (size_t)(data_offset % BLOCK_TOTAL_SIZE), seed) : 0;
        if (got > 0) {
            if (nj == cap) junk = realloc(junk, (cap = cap ? cap * 2 : 64) * sizeof *junk);
            if (!junk) die("out of memory");
            if (!nj || junk[nj - 1].end < pos + got) {
                junk[nj].end = pos + got;
                junk[nj].start = pos;
                memcpy(junk[nj].seed, seed, SEED_BYTES);
                nj++;
            }
        }
        if (fs) {
            const extent_t *fi = fst_find(fs, data_offset + got);
            if (fi) {
                u64 fend = fi->off + fi->size;
                if (fend < data_offset + btr) {
                    pos += fend - data_offset;
                    data_offset = fend;
                    continue;
                }
            }
        }
        pos += btr;
        data_offset += btr;
    }

    for (size_t i = 0; i < chunks; i++) {
        outent_t *e = &out[i];
        u64 cur = i * bytes_per_chunk, end = min64(cur + bytes_per_chunk, total);
        int efficient = allow_junk_reuse || !e->rid.has;
        int first = !multipart;
        while (cur < end) {
            u64 jstart = end, jend = end;
            const u8 *seed = NULL;
            if (efficient && end - cur > SEED_BYTES) {
                /* first junk run ending after cur + SEED_BYTES */
                size_t lo = 0, hi = nj;
                while (lo < hi) {
                    size_t mid = (lo + hi) / 2;
                    if (junk[mid].end <= cur + SEED_BYTES) lo = mid + 1;
                    else hi = mid;
                }
                if (lo < nj && junk[lo].start + SEED_BYTES < end) {
                    jstart = max64(cur, junk[lo].start);
                    jend = min64(end, junk[lo].end);
                    seed = junk[lo].seed;
                }
            }
            if (first) {
                if (jstart == end) { /* no junk: stored without packing */
                    buf_add(&e->main, in + cur, end - cur);
                    break;
                }
                first = 0;
            }
            u64 n = jstart - cur;
            if (n > 0) {
                buf_add32(&e->main, (u32)n);
                buf_add(&e->main, in + cur, n);
                cur += n;
                e->packed += 4 + (u32)n;
            }
            n = jend - cur;
            if (n > 0) {
                buf_add32(&e->main, (u32)n | 0x80000000u);
                buf_add(&e->main, seed, SEED_BYTES);
                cur += n;
                e->packed += 4 + SEED_BYTES;
            }
        }
    }
    free(junk);
}

static void add_exception(buf_t *list, u32 *count, u16 off, const u8 *hash)
{
    u8 x[2];
    put16(x, off);
    buf_add(list, x, 2);
    buf_add(list, hash, 20);
    (*count)++;
}

static void process_unit(const wctx_t *w, unit_t *u, ZSTD_CCtx *cctx)
{
    if (!u->de->is_part) {
        u->nents = 1;
        u->ents = xcalloc(1, sizeof(outent_t));
        outent_t *e = &u->ents[0];
        if (all_same(u->data, u->size)) {
            e->rid.has = 1;
            e->rid.size = u->size;
            e->rid.value = u->data[0];
        }
        rvz_pack(u->data, e, u->size, 1, u->size, u->dop, 0, 1, w->compression, w->disc_fst);
    } else {
        const part_t *p = &w->parts[u->de->index];
        u64 groups = div_up(u->size, GROUP_TOTAL_SIZE), blocks = u->size / BLOCK_TOTAL_SIZE;
        u64 bpc = w->cpwg == 1 ? w->elpc * BLOCKS_PER_GROUP : BLOCKS_PER_GROUP / w->cpwg;
        u64 chunks = div_up(blocks, bpc);
        u64 out_per_chunk = bpc * BLOCK_DATA_SIZE;
        u->nents = chunks;
        u->ents = xcalloc(chunks, sizeof(outent_t));
        for (u64 i = 0; i < chunks; i++) {
            const u8 *d = u->data + i * bpc * BLOCK_TOTAL_SIZE;
            u64 n = min64(u->size - i * bpc * BLOCK_TOTAL_SIZE, bpc * BLOCK_TOTAL_SIZE);
            if (all_same(d, n)) {
                reuse_t *r = &u->ents[i].rid;
                r->has = 1;
                memcpy(r->key, p->key, 16);
                r->size = min64(blocks - i * bpc, bpc) * BLOCK_DATA_SIZE;
                r->encrypted = 1;
                r->value = d[0];
            }
        }
        u64 nlists = w->cpwg == 1 ? w->elpc : chunks;
        buf_t *lists = xcalloc(nlists, sizeof(buf_t));
        u32 *counts = xcalloc(nlists, sizeof(u32));
        u8(*dec)[BLOCK_DATA_SIZE] = xmalloc(BLOCKS_PER_GROUP * BLOCK_DATA_SIZE);
        hash_block_t *calc = xmalloc(sizeof(hash_block_t) * BLOCKS_PER_GROUP), orig;
        static const struct {
            u16 off, size;
        } fields[] = {{0, 0x26C}, {0x26C, 0x14}, {0x280, 0xA0}, {0x320, 0x20}, {0x340, 0xA0}, {0x3E0, 0x20}};
        for (u64 g = 0; g < groups; g++) {
            u64 in_group = min64(BLOCKS_PER_GROUP, blocks - g * BLOCKS_PER_GROUP);
            for (u64 j = 0; j < BLOCKS_PER_GROUP; j++) {
                if (j < in_group)
                    wii_decrypt_block(p->key, u->data + g * GROUP_TOTAL_SIZE + j * BLOCK_TOTAL_SIZE, dec[j], NULL);
                else
                    memset(dec[j], 0, BLOCK_DATA_SIZE);
            }
            wii_hash_group((const u8(*)[BLOCK_DATA_SIZE])dec, calc);
            for (u64 j = 0; j < in_group; j++) {
                u64 ci = j / bpc, bic = j % bpc;
                u64 li = w->cpwg == 1 ? g : ci;
                wii_decrypt_block(p->key, u->data + g * GROUP_TOTAL_SIZE + j * BLOCK_TOTAL_SIZE, NULL, &orig);
                int force = w->cpwg != 1 && u->ents[ci].rid.has;
                for (size_t f = 0; f < sizeof fields / sizeof fields[0]; f++)
                    for (u32 l = 0; l < fields[f].size; l += 20) {
                        u32 o = fields[f].off + (l < fields[f].size - 20u ? l : fields[f].size - 20u);
                        const u8 *want = (const u8 *)&orig + o, *got = (const u8 *)&calc[j] + o;
                        if (force || memcmp(want, got, 20) != 0)
                            add_exception(&lists[li], &counts[li], (u16)(bic * BLOCK_HEADER_SIZE + o), want);
                    }
            }
            rvz_pack(dec[0], u->ents, min64(out_per_chunk, GROUP_DATA_SIZE), chunks, in_group * BLOCK_DATA_SIZE,
                     u->dop + g * GROUP_DATA_SIZE, groups > 1, w->cpwg == 1, w->compression, &p->fst);
        }
        for (u64 i = 0; i < nlists; i++) {
            outent_t *e = &u->ents[w->cpwg == 1 ? 0 : i];
            u8 x[2];
            put16(x, (u16)counts[i]);
            buf_add(&e->exc, x, 2);
            buf_add(&e->exc, lists[i].p, lists[i].n);
            buf_free(&lists[i]);
        }
        free(lists);
        free(counts);
        free(dec);
        free(calc);
    }

    /* compress each chunk. Unlike Dolphin we keep the zstd frame even when it
     * is a few bytes larger than the input: its checksum is the only thing
     * that lets verify catch damage in a GameCube or raw-data group. */
    for (size_t i = 0; i < u->nents; i++) {
        outent_t *e = &u->ents[i];
        if (e->rid.has && !e->rid.encrypted && e->rid.value == 0) { /* all zeroes: size 0 */
            e->exc.n = 0;
            e->main.n = 0;
            e->packed = 0;
            e->compressed = 0;
            continue;
        }
        size_t raw_n = e->exc.n + e->main.n;
        e->compressed = 0;
        if (w->compression == COMP_ZSTD && raw_n > 0) {
            u8 *in = xmalloc(raw_n);
            memcpy(in, e->exc.p, e->exc.n);
            memcpy(in + e->exc.n, e->main.p, e->main.n);
            size_t cap = ZSTD_compressBound(raw_n);
            u8 *z = xmalloc(cap);
            size_t zn = ZSTD_compress2(cctx, z, cap, in, raw_n);
            if (ZSTD_isError(zn)) die("zstd: %s", ZSTD_getErrorName(zn));
            {
                e->compressed = 1;
                e->main.n = 0;
                buf_add(&e->main, z, zn);
                e->exc.n = 0;
            }
            free(in);
            free(z);
        }
        if (!e->compressed)
            while (e->exc.n % 4) buf_add(&e->exc, "", 1);
    }
}

typedef struct {
    const wctx_t *w;
    unit_t *units;
    size_t n;
    size_t next;
    pthread_mutex_t mu;
} pool_t;

static void *worker(void *arg)
{
    pool_t *pl = arg;
    ZSTD_CCtx *c = ZSTD_createCCtx();
    if (!c) die("zstd: out of memory");
    ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, pl->w->level);
    ZSTD_CCtx_setParameter(c, ZSTD_c_contentSizeFlag, 0);
    ZSTD_CCtx_setParameter(c, ZSTD_c_checksumFlag, 1);
    for (;;) {
        pthread_mutex_lock(&pl->mu);
        size_t i = pl->next++;
        pthread_mutex_unlock(&pl->mu);
        if (i >= pl->n) break;
        process_unit(pl->w, &pl->units[i], c);
        free(pl->units[i].data);
        pl->units[i].data = NULL;
    }
    ZSTD_freeCCtx(c);
    return NULL;
}

typedef struct {
    reuse_t rid;
    u8 entry[GROUP_ENTRY_SIZE];
} reused_t;

static int same_reuse(const reuse_t *a, const reuse_t *b)
{
    return a->size == b->size && a->encrypted == b->encrypted && a->value == b->value && !memcmp(a->key, b->key, 16);
}

typedef struct {
    const wctx_t *w;
    int ofd, threads;
    const char *path;
    u64 written;
    u8 *gents;
    reused_t *reused;
    size_t nreused;
    unit_t *units;
    size_t nu, cap;
} writer_t;

/* compress a batch of units in parallel, write them in order */
static void writer_flush(writer_t *wr)
{
    pool_t pl = {.w = wr->w, .units = wr->units, .n = wr->nu, .next = 0};
    pthread_mutex_init(&pl.mu, NULL);
    int nt = wr->threads < (int)wr->nu ? wr->threads : (int)wr->nu;
    pthread_t *th = xcalloc((size_t)(nt > 0 ? nt : 1), sizeof(pthread_t));
    for (int i = 0; i < nt; i++)
        if (pthread_create(&th[i], NULL, worker, &pl) != 0) die("can't start a thread");
    for (int i = 0; i < nt; i++) pthread_join(th[i], NULL);
    free(th);
    pthread_mutex_destroy(&pl.mu);
    for (size_t i = 0; i < wr->nu; i++) {
        unit_t *u = &wr->units[i];
        for (size_t k = 0; k < u->nents; k++) {
            outent_t *e = &u->ents[k];
            u8 *ge = wr->gents + (size_t)(u->gidx + k) * GROUP_ENTRY_SIZE;
            size_t r = wr->nreused;
            if (e->rid.has)
                for (r = 0; r < wr->nreused; r++)
                    if (same_reuse(&wr->reused[r].rid, &e->rid)) break;
            if (e->rid.has && r < wr->nreused) {
                memcpy(ge, wr->reused[r].entry, GROUP_ENTRY_SIZE);
            } else {
                if (wr->written >> 2 > 0xFFFFFFFFu) die("output too large");
                put32(ge, (u32)(wr->written >> 2));
                u32 ds = (u32)(e->exc.n + e->main.n);
                put32(ge + 4, (ds & 0x7FFFFFFFu) | ((u32)e->compressed << 31));
                put32(ge + 8, e->packed);
                if (pwrite_all(wr->ofd, e->exc.p, e->exc.n, wr->written) ||
                    pwrite_all(wr->ofd, e->main.p, e->main.n, wr->written + e->exc.n))
                    die("can't write %s: %s", wr->path, strerror(errno));
                wr->written += e->exc.n + e->main.n;
                if (e->rid.has) {
                    wr->reused = realloc(wr->reused, (wr->nreused + 1) * sizeof *wr->reused);
                    if (!wr->reused) die("out of memory");
                    wr->reused[wr->nreused].rid = e->rid;
                    memcpy(wr->reused[wr->nreused].entry, ge, GROUP_ENTRY_SIZE);
                    wr->nreused++;
                }
                if (wr->written % 4) {
                    static const u8 z[4];
                    u64 pad = 4 - wr->written % 4;
                    if (pwrite_all(wr->ofd, z, pad, wr->written)) die("can't write %s", wr->path);
                    wr->written += pad;
                }
            }
            buf_free(&e->exc);
            buf_free(&e->main);
        }
        free(u->ents);
    }
    memset(wr->units, 0, wr->cap * sizeof(unit_t));
    wr->nu = 0;
}

static void ensure_key(const wii_keys_t *keys, int idx, const char *keys_opt)
{
    static const char *names[] = {"common", "Korean", "vWii"};
    if (idx < 0 || idx > 2) die("unknown Wii common key index %d in a ticket", idx);
    if (!keys->have[idx])
        die("this Wii disc needs the Wii %s key: put it in %s (16 bytes, or a line \"%s_key = <32 hex digits>\")%s",
            names[idx], keys->path, idx == 0 ? "common" : idx == 1 ? "korean" : "vwii",
            keys_opt ? "" : ", or give --keys <file> / CURATOR_WII_KEYS");
}

/* Sets up partition and raw data entries the way Dolphin does. */
static void setup_entries(int fd, const u8 *hdr, u64 iso_size, const compress_opts_t *o, part_t **parts_out,
                          size_t *nparts_out, raw_t **raws_out, size_t *nraws_out, dentry_t **des_out,
                          size_t *ndes_out, u32 *total_groups)
{
    part_t *parts = NULL;
    size_t np = 0;
    raw_t *raws = NULL;
    size_t nr = 0;
    dentry_t *des = NULL;
    size_t nd = 0;
    u32 tg = 0;
    u64 chunk = (u64)o->chunk;
    u64 last_end = 0;

    /* the partitions (Wii, hashed and encrypted) */
    u64 *poff = NULL;
    size_t npo = 0;
    if (platform_of(hdr) == 2 && hdr[0x60] == 0 && hdr[0x61] == 0) {
        u8 tab[32];
        if (pread_all(fd, tab, 32, 0x40000)) die("can't read the partition table");
        for (int t = 0; t < 4; t++) {
            u32 cnt = be32(tab + 8 * t), toff = be32(tab + 8 * t + 4);
            if (!cnt || cnt > 32) continue;
            u8 *ents = xmalloc(cnt * 8);
            if (pread_all(fd, ents, cnt * 8, (u64)toff << 2) == 0)
                for (u32 i = 0; i < cnt; i++) {
                    poff = realloc(poff, (npo + 1) * sizeof *poff);
                    poff[npo++] = (u64)be32(ents + 8 * i) << 2;
                }
            free(ents);
        }
        for (size_t i = 0; i < npo; i++) /* sort by offset */
            for (size_t j = i + 1; j < npo; j++)
                if (poff[j] < poff[i]) { u64 x = poff[i]; poff[i] = poff[j]; poff[j] = x; }
    }

    wii_keys_t keys;
    int keys_loaded = -1;
#define ADD_RAW(OFF, SIZE)                                                     \
    do {                                                                       \
        u64 o_ = (OFF), s_ = (SIZE);                                           \
        u64 skip_ = o_ < 0x80 ? min64(0x80 - o_, s_) : 0;                      \
        o_ += skip_;                                                           \
        s_ -= skip_;                                                           \
        if (s_) {                                                              \
            u64 r_ = o_ % BLOCK_TOTAL_SIZE;                                    \
            u32 g_ = (u32)div_up(s_ + r_, chunk);                              \
            raws = realloc(raws, (nr + 1) * sizeof *raws);                     \
            raws[nr] = (raw_t){o_, s_, tg, g_};                                \
            tg += g_;                                                          \
            des = realloc(des, (nd + 1) * sizeof *des);                        \
            des[nd++] = (dentry_t){0, (int)nr, 0};                             \
            nr++;                                                              \
        }                                                                      \
    } while (0)

    for (size_t i = 0; i < npo; i++) {
        u64 po = poff[i];
        u8 ph[0x2C0];
        if (po < last_end) { warnx("overlapping partitions at 0x%llx: stored as plain data", (unsigned long long)po); continue; }
        if (po + sizeof ph > iso_size || pread_all(fd, ph, sizeof ph, po) || be32(ph) != 0x10001u) {
            warnx("invalid partition at 0x%llx: stored as plain data", (unsigned long long)po);
            continue;
        }
        u64 doff = (u64)be32(ph + 0x2B8) << 2, dsize = (u64)be32(ph + 0x2BC) << 2;
        u64 dstart = po + doff, dend = dstart + dsize;
        if (dstart % BLOCK_TOTAL_SIZE || dsize < BLOCK_TOTAL_SIZE) {
            warnx("odd partition at 0x%llx: stored as plain data", (unsigned long long)po);
            continue;
        }
        if (dend > iso_size) {
            dsize = iso_size - doff - po;
            dend = dstart + dsize;
        }
        /* the title key, with the common key the ticket names */
        if (keys_loaded < 0) keys_loaded = wii_keys_load(&keys, o->keys);
        int kidx = ph[0x1F1];
        ensure_key(&keys, kidx, o->keys);
        part_t p;
        memset(&p, 0, sizeof p);
        u8 iv[16] = {0};
        memcpy(iv, ph + 0x1DC, 8);
        aes_cbc(0, keys.key[kidx], iv, ph + 0x1BF, p.key, 16);
        /* is it the right key? the first block's data must match its H0 */
        {
            u8 *enc = xmalloc(BLOCK_TOTAL_SIZE), *d = xmalloc(BLOCK_DATA_SIZE), h[20];
            hash_block_t hb;
            if (pread_all(fd, enc, BLOCK_TOTAL_SIZE, dstart)) die("can't read the partition at 0x%llx", (unsigned long long)po);
            wii_decrypt_block(p.key, enc, d, &hb);
            sha1(d, 0x400, h);
            if (memcmp(h, hb.h0[0], 20) != 0)
                die("the Wii key in %s doesn't decrypt this disc's partition at 0x%llx (wrong key?)", keys.path,
                    (unsigned long long)po);
            free(enc);
            free(d);
        }
        u8 b[8];
        if (read_part_dec(fd, p.key, dstart, 0x424, 8, b)) die("can't read the partition's header");
        u64 fst_off = (u64)be32(b) << 2, fst_size = (u64)be32(b + 4) << 2;
        if (fst_size && fst_size < 64u << 20 && fst_off + fst_size <= dsize / BLOCK_TOTAL_SIZE * BLOCK_DATA_SIZE) {
            u8 *f = xmalloc(fst_size);
            if (read_part_dec(fd, p.key, dstart, fst_off, fst_size, f) == 0) fst_parse(&p.fst, f, fst_size, 2);
            free(f);
        }
        u64 fend = fst_off + fst_size;
        u64 fst_end_raw = dstart + fend / BLOCK_DATA_SIZE * BLOCK_TOTAL_SIZE + BLOCK_HEADER_SIZE + fend % BLOCK_DATA_SIZE;
        u64 split = min64(dend, align_up(fst_end_raw - dstart, GROUP_TOTAL_SIZE) + dstart);

        ADD_RAW(last_end, po - last_end);
        ADD_RAW(po, doff);

        p.part_off = po;
        p.data_start = dstart;
        p.data_end = dend;
        u64 seg_off[2] = {dstart, split}, seg_size[2] = {split - dstart, dend - split};
        for (int s = 0; s < 2; s++) {
            u64 rounded = align_down(seg_size[s], BLOCK_TOTAL_SIZE);
            u32 g = (u32)div_up(rounded, chunk);
            p.first_sector[s] = (u32)(seg_off[s] / BLOCK_TOTAL_SIZE);
            p.n_sectors[s] = (u32)(seg_size[s] / BLOCK_TOTAL_SIZE);
            p.group_index[s] = tg;
            p.n_groups[s] = g;
            tg += g;
            des = realloc(des, (nd + 1) * sizeof *des);
            des[nd++] = (dentry_t){1, (int)np, s};
        }
        last_end = ((u64)p.first_sector[1] + p.n_sectors[1]) * BLOCK_TOTAL_SIZE;
        parts = realloc(parts, (np + 1) * sizeof *parts);
        parts[np++] = p;
    }
    ADD_RAW(last_end, iso_size - last_end);
#undef ADD_RAW
    free(poff);
    *parts_out = parts;
    *nparts_out = np;
    *raws_out = raws;
    *nraws_out = nr;
    *des_out = des;
    *ndes_out = nd;
    *total_groups = tg;
}

static void zstd_whole(int level, const u8 *in, size_t n, buf_t *out)
{
    size_t cap = ZSTD_compressBound(n);
    out->n = 0;
    buf_reserve(out, cap);
    ZSTD_CCtx *c = ZSTD_createCCtx();
    ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, level);
    ZSTD_CCtx_setParameter(c, ZSTD_c_contentSizeFlag, 0);
    ZSTD_CCtx_setParameter(c, ZSTD_c_checksumFlag, 1);
    size_t r = ZSTD_compress2(c, out->p, cap, in, n);
    if (ZSTD_isError(r)) die("zstd: %s", ZSTD_getErrorName(r));
    out->n = r;
    ZSTD_freeCCtx(c);
}

int rvz_compress(const char *inpath, const char *outpath, const compress_opts_t *o)
{
    int fd = open(inpath, O_RDONLY);
    if (fd < 0) die("can't open %s: %s", inpath, strerror(errno));
    u64 iso_size = file_size_fd(fd);
    u8 hdr[0x440];
    if (iso_size < sizeof hdr || pread_all(fd, hdr, sizeof hdr, 0)) die("%s: too small for a disc image", inpath);
    int plat = platform_of(hdr);
    if (!plat) die("%s: not a GameCube or Wii disc image", inpath);
    if (o->chunk < (int)BLOCK_TOTAL_SIZE ||
        (o->chunk % (int)GROUP_TOTAL_SIZE != 0 && (o->chunk & (o->chunk - 1)) != 0))
        die("chunk size must be a power of two from 32 KiB, or a multiple of 2 MiB");

    part_t *parts;
    raw_t *raws;
    dentry_t *des;
    size_t np, nr, nd;
    u32 tg;
    setup_entries(fd, hdr, iso_size, o, &parts, &np, &raws, &nr, &des, &nd, &tg);

    fst_t disc_fst = {0};
    if (plat == 1) {
        u64 fo = be32(hdr + 0x424), fs = be32(hdr + 0x428);
        if (fs && fs < 64u << 20 && fo + fs <= iso_size) {
            u8 *f = xmalloc(fs);
            if (pread_all(fd, f, fs, fo) == 0) fst_parse(&disc_fst, f, fs, 0);
            free(f);
        }
    }

    wctx_t w = {.level = o->level, .compression = COMP_ZSTD, .chunk = (u32)o->chunk, .parts = parts,
                .disc_fst = plat == 1 ? &disc_fst : NULL};
    w.cpwg = max64(1, GROUP_TOTAL_SIZE / (u64)o->chunk);
    w.elpc = max64(1, (u64)o->chunk / GROUP_TOTAL_SIZE);

    char *part_path = xmalloc(strlen(outpath) + 6);
    sprintf(part_path, "%s.part", outpath);
    int ofd = open(part_path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (ofd < 0) die("can't create %s: %s", part_path, strerror(errno));

    u64 hdr_bound = align_up(H1_SIZE + H2_SIZE + np * PART_ENTRY_SIZE + nr * RAW_ENTRY_SIZE + 0x100 +
                                 (u64)tg * GROUP_ENTRY_SIZE * 9 / 16,
                             BLOCK_TOTAL_SIZE);
    writer_t wr = {.w = &w, .ofd = ofd, .threads = o->threads > 0 ? o->threads : 1, .path = part_path,
                   .written = hdr_bound};
    wr.gents = xcalloc(tg ? tg : 1, GROUP_ENTRY_SIZE);
    wr.cap = (size_t)wr.threads * 4;
    wr.units = xcalloc(wr.cap, sizeof(unit_t));
    u32 groups_done = 0;

    for (size_t d = 0; d < nd; d++) {
        const dentry_t *de = &des[d];
        u64 doff, dsize, dop;
        u32 last;
        if (de->is_part) {
            const part_t *p = &parts[de->index];
            u32 fs = p->first_sector[de->pdi];
            doff = (u64)fs * BLOCK_TOTAL_SIZE;
            dsize = (u64)p->n_sectors[de->pdi] * BLOCK_TOTAL_SIZE;
            dop = (u64)(fs - p->first_sector[0]) * BLOCK_DATA_SIZE;
            groups_done = p->group_index[de->pdi];
            last = groups_done + p->n_groups[de->pdi];
        } else {
            const raw_t *r = &raws[de->index];
            u64 skipped = r->off % BLOCK_TOTAL_SIZE;
            doff = r->off - skipped;
            dsize = r->size + skipped;
            dop = doff;
            groups_done = r->group_index;
            last = groups_done + r->n_groups;
        }
        while (groups_done < last) {
            u64 btr = (u64)o->chunk;
            if (de->is_part) btr = max64(btr, GROUP_TOTAL_SIZE);
            btr = min64(btr, dsize);
            unit_t *u = &wr.units[wr.nu++];
            u->de = de;
            u->data = xmalloc(btr);
            if (pread_all(fd, u->data, btr, doff)) die("can't read %s at 0x%llx", inpath, (unsigned long long)doff);
            u->size = btr;
            u->dop = dop;
            u->gidx = groups_done;
            doff += btr;
            dsize -= btr;
            dop += de->is_part ? btr / BLOCK_TOTAL_SIZE * BLOCK_DATA_SIZE : btr;
            groups_done += (u32)div_up(btr, (u64)o->chunk);
            if (wr.nu == wr.cap) writer_flush(&wr);
        }
    }
    if (wr.nu) writer_flush(&wr);
    free(wr.units);
    u64 written = wr.written;
    u8 *gents = wr.gents;

    /* the tables */
    u8 *pe = xcalloc(np ? np : 1, PART_ENTRY_SIZE);
    for (size_t i = 0; i < np; i++) {
        u8 *e = pe + i * PART_ENTRY_SIZE;
        memcpy(e, parts[i].key, 16);
        for (int s = 0; s < 2; s++) {
            put32(e + 16 + 16 * s, parts[i].first_sector[s]);
            put32(e + 20 + 16 * s, parts[i].n_sectors[s]);
            put32(e + 24 + 16 * s, parts[i].group_index[s]);
            put32(e + 28 + 16 * s, parts[i].n_groups[s]);
        }
    }
    u8 *re = xcalloc(nr ? nr : 1, RAW_ENTRY_SIZE);
    for (size_t i = 0; i < nr; i++) {
        u8 *e = re + i * RAW_ENTRY_SIZE;
        put64(e, raws[i].off);
        put64(e + 8, raws[i].size);
        put32(e + 16, raws[i].group_index);
        put32(e + 20, raws[i].n_groups);
    }
    buf_t zr = {0}, zg = {0};
    zstd_whole(o->level, re, nr * RAW_ENTRY_SIZE, &zr);
    zstd_whole(o->level, gents, (size_t)tg * GROUP_ENTRY_SIZE, &zg);

    u64 hw = H1_SIZE + H2_SIZE, offs[3];
    const u8 *blobs[3] = {pe, zr.p, zg.p};
    size_t sizes[3] = {np * PART_ENTRY_SIZE, zr.n, zg.n};
    for (int i = 0; i < 3; i++) {
        if (hw <= hdr_bound && hw + sizes[i] > hdr_bound) hw = written; /* doesn't fit: at the end */
        offs[i] = hw;
        if (pwrite_all(ofd, blobs[i], sizes[i], hw)) die("can't write %s", part_path);
        hw += sizes[i];
        hw = align_up(hw, 4);
        if (hw > written) {
            static const u8 z[4];
            if (pwrite_all(ofd, z, hw - (offs[i] + sizes[i]), offs[i] + sizes[i])) die("can't write %s", part_path);
            written = hw;
        }
    }
    u8 h2[H2_SIZE] = {0};
    put32(h2, (u32)plat);
    put32(h2 + 4, COMP_ZSTD);
    put32(h2 + 8, (u32)o->level);
    put32(h2 + 0xC, (u32)o->chunk);
    memcpy(h2 + 0x10, hdr, 0x80);
    put32(h2 + 0x90, (u32)np);
    put32(h2 + 0x94, PART_ENTRY_SIZE);
    put64(h2 + 0x98, offs[0]);
    sha1(pe, np * PART_ENTRY_SIZE, h2 + 0xA0);
    put32(h2 + 0xB4, (u32)nr);
    put64(h2 + 0xB8, offs[1]);
    put32(h2 + 0xC0, (u32)zr.n);
    put32(h2 + 0xC4, tg);
    put64(h2 + 0xC8, offs[2]);
    put32(h2 + 0xD0, (u32)zg.n);
    if (ftruncate(ofd, (off_t)written) != 0) die("can't size %s", part_path);
    u8 h1[H1_SIZE] = {0};
    memcpy(h1, "RVZ\x01", 4);
    put32(h1 + 4, RVZ_VERSION);
    put32(h1 + 8, RVZ_VERSION_WRITE_COMPAT);
    put32(h1 + 0xC, H2_SIZE);
    sha1(h2, H2_SIZE, h1 + 0x10);
    put64(h1 + 0x24, iso_size);
    put64(h1 + 0x2C, written);
    sha1(h1, 0x34, h1 + 0x34);
    if (pwrite_all(ofd, h1, H1_SIZE, 0) || pwrite_all(ofd, h2, H2_SIZE, H1_SIZE)) die("can't write %s", part_path);
    if (fsync(ofd) != 0 || close(ofd) != 0) die("can't write %s: %s", part_path, strerror(errno));
    close(fd);
    if (rename(part_path, outpath) != 0) die("can't rename %s: %s", part_path, strerror(errno));

    for (size_t i = 0; i < np; i++) fst_free(&parts[i].fst);
    fst_free(&disc_fst);
    free(parts);
    free(raws);
    free(des);
    free(gents);
    free(wr.reused);
    free(pe);
    free(re);
    buf_free(&zr);
    buf_free(&zg);
    free(part_path);
    return 0;
}

/* ================================================================ reader */

typedef struct {
    int fd;
    u64 file_size, iso_size;
    u8 h1[H1_SIZE], h2[H2_SIZE];
    int ok_h1, ok_h2, ok_parts, ok_size;
    u32 comp, chunk, version, compat;
    int level;
    u8 lzma_props[7];
    u8 lzma_props_n;
    u32 np, nr, ng;
    u8 *pe, *re, *ge;
    int is_wia;
} rvz_t;

static int decompress_blob(const rvz_t *r, const u8 *in, size_t n, buf_t *out, u64 expect)
{
    out->n = 0;
    if (r->comp == COMP_NONE) {
        buf_add(out, in, n);
        return 0;
    }
    if (r->comp == COMP_ZSTD) {
        ZSTD_DStream *z = ZSTD_createDStream();
        ZSTD_initDStream(z);
        ZSTD_inBuffer ib = {in, n, 0};
        buf_reserve(out, expect ? expect + 64 : 1 << 20);
        size_t ret = 1;
        while (ib.pos < ib.size || ret != 0) {
            if (out->cap - out->n < 65536) buf_reserve(out, out->cap * 2);
            ZSTD_outBuffer ob = {out->p + out->n, out->cap - out->n, 0};
            ret = ZSTD_decompressStream(z, &ob, &ib);
            out->n += ob.pos;
            if (ZSTD_isError(ret)) {
                ZSTD_freeDStream(z);
                return -1;
            }
            if (ret == 0 && ib.pos == ib.size) break;
            if (ob.pos == 0 && ib.pos == ib.size) {
                ZSTD_freeDStream(z);
                return -1;
            }
        }
        ZSTD_freeDStream(z);
        return 0;
    }
    if (r->comp == COMP_LZMA || r->comp == COMP_LZMA2) {
        lzma_options_lzma opt;
        memset(&opt, 0, sizeof opt);
        lzma_filter f[2] = {{LZMA_VLI_UNKNOWN, NULL}, {LZMA_VLI_UNKNOWN, NULL}};
        if (r->comp == COMP_LZMA) {
            if (r->lzma_props_n < 5) return -1;
            u8 d = r->lzma_props[0];
            if (d >= 9 * 5 * 5) return -1;
            opt.lc = d % 9;
            d /= 9;
            opt.pb = d / 5;
            opt.lp = d % 5;
            opt.dict_size = (u32)r->lzma_props[1] | (u32)r->lzma_props[2] << 8 | (u32)r->lzma_props[3] << 16 |
                            (u32)r->lzma_props[4] << 24;
            f[0].id = LZMA_FILTER_LZMA1;
        } else {
            if (r->lzma_props_n < 1 || r->lzma_props[0] > 40) return -1;
            u8 p = r->lzma_props[0];
            opt.dict_size = p == 40 ? 0xFFFFFFFFu : ((u32)2 | (p & 1)) << (p / 2 + 11);
            f[0].id = LZMA_FILTER_LZMA2;
        }
        f[0].options = &opt;
        lzma_stream s = LZMA_STREAM_INIT;
        if (lzma_raw_decoder(&s, f) != LZMA_OK) return -1;
        buf_reserve(out, expect ? expect + 64 : 1 << 20);
        s.next_in = in;
        s.avail_in = n;
        for (;;) {
            if (out->cap - out->n < 65536) buf_reserve(out, out->cap * 2);
            s.next_out = out->p + out->n;
            s.avail_out = out->cap - out->n;
            lzma_ret ret = lzma_code(&s, LZMA_RUN);
            out->n = out->cap - s.avail_out;
            if (ret == LZMA_STREAM_END) break;
            if (ret != LZMA_OK) {
                lzma_end(&s);
                return -1;
            }
            if (s.avail_in == 0 && s.avail_out != 0) break; /* no end marker */
        }
        lzma_end(&s);
        return 0;
    }
    return -2; /* bzip2, purge: not supported */
}

static int rvz_open(const char *path, rvz_t *r)
{
    memset(r, 0, sizeof *r);
    r->fd = open(path, O_RDONLY);
    if (r->fd < 0) return -1;
    r->file_size = file_size_fd(r->fd);
    if (r->file_size < H1_SIZE + H2_SIZE - 7 || pread_all(r->fd, r->h1, H1_SIZE, 0)) return -2;
    if (memcmp(r->h1, "RVZ\x01", 4) == 0) r->is_wia = 0;
    else if (memcmp(r->h1, "WIA\x01", 4) == 0) r->is_wia = 1;
    else return -2;
    u8 h[20];
    sha1(r->h1, 0x34, h);
    r->ok_h1 = !memcmp(h, r->h1 + 0x34, 20);
    r->version = be32(r->h1 + 4);
    r->compat = be32(r->h1 + 8);
    u32 h2s = be32(r->h1 + 0xC);
    r->iso_size = be64(r->h1 + 0x24);
    r->ok_size = be64(r->h1 + 0x2C) == r->file_size;
    if (h2s < H2_SIZE - 7 || h2s > 0x1000) return -3;
    u8 *h2 = xcalloc(1, h2s > H2_SIZE ? h2s : H2_SIZE);
    if (pread_all(r->fd, h2, h2s, H1_SIZE)) { free(h2); return -3; }
    sha1(h2, h2s, h);
    r->ok_h2 = !memcmp(h, r->h1 + 0x10, 20);
    memcpy(r->h2, h2, H2_SIZE);
    free(h2);
    r->comp = be32(r->h2 + 4);
    r->level = (int)be32(r->h2 + 8);
    r->chunk = be32(r->h2 + 0xC);
    r->lzma_props_n = r->h2[0xD4] > 7 ? 7 : r->h2[0xD4];
    memcpy(r->lzma_props, r->h2 + 0xD5, 7);
    r->np = be32(r->h2 + 0x90);
    u32 pes = be32(r->h2 + 0x94);
    if (r->np > 4096 || pes > 0x1000) return -3;
    u8 *praw = xcalloc(r->np ? r->np : 1, pes ? pes : 1);
    if (pread_all(r->fd, praw, (size_t)r->np * pes, be64(r->h2 + 0x98))) { free(praw); return -3; }
    sha1(praw, (size_t)r->np * pes, h);
    r->ok_parts = !memcmp(h, r->h2 + 0xA0, 20);
    r->pe = xcalloc(r->np ? r->np : 1, PART_ENTRY_SIZE);
    for (u32 i = 0; i < r->np; i++) memcpy(r->pe + i * PART_ENTRY_SIZE, praw + i * pes, pes < PART_ENTRY_SIZE ? pes : PART_ENTRY_SIZE);
    free(praw);
    r->nr = be32(r->h2 + 0xB4);
    r->ng = be32(r->h2 + 0xC4);
    u32 rs = be32(r->h2 + 0xC0), gs = be32(r->h2 + 0xD0);
    u32 gsz = r->is_wia ? 8 : GROUP_ENTRY_SIZE;
    if (r->nr > (1u << 24) || r->ng > (1u << 28) || rs > (1u << 30) || gs > (1u << 30)) return -3;
    u8 *tmp = xmalloc(rs ? rs : 1);
    buf_t out = {0};
    if (pread_all(r->fd, tmp, rs, be64(r->h2 + 0xB8)) ||
        decompress_blob(r, tmp, rs, &out, (u64)r->nr * RAW_ENTRY_SIZE) || out.n < (size_t)r->nr * RAW_ENTRY_SIZE) {
        free(tmp);
        buf_free(&out);
        return -4;
    }
    r->re = out.p;
    memset(&out, 0, sizeof out);
    free(tmp);
    tmp = xmalloc(gs ? gs : 1);
    if (pread_all(r->fd, tmp, gs, be64(r->h2 + 0xC8)) ||
        decompress_blob(r, tmp, gs, &out, (u64)r->ng * gsz) || out.n < (size_t)r->ng * gsz) {
        free(tmp);
        buf_free(&out);
        return -4;
    }
    free(tmp);
    r->ge = xcalloc(r->ng ? r->ng : 1, GROUP_ENTRY_SIZE);
    for (u32 i = 0; i < r->ng; i++) memcpy(r->ge + (size_t)i * GROUP_ENTRY_SIZE, out.p + (size_t)i * gsz, gsz);
    buf_free(&out);
    return 0;
}

static void rvz_close(rvz_t *r)
{
    if (r->fd >= 0) close(r->fd);
    free(r->pe);
    free(r->re);
    free(r->ge);
}

/* decodes one group: exception lists (nlists of them; offsets kept as is)
 * and exactly size bytes of data; data_offset is for the junk generator */
typedef struct {
    u16 off;
    u8 hash[20];
} exc_t;

static int read_group(const rvz_t *r, u32 gi, u64 size, u32 nlists, u64 data_offset, u8 *out, exc_t **excs,
                      u32 *nexc_per_list)
{
    if (gi >= r->ng) return -1;
    const u8 *g = r->ge + (size_t)gi * GROUP_ENTRY_SIZE;
    u64 off = (u64)be32(g) << 2;
    u32 ds = be32(g + 4), packed = r->is_wia ? 0 : be32(g + 8);
    int compressed = r->is_wia ? (r->comp != COMP_NONE) : (int)(ds >> 31);
    if (!r->is_wia) ds &= 0x7FFFFFFFu;
    for (u32 l = 0; l < nlists; l++) nexc_per_list[l] = 0;
    if (ds == 0) {
        memset(out, 0, size);
        return 0;
    }
    if (off + ds > r->file_size) return -1;
    u8 *in = xmalloc(ds);
    if (pread_all(r->fd, in, ds, off)) {
        free(in);
        return -1;
    }
    buf_t dec = {0};
    const u8 *s;
    size_t sn, pos = 0;
    if (compressed) {
        rvz_t rr = *r;
        if (decompress_blob(&rr, in, ds, &dec, size + 0x10000)) {
            free(in);
            buf_free(&dec);
            return -1;
        }
        s = dec.p;
        sn = dec.n;
    } else {
        s = in;
        sn = ds;
    }
    /* the exception lists */
    size_t total = 0;
    for (u32 l = 0; l < nlists; l++) {
        if (pos + 2 > sn) goto bad;
        u32 n = be16(s + pos);
        pos += 2;
        if (pos + (size_t)n * 22 > sn) goto bad;
        *excs = realloc(*excs, (total + n + 1) * sizeof(exc_t));
        for (u32 i = 0; i < n; i++) {
            (*excs)[total + i].off = be16(s + pos);
            memcpy((*excs)[total + i].hash, s + pos + 2, 20);
            pos += 22;
        }
        total += n;
        nexc_per_list[l] = n;
    }
    if (nlists && !compressed) pos = align_up(pos, 4);
    if (pos > sn) goto bad;
    s += pos;
    sn -= pos;
    if (packed) {
        if (packed != sn) goto bad;
        u64 done = 0, p = 0;
        lfg_t lfg;
        while (done < size) {
            if (p + 4 > sn) goto bad;
            u32 n = be32(s + p);
            p += 4;
            int junk = n >> 31;
            n &= 0x7FFFFFFFu;
            if (n > size - done) goto bad;
            if (junk) {
                if (p + SEED_BYTES > sn) goto bad;
                lfg_set_seed(&lfg, s + p);
                p += SEED_BYTES;
                lfg_forward_bytes(&lfg, (size_t)((data_offset + done) % BLOCK_TOTAL_SIZE));
                lfg_get_bytes(&lfg, n, out + done);
            } else {
                if (p + n > sn) goto bad;
                memcpy(out + done, s + p, n);
                p += n;
            }
            done += n;
        }
        if (p != sn) goto bad;
    } else {
        if (sn < size) goto bad;
        memcpy(out, s, size);
    }
    free(in);
    buf_free(&dec);
    return 0;
bad:
    free(in);
    buf_free(&dec);
    return -1;
}

/* ---- the output sink: sequential, overlaps skipped, the disc header from header 2 */
static void sink_write(sink_t *k, const rvz_t *r, u64 off, const u8 *d, u64 n)
{
    if (off + n <= k->pos) return;
    if (off < k->pos) {
        d += k->pos - off;
        n -= k->pos - off;
        off = k->pos;
    }
    if (off > k->pos) die("internal: gap in the decoded data at 0x%llx", (unsigned long long)k->pos);
    u8 head[0x80];
    if (off < 0x80 && r) { /* the first 0x80 bytes come from header 2 */
        u64 m = min64(0x80 - off, n);
        memcpy(head, r->h2 + 0x10 + off, m);
        if (k->fd >= 0 && pwrite_all(k->fd, head, m, off)) die("can't write the output: %s", strerror(errno));
        if (k->hashing) {
            k->crc = (u32)crc32(k->crc, head, (uInt)m);
            EVP_DigestUpdate(k->md5, head, m);
            EVP_DigestUpdate(k->sha, head, m);
        }
        off += m;
        d += m;
        n -= m;
        k->pos = off;
    }
    if (!n) return;
    if (k->fd >= 0 && pwrite_all(k->fd, d, n, off)) die("can't write the output: %s", strerror(errno));
    if (k->hashing) {
        for (u64 x = 0; x < n; x += 1u << 30) {
            u64 m = min64(n - x, 1u << 30);
            k->crc = (u32)crc32(k->crc, d + x, (uInt)m);
        }
        EVP_DigestUpdate(k->md5, d, n);
        EVP_DigestUpdate(k->sha, d, n);
    }
    k->pos = off + n;
}

typedef struct {
    u64 off; /* disc offset (raw: rounded down) */
    int is_part, index, pdi;
} region_t;

static int cmp_region(const void *a, const void *b)
{
    const region_t *x = a, *y = b;
    return x->off < y->off ? -1 : x->off > y->off;
}

u32 rvz_scrubbed_groups;

int rvz_decode(const char *path, sink_t *k, int *h3_bad)
{
    rvz_t r;
    int rc = rvz_open(path, &r);
    if (rc) {
        if (rc == -1) die("can't open %s: %s", path, strerror(errno));
        die("%s: not a readable RVZ/WIA file (damaged header or tables)", path);
    }
    if (!r.ok_h1 || !r.ok_h2 || !r.ok_parts) die("%s: header checksum mismatch (damaged file)", path);
    if (!r.ok_size) die("%s: file size doesn't match its header (truncated?)", path);
    if (r.is_wia && r.comp == COMP_PURGE) die("%s: WIA with purge compression isn't supported", path);
    if (r.comp == COMP_BZIP2) die("%s: bzip2 compression isn't supported", path);
    if (r.comp > COMP_ZSTD) die("%s: unknown compression %u", path, r.comp);
    u32 chunk = r.chunk;
    if (chunk < BLOCK_TOTAL_SIZE || ((chunk & (chunk - 1)) && chunk % GROUP_TOTAL_SIZE)) die("%s: bad chunk size", path);
    if (h3_bad) *h3_bad = 0;

    region_t *rg = xcalloc((size_t)r.nr + 2u * r.np + 1, sizeof(region_t));
    size_t n = 0;
    for (u32 i = 0; i < r.nr; i++) {
        const u8 *e = r.re + (size_t)i * RAW_ENTRY_SIZE;
        if (be64(e + 8) == 0) continue;
        rg[n++] = (region_t){be64(e) - be64(e) % BLOCK_TOTAL_SIZE, 0, (int)i, 0};
    }
    for (u32 i = 0; i < r.np; i++)
        for (int s = 0; s < 2; s++) {
            const u8 *pd = r.pe + (size_t)i * PART_ENTRY_SIZE + 16 + 16 * s;
            if (be32(pd + 4) == 0) continue;
            rg[n++] = (region_t){(u64)be32(pd) * BLOCK_TOTAL_SIZE, 1, (int)i, s};
        }
    qsort(rg, n, sizeof *rg, cmp_region);

    u8 *data = xmalloc(max64(chunk, GROUP_TOTAL_SIZE) + GROUP_TOTAL_SIZE);
    u32 nl_max = (u32)max64(1, chunk / GROUP_TOTAL_SIZE);
    u32 *nexc = xcalloc(nl_max, sizeof(u32));
    exc_t *excs = NULL;
    /* the last raw region, kept to find a partition's H3 table */
    u8 *lastraw = NULL;
    u64 lastraw_off = 0, lastraw_n = 0;
    const u8 *h3_part = NULL;

    for (size_t ri = 0; ri < n; ri++) {
        if (!rg[ri].is_part) {
            const u8 *e = r.re + (size_t)rg[ri].index * RAW_ENTRY_SIZE;
            u64 doff = be64(e), dsize = be64(e + 8);
            u32 gi = be32(e + 16), ng = be32(e + 20);
            u64 skipped = doff % BLOCK_TOTAL_SIZE;
            doff -= skipped;
            dsize += skipped;
            int keep = dsize <= (8u << 20);
            if (keep) {
                free(lastraw);
                lastraw = xmalloc(dsize);
                lastraw_off = doff;
                lastraw_n = dsize;
            }
            for (u32 i = 0; i < ng; i++) {
                u64 go = (u64)i * chunk;
                if (go >= dsize) break;
                u64 sz = min64(chunk, dsize - go);
                if (read_group(&r, gi + i, sz, 0, go, data, &excs, nexc))
                    die("%s: damaged data in group %u", path, gi + i);
                sink_write(k, &r, doff + go, data, sz);
                if (keep) memcpy(lastraw + go, data, sz);
            }
            continue;
        }
        /* Wii partition data: decrypted chunks -> hashed, encrypted 2 MiB groups */
        const u8 *pe = r.pe + (size_t)rg[ri].index * PART_ENTRY_SIZE;
        const u8 *key = pe;
        const u8 *pd = pe + 16 + 16 * rg[ri].pdi;
        u32 first = be32(pd), nsect = be32(pd + 4), gi = be32(pd + 8), ng = be32(pd + 12);
        u32 p_first = be32(pe + 16);
        u64 chunk_dec = (u64)chunk / BLOCK_TOTAL_SIZE * BLOCK_DATA_SIZE;
        u64 total_dec = (u64)nsect * BLOCK_DATA_SIZE;
        u64 wgroups = div_up(nsect, BLOCKS_PER_GROUP);
        u32 nl = (u32)max64(1, chunk / GROUP_TOTAL_SIZE);
        u64 k_per_group = max64(1, GROUP_TOTAL_SIZE / chunk);
        /* the H3 table, if the partition's header is the raw data just before */
        const u8 *h3 = NULL;
        if (lastraw && lastraw_off + lastraw_n >= (u64)first * BLOCK_TOTAL_SIZE && rg[ri].pdi == 0 && lastraw_n >= 0x2C0) {
            /* the partition header starts the raw region (it was stored as its own entry) */
            const u8 *e = NULL;
            for (u32 i = 0; i < r.nr; i++) {
                const u8 *x = r.re + (size_t)i * RAW_ENTRY_SIZE;
                if (be64(x) + be64(x + 8) == (u64)first * BLOCK_TOTAL_SIZE) e = x;
            }
            if (e) {
                u64 po = be64(e);
                if (po >= lastraw_off && po + 0x2C0 <= lastraw_off + lastraw_n) {
                    const u8 *ph = lastraw + (po - lastraw_off);
                    u64 h3o = po + ((u64)be32(ph + 0x2B4) << 2);
                    if (be32(ph) == 0x10001u && h3o >= lastraw_off && h3o + 0x18000 <= lastraw_off + lastraw_n)
                        h3 = lastraw + (h3o - lastraw_off);
                }
            }
        }
        if (rg[ri].pdi == 0) h3_part = h3;
        else h3 = h3_part;

        u8(*dec)[BLOCK_DATA_SIZE] = xmalloc(BLOCKS_PER_GROUP * BLOCK_DATA_SIZE);
        hash_block_t *hb = xmalloc(sizeof(hash_block_t) * BLOCKS_PER_GROUP);
        u8 *enc = xmalloc(BLOCK_TOTAL_SIZE);
        exc_t *gexc = NULL;
        size_t ngexc = 0;
        u64 next_chunk = 0; /* chunks read so far */
        u8 *cbuf = data;    /* decoded chunk (C >= 2 MiB) */
        exc_t *cexc = NULL;
        u32 *cnexc = xcalloc(nl, sizeof(u32));
        for (u64 g = 0; g < wgroups; g++) {
            u64 in_group = min64(BLOCKS_PER_GROUP, nsect - g * BLOCKS_PER_GROUP);
            memset(dec, 0, BLOCKS_PER_GROUP * BLOCK_DATA_SIZE);
            ngexc = 0;
            if (chunk >= GROUP_TOTAL_SIZE) {
                u64 ci = g / nl, li = g % nl;
                if (li == 0) { /* read the next chunk */
                    if (ci >= ng) die("%s: missing data", path);
                    u64 sz = min64(chunk_dec, total_dec - ci * chunk_dec);
                    free(cexc);
                    cexc = NULL;
                    if (read_group(&r, gi + (u32)ci, sz, nl, ci * chunk_dec, cbuf, &cexc, cnexc))
                        die("%s: damaged data in group %u", path, gi + (u32)ci);
                    next_chunk = ci + 1;
                }
                memcpy(dec, cbuf + li * GROUP_DATA_SIZE, in_group * BLOCK_DATA_SIZE);
                u32 skip = 0;
                for (u64 l = 0; l < li; l++) skip += cnexc[l];
                gexc = realloc(gexc, (cnexc[li] + 1) * sizeof(exc_t));
                memcpy(gexc, cexc + skip, cnexc[li] * sizeof(exc_t));
                ngexc = cnexc[li];
            } else {
                for (u64 s = 0; s < k_per_group; s++) {
                    u64 ci = g * k_per_group + s;
                    if (ci * chunk_dec >= total_dec) break;
                    if (ci >= ng) die("%s: missing data", path);
                    u64 sz = min64(chunk_dec, total_dec - ci * chunk_dec);
                    exc_t *ce = NULL;
                    u32 cn = 0;
                    if (read_group(&r, gi + (u32)ci, sz, 1, ci * chunk_dec, (u8 *)dec + s * chunk_dec, &ce, &cn))
                        die("%s: damaged data in group %u", path, gi + (u32)ci);
                    gexc = realloc(gexc, (ngexc + cn + 1) * sizeof(exc_t));
                    for (u32 x = 0; x < cn; x++) {
                        gexc[ngexc + x] = ce[x];
                        gexc[ngexc + x].off = (u16)(ce[x].off + s * (chunk / BLOCK_TOTAL_SIZE) * BLOCK_HEADER_SIZE);
                    }
                    ngexc += cn;
                    free(ce);
                    next_chunk = ci + 1;
                }
            }
            wii_hash_group((const u8(*)[BLOCK_DATA_SIZE])dec, hb);
            for (size_t x = 0; x < ngexc; x++) {
                u32 b = gexc[x].off / BLOCK_HEADER_SIZE, o = gexc[x].off % BLOCK_HEADER_SIZE;
                if (b >= BLOCKS_PER_GROUP || o + 20 > BLOCK_HEADER_SIZE) die("%s: bad hash exception", path);
                memcpy((u8 *)&hb[b] + o, gexc[x].hash, 20);
            }
            int zero_blocks = 0;
            for (u64 b = 0; b < in_group; b++) {
                wii_encrypt_block(key, &hb[b], dec[b], enc);
                if (enc[0] == 0 && !memcmp(enc, enc + 1, BLOCK_TOTAL_SIZE - 1)) zero_blocks++;
                sink_write(k, &r, ((u64)first + g * BLOCKS_PER_GROUP + b) * BLOCK_TOTAL_SIZE, enc, BLOCK_TOTAL_SIZE);
            }
            if (h3) {
                u64 pg = ((u64)first - p_first) / BLOCKS_PER_GROUP + g;
                u8 h[20];
                sha1(hb[0].h2, sizeof hb[0].h2, h);
                /* a group with zeroed 32 KiB blocks was scrubbed (a WBFS or
                 * scrubbed image): its hashes can't match, that isn't damage */
                if (pg * 20 + 20 <= 0x18000 && memcmp(h, h3 + pg * 20, 20) != 0) {
                    if (zero_blocks) rvz_scrubbed_groups++;
                    else if (h3_bad) (*h3_bad)++;
                }
            }
        }
        (void)next_chunk;
        free(cexc);
        free(cnexc);
        free(gexc);
        free(dec);
        free(hb);
        free(enc);
    }
    if (k->pos != r.iso_size) die("%s: decoded %llu bytes, expected %llu", path, (unsigned long long)k->pos,
                                  (unsigned long long)r.iso_size);
    free(lastraw);
    free(excs);
    free(nexc);
    free(data);
    free(rg);
    rvz_close(&r);
    return 0;
}

int is_rvz(const char *path)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    u8 m[4] = {0};
    int ok = pread_all(fd, m, 4, 0) == 0 && (!memcmp(m, "RVZ\x01", 4) || !memcmp(m, "WIA\x01", 4));
    close(fd);
    return ok;
}

static void print_disc(const u8 *hdr)
{
    char t[0x61];
    int plat = platform_of(hdr);
    printf("platform\t%s\n", plat == 2 ? "wii" : plat == 1 ? "gamecube" : "unknown");
    printf("game_id\t%.6s\n", (const char *)hdr);
    for (int i = 0; i < 6; i++)
        if (hdr[i] < 0x20 || hdr[i] > 0x7E) break;
    title(hdr, t, sizeof t);
    printf("title\t%s\n", t);
    printf("disc_number\t%u\n", hdr[6] + 1u);
    printf("revision\t%u\n", hdr[7]);
}

int rvz_info(const char *path)
{
    if (!is_rvz(path)) {
        int fd = open(path, O_RDONLY);
        if (fd < 0) die("can't open %s: %s", path, strerror(errno));
        u8 hdr[0x80];
        u64 sz = file_size_fd(fd);
        if (sz < 0x80 || pread_all(fd, hdr, 0x80, 0)) die("%s: too small", path);
        close(fd);
        if (!platform_of(hdr)) die("%s: not a GameCube or Wii disc image", path);
        printf("format\tiso\n");
        print_disc(hdr);
        printf("iso_size\t%llu\nfile_size\t%llu\n", (unsigned long long)sz, (unsigned long long)sz);
        return 0;
    }
    rvz_t r;
    int rc = rvz_open(path, &r);
    if (rc == -1) die("can't open %s: %s", path, strerror(errno));
    if (rc == -2 || rc == -3) die("%s: damaged header", path);
    printf("format\t%s\n", r.is_wia ? "wia" : "rvz");
    print_disc(r.h2 + 0x10);
    printf("iso_size\t%llu\nfile_size\t%llu\n", (unsigned long long)r.iso_size, (unsigned long long)r.file_size);
    printf("compression\t%s\n", r.comp <= COMP_ZSTD ? comp_name[r.comp] : "unknown");
    printf("compression_level\t%d\n", r.level);
    printf("chunk_size\t%u\n", r.chunk);
    printf("version\t%u.%02x.%02x\n", r.version >> 24, (r.version >> 16) & 0xFF, (r.version >> 8) & 0xFF);
    printf("partitions\t%u\n", r.np);
    printf("groups\t%u\n", r.ng);
    printf("header_sha1\t%s\n", r.ok_h1 ? "ok" : "bad");
    printf("disc_struct_sha1\t%s\n", r.ok_h2 ? "ok" : "bad");
    printf("partition_table_sha1\t%s\n", r.ok_parts ? "ok" : "bad");
    printf("file_size_check\t%s\n", r.ok_size ? "ok" : "bad");
    printf("tables\t%s\n", rc == 0 ? "ok" : "bad");
    rvz_close(&r);
    return 0;
}
