/* chdtool - make and read CHD v5 files (CD, GD-ROM and DVD images).
 *
 *   chdtool create-cd  [-j <threads>] [-c <codecs>] <in.cue|in.gdi|in.iso> <out.chd>
 *   chdtool create-dvd [-j <threads>] [-c <codecs>] <in.iso> <out.chd>
 *   chdtool extract <in.chd> <out.cue|out.gdi|out.iso>
 *   chdtool info <in.chd>
 *   chdtool verify <in.chd>
 *   chdtool hash <in.chd|in.cue|in.gdi|in.iso>
 *
 * Codecs: CD default cdlz,cdzl,cdfl (as chdman); DVD default lzma,zlib.
 * zstd (cdzs, zstd) can be chosen; older readers can't read it.
 * hash prints, per track, the bytes a .bin/.iso of it holds: size, CRC32,
 * SHA-1 (what Redump lists), so an image and its CHD can be compared. */
#define _FILE_OFFSET_BITS 64
#include "chd.h"
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <sys/stat.h>
#include <zlib.h>
#include <openssl/evp.h>

/* ---------------------------------------------------------------- sha1 */
typedef struct { EVP_MD_CTX *c; } sha1_t;
static void sha1_init(sha1_t *s) { s->c = EVP_MD_CTX_new(); EVP_DigestInit_ex(s->c, EVP_sha1(), NULL); }
static void sha1_add(sha1_t *s, const void *p, size_t n) { EVP_DigestUpdate(s->c, p, n); }
static void sha1_done(sha1_t *s, uint8_t out[20]) { unsigned n; EVP_DigestFinal_ex(s->c, out, &n); EVP_MD_CTX_free(s->c); }
static void sha1_buf(const void *p, size_t n, uint8_t out[20]) { sha1_t s; sha1_init(&s); sha1_add(&s, p, n); sha1_done(&s, out); }
static void hex(const uint8_t *p, int n, char *out) { for (int i = 0; i < n; i++) sprintf(out + 2 * i, "%02x", p[i]); }

/* ---------------------------------------------------------------- metadata */
typedef struct { uint32_t tag; uint8_t flags; uint32_t len; uint8_t *data; } meta_t;

/* ---------------------------------------------------------------- reading */
typedef struct {
    FILE *f;
    uint32_t version, compressors[4], hunkbytes, unitbytes, hunkcount;
    uint64_t logical, mapoffset, metaoffset;
    uint8_t rawsha1[20], sha1[20], parentsha1[20];
    uint8_t *map;          /* 12 bytes per hunk: type, len24, offset48, crc16 */
    meta_t *meta; int nmeta;
    codec_ctx *codec[4];
    uint8_t *cbuf;
} chd_t;

static void rd(FILE *f, uint64_t off, void *p, size_t n, const char *what)
{
    if (fseeko(f, (off_t)off, SEEK_SET) || fread(p, 1, n, f) != n) die("can't read the %s", what);
}

static int chd_map_v5(chd_t *c)
{
    c->map = xcalloc(c->hunkcount, 12);
    if (!c->compressors[0]) {   /* uncompressed: 4-byte entries, offset / hunkbytes */
        uint8_t *raw = xmalloc((size_t)c->hunkcount * 4);
        rd(c->f, c->mapoffset, raw, (size_t)c->hunkcount * 4, "map");
        for (uint32_t i = 0; i < c->hunkcount; i++) {
            uint8_t *e = c->map + i * 12;
            e[0] = MAP_NONE; put_u24(e + 1, c->hunkbytes); put_u48(e + 4, (uint64_t)get_u32(raw + 4 * i) * c->hunkbytes);
        }
        free(raw);
        return 0;
    }
    uint8_t h[16];
    rd(c->f, c->mapoffset, h, 16, "map");
    uint32_t mapbytes = get_u32(h);
    uint64_t firstoffs = get_u48(h + 4);
    uint16_t mapcrc = (uint16_t)get_u16(h + 10);
    int lengthbits = h[12], selfbits = h[13], parentbits = h[14];
    uint8_t *comp = xmalloc(mapbytes + 8);
    memset(comp + mapbytes, 0, 8);
    rd(c->f, c->mapoffset + 16, comp, mapbytes, "map");
    bitin_t b; bi_init(&b, comp, mapbytes);
    huff_t hf; huff_init(&hf, 16, 8);
    if (huff_import_rle(&hf, &b)) { free(comp); huff_free(&hf); return -1; }
    uint8_t last = 0; int rep = 0;
    for (uint32_t i = 0; i < c->hunkcount; i++) {
        uint8_t *e = c->map + i * 12;
        if (rep > 0) { e[0] = last; rep--; }
        else {
            int v = huff_decode(&hf, &b);
            if (v == MAP_RLE_SMALL) { e[0] = last; rep = 2 + huff_decode(&hf, &b); }
            else if (v == MAP_RLE_LARGE) { e[0] = last; rep = 2 + 16 + (huff_decode(&hf, &b) << 4); rep += huff_decode(&hf, &b); }
            else e[0] = last = (uint8_t)v;
        }
    }
    uint64_t cur = firstoffs, last_parent = 0;
    uint32_t last_self = 0;
    for (uint32_t i = 0; i < c->hunkcount; i++) {
        uint8_t *e = c->map + i * 12;
        uint64_t off = cur; uint32_t len = 0; uint16_t crc = 0;
        switch (e[0]) {
        case MAP_TYPE0: case MAP_TYPE1: case MAP_TYPE2: case MAP_TYPE3:
            cur += len = bi_read(&b, lengthbits); crc = (uint16_t)bi_read(&b, 16); break;
        case MAP_NONE: cur += len = c->hunkbytes; crc = (uint16_t)bi_read(&b, 16); break;
        case MAP_SELF: last_self = (uint32_t)(off = bi_read(&b, selfbits)); break;
        case MAP_PARENT: off = bi_read(&b, parentbits); last_parent = off; break;
        case MAP_SELF_1: last_self++; /* fall through */
        case MAP_SELF_0: e[0] = MAP_SELF; off = last_self; break;
        case MAP_PARENT_SELF: e[0] = MAP_PARENT; last_parent = off = (uint64_t)i * c->hunkbytes / c->unitbytes; break;
        case MAP_PARENT_1: last_parent += c->hunkbytes / c->unitbytes; /* fall through */
        case MAP_PARENT_0: e[0] = MAP_PARENT; off = last_parent; break;
        default: free(comp); huff_free(&hf); return -1;
        }
        put_u24(e + 1, len); put_u48(e + 4, off); put_u16(e + 10, crc);
    }
    free(comp); huff_free(&hf);
    return crc16(c->map, (size_t)c->hunkcount * 12) == mapcrc ? 0 : -1;
}

