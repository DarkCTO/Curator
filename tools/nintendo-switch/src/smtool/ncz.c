/* ncz.c - NCZ (compressed NCA) support for switch-compress.sh: the
 * compiled counterpart of lib/ncz.sh, following the same op_* / --pure
 * split as every other smtool module (see main.c and switch-merge.sh).
 *
 * Subcommands (all read NCAs in place inside a container at <offset>):
 *   ncz-nca-info  <container> <offset> --keys <keys>
 *   ncz-sections  <container> <offset> <nca_size> --keys <keys> [--titlekey <hex32>]
 *   ncz-compress  <container> <offset> <nca_size> <sections_file>
 *                 --level <1-22> [--long] [--threads <n>] [--block <exp>]   (NCZ -> stdout)
 *   ncz-decompress <container> <offset> <ncz_size>                         (NCA -> stdout)
 *   nca-decrypt   <container> <offset> <nca_size> --keys <keys> [--titlekey <hex32>] [--compat]
 *   nca-encrypt   <container> <offset> <nca_size> --keys <keys> [--titlekey <hex32>] [--compat]
 *   nca-header / nca-read (switch-check, switch-scan: see the end of this file)
 *                 (for switch-decrypt.sh / switch-encrypt.sh; NCA -> stdout,
 *                 see lib/ncz.sh ncz_nca_crypt for the format)
 *
 * The NCZ format and every rule below (section list, BKTR split, gap
 * handling, block layout) is documented in lib/ncz.sh's header comment;
 * this file is a straight port of that bash implementation, and
 * tests/ncz_roundtrip.sh checks both produce identical output.
 */
#include "common.h"
#include "crypto.h"
#include "nca_common.h"

#include <openssl/evp.h>
#include <openssl/sha.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <sys/types.h>
#include <unistd.h>
#include <zstd.h>

#define NCZ_INCOMPRESSIBLE 0x4000ULL
#define CHUNK (1u << 20)

static uint32_t le32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t le64(const unsigned char *p) {
    return (uint64_t)le32(p) | ((uint64_t)le32(p + 4) << 32);
}
static void put_le(unsigned char *p, uint64_t v, int n) {
    for (int i = 0; i < n; i++) { p[i] = (unsigned char)(v & 0xFF); v >>= 8; }
}
static int parse_u64(const char *s, uint64_t *out) {
    char *end;
    unsigned long long v = strtoull(s, &end, 0);
    if (!*s || *end) return 1;
    *out = v;
    return 0;
}
static int parse_hex16(const char *hex, unsigned char out[16]) {
    size_t n;
    unsigned char *b = hex_decode(hex, &n);
    if (!b || n != 16) { free(b); return 1; }
    memcpy(out, b, 16);
    free(b);
    return 0;
}

/* pread_full - read exactly len bytes at off (0 on success). */
static int pread_full(int fd, void *buf, size_t len, uint64_t off) {
    unsigned char *p = buf;
    while (len) {
        ssize_t r = pread(fd, p, len, (off_t)off);
        if (r <= 0) return 1;
        p += r; len -= (size_t)r; off += (uint64_t)r;
    }
    return 0;
}
static int open_container(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) fprintf(stderr, "could not open %s\n", path);
    return fd;
}
static int write_full(FILE *out, const void *buf, size_t len) {
    return fwrite(buf, 1, len, out) == len ? 0 : 1;
}

/* ---------------------------------------------------------------- AES-CTR */

/* A streaming AES-128-CTR context positioned at an absolute NCA offset:
 * IV = counter[0..7] || be64(offset >> 4). Unaligned starts are handled
 * by burning the extra keystream bytes first. */
typedef struct { EVP_CIPHER_CTX *ctx; } ctr_t;

static int ctr_init(ctr_t *c, const unsigned char key[16], const unsigned char counter[16], uint64_t abs_off) {
    unsigned char iv[16];
    uint64_t aligned = abs_off & ~15ULL, blk = aligned >> 4;
    memcpy(iv, counter, 8);
    for (int i = 0; i < 8; i++) iv[15 - i] = (unsigned char)(blk >> (8 * i));
    c->ctx = EVP_CIPHER_CTX_new();
    if (!c->ctx || EVP_EncryptInit_ex(c->ctx, EVP_aes_128_ctr(), NULL, key, iv) != 1) return 1;
    unsigned char junk[16], out[32];
    int ol, pre = (int)(abs_off - aligned);
    if (pre) {
        memset(junk, 0, sizeof junk);
        if (EVP_EncryptUpdate(c->ctx, out, &ol, junk, pre) != 1) return 1;
    }
    return 0;
}
static int ctr_apply(ctr_t *c, unsigned char *buf, size_t len) {
    int ol;
    while (len) {
        int n = len > (1u << 30) ? (1 << 30) : (int)len;
        if (EVP_EncryptUpdate(c->ctx, buf, &ol, buf, n) != 1) return 1;
        buf += n; len -= (size_t)n;
    }
    return 0;
}
static void ctr_free(ctr_t *c) { EVP_CIPHER_CTX_free(c->ctx); c->ctx = NULL; }

/* ---------------------------------------------------------------- sections */

typedef struct {
    uint64_t off, size;
    int type;
    unsigned char key[16], ctr[16];
} ncz_section_t;

typedef struct { ncz_section_t *v; size_t n, cap; } section_list_t;

static void sl_push(section_list_t *l, uint64_t off, uint64_t size, int type, const unsigned char key[16], const unsigned char ctr[16]) {
    if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 16; l->v = realloc(l->v, l->cap * sizeof *l->v); }
    ncz_section_t *s = &l->v[l->n++];
    s->off = off; s->size = size; s->type = type;
    memcpy(s->key, key, 16); memcpy(s->ctr, ctr, 16);
}

static int load_header(const char *path, uint64_t base, const char *keys, unsigned char h[NCA_HEADER_SIZE], int *plain);