static chd_t *chd_open(const char *path)
{
    chd_t *c = xcalloc(1, sizeof(*c));
    c->f = fopen(path, "rb");
    if (!c->f) die("can't open %s: %s", path, strerror(errno));
    uint8_t h[124];
    if (fread(h, 1, 16, c->f) != 16 || memcmp(h, "MComprHD", 8)) die("%s isn't a CHD", path);
    c->version = get_u32(h + 12);
    if (c->version != 5) die("%s is a version %u CHD; only version 5 (chdman 0.146 and later) is supported - convert it with chdman copy", path, c->version);
    rd(c->f, 0, h, 124, "header");
    for (int i = 0; i < 4; i++) c->compressors[i] = get_u32(h + 16 + 4 * i);
    c->logical = get_u64(h + 32); c->mapoffset = get_u64(h + 40); c->metaoffset = get_u64(h + 48);
    c->hunkbytes = get_u32(h + 56); c->unitbytes = get_u32(h + 60);
    memcpy(c->rawsha1, h + 64, 20); memcpy(c->sha1, h + 84, 20); memcpy(c->parentsha1, h + 104, 20);
    if (!c->hunkbytes || c->hunkbytes > 1024 * 1024 || !c->unitbytes) die("%s: bad hunk size", path);
    c->hunkcount = (uint32_t)((c->logical + c->hunkbytes - 1) / c->hunkbytes);
    for (int i = 0; i < 4; i++)
        if (c->compressors[i]) {
            if (!codec_known(c->compressors[i])) { char t[5]; tag_string(c->compressors[i], t); die("%s uses the codec '%s', which isn't supported", path, t); }
            c->codec[i] = codec_new(c->compressors[i], c->hunkbytes);
        }
    if (chd_map_v5(c)) die("%s: the hunk map is damaged", path);
    for (uint64_t off = c->metaoffset; off; ) {
        uint8_t mh[16];
        rd(c->f, off, mh, 16, "metadata");
        c->meta = realloc(c->meta, sizeof(meta_t) * (size_t)(c->nmeta + 1));
        meta_t *m = &c->meta[c->nmeta++];
        m->tag = get_u32(mh); m->flags = mh[4]; m->len = get_u24(mh + 5);
        m->data = xmalloc(m->len + 1);
        rd(c->f, off + 16, m->data, m->len, "metadata");
        m->data[m->len] = 0;
        off = get_u64(mh + 8);
        if (c->nmeta > 100000) die("%s: metadata loops", path);
    }
    c->cbuf = xmalloc(c->hunkbytes * 2 + 64);
    return c;
}

static int chd_read_hunk(chd_t *c, uint32_t i, uint8_t *dst, int depth)
{
    if (i >= c->hunkcount || depth > 4) return -1;
    uint8_t *e = c->map + (size_t)i * 12;
    uint32_t len = get_u24(e + 1);
    uint64_t off = get_u48(e + 4);
    uint16_t crc = (uint16_t)get_u16(e + 10);
    switch (e[0]) {
    case MAP_TYPE0: case MAP_TYPE1: case MAP_TYPE2: case MAP_TYPE3:
        if (!c->codec[e[0]] || len > c->hunkbytes * 2) return -1;
        rd(c->f, off, c->cbuf, len, "hunk");
        if (codec_decompress(c->codec[e[0]], c->cbuf, len, dst)) return -1;
        break;
    case MAP_NONE:
        rd(c->f, off, dst, c->hunkbytes, "hunk");
        break;
    case MAP_SELF:
        return chd_read_hunk(c, (uint32_t)off, dst, depth + 1);
    case MAP_PARENT:
        die("this CHD needs its parent CHD, which isn't supported");
    default:
        return -1;
    }
    if (c->compressors[0] && crc16(dst, c->hunkbytes) != crc) return -1;
    return 0;
}

static int chd_kind(chd_t *c, toc_t *toc)
{
    int cd = 0, dvd = 0;
    memset(toc, 0, sizeof(*toc));
    for (int i = 0; i < c->nmeta; i++) {
        meta_t *m = &c->meta[i];
        if (m->tag == META_CHT2 || m->tag == META_CHGD || m->tag == META_CHTR) {
            if (toc_from_metadata(toc, m->tag, (char *)m->data, i)) die("can't read the track list (%.100s)", (char *)m->data);
            cd = 1;
        } else if (m->tag == META_DVD) dvd = 1;
    }
    if (cd) { toc_finish(toc); return 1; }
    return dvd ? 2 : 0;
}

static void overall_sha1(const uint8_t rawsha1[20], meta_t *meta, int nmeta, uint8_t out[20])
{
    uint8_t (*h)[24] = xcalloc((size_t)nmeta + 1, 24);
    int n = 0;
    for (int i = 0; i < nmeta; i++)
        if (meta[i].flags & 1) { put_u32(h[n], meta[i].tag); sha1_buf(meta[i].data, meta[i].len, h[n] + 4); n++; }
    for (int a = 1; a < n; a++)
        for (int b = a; b > 0 && memcmp(h[b - 1], h[b], 24) > 0; b--) { uint8_t t[24]; memcpy(t, h[b], 24); memcpy(h[b], h[b - 1], 24); memcpy(h[b - 1], t, 24); }
    sha1_t s; sha1_init(&s);
    sha1_add(&s, rawsha1, 20);
    if (n) sha1_add(&s, h, (size_t)n * 24);
    sha1_done(&s, out);
    free(h);
}

/* ---------------------------------------------------------------- writing */
typedef struct {
    uint32_t hunkbytes, ncodecs, codecs[4];
    uint8_t *in;              /* batch of raw hunks */
    uint8_t *out;             /* per hunk: 2*hunkbytes */
    uint32_t *outlen; int *outtype;
    uint32_t count;
    uint32_t next;
    pthread_mutex_t lock;
    codec_ctx **ctx;          /* per thread x codec */
    uint8_t **tmp;            /* per thread */
} pool_t;

typedef struct { pool_t *p; int id; } worker_t;

static void *worker(void *arg)
{
    worker_t *w = arg;
    pool_t *p = w->p;
    for (;;) {
        pthread_mutex_lock(&p->lock);
        uint32_t i = p->next++;
        pthread_mutex_unlock(&p->lock);
        if (i >= p->count) break;
        const uint8_t *src = p->in + (size_t)i * p->hunkbytes;
        uint8_t *dst = p->out + (size_t)i * p->hunkbytes * 2;
        uint32_t best = p->hunkbytes; int bt = MAP_NONE;
        for (uint32_t k = 0; k < p->ncodecs; k++) {
            uint8_t *t = p->tmp[w->id];
            uint32_t n = codec_compress(p->ctx[w->id * 4 + k], src, t, p->hunkbytes * 2);
            if (n && n < best) { best = n; bt = (int)k; memcpy(dst, t, n); }
        }
        p->outlen[i] = best; p->outtype[i] = bt;
    }
    return NULL;
}

typedef void (*reader_fn)(void *ctx, uint64_t hunk, uint32_t count, uint8_t *dst);

typedef struct { uint8_t sha[20]; uint32_t hunk; } seen_t;

static int seen_cmp(const void *a, const void *b) { return memcmp(a, b, 20); }

static void compress_map(FILE *f, uint8_t *map, uint32_t hunkcount, uint64_t *mapoffset)
{
    uint16_t mapcrc = crc16(map, (size_t)hunkcount * 12);
    uint8_t *rle = xmalloc((size_t)hunkcount * 3 + 16), *dest = rle;
    huff_t h; huff_init(&h, 16, 8);
    uint32_t max_self = 0, last_self = 0, max_complen = 0;
    uint8_t lastcomp = 0;
    int count = 0;
    for (uint32_t i = 0; i < hunkcount; i++) {
        uint8_t cur = map[i * 12];
        if (cur == MAP_SELF) {
            uint32_t ref = (uint32_t)get_u48(&map[i * 12 + 4]);
            if (ref == last_self) cur = MAP_SELF_0;
            else if (ref == last_self + 1) cur = MAP_SELF_1;
            else if (ref > max_self) max_self = ref;
            last_self = ref;
        } else {
            uint32_t l = get_u24(&map[i * 12 + 1]);
            if (l > max_complen) max_complen = l;
        }
        if (cur == lastcomp) count++;
        if (cur != lastcomp || i == hunkcount - 1) {
            while (count) {
                if (count < 3) { h.histo[*dest++ = lastcomp]++; count--; }
                else if (count <= 3 + 15) { h.histo[*dest++ = MAP_RLE_SMALL]++; h.histo[*dest++ = (uint8_t)(count - 3)]++; count = 0; }
                else {
                    int tc = count < 3 + 16 + 255 ? count : 3 + 16 + 255;
                    h.histo[*dest++ = MAP_RLE_LARGE]++;
                    h.histo[*dest++ = (uint8_t)((tc - 3 - 16) >> 4)]++;
                    h.histo[*dest++ = (uint8_t)((tc - 3 - 16) & 15)]++;
                    count -= tc;
                }
            }
            if (cur != lastcomp) h.histo[*dest++ = lastcomp = cur]++;
        }
    }
    int lengthbits = bit_width(max_complen), selfbits = bit_width(max_self), parentbits = 0;
    size_t cap = 16 + ((size_t)(12 + (lengthbits + 16 > selfbits ? lengthbits + 16 : selfbits)) * hunkcount) / 8 + 64;
    uint8_t *out = xcalloc(cap, 1);
    bitout_t b; bo_init(&b, out + 16, cap - 16);
    if (huff_build(&h)) die("internal error: map tree");
    huff_export_rle(&h, &b);
    for (uint8_t *s = rle; s < dest; s++) huff_encode(&h, &b, *s);
    lastcomp = 0; count = 0;
    uint8_t *src = rle;
    uint64_t firstoffs = 0;
    for (uint32_t i = 0; i < hunkcount; i++) {
        uint8_t *e = &map[i * 12];
        uint32_t len = get_u24(e + 1);
        uint64_t off = get_u48(e + 4);
        uint16_t crc = (uint16_t)get_u16(e + 10);
        if (count == 0) {
            uint8_t v = *src++;
            if (v == MAP_RLE_SMALL) count = 2 + *src++;
            else if (v == MAP_RLE_LARGE) { count = 2 + 16 + (*src++ << 4); count += *src++; }
            else lastcomp = v;
        } else count--;
        switch (lastcomp) {
        case MAP_TYPE0: case MAP_TYPE1: case MAP_TYPE2: case MAP_TYPE3:
            bo_write(&b, len, lengthbits); bo_write(&b, crc, 16); if (!firstoffs) firstoffs = off; break;
        case MAP_NONE: bo_write(&b, crc, 16); if (!firstoffs) firstoffs = off; break;
        case MAP_SELF: bo_write(&b, (uint32_t)off, selfbits); break;
        default: break;
        }
    }
    uint32_t complen = (uint32_t)bo_flush(&b);
    if (complen > cap - 16) die("internal error: map overflow");
    put_u32(out, complen); put_u48(out + 4, firstoffs); put_u16(out + 10, mapcrc);
    out[12] = (uint8_t)lengthbits; out[13] = (uint8_t)selfbits; out[14] = (uint8_t)parentbits; out[15] = 0;
    if (fseeko(f, 0, SEEK_END)) die("seek");
    *mapoffset = (uint64_t)ftello(f);
    if (fwrite(out, 1, complen + 16, f) != complen + 16) die("can't write the map");
    free(out); free(rle); huff_free(&h);
}