static int keys_from_args(int argc, char **argv, const char **keys, const char **titlekey) {
    for (int i = 0; i < argc; i++) {
        if (!strcmp(argv[i], "--keys") && i + 1 < argc) *keys = argv[++i];
        else if (titlekey && !strcmp(argv[i], "--titlekey") && i + 1 < argc) *titlekey = argv[++i];
    }
    return *keys ? 0 : 1;
}

int cmd_ncz_nca_info(int argc, char **argv) {
    const char *keys = NULL;
    uint64_t off;
    if (argc < 2 || parse_u64(argv[1], &off) || keys_from_args(argc - 2, argv + 2, &keys, NULL)) {
        fprintf(stderr, "usage: ncz-nca-info <container> <offset> --keys <keys_file>\n");
        return 1;
    }
    unsigned char h[NCA_HEADER_SIZE];
    int plain;
    if (load_header(argv[0], off, keys, h, &plain)) {
        /* not an NCA3 we can read: report it rather than fail */
        if (nca_decrypt_header_at(argv[0], off, keys, h)) return 1;
        plain = 0;
    }
    print_kv_u64("NCA_PLAIN", (uint64_t)plain);
    print_kv_u64("NCA_MAGIC_OK", memcmp(h + 0x200, "NCA3", 4) == 0);
    print_kv_u64("NCA_CONTENT_TYPE", h[0x205]);
    print_kv_u64("NCA_MKEY_REV", (uint64_t)nca_crypto_type(h));
    print_kv_u64("NCA_KAEK_INDEX", h[0x207]);
    print_kv_hex("NCA_RIGHTS_ID", h + 0x230, 16);
    return 0;
}

/* Appends the NCZ sections of one BKTR fs section: one per subsection
 * entry (counter bytes 4-7 = entry ctr, big-endian), then the tail. */
static int bktr_sections(int fd, uint64_t base, const unsigned char *fs, uint64_t sec_off, uint64_t sec_size,
                         const unsigned char key[16], const unsigned char base_ctr[16], int data_plain,
                         section_list_t *out) {
    uint64_t tbl_off = le64(fs + 0x120), tbl_size = le64(fs + 0x128);
    if (tbl_size < 0x4000 || tbl_size > (1ULL << 32)) { fprintf(stderr, "implausible BKTR subsection table size %llu\n", (unsigned long long)tbl_size); return 1; }
    unsigned char *t = malloc(tbl_size);
    if (!t || pread_full(fd, t, tbl_size, base + sec_off + tbl_off)) { free(t); fprintf(stderr, "could not read BKTR subsection table\n"); return 1; }
    if (!data_plain) {   /* a decrypted NCA already holds the table in the clear */
        ctr_t c;
        if (ctr_init(&c, key, base_ctr, sec_off + tbl_off) || ctr_apply(&c, t, tbl_size)) { free(t); return 1; }
        ctr_free(&c);
    }

    uint32_t nb = le32(t + 4);
    uint64_t *offs = NULL; uint32_t *ctrs = NULL; size_t n = 0, cap = 0;
    uint64_t table_end = 0;
    for (uint32_t b = 0; b < nb; b++) {
        uint64_t bo = 0x4000ULL + (uint64_t)b * 0x4000ULL;
        if (bo + 0x10 > tbl_size) break;
        uint32_t ne = le32(t + bo + 4);
        table_end = le64(t + bo + 8);
        for (uint32_t e = 0; e < ne && bo + 0x10 + (uint64_t)(e + 1) * 0x10 <= tbl_size; e++) {
            const unsigned char *ep = t + bo + 0x10 + (uint64_t)e * 0x10;
            if (n == cap) { cap = cap ? cap * 2 : 64; offs = realloc(offs, cap * 8); ctrs = realloc(ctrs, cap * 4); }
            offs[n] = le64(ep); ctrs[n] = le32(ep + 12); n++;
        }
    }
    free(t);
    if (n == 0) { sl_push(out, sec_off, sec_size, 3, key, base_ctr); free(offs); free(ctrs); return 0; }
    for (size_t j = 0; j < n; j++) {
        uint64_t e = (j + 1 < n) ? offs[j + 1] : table_end;
        unsigned char ctr[16];
        memcpy(ctr, base_ctr, 4);
        ctr[4] = (unsigned char)(ctrs[j] >> 24); ctr[5] = (unsigned char)(ctrs[j] >> 16);
        ctr[6] = (unsigned char)(ctrs[j] >> 8);  ctr[7] = (unsigned char)ctrs[j];
        memset(ctr + 8, 0, 8);
        sl_push(out, sec_off + offs[j], e - offs[j], 3, key, ctr);
    }
    uint64_t tail = sec_off + table_end;
    sl_push(out, tail, sec_off + sec_size - tail, 3, key, base_ctr);
    free(offs); free(ctrs);
    return 0;
}

/* content_key - the NCA's AES-CTR key from its (plaintext) header: the
 * ticket's titlekey when it has a rights ID, else key area slot 2. */
static int content_key(const unsigned char *h, const char *keys, const char *titlekey_hex, unsigned char key[16]) {
    static const unsigned char zero16[16];
    if (memcmp(h + 0x230, zero16, 16) != 0) {
        unsigned char tk[16];
        if (!titlekey_hex || parse_hex16(titlekey_hex, tk)) {
            char *rid = hex_encode(h + 0x230, 16);
            fprintf(stderr, "missing title key for rights ID %s (no matching ticket in this file)\n", rid);
            free(rid);
            return 1;
        }
        return nca_content_key_titlekey(tk, nca_crypto_type(h), keys, key);
    }
    return nca_content_key_standard(h, keys, key);
}

/* compute_sections - the NCZ section list (fs sections with hash type != 0,
 * sorted by offset, BKTR ones split per subsection) from a plaintext
 * header. data_plain: the section data in the file is already decrypted
 * (a decrypted NCA), so the BKTR subsection table is read as is. */