static int g_threads;
static int g_quiet;

static void chd_write(const char *outpath, uint64_t logical, uint32_t hunkbytes, uint32_t unitbytes,
                      const uint32_t codecs[4], meta_t *meta, int nmeta, reader_fn rdr, void *rctx)
{
    char *part = xmalloc(strlen(outpath) + 6);
    sprintf(part, "%s.part", outpath);
    FILE *f = fopen(part, "wb");
    if (!f) die("can't write %s: %s", part, strerror(errno));
    uint8_t hdr[124] = { 0 };
    memcpy(hdr, "MComprHD", 8); put_u32(hdr + 8, 124); put_u32(hdr + 12, 5);
    if (fwrite(hdr, 1, 124, f) != 124) die("write");
    /* metadata, linked in order */
    uint64_t off = 124;
    for (int i = 0; i < nmeta; i++) {
        uint8_t mh[16];
        put_u32(mh, meta[i].tag); mh[4] = meta[i].flags; put_u24(mh + 5, meta[i].len);
        uint64_t next = i + 1 < nmeta ? off + 16 + meta[i].len : 0;
        put_u64(mh + 8, next);
        if (fwrite(mh, 1, 16, f) != 16 || fwrite(meta[i].data, 1, meta[i].len, f) != meta[i].len) die("write");
        off += 16 + meta[i].len;
    }
    uint32_t hunkcount = (uint32_t)((logical + hunkbytes - 1) / hunkbytes);
    uint8_t *map = xcalloc(hunkcount ? hunkcount : 1, 12);
    int T = g_threads > 0 ? g_threads : nproc();
    uint32_t ncodecs = 0;
    while (ncodecs < 4 && codecs[ncodecs]) ncodecs++;
    uint32_t batch = (uint32_t)T * 8;
    if ((uint64_t)batch * hunkbytes > 256u * 1024 * 1024) batch = (uint32_t)(256u * 1024 * 1024 / hunkbytes);
    if (batch < 1) batch = 1;
    pool_t p; memset(&p, 0, sizeof(p));
    p.hunkbytes = hunkbytes; p.ncodecs = ncodecs; memcpy(p.codecs, codecs, sizeof(p.codecs));
    p.in = xmalloc((size_t)batch * hunkbytes);
    p.out = xmalloc((size_t)batch * hunkbytes * 2);
    p.outlen = xcalloc(batch, sizeof(uint32_t)); p.outtype = xcalloc(batch, sizeof(int));
    p.ctx = xcalloc((size_t)T * 4, sizeof(codec_ctx *));
    p.tmp = xcalloc((size_t)T, sizeof(uint8_t *));
    for (int t = 0; t < T; t++) {
        p.tmp[t] = xmalloc((size_t)hunkbytes * 2 + 64);
        for (uint32_t k = 0; k < ncodecs; k++) p.ctx[t * 4 + k] = codec_new(codecs[k], hunkbytes);
    }
    pthread_mutex_init(&p.lock, NULL);
    seen_t *seen = xmalloc(sizeof(seen_t) * (hunkcount ? hunkcount : 1));
    uint32_t nseen = 0, sorted = 0;
    sha1_t raw; sha1_init(&raw);
    uint64_t done_bytes = 0;
    pthread_t *th = xcalloc((size_t)T, sizeof(pthread_t));
    worker_t *wk = xcalloc((size_t)T, sizeof(worker_t));
    for (uint32_t h0 = 0; h0 < hunkcount; h0 += batch) {
        uint32_t n = hunkcount - h0 < batch ? hunkcount - h0 : batch;
        rdr(rctx, h0, n, p.in);
        /* hunks past the end are zeros, and only the logical bytes are hashed */
        for (uint32_t i = 0; i < n; i++) {
            uint64_t start = (uint64_t)(h0 + i) * hunkbytes;
            uint64_t len = logical - start < hunkbytes ? logical - start : hunkbytes;
            if (len < hunkbytes) memset(p.in + (size_t)i * hunkbytes + len, 0, hunkbytes - len);
            sha1_add(&raw, p.in + (size_t)i * hunkbytes, (size_t)len);
        }
        p.count = n; p.next = 0;
        for (int t = 0; t < T; t++) { wk[t].p = &p; wk[t].id = t; pthread_create(&th[t], NULL, worker, &wk[t]); }
        for (int t = 0; t < T; t++) pthread_join(th[t], NULL);
        for (uint32_t i = 0; i < n; i++) {
            uint32_t hn = h0 + i;
            uint8_t *src = p.in + (size_t)i * hunkbytes;
            uint8_t *e = map + (size_t)hn * 12;
            uint16_t crc = crc16(src, hunkbytes);
            seen_t key; sha1_buf(src, hunkbytes, key.sha); key.hunk = hn;
            /* a copy of an earlier hunk: a reference */
            seen_t *hit = sorted ? bsearch(&key, seen, sorted, sizeof(seen_t), seen_cmp) : NULL;
            if (!hit) for (uint32_t k = sorted; k < nseen; k++) if (!memcmp(seen[k].sha, key.sha, 20)) { hit = &seen[k]; break; }
            if (hit) {
                e[0] = MAP_SELF; put_u24(e + 1, 0); put_u48(e + 4, hit->hunk); put_u16(e + 10, 0);   /* (readers rebuild a reference with no CRC) */
                continue;
            }
            seen[nseen++] = key;
            if (nseen - sorted > 4096) { qsort(seen, nseen, sizeof(seen_t), seen_cmp); sorted = nseen; }
            uint64_t pos = (uint64_t)ftello(f);
            if (p.outtype[i] == MAP_NONE) {
                if (fwrite(src, 1, hunkbytes, f) != hunkbytes) die("can't write %s: %s", part, strerror(errno));
                e[0] = MAP_NONE; put_u24(e + 1, hunkbytes);
            } else {
                if (fwrite(p.out + (size_t)i * hunkbytes * 2, 1, p.outlen[i], f) != p.outlen[i]) die("can't write %s: %s", part, strerror(errno));
                e[0] = (uint8_t)p.outtype[i]; put_u24(e + 1, p.outlen[i]);
            }
            put_u48(e + 4, pos); put_u16(e + 10, crc);
        }
        done_bytes += (uint64_t)n * hunkbytes;
        if (!g_quiet) { fprintf(stderr, "\rcompressing: %3d%%", (int)(done_bytes * 100 / ((uint64_t)hunkcount * hunkbytes))); fflush(stderr); }
    }
    if (!g_quiet) fprintf(stderr, "\r                  \r");
    uint64_t mapoffset;
    compress_map(f, map, hunkcount, &mapoffset);
    uint8_t rawsha[20], all[20];
    sha1_done(&raw, rawsha);
    overall_sha1(rawsha, meta, nmeta, all);
    for (uint32_t k = 0; k < 4; k++) put_u32(hdr + 16 + 4 * k, codecs[k]);
    put_u64(hdr + 32, logical); put_u64(hdr + 40, mapoffset); put_u64(hdr + 48, nmeta ? 124 : 0);
    put_u32(hdr + 56, hunkbytes); put_u32(hdr + 60, unitbytes);
    memcpy(hdr + 64, rawsha, 20); memcpy(hdr + 84, all, 20);
    if (fseeko(f, 0, SEEK_SET) || fwrite(hdr, 1, 124, f) != 124) die("write");
    if (fflush(f) || fsync(fileno(f)) || fclose(f)) die("can't write %s: %s", part, strerror(errno));
    if (rename(part, outpath)) die("can't rename %s: %s", part, strerror(errno));
    for (int t = 0; t < T; t++) { free(p.tmp[t]); for (uint32_t k = 0; k < ncodecs; k++) codec_free(p.ctx[t * 4 + k]); }
    free(p.tmp); free(p.ctx); free(p.in); free(p.out); free(p.outlen); free(p.outtype);
    free(seen); free(map); free(th); free(wk); free(part);
}

static void parse_codecs(const char *s, uint32_t out[4])
{
    memset(out, 0, 16);
    if (!strcasecmp(s, "none")) die("uncompressed CHDs aren't made: give one or more codecs");
    char *d = xstrdup(s), *save = NULL;
    int n = 0;
    for (char *t = strtok_r(d, ",", &save); t; t = strtok_r(NULL, ",", &save)) {
        if (strlen(t) != 4 || n >= 4) die("bad codec list: %s", s);
        uint32_t c = CHD_TAG(t[0], t[1], t[2], t[3]);
        if (!codec_known(c)) die("unknown codec: %s", t);
        out[n++] = c;
    }
    free(d);
}

/* ---------------------------------------------------------------- create */
static void cd_reader(void *ctx, uint64_t hunk, uint32_t count, uint8_t *dst)
{
    toc_read_frames(ctx, hunk * CD_FRAMES_PER_HUNK, count * CD_FRAMES_PER_HUNK, dst);
}

typedef struct { FILE *f; uint64_t size; } raw_t;
static void raw_reader(void *ctx, uint64_t hunk, uint32_t count, uint8_t *dst)
{
    raw_t *r = ctx;
    uint64_t off = hunk * 4096;   /* DVD hunk */
    size_t want = (size_t)count * 4096, got = 0;
    memset(dst, 0, want);
    if (off < r->size) {
        if (fseeko(r->f, (off_t)off, SEEK_SET)) die("seek");
        uint64_t left = r->size - off;
        size_t n = left < want ? (size_t)left : want;
        got = fread(dst, 1, n, r->f);
        if (got != n) die("can't read the image");
    }
}

static int has_ext(const char *p, const char *e)
{
    size_t a = strlen(p), b = strlen(e);
    return a > b && !strcasecmp(p + a - b, e);
}

static meta_t *cd_meta(toc_t *toc, int *n)
{
    meta_t *m = xcalloc((size_t)toc->numtrks, sizeof(meta_t));
    for (int t = 0; t < toc->numtrks; t++) {
        track_t *k = &toc->trk[t];
        char pg[40], buf[256];
        if (k->pgdatasize > 0) snprintf(pg, sizeof(pg), "V%s", type_string(k->pgtype));
        else snprintf(pg, sizeof(pg), "%s", type_string(k->pgtype));
        if (toc->gdrom)
            snprintf(buf, sizeof(buf), "TRACK:%d TYPE:%s SUBTYPE:%s FRAMES:%d PAD:%d PREGAP:%d PGTYPE:%s PGSUB:%s POSTGAP:%d",
                     t + 1, type_string(k->type), sub_string(k->subtype), k->frames, k->padframes, k->pregap, pg, sub_string(k->pgsub), k->postgap);
        else
            snprintf(buf, sizeof(buf), "TRACK:%d TYPE:%s SUBTYPE:%s FRAMES:%d PREGAP:%d PGTYPE:%s PGSUB:%s POSTGAP:%d",
                     t + 1, type_string(k->type), sub_string(k->subtype), k->frames, k->pregap, pg, sub_string(k->pgsub), k->postgap);
        m[t].tag = toc->gdrom ? META_CHGD : META_CHT2;
        m[t].flags = 1;
        m[t].len = (uint32_t)strlen(buf) + 1;
        m[t].data = (uint8_t *)xstrdup(buf);
    }
    *n = toc->numtrks;
    return m;
}