static int compute_sections(int fd, uint64_t base, uint64_t nca_size, const unsigned char *h,
                            const unsigned char key[16], int data_plain, section_list_t *out, int *packed) {
    int idx[4], n = 0;
    uint64_t offs[4];
    for (int i = 0; i < 4; i++) {
        if (h[0x400 + i * 0x200 + 3] == 0) continue;
        uint64_t o = (uint64_t)le32(h + 0x240 + i * 0x10) * 0x200;
        int k = n++;
        while (k > 0 && offs[k - 1] > o) { offs[k] = offs[k - 1]; idx[k] = idx[k - 1]; k--; }
        offs[k] = o; idx[k] = i;
    }
    *packed = n > 0;
    uint64_t next = 0;
    for (int k = 0; k < n; k++) {
        int i = idx[k];
        const unsigned char *fs = h + 0x400 + i * 0x200;
        uint64_t start = le32(h + 0x240 + i * 0x10), end = le32(h + 0x240 + i * 0x10 + 4);
        uint64_t off = start * 0x200, size = (end - start) * 0x200;
        if (k > 0 && off != next) *packed = 0;
        next = off + size;
        int ctype = fs[4];
        unsigned char base_ctr[16];
        for (int b = 0; b < 8; b++) base_ctr[b] = fs[0x140 + 7 - b];
        memset(base_ctr + 8, 0, 8);
        if (ctype == 4 && le64(fs + 0x128) > 0) {
            if (bktr_sections(fd, base, fs, off, size, key, base_ctr, data_plain, out)) return 1;
        } else {
            sl_push(out, off, size, ctype == 4 ? 3 : ctype, key, base_ctr);
        }
    }
    if (next != nca_size) *packed = 0;
    return 0;
}

int cmd_ncz_sections(int argc, char **argv) {
    const char *keys = NULL, *titlekey_hex = NULL;
    uint64_t base, nca_size;
    if (argc < 3 || parse_u64(argv[1], &base) || parse_u64(argv[2], &nca_size) ||
        keys_from_args(argc - 3, argv + 3, &keys, &titlekey_hex)) {
        fprintf(stderr, "usage: ncz-sections <container> <offset> <nca_size> --keys <keys_file> [--titlekey <hex32>]\n");
        return 1;
    }
    unsigned char h[NCA_HEADER_SIZE], key[16];
    if (nca_decrypt_header_at(argv[0], base, keys, h)) return 1;
    if (content_key(h, keys, titlekey_hex, key)) return 1;
    int fd = open_container(argv[0]);
    if (fd < 0) return 1;
    section_list_t out = {0};
    int packed;
    if (compute_sections(fd, base, nca_size, h, key, 0, &out, &packed)) { close(fd); free(out.v); return 1; }
    close(fd);
    printf("PACKED=%d\n", packed);
    for (size_t j = 0; j < out.n; j++) {
        char *kh = hex_encode(out.v[j].key, 16), *ch = hex_encode(out.v[j].ctr, 16);
        printf("%llu %llu %d %s %s\n", (unsigned long long)out.v[j].off, (unsigned long long)out.v[j].size, out.v[j].type, kh, ch);
        free(kh); free(ch);
    }
    free(out.v);
    return 0;
}

/* ---------------------------------------------------------------- plaintext source (compression) */

static int read_sections_file(const char *path, section_list_t *l) {
    FILE *f = fopen(path, "r");
    if (!f) { fprintf(stderr, "could not open %s\n", path); return 1; }
    char line[512];
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, "PACKED=", 7) || line[0] == '\n') continue;
        unsigned long long off, size; int type; char kh[64], ch[64];
        unsigned char key[16], ctr[16];
        if (sscanf(line, "%llu %llu %d %63s %63s", &off, &size, &type, kh, ch) != 5 ||
            parse_hex16(kh, key) || parse_hex16(ch, ctr)) {
            fprintf(stderr, "bad line in sections file: %s", line);
            fclose(f); return 1;
        }
        sl_push(l, off, size, type, key, ctr);
    }
    fclose(f);
    return 0;
}

/* Produces the NCA bytes from 0x4000 to the end with CTR sections
 * decrypted: the raw gap before the first section (if any), then every
 * section clipped to >= 0x4000. */
typedef struct {
    int fd; uint64_t base;
    section_list_t *secs;
    int seg;              /* -1 = gap, then section index */
    uint64_t pos, end;    /* absolute NCA offsets within the current segment */
    int crypt; ctr_t ctr;
} plain_src_t;

static int ps_open_seg(plain_src_t *p) {
    for (;;) {
        if (p->crypt) { ctr_free(&p->ctr); p->crypt = 0; }
        p->seg++;
        if (p->seg >= (int)p->secs->n) return 0;
        ncz_section_t *s = &p->secs->v[p->seg];
        p->pos = s->off < NCZ_INCOMPRESSIBLE ? NCZ_INCOMPRESSIBLE : s->off;
        p->end = s->off + s->size;
        if (p->end <= p->pos) continue;
        if (s->type == 3 || s->type == 4) {
            if (ctr_init(&p->ctr, s->key, s->ctr, p->pos)) return -1;
            p->crypt = 1;
        }
        return 1;
    }
}

static int ps_init(plain_src_t *p, int fd, uint64_t base, section_list_t *secs) {
    memset(p, 0, sizeof *p);
    p->fd = fd; p->base = base; p->secs = secs; p->seg = -1;
    if (secs->n && secs->v[0].off > NCZ_INCOMPRESSIBLE) {
        p->pos = NCZ_INCOMPRESSIBLE; p->end = secs->v[0].off;   /* raw gap, seg stays -1 */
        return 0;
    }
    return ps_open_seg(p) < 0 ? 1 : 0;
}

/* Fills buf with up to len bytes; returns bytes produced (0 = end, <0 error). */
static long ps_read(plain_src_t *p, unsigned char *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        if (p->pos >= p->end) {
            int r = ps_open_seg(p);
            if (r < 0) return -1;
            if (r == 0) break;
        }
        size_t n = len - got;
        if (n > p->end - p->pos) n = (size_t)(p->end - p->pos);
        if (pread_full(p->fd, buf + got, n, p->base + p->pos)) { fprintf(stderr, "read error in container\n"); return -1; }
        if (p->crypt && ctr_apply(&p->ctr, buf + got, n)) return -1;
        p->pos += n; got += n;
    }
    return (long)got;
}