static int cmd_create_cd(const char *in, const char *out, const char *codecs)
{
    toc_t toc;
    int r;
    if (has_ext(in, ".cue")) r = parse_cue(in, &toc);
    else if (has_ext(in, ".gdi")) r = parse_gdi(in, &toc);
    else { toc_iso(in, &toc); r = toc.trk[0].frames ? 0 : -1; }
    if (r) die("can't read %s as a disc image", in);
    toc_finish(&toc);
    uint64_t frames = toc_total_frames(&toc);
    uint32_t cod[4] = { CODEC_CDLZ, CODEC_CDZL, CODEC_CDFL, 0 };
    if (codecs) parse_codecs(codecs, cod);
    int nm; meta_t *m = cd_meta(&toc, &nm);
    chd_write(out, frames * CD_FRAME, CD_FRAME * CD_FRAMES_PER_HUNK, CD_FRAME, cod, m, nm, cd_reader, &toc);
    toc_close();
    return 0;
}

static int cmd_create_dvd(const char *in, const char *out, const char *codecs)
{
    raw_t r;
    r.f = fopen(in, "rb");
    if (!r.f) die("can't open %s: %s", in, strerror(errno));
    struct stat st; fstat(fileno(r.f), &st); r.size = (uint64_t)st.st_size;
    if (!r.size || r.size % 2048) die("%s: the size isn't a multiple of 2048 bytes (not a DVD image)", in);
    uint32_t cod[4] = { CODEC_LZMA, CODEC_ZLIB, 0, 0 };
    if (codecs) parse_codecs(codecs, cod);
    meta_t m = { META_DVD, 1, 1, (uint8_t *)"" };
    chd_write(out, r.size, 4096, 2048, cod, &m, 1, raw_reader, &r);
    fclose(r.f);
    return 0;
}

/* ---------------------------------------------------------------- per-track hashes */
typedef struct { uint64_t size; uLong crc; sha1_t sha; } trackhash_t;

static void th_add(trackhash_t *h, const uint8_t *p, size_t n) { h->size += n; h->crc = crc32(h->crc, p, (uInt)n); sha1_add(&h->sha, p, n); }
static void th_print(int t, const char *type, trackhash_t *h)
{
    uint8_t s[20]; char x[41];
    (void)type;
    sha1_done(&h->sha, s); hex(s, 20, x);
    printf("track\t%d\t%llu\t%08lx\t%s\n", t, (unsigned long long)h->size, h->crc, x);
}

/* the bytes each track's file holds, decoded from a CD CHD; with outdir,
 * also written as <base> (Track N).bin (or <base>.bin for one track) */
typedef struct { chd_t *c; uint8_t *hunk; int64_t have; } chdsrc_t;
static const uint8_t *chd_frame(chdsrc_t *s, uint64_t frame)
{
    uint64_t byte = frame * CD_FRAME;
    int64_t h = (int64_t)(byte / s->c->hunkbytes);
    if (h != s->have) {
        if (chd_read_hunk(s->c, (uint32_t)h, s->hunk, 0)) die("hunk %lld is damaged", (long long)h);
        s->have = h;
    }
    return s->hunk + (byte % s->c->hunkbytes);
}

static char *track_file(const char *base, int ntracks, int t)
{
    char *r = xmalloc(strlen(base) + 32);
    if (ntracks > 1) sprintf(r, "%s (Track %d).bin", base, t + 1);
    else sprintf(r, "%s.bin", base);
    return r;
}

static const char *cue_type(const track_t *k)
{
    switch (k->type) {
    case TRK_MODE1: return "MODE1/2048";
    case TRK_MODE1_RAW: return "MODE1/2352";
    case TRK_MODE2: return "MODE2/2336";
    case TRK_MODE2_FORM1: return "MODE2/2048";
    case TRK_MODE2_FORM2: return "MODE2/2324";
    case TRK_MODE2_FORM_MIX: return "MODE2/2336";
    case TRK_MODE2_RAW: return "MODE2/2352";
    default: return "AUDIO";
    }
}

static void msf_str(int f, char *out) { sprintf(out, "%02d:%02d:%02d", f / (75 * 60), (f / 75) % 60, f % 75); }

static int cd_tracks(chd_t *c, toc_t *toc, const char *outpath, int print)
{
    chdsrc_t s = { c, xmalloc(c->hunkbytes), -1 };
    char *base = NULL, *dir = NULL;
    FILE *cue = NULL;
    int iso = outpath && has_ext(outpath, ".iso");   /* one 2048-byte track: a plain image */
    if (iso) {
        if (toc->numtrks != 1 || toc->trk[0].datasize != 2048 || toc->trk[0].subsize) die("only a CD of one data track of 2048-byte sectors makes an .iso: extract it to a .cue");
        base = xstrdup(outpath); dir = xstrdup("");
    } else if (outpath) {
        base = xstrdup(outpath);
        char *dot = strrchr(base, '.'); if (dot && !strchr(dot, '/')) *dot = 0;
        cue = fopen(outpath, "w");
        if (!cue) die("can't write %s: %s", outpath, strerror(errno));
        if (toc->gdrom) fprintf(cue, "%d\n", toc->numtrks);
        dir = xstrdup(outpath); char *sl = strrchr(dir, '/'); if (sl) sl[1] = 0; else dir[0] = 0;
    }
    uint64_t start = 0;
    int phys = 0;
    for (int t = 0; t < toc->numtrks; t++) {
        track_t *k = &toc->trk[t];
        int bpf = k->datasize + k->subsize;
        int n = k->frames - k->padframes;
        trackhash_t h = { 0, crc32(0, NULL, 0), { 0 } }; sha1_init(&h.sha);
        FILE *bin = NULL; char *bname = NULL;
        if (outpath) {
            if (iso) { bname = xmalloc(strlen(outpath) + 6); sprintf(bname, "%s.part", outpath); }
            else bname = track_file(base, toc->numtrks, t);
            bin = fopen(bname, "wb");
            if (!bin) die("can't write %s: %s", bname, strerror(errno));
        }
        uint8_t fr[CD_FRAME];
        for (int i = 0; i < n; i++) {
            memcpy(fr, chd_frame(&s, start + (uint64_t)i), CD_FRAME);
            if (k->swap) for (int j = 0; j < CD_SECTOR; j += 2) { uint8_t x = fr[j]; fr[j] = fr[j + 1]; fr[j + 1] = x; }
            th_add(&h, fr, (size_t)bpf);
            if (bin && fwrite(fr, 1, (size_t)bpf, bin) != (size_t)bpf) die("can't write %s", bname);
        }
        if (bin && fclose(bin)) die("can't write %s", bname);
        if (iso && rename(bname, outpath)) die("can't write %s", outpath);
        if (print) th_print(t + 1, type_string(k->type), &h); else { uint8_t x[20]; sha1_done(&h.sha, x); }
        if (cue) {
            const char *fname = bname + strlen(dir);
            if (toc->gdrom) {
                /* LBA: where the track's data starts (the high-density area at 45000) */
                if (t > 0) phys += toc->trk[t - 1].frames;
                fprintf(cue, "%d %d %d %d \"%s\" 0\n", t + 1, phys + k->pregap, k->type == TRK_AUDIO ? 0 : 4, k->datasize, fname);
            } else {
                char m1[16], m2[16];
                if (t == 0 || toc->numtrks > 1) fprintf(cue, "FILE \"%s\" BINARY\n", fname);
                fprintf(cue, "  TRACK %02d %s\n", t + 1, k->type == TRK_AUDIO ? "AUDIO" : cue_type(k));
                if (k->pregap && k->pgdatasize) { msf_str(0, m1); msf_str(k->pregap, m2); fprintf(cue, "    INDEX 00 %s\n    INDEX 01 %s\n", m1, m2); }
                else { if (k->pregap) { msf_str(k->pregap, m1); fprintf(cue, "    PREGAP %s\n", m1); } msf_str(0, m2); fprintf(cue, "    INDEX 01 %s\n", m2); }
                if (k->postgap) { msf_str(k->postgap, m1); fprintf(cue, "    POSTGAP %s\n", m1); }
            }
        }
        free(bname);
        start += (uint64_t)(k->frames + k->extraframes);
    }
    if (cue && fclose(cue)) die("can't write %s", outpath);
    free(base); free(dir); free(s.hunk);
    return 0;
}

static int dvd_data(chd_t *c, const char *outpath, int print)
{
    uint8_t *hk = xmalloc(c->hunkbytes);
    trackhash_t h = { 0, crc32(0, NULL, 0), { 0 } }; sha1_init(&h.sha);
    FILE *o = NULL;
    char *part = NULL;
    if (outpath) {
        part = xmalloc(strlen(outpath) + 6); sprintf(part, "%s.part", outpath);
        o = fopen(part, "wb");
        if (!o) die("can't write %s: %s", part, strerror(errno));
    }
    for (uint32_t i = 0; i < c->hunkcount; i++) {
        if (chd_read_hunk(c, i, hk, 0)) die("hunk %u is damaged", i);
        uint64_t st = (uint64_t)i * c->hunkbytes;
        size_t n = c->logical - st < c->hunkbytes ? (size_t)(c->logical - st) : c->hunkbytes;
        th_add(&h, hk, n);
        if (o && fwrite(hk, 1, n, o) != n) die("can't write %s", part);
    }
    if (print) th_print(1, "DVD", &h); else { uint8_t x[20]; sha1_done(&h.sha, x); }
    if (o) { if (fclose(o) || rename(part, outpath)) die("can't write %s", outpath); }
    free(part); free(hk);
    return 0;
}

static int cmd_hash(const char *in)
{
    if (has_ext(in, ".chd")) {
        chd_t *c = chd_open(in);
        toc_t toc;
        int kind = chd_kind(c, &toc);
        if (kind == 1) return cd_tracks(c, &toc, NULL, 1);
        return dvd_data(c, NULL, 1);
    }
    toc_t toc;
    int r;
    if (has_ext(in, ".cue")) r = parse_cue(in, &toc);
    else if (has_ext(in, ".gdi")) r = parse_gdi(in, &toc);
    else {
        /* a plain image: the file */
        FILE *f = fopen(in, "rb");
        if (!f) die("can't open %s", in);
        trackhash_t h = { 0, crc32(0, NULL, 0), { 0 } }; sha1_init(&h.sha);
        uint8_t *b = xmalloc(1 << 20); size_t n;
        while ((n = fread(b, 1, 1 << 20, f)) > 0) th_add(&h, b, n);
        fclose(f); free(b);
        th_print(1, "DVD", &h);
        return 0;
    }
    if (r) die("can't read %s as a disc image", in);
    for (int t = 0; t < toc.numtrks; t++) {
        track_t *k = &toc.trk[t];
        int bpf = k->datasize + k->subsize, n = k->frames - k->padframes;
        FILE *f = fopen(k->fname, "rb");
        if (!f || fseeko(f, (off_t)k->offset, SEEK_SET)) die("can't read %s", k->fname);
        trackhash_t h = { 0, crc32(0, NULL, 0), { 0 } }; sha1_init(&h.sha);
        uint8_t *b = xmalloc((size_t)bpf * 256);
        for (int i = 0; i < n; i += 256) {
            int m = n - i < 256 ? n - i : 256;
            if (fread(b, (size_t)bpf, (size_t)m, f) != (size_t)m) die("can't read %s", k->fname);
            th_add(&h, b, (size_t)bpf * (size_t)m);
        }
        fclose(f); free(b);
        th_print(t + 1, type_string(k->type), &h);
    }
    return 0;
}