/* ---------------------------------------------------------------- compress */

typedef struct { int level, long_mode, threads; } zparams_t;

static int set_cparams(ZSTD_CCtx *c, const zparams_t *z, int workers) {
    if (ZSTD_isError(ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, z->level))) return 1;
    ZSTD_CCtx_setParameter(c, ZSTD_c_checksumFlag, 1);            /* same as the zstd CLI default */
    if (z->long_mode) {
        ZSTD_CCtx_setParameter(c, ZSTD_c_enableLongDistanceMatching, 1);
        ZSTD_CCtx_setParameter(c, ZSTD_c_windowLog, 27);          /* zstd --long=27 */
    }
    if (workers > 0) ZSTD_CCtx_setParameter(c, ZSTD_c_nbWorkers, workers);
    return 0;
}

static int compress_solid(plain_src_t *p, const zparams_t *z, FILE *out) {
    ZSTD_CCtx *c = ZSTD_createCCtx();
    if (!c || set_cparams(c, z, z->threads)) { fprintf(stderr, "zstd init failed\n"); ZSTD_freeCCtx(c); return 1; }
    size_t outcap = ZSTD_CStreamOutSize();
    unsigned char *in = malloc(CHUNK), *ob = malloc(outcap);
    int rc = 1;
    for (;;) {
        long n = ps_read(p, in, CHUNK);
        if (n < 0) goto done;
        ZSTD_EndDirective mode = n == 0 ? ZSTD_e_end : ZSTD_e_continue;
        ZSTD_inBuffer ib = { in, (size_t)n, 0 };
        int finished;
        do {
            ZSTD_outBuffer o = { ob, outcap, 0 };
            size_t rem = ZSTD_compressStream2(c, &o, &ib, mode);
            if (ZSTD_isError(rem)) { fprintf(stderr, "zstd: %s\n", ZSTD_getErrorName(rem)); goto done; }
            if (write_full(out, ob, o.pos)) goto done;
            finished = mode == ZSTD_e_end ? rem == 0 : ib.pos == ib.size;
        } while (!finished);
        if (n == 0) break;
    }
    rc = 0;
done:
    free(in); free(ob); ZSTD_freeCCtx(c);
    return rc;
}

/* Block mode (nsz -B layout): every 2^exp block is its own zstd frame,
 * stored raw when compressing doesn't make it smaller. Blocks are
 * compressed in parallel batches; output order is preserved. */
typedef struct {
    unsigned char *in, *out;
    size_t in_len, out_cap, out_len;
    int raw;
    const zparams_t *z;
    ZSTD_CCtx *cctx;
    int err;
} block_job_t;

static void *block_worker(void *arg) {
    block_job_t *j = arg;
    size_t r = ZSTD_compress2(j->cctx, j->out, j->out_cap, j->in, j->in_len);
    if (ZSTD_isError(r)) { j->err = 1; return NULL; }
    if (r < j->in_len) { j->out_len = r; j->raw = 0; }
    else { j->raw = 1; }
    return NULL;
}

static int compress_block(plain_src_t *p, const zparams_t *z, int exp, uint64_t total, FILE *out) {
    uint64_t bsize = 1ULL << exp, nblocks = (total + bsize - 1) / bsize;
    int threads = z->threads > 0 ? z->threads : 1;
    char tmpl[512];
    make_scratch_template("ncz_blocks", tmpl, sizeof tmpl);
    int tfd = mkstemp(tmpl);
    if (tfd < 0) { fprintf(stderr, "could not create scratch file\n"); return 1; }
    unlink(tmpl);
    FILE *tf = fdopen(tfd, "w+b");
    uint32_t *sizes = calloc(nblocks ? nblocks : 1, 4);
    block_job_t *jobs = calloc((size_t)threads, sizeof *jobs);
    pthread_t *tids = calloc((size_t)threads, sizeof *tids);
    int rc = 1;
    for (int t = 0; t < threads; t++) {
        jobs[t].in = malloc(bsize);
        jobs[t].out_cap = ZSTD_compressBound(bsize);
        jobs[t].out = malloc(jobs[t].out_cap);
        jobs[t].z = z;
        jobs[t].cctx = ZSTD_createCCtx();
        if (!jobs[t].in || !jobs[t].out || !jobs[t].cctx || set_cparams(jobs[t].cctx, z, 0)) { fprintf(stderr, "out of memory\n"); goto done; }
    }
    for (uint64_t b = 0; b < nblocks; ) {
        int batch = 0;
        for (; batch < threads && b + (uint64_t)batch < nblocks; batch++) {
            long n = ps_read(p, jobs[batch].in, bsize);
            if (n <= 0) { fprintf(stderr, "unexpected end of NCA data at block %llu\n", (unsigned long long)(b + batch)); goto done; }
            jobs[batch].in_len = (size_t)n; jobs[batch].err = 0;
            if (pthread_create(&tids[batch], NULL, block_worker, &jobs[batch])) { block_worker(&jobs[batch]); tids[batch] = 0; }
        }
        for (int t = 0; t < batch; t++) {
            if (tids[t]) pthread_join(tids[t], NULL);
            if (jobs[t].err) { fprintf(stderr, "zstd block compression failed\n"); goto done; }
            const unsigned char *src = jobs[t].raw ? jobs[t].in : jobs[t].out;
            size_t len = jobs[t].raw ? jobs[t].in_len : jobs[t].out_len;
            if (write_full(tf, src, len)) goto done;
            sizes[b + (uint64_t)t] = (uint32_t)len;
        }
        b += (uint64_t)batch;
    }
    unsigned char hdr[24];
    memcpy(hdr, "NCZBLOCK", 8);
    hdr[8] = 2; hdr[9] = 1; hdr[10] = 0; hdr[11] = (unsigned char)exp;
    put_le(hdr + 12, nblocks, 4);
    put_le(hdr + 16, total, 8);
    if (write_full(out, hdr, 24)) goto done;
    for (uint64_t b = 0; b < nblocks; b++) {
        unsigned char s4[4]; put_le(s4, sizes[b], 4);
        if (write_full(out, s4, 4)) goto done;
    }
    rewind(tf);
    {
        unsigned char *buf = malloc(CHUNK);
        size_t r;
        while ((r = fread(buf, 1, CHUNK, tf)) > 0)
            if (write_full(out, buf, r)) { free(buf); goto done; }
        free(buf);
    }
    rc = 0;
done:
    for (int t = 0; t < threads; t++) { free(jobs[t].in); free(jobs[t].out); ZSTD_freeCCtx(jobs[t].cctx); }
    free(jobs); free(tids); free(sizes);
    fclose(tf);
    return rc;
}

int cmd_ncz_compress(int argc, char **argv) {
    uint64_t base, nca_size;
    zparams_t z = { 18, 0, 0 };
    int block_exp = 0;
    if (argc < 4 || parse_u64(argv[1], &base) || parse_u64(argv[2], &nca_size)) goto usage;
    for (int i = 4; i < argc; i++) {
        if (!strcmp(argv[i], "--level") && i + 1 < argc) z.level = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--long")) z.long_mode = 1;
        else if (!strcmp(argv[i], "--threads") && i + 1 < argc) z.threads = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--block") && i + 1 < argc) block_exp = atoi(argv[++i]);
        else goto usage;
    }
    if (z.level < 1 || z.level > 22 || (block_exp && (block_exp < 14 || block_exp > 32))) goto usage;

    section_list_t secs = {0};
    if (read_sections_file(argv[3], &secs)) return 1;
    if (secs.n == 0) { fprintf(stderr, "no sections to compress\n"); return 1; }
    int fd = open_container(argv[0]);
    if (fd < 0) { free(secs.v); return 1; }

    FILE *out = stdout;
    unsigned char *head = malloc(NCZ_INCOMPRESSIBLE);
    int rc = 1;
    if (!head || pread_full(fd, head, NCZ_INCOMPRESSIBLE, base) || write_full(out, head, NCZ_INCOMPRESSIBLE)) {
        fprintf(stderr, "could not copy the NCA header area\n"); goto done;
    }
    {
        unsigned char sh[16 + 0x40];
        memcpy(sh, "NCZSECTN", 8); put_le(sh + 8, secs.n, 8);
        if (write_full(out, sh, 16)) goto done;
        for (size_t i = 0; i < secs.n; i++) {
            memset(sh, 0, 0x40);
            put_le(sh, secs.v[i].off, 8); put_le(sh + 8, secs.v[i].size, 8); put_le(sh + 16, (uint64_t)secs.v[i].type, 8);
            memcpy(sh + 32, secs.v[i].key, 16); memcpy(sh + 48, secs.v[i].ctr, 16);
            if (write_full(out, sh, 0x40)) goto done;
        }
    }
    plain_src_t p;
    if (ps_init(&p, fd, base, &secs)) goto done;
    rc = block_exp ? compress_block(&p, &z, block_exp, nca_size - NCZ_INCOMPRESSIBLE, out)
                   : compress_solid(&p, &z, out);
    if (p.crypt) ctr_free(&p.ctr);
    if (fflush(out)) rc = 1;
done:
    free(head); free(secs.v); close(fd);
    return rc;
usage:
    fprintf(stderr, "usage: ncz-compress <container> <offset> <nca_size> <sections_file> --level <1-22> [--long] [--threads <n>] [--block <14-32>]\n");
    return 1;
}

/* ---------------------------------------------------------------- decompress */

/* Decompressed-data source: one zstd frame (solid) or NCZBLOCK blocks. */
typedef struct {
    int fd; uint64_t pos, end;          /* compressed bytes still to read (absolute) */
    int block;
    ZSTD_DCtx *d; unsigned char *zin; ZSTD_inBuffer ib; int eof;
    /* block mode */
    uint32_t *csizes; uint64_t nblocks, bi, bsize, dsize;
    unsigned char *bbuf, *cbuf; size_t blen, bpos;
} unz_t;

static long unz_read(unz_t *u, unsigned char *buf, size_t len) {
    size_t got = 0;
    if (!u->block) {
        while (got < len && !u->eof) {
            if (u->ib.pos == u->ib.size && u->pos < u->end) {
                size_t n = u->end - u->pos > CHUNK ? CHUNK : (size_t)(u->end - u->pos);
                if (pread_full(u->fd, u->zin, n, u->pos)) return -1;
                u->pos += n; u->ib.src = u->zin; u->ib.size = n; u->ib.pos = 0;
            }
            ZSTD_outBuffer o = { buf + got, len - got, 0 };
            size_t r = ZSTD_decompressStream(u->d, &o, &u->ib);
            if (ZSTD_isError(r)) { fprintf(stderr, "zstd: %s\n", ZSTD_getErrorName(r)); return -1; }
            got += o.pos;
            if (r == 0) u->eof = 1;                                    /* end of the (only) frame */
            else if (o.pos == 0 && u->ib.pos == u->ib.size && u->pos >= u->end) { fprintf(stderr, "truncated zstd stream\n"); return -1; }
        }
        return (long)got;
    }
    while (got < len) {
        if (u->bpos == u->blen) {
            if (u->bi >= u->nblocks) break;
            uint64_t dsz = u->bsize;
            if (u->bi == u->nblocks - 1 && u->dsize % u->bsize) dsz = u->dsize % u->bsize;
            uint32_t cs = u->csizes[u->bi];
            if (cs < dsz) {
                if (pread_full(u->fd, u->cbuf, cs, u->pos)) return -1;
                size_t r = ZSTD_decompress(u->bbuf, dsz, u->cbuf, cs);
                if (ZSTD_isError(r)) { fprintf(stderr, "zstd block %llu: %s\n", (unsigned long long)u->bi, ZSTD_getErrorName(r)); return -1; }
                u->blen = r;
            } else {
                if (pread_full(u->fd, u->bbuf, dsz, u->pos)) return -1;
                u->blen = dsz;
            }
            u->pos += cs; u->bpos = 0; u->bi++;
        }
        size_t n = len - got;
        if (n > u->blen - u->bpos) n = u->blen - u->bpos;
        memcpy(buf + got, u->bbuf + u->bpos, n);
        u->bpos += n; got += n;
    }
    return (long)got;
}