static int cmd_extract(const char *in, const char *out)
{
    chd_t *c = chd_open(in);
    toc_t toc;
    int kind = chd_kind(c, &toc);
    if (kind == 1) {
        if (toc.gdrom && !has_ext(out, ".gdi")) die("this is a GD-ROM (Dreamcast): extract it to a .gdi");
        if (!toc.gdrom && !has_ext(out, ".cue") && !has_ext(out, ".iso")) die("this is a CD: extract it to a .cue (or an .iso, for one 2048-byte data track)");
        return cd_tracks(c, &toc, out, 0);
    }
    if (kind == 2 || c->unitbytes == 2048) return dvd_data(c, out, 0);
    die("%s holds neither a CD nor a DVD (a hard disk or LaserDisc CHD?)", in);
}

static int cmd_info(const char *in)
{
    chd_t *c = chd_open(in);
    toc_t toc;
    int kind = chd_kind(c, &toc);
    char x[41], t[5];
    struct stat st; stat(in, &st);
    printf("format\tchd\nversion\t%u\n", c->version);
    printf("kind\t%s\n", kind == 1 ? (toc.gdrom ? "gdrom" : "cd") : kind == 2 ? "dvd" : "other");
    printf("logical_size\t%llu\nfile_size\t%llu\nhunk_bytes\t%u\nunit_bytes\t%u\nhunks\t%u\n",
           (unsigned long long)c->logical, (unsigned long long)st.st_size, c->hunkbytes, c->unitbytes, c->hunkcount);
    printf("compression\t");
    for (int i = 0; i < 4 && c->compressors[i]; i++) { tag_string(c->compressors[i], t); printf("%s%s", i ? "," : "", t); }
    if (!c->compressors[0]) printf("none");
    printf("\n");
    hex(c->sha1, 20, x); printf("sha1\t%s\n", x);
    hex(c->rawsha1, 20, x); printf("data_sha1\t%s\n", x);
    int parent = 0; for (int i = 0; i < 20; i++) parent |= c->parentsha1[i];
    printf("parent\t%s\n", parent ? "yes" : "no");
    if (kind == 1) {
        printf("tracks\t%d\n", toc.numtrks);
        for (int i = 0; i < toc.numtrks; i++) {
            track_t *k = &toc.trk[i];
            printf("track\t%d\t%s\t%s\t%d\t%d\n", i + 1, type_string(k->type), sub_string(k->subtype), k->frames, k->pregap);
        }
    }
    return 0;
}

static int cmd_verify(const char *in)
{
    chd_t *c = chd_open(in);
    uint8_t *hk = xmalloc(c->hunkbytes);
    sha1_t raw; sha1_init(&raw);
    int bad = 0;
    for (uint32_t i = 0; i < c->hunkcount; i++) {
        if (chd_read_hunk(c, i, hk, 0)) { fprintf(stderr, "chdtool: hunk %u is damaged\n", i); bad = 1; memset(hk, 0, c->hunkbytes); }
        uint64_t st = (uint64_t)i * c->hunkbytes;
        size_t n = c->logical - st < c->hunkbytes ? (size_t)(c->logical - st) : c->hunkbytes;
        sha1_add(&raw, hk, n);
    }
    uint8_t r[20], all[20];
    sha1_done(&raw, r);
    if (memcmp(r, c->rawsha1, 20)) { fprintf(stderr, "chdtool: the data's SHA-1 doesn't match the header's\n"); bad = 1; }
    overall_sha1(r, c->meta, c->nmeta, all);
    if (memcmp(all, c->sha1, 20)) { fprintf(stderr, "chdtool: the overall SHA-1 doesn't match the header's\n"); bad = 1; }
    if (!bad) printf("ok\n");
    free(hk);
    return bad;
}

static void usage(void)
{
    fputs("Usage: chdtool create-cd  [-j <threads>] [-c <codecs>] <in.cue|in.gdi|in.iso> <out.chd>\n"
          "       chdtool create-dvd [-j <threads>] [-c <codecs>] <in.iso> <out.chd>\n"
          "       chdtool extract <in.chd> <out.cue|out.gdi|out.iso>\n"
          "       chdtool info|verify <in.chd>\n"
          "       chdtool hash <in.chd|in.cue|in.gdi|in.iso>\n", stderr);
    exit(2);
}

int main(int argc, char **argv)
{
    if (argc < 2) usage();
    const char *cmd = argv[1], *codecs = NULL;
    int i = 2;
    for (; i < argc && argv[i][0] == '-' && argv[i][1]; i++) {
        if (!strcmp(argv[i], "-j") && i + 1 < argc) g_threads = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-c") && i + 1 < argc) codecs = argv[++i];
        else if (!strcmp(argv[i], "-q")) g_quiet = 1;
        else usage();
    }
    if (!isatty(2)) g_quiet = 1;
    int n = argc - i;
    char **a = argv + i;
    if (!strcmp(cmd, "create-cd") && n == 2) return cmd_create_cd(a[0], a[1], codecs);
    if (!strcmp(cmd, "create-dvd") && n == 2) return cmd_create_dvd(a[0], a[1], codecs);
    if (!strcmp(cmd, "extract") && n == 2) return cmd_extract(a[0], a[1]);
    if (!strcmp(cmd, "info") && n == 1) return cmd_info(a[0]);
    if (!strcmp(cmd, "verify") && n == 1) return cmd_verify(a[0]);
    if (!strcmp(cmd, "hash") && n == 1) return cmd_hash(a[0]);
    usage();
}