int cmd_ncz_decompress(int argc, char **argv) {
    uint64_t base, ncz_size;
    if (argc != 3 || parse_u64(argv[1], &base) || parse_u64(argv[2], &ncz_size)) {
        fprintf(stderr, "usage: ncz-decompress <container> <offset> <ncz_size>\n");
        return 1;
    }
    int fd = open_container(argv[0]);
    if (fd < 0) return 1;
    int rc = 1;
    unsigned char *buf = malloc(CHUNK), sh[16];
    section_list_t secs = {0};
    unz_t u; memset(&u, 0, sizeof u); u.fd = fd;

    if (pread_full(fd, sh, 16, base + NCZ_INCOMPRESSIBLE) || memcmp(sh, "NCZSECTN", 8)) {
        fprintf(stderr, "not an NCZ (no NCZSECTN header)\n"); goto done;
    }
    uint64_t count = le64(sh + 8);
    if (count > 4096) { fprintf(stderr, "implausible NCZ section count %llu\n", (unsigned long long)count); goto done; }
    unsigned char *st = malloc(count * 0x40 + 1);
    if (pread_full(fd, st, count * 0x40, base + NCZ_INCOMPRESSIBLE + 16)) { free(st); goto done; }
    static const unsigned char zero16[16];
    if (count && le64(st) > NCZ_INCOMPRESSIBLE)                         /* nsz's implicit raw gap */
        sl_push(&secs, NCZ_INCOMPRESSIBLE, le64(st) - NCZ_INCOMPRESSIBLE, 1, zero16, zero16);
    for (uint64_t i = 0; i < count; i++) {
        const unsigned char *e = st + i * 0x40;
        sl_push(&secs, le64(e), le64(e + 8), (int)le64(e + 16), e + 32, e + 48);
    }
    free(st);
    uint64_t pos = NCZ_INCOMPRESSIBLE + 16 + count * 0x40;

    unsigned char bh[24];
    if (pread_full(fd, bh, 8, base + pos)) goto done;
    if (!memcmp(bh, "NCZBLOCK", 8)) {
        if (pread_full(fd, bh, 24, base + pos)) goto done;
        int exp = bh[11];
        if (exp < 14 || exp > 32) { fprintf(stderr, "corrupt NCZBLOCK header (block size 2^%d)\n", exp); goto done; }
        u.block = 1; u.bsize = 1ULL << exp; u.nblocks = le32(bh + 12); u.dsize = le64(bh + 16);
        unsigned char *raw = malloc(u.nblocks * 4 + 1);
        u.csizes = malloc(u.nblocks * 4 + 4);
        if (pread_full(fd, raw, u.nblocks * 4, base + pos + 24)) { free(raw); goto done; }
        for (uint64_t i = 0; i < u.nblocks; i++) u.csizes[i] = le32(raw + i * 4);
        free(raw);
        u.pos = base + pos + 24 + u.nblocks * 4;
        u.bbuf = malloc(u.bsize); u.cbuf = malloc(u.bsize);
        if (!u.bbuf || !u.cbuf) { fprintf(stderr, "out of memory\n"); goto done; }
    } else {
        u.pos = base + pos; u.end = base + ncz_size;
        u.d = ZSTD_createDCtx(); u.zin = malloc(CHUNK);
        ZSTD_DCtx_setParameter(u.d, ZSTD_d_windowLogMax, 31);
    }

    if (pread_full(fd, buf, NCZ_INCOMPRESSIBLE, base) || write_full(stdout, buf, NCZ_INCOMPRESSIBLE)) goto done;
    for (size_t i = 0; i < secs.n; i++) {
        uint64_t s = secs.v[i].off, e = secs.v[i].off + secs.v[i].size;
        if (i == 0 && s < NCZ_INCOMPRESSIBLE) s = NCZ_INCOMPRESSIBLE;
        if (e <= s) continue;
        int crypt = secs.v[i].type == 3 || secs.v[i].type == 4;
        ctr_t c;
        if (crypt && ctr_init(&c, secs.v[i].key, secs.v[i].ctr, s)) goto done;
        for (uint64_t left = e - s; left; ) {
            size_t want = left > CHUNK ? CHUNK : (size_t)left;
            long n = unz_read(&u, buf, want);
            if (n < 0) { if (crypt) ctr_free(&c); goto done; }
            if (n == 0) { fprintf(stderr, "NCZ data ended early\n"); if (crypt) ctr_free(&c); goto done; }
            if (crypt && ctr_apply(&c, buf, (size_t)n)) { ctr_free(&c); goto done; }
            if (write_full(stdout, buf, (size_t)n)) { if (crypt) ctr_free(&c); goto done; }
            left -= (uint64_t)n;
        }
        if (crypt) ctr_free(&c);
    }
    rc = fflush(stdout) ? 1 : 0;
done:
    free(buf); free(secs.v); free(u.csizes); free(u.bbuf); free(u.cbuf); free(u.zin);
    ZSTD_freeDCtx(u.d);
    close(fd);
    return rc;
}

/* ---------------------------------------------------------------- decrypt / encrypt */

/* load_header - the NCA header at base, and whether it was stored in the
 * clear (a decrypted NCA: "NCA3" readable without decrypting). */
static int load_header(const char *path, uint64_t base, const char *keys, unsigned char h[NCA_HEADER_SIZE], int *plain) {
    int fd = open_container(path);
    if (fd < 0) return 1;
    int r = pread_full(fd, h, NCA_HEADER_SIZE, base);
    close(fd);
    if (r) { fprintf(stderr, "could not read the NCA header at %llu\n", (unsigned long long)base); return 1; }
    if (memcmp(h + 0x200, "NCA3", 4) == 0) { *plain = 1; return 0; }
    *plain = 0;
    if (nca_decrypt_header_at(path, base, keys, h)) return 1;
    if (memcmp(h + 0x200, "NCA3", 4) != 0) { fprintf(stderr, "not an NCA3 header (wrong header_key, or not an NCA)\n"); return 1; }
    return 0;
}

/* --compat records each section's original crypto type in reserved bytes
 * of its fs header (0x1D0-0x200 is reserved in every NCA3 version; the tag
 * is written only when those bytes are zero) so encrypting restores it
 * exactly: "CURC" at 0x1F8, the type at 0x1FC. */
#define COMPAT_TAG_OFF 0x1F8
static const unsigned char compat_tag[4] = { 'C', 'U', 'R', 'C' };

/* set_fs_type - sets fs section i's crypto type and its fs header hash. */
static void set_fs_type(unsigned char *h, int i, int type) {
    unsigned char *fs = h + 0x400 + i * 0x200;
    fs[4] = (unsigned char)type;
    SHA256(fs, 0x200, h + 0x280 + i * 0x20);
}

static int copy_range(int fd, uint64_t off, uint64_t len, FILE *out, unsigned char *buf) {
    while (len) {
        size_t n = len > CHUNK * 4 ? CHUNK * 4 : (size_t)len;
        if (pread_full(fd, buf, n, off) || write_full(out, buf, n)) return 1;
        off += n; len -= n;
    }
    return 0;
}

/* nca_crypt - decrypt (encrypt=0) or encrypt (encrypt=1) one NCA to stdout.
 * Decrypted NCA: header (0x000-0xC00) in the clear, every section listed
 * by compute_sections in the clear, everything else as is. With compat,
 * decrypting also marks those sections unencrypted (crypto type 1, fs
 * header hashes updated) so other tools read them directly, and records
 * each section's original type (see compat_tag); encrypting restores
 * recorded types exactly. With compat, encrypting also turns type-1
 * sections with no record (decrypted by another tool) into 3 (CTR), or 4
 * (BKTR) when the section has a BKTR subsection table - a guess. An NCA
 * already in the wanted state is copied unchanged. */
static int nca_crypt(int argc, char **argv, int encrypt) {
    const char *keys = NULL, *titlekey_hex = NULL;
    const char *name = encrypt ? "nca-encrypt" : "nca-decrypt";
    uint64_t base, nca_size;
    int compat = 0;
    for (int i = 3; i < argc; i++) if (!strcmp(argv[i], "--compat")) compat = 1;
    if (argc < 3 || parse_u64(argv[1], &base) || parse_u64(argv[2], &nca_size) ||
        keys_from_args(argc - 3, argv + 3, &keys, &titlekey_hex) || nca_size < NCA_HEADER_SIZE) {
        fprintf(stderr, "usage: %s <container> <offset> <nca_size> --keys <keys_file> [--titlekey <hex32>] [--compat]\n", name);
        return 1;
    }
    unsigned char h[NCA_HEADER_SIZE], key[16];
    int plain;
    if (load_header(argv[0], base, keys, h, &plain)) return 1;
    int fd = open_container(argv[0]);
    if (fd < 0) return 1;
    unsigned char *buf = malloc(CHUNK * 4);
    if (!buf) { close(fd); return 1; }
    int rc = 1;
    section_list_t secs = {0};

    if (plain != encrypt) {               /* already decrypted / encrypted */
        rc = copy_range(fd, base, nca_size, stdout, buf);
        goto done;
    }
    if (encrypt) {
        /* A tag anywhere means --compat recorded every section it changed,
         * so untagged type-1 sections were never encrypted: no guessing. */
        int tagged = 0;
        for (int i = 0; i < 4; i++)
            if (memcmp(h + 0x400 + i * 0x200 + COMPAT_TAG_OFF, compat_tag, 4) == 0) tagged = 1;
        for (int i = 0; i < 4; i++) {
            unsigned char *fs = h + 0x400 + i * 0x200;
            if (fs[3] == 0 || fs[4] != 1) continue;
            if (memcmp(fs + COMPAT_TAG_OFF, compat_tag, 4) == 0) {     /* recorded by --compat */
                int t = fs[COMPAT_TAG_OFF + 4];
                memset(fs + COMPAT_TAG_OFF, 0, 8);
                set_fs_type(h, i, t);
            } else if (compat && !tagged) {                              /* not recorded: infer */
                set_fs_type(h, i, le64(fs + 0x128) > 0 ? 4 : 3);
            }
        }
    }
    int packed;
    if (content_key(h, keys, titlekey_hex, key) ||
        compute_sections(fd, base, nca_size, h, key, encrypt, &secs, &packed)) goto done;
    for (size_t j = 0; j < secs.n; j++) {
        if (secs.v[j].type != 1 && secs.v[j].type != 3) {
            fprintf(stderr, "section crypto type %d isn't supported (only none, CTR and BKTR)\n", secs.v[j].type);
            goto done;
        }
    }

    unsigned char out_hdr[NCA_HEADER_SIZE];
    if (encrypt) {
        if (nca_encrypt_header(h, keys, out_hdr)) goto done;
    } else {
        memcpy(out_hdr, h, NCA_HEADER_SIZE);
        if (compat) {
            for (int i = 0; i < 4; i++) {
                unsigned char *fs = out_hdr + 0x400 + i * 0x200;
                if (fs[3] == 0 || (fs[4] != 3 && fs[4] != 4)) continue;
                static const unsigned char zero8[8];
                if (memcmp(fs + COMPAT_TAG_OFF, zero8, 8) == 0) {
                    memcpy(fs + COMPAT_TAG_OFF, compat_tag, 4);
                    fs[COMPAT_TAG_OFF + 4] = fs[4];
                }
                set_fs_type(out_hdr, i, 1);
            }
        }
    }
    if (write_full(stdout, out_hdr, NCA_HEADER_SIZE)) goto done;

    uint64_t pos = NCA_HEADER_SIZE;
    for (size_t j = 0; j < secs.n; j++) {
        ncz_section_t *s = &secs.v[j];
        if (s->off < pos || s->off + s->size > nca_size) { fprintf(stderr, "NCA sections overlap or run past the end\n"); goto done; }
        if (copy_range(fd, base + pos, s->off - pos, stdout, buf)) goto done;
        if (s->type == 1) {
            if (copy_range(fd, base + s->off, s->size, stdout, buf)) goto done;
        } else {
            ctr_t c;
            if (ctr_init(&c, s->key, s->ctr, s->off)) goto done;
            uint64_t o = s->off, left = s->size;
            while (left) {
                size_t n = left > CHUNK * 4 ? CHUNK * 4 : (size_t)left;
                if (pread_full(fd, buf, n, base + o) || ctr_apply(&c, buf, n) || write_full(stdout, buf, n)) { ctr_free(&c); goto done; }
                o += n; left -= n;
            }
            ctr_free(&c);
        }
        pos = s->off + s->size;
    }
    if (copy_range(fd, base + pos, nca_size - pos, stdout, buf)) goto done;
    rc = fflush(stdout) ? 1 : 0;
done:
    free(secs.v); free(buf); close(fd);
    return rc;
}

int cmd_nca_decrypt(int argc, char **argv) { return nca_crypt(argc, argv, 0); }
int cmd_nca_encrypt(int argc, char **argv) { return nca_crypt(argc, argv, 1); }

/* ---------------------------------------------------------------- reading (switch-check / switch-scan)
 *
 *   nca-header <container> <offset> --keys <keys>
 *       The NCA's 0xC00-byte header in the clear to stdout, with the
 *       signature sector (0x000-0x200) zeroed: the checks never use it,
 *       and lib/ncz.sh's bash twin doesn't decrypt it. A header that
 *       doesn't decrypt to NCA3 (wrong keys, not an NCA) is still
 *       written, so the caller can report it.
 *   nca-read <container> <offset> <section 0-3> <rel_off> <len> --keys <keys> [--titlekey <hex32>]
 *       <len> bytes of fs section <section>, starting <rel_off> bytes into
 *       it, in the clear to stdout. Exit 3: the section can't be read on
 *       its own (BKTR patch data, AES-XTS). */
int cmd_nca_header(int argc, char **argv) {
    const char *keys = NULL;
    uint64_t off;
    if (argc < 2 || parse_u64(argv[1], &off) || keys_from_args(argc - 2, argv + 2, &keys, NULL)) {
        fprintf(stderr, "usage: nca-header <container> <offset> --keys <keys_file>\n");
        return 1;
    }
    unsigned char h[NCA_HEADER_SIZE];
    int plain;
    if (load_header(argv[0], off, keys, h, &plain) && nca_decrypt_header_at(argv[0], off, keys, h)) return 1;
    memset(h, 0, 0x200);
    if (write_full(stdout, h, NCA_HEADER_SIZE) || fflush(stdout)) return 1;
    return 0;
}

int cmd_nca_read(int argc, char **argv) {
    const char *keys = NULL, *titlekey_hex = NULL;
    uint64_t base, sec, rel, len;
    if (argc < 5 || parse_u64(argv[1], &base) || parse_u64(argv[2], &sec) || sec > 3 ||
        parse_u64(argv[3], &rel) || parse_u64(argv[4], &len) ||
        keys_from_args(argc - 5, argv + 5, &keys, &titlekey_hex)) {
        fprintf(stderr, "usage: nca-read <container> <offset> <section 0-3> <rel_off> <len> --keys <keys_file> [--titlekey <hex32>]\n");
        return 1;
    }
    unsigned char h[NCA_HEADER_SIZE], key[16];
    int plain;
    if (load_header(argv[0], base, keys, h, &plain)) return 1;
    const unsigned char *fs = h + 0x400 + sec * 0x200;
    uint64_t start = (uint64_t)le32(h + 0x240 + sec * 0x10) * 0x200;
    uint64_t end = (uint64_t)le32(h + 0x240 + sec * 0x10 + 4) * 0x200;
    if (fs[3] == 0 || end <= start) { fprintf(stderr, "NCA has no section %llu\n", (unsigned long long)sec); return 1; }
    if (rel > end - start || len > end - start - rel) { fprintf(stderr, "read past the end of section %llu\n", (unsigned long long)sec); return 1; }
    int ctype = fs[4];
    if (!plain && ctype == 4 && le64(fs + 0x128) > 0) { fprintf(stderr, "section %llu is BKTR patch data (needs the base game)\n", (unsigned long long)sec); return 3; }
    if (!plain && ctype != 1 && ctype != 3 && ctype != 4) { fprintf(stderr, "section crypto type %d isn't supported\n", ctype); return 3; }
    int fd = open_container(argv[0]);
    if (fd < 0) return 1;
    unsigned char *buf = malloc(CHUNK);
    int rc = 1;
    if (!buf) goto out;
    uint64_t o = start + rel, left = len;
    if (plain || ctype == 1) {
        rc = copy_range(fd, base + o, left, stdout, buf) || fflush(stdout) ? 1 : 0;
        goto out;
    }
    if (content_key(h, keys, titlekey_hex, key)) goto out;
    unsigned char ctr[16];
    for (int b = 0; b < 8; b++) ctr[b] = fs[0x140 + 7 - b];
    memset(ctr + 8, 0, 8);
    ctr_t c;
    if (ctr_init(&c, key, ctr, o)) goto out;
    while (left) {
        size_t n = left > CHUNK ? CHUNK : (size_t)left;
        if (pread_full(fd, buf, n, base + o) || ctr_apply(&c, buf, n) || write_full(stdout, buf, n)) { ctr_free(&c); goto out; }
        o += n; left -= n;
    }
    ctr_free(&c);
    rc = fflush(stdout) ? 1 : 0;
out:
    free(buf); close(fd);
    return rc;
}
