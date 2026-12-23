/* wbfstool - Wii disc images <-> WBFS files (what USB loaders on a Wii
 * read; Dolphin reads them too).
 *
 *   wbfstool create [--split | --split-size <bytes>] [--keys <file>] <in.iso> <out.wbfs>
 *   wbfstool extract <in.wbfs> <out.iso>
 *   wbfstool info <in.wbfs>
 *   wbfstool verify <in.wbfs>
 *   wbfstool hash <in.wbfs|in.iso>
 *
 * A WBFS file is a WBFS partition holding one disc (as libwbfs and wit
 * make them): hd sectors of 512 bytes, WBFS blocks of 2 MiB.
 *   block 0: the head ("WBFS", be32 hd sectors, u8 log2 hd sector size,
 *            u8 log2 block size, 2 bytes 0, then the disc table: byte 0
 *            is 1, disc 0 is there); at hd sector 1 the disc's info
 *            (0x100 bytes: a copy of the disc header, then be16 per 2 MiB
 *            of the disc: the block holding it, 0 for none); at the end of
 *            the block the free-blocks bitmap (a bit per block, 1 = free).
 *   blocks 1..: the disc's blocks that are used, in disc order.
 * Only the blocks the disc's partitions use are kept (libwbfs's choice:
 * the disc header and partition table, each partition's ticket, TMD,
 * certificates and H3 table, and the clusters holding its boot block,
 * apploader, main.dol, file table and files; finding them takes the Wii
 * common key). The rest (padding, the unused part of each partition)
 * comes back as zeros: a WBFS gives back a "scrubbed" image, not the
 * original disc. It plays the same.
 *
 * --split: in pieces of 4 GiB - 32 KiB, for FAT32: x.wbfs, x.wbf1, ...
 * (--split-size: pieces of another size, a multiple of 32 KiB)
 * extract writes the disc at its full size: a single-layer disc
 * (4,699,979,776 bytes) unless blocks lie beyond that, then a dual-layer
 * one (8,511,160,320). hash gives that image's size, CRC32, MD5 and SHA-1.
 * Output goes to .part files, renamed when complete. */
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <openssl/evp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

const char *g_prog = "wbfstool";

#define HD_SHIFT 9
#define BLOCK_SHIFT 21
#define BLOCK (1u << BLOCK_SHIFT)
#define SECS_PER_BLOCK (BLOCK / BLOCK_TOTAL_SIZE)
#define DISC_MAX_SECS (143432u * 2)             /* libwbfs's disc: two layers */
#define SINGLE_SIZE (143432ull * 0x8000)        /* 4,699,979,776 */
#define DUAL_SIZE 8511160320ull
#define SPLIT_SIZE (0x100000000ull - 0x8000)

/* ---------------------------------------------------------------- a WBFS, maybe in pieces */

typedef struct {
    int fd[10];
    u64 base[10], size[10];
    int n;
    u64 total;
    char *names[10];
} multi_t;

static char *piece_name(const char *path, int i)
{
    char *s = xmalloc(strlen(path) + 8);
    strcpy(s, path);
    if (i) s[strlen(s) - 1] = (char)('0' + i);   /* x.wbfs, x.wbf1, ... (as Dolphin and wit) */
    return s;
}

static void multi_open(multi_t *m, const char *path)
{
    memset(m, 0, sizeof *m);
    for (int i = 0; i < 10; i++) {
        char *p = piece_name(path, i);
        int fd = open(p, O_RDONLY);
        if (fd < 0) {
            if (i == 0) die("can't open %s: %s", path, strerror(errno));
            free(p);
            break;
        }
        struct stat st; fstat(fd, &st);
        m->fd[i] = fd; m->base[i] = m->total; m->size[i] = (u64)st.st_size; m->names[i] = p;
        m->total += (u64)st.st_size; m->n = i + 1;
        size_t l = strlen(path);
        if (l < 5 || strcasecmp(path + l - 5, ".wbfs")) break;   /* pieces only for x.wbfs */
    }
}

static void multi_read(multi_t *m, u64 off, void *buf, size_t len)
{
    u8 *b = buf;
    while (len) {
        int i = 0;
        while (i < m->n && off >= m->base[i] + m->size[i]) i++;
        if (i == m->n) die("%s is cut short (wanted byte %llu)", m->names[0], (unsigned long long)off);
        u64 in = off - m->base[i];
        size_t k = (size_t)min64(len, m->size[i] - in);
        if (pread_all(m->fd[i], b, k, in)) die("can't read %s: %s", m->names[i], strerror(errno));
        b += k; off += k; len -= k;
    }
}

typedef struct {
    multi_t m;
    u32 hd_secs;
    int hd_shift, blk_shift;
    u64 blk;
    u32 per_disc;       /* blocks per disc (table entries) */
    u8 header[0x100];
    u16 *wlba;
    u32 used, last;     /* blocks used, the last disc block used + 1 */
    u64 disc_size;
} wbfs_t;

static void wbfs_open(wbfs_t *w, const char *path)
{
    memset(w, 0, sizeof *w);
    multi_open(&w->m, path);
    u8 h[16];
    if (w->m.total < 512) die("%s isn't a WBFS file", path);
    multi_read(&w->m, 0, h, 16);
    if (memcmp(h, "WBFS", 4)) die("%s isn't a WBFS file", path);
    w->hd_secs = be32(h + 4); w->hd_shift = h[8]; w->blk_shift = h[9];
    if (w->hd_shift < 9 || w->hd_shift > 16 || w->blk_shift < 15 || w->blk_shift > 30)
        die("%s: a broken WBFS head", path);
    if (!h[12]) die("%s holds no disc", path);
    w->blk = 1ull << w->blk_shift;
    w->per_disc = DISC_MAX_SECS >> (w->blk_shift - 15);
    multi_read(&w->m, 1ull << w->hd_shift, w->header, 0x100);
    u8 *t = xmalloc((size_t)w->per_disc * 2);
    multi_read(&w->m, (1ull << w->hd_shift) + 0x100, t, (size_t)w->per_disc * 2);
    w->wlba = xcalloc(w->per_disc, 2);
    for (u32 i = 0; i < w->per_disc; i++) {
        w->wlba[i] = be16(t + 2 * i);
        if (w->wlba[i]) { w->used++; w->last = i + 1; }
    }
    free(t);
    u64 end = (u64)(w->last ? w->last - 1 : 0) * w->blk;   /* where the last block starts */
    w->disc_size = end < SINGLE_SIZE ? SINGLE_SIZE : end < DUAL_SIZE ? DUAL_SIZE : (u64)DISC_MAX_SECS * 0x8000;
}

/* the disc's bytes [off, off + len) (within one block); zeros where nothing is kept */
static void wbfs_read(wbfs_t *w, u64 off, u8 *buf, size_t len)
{
    u64 b = off >> w->blk_shift;
    u16 e = b < w->per_disc ? w->wlba[b] : 0;
    if (!e) { memset(buf, 0, len); return; }
    multi_read(&w->m, (u64)e * w->blk + (off & (w->blk - 1)), buf, len);
}

/* ---------------------------------------------------------------- which sectors a Wii disc uses */

typedef struct {
    int fd;
    u64 size;
    u8 *used;           /* per 0x8000 sector */
    u32 nsec;
    wii_keys_t keys;
    int keys_loaded;
    const char *keys_path;
} disc_t;

static void mark(disc_t *d, u64 off, u64 len)
{
    if (!len) return;
    u64 a = off / BLOCK_TOTAL_SIZE, b = (off + len - 1) / BLOCK_TOTAL_SIZE;
    for (u64 i = a; i <= b && i < d->nsec; i++) d->used[i] = 1;
}

static void rd(disc_t *d, u64 off, void *p, size_t n)
{
    if (off + n > d->size || pread_all(d->fd, p, n, off)) die("can't read the disc at 0x%llx (cut short?)", (unsigned long long)off);
}

typedef struct { disc_t *d; u64 dstart; u8 key[16]; u64 cached; u8 *enc, *dec; } part_t;

/* decrypted partition data [off, off + n), marking the clusters it's in */
static void pread_dec(part_t *p, u64 off, u8 *out, u64 n)
{
    while (n) {
        u64 c = off / BLOCK_DATA_SIZE, in = off % BLOCK_DATA_SIZE;
        u64 k = min64(n, BLOCK_DATA_SIZE - in);
        if (p->cached != c) {
            hash_block_t hb;
            rd(p->d, p->dstart + c * BLOCK_TOTAL_SIZE, p->enc, BLOCK_TOTAL_SIZE);
            wii_decrypt_block(p->key, p->enc, p->dec, &hb);
            p->cached = c;
        }
        mark(p->d, p->dstart + c * BLOCK_TOTAL_SIZE, 1);
        if (out) { memcpy(out, p->dec + in, k); out += k; }
        off += k; n -= k;
    }
}
/* the clusters [off, off + n) of partition data, unread */
static void mark_dec(part_t *p, u64 off, u64 n)
{
    if (!n) return;
    u64 a = off / BLOCK_DATA_SIZE, b = (off + n - 1) / BLOCK_DATA_SIZE;
    mark(p->d, p->dstart + a * BLOCK_TOTAL_SIZE, (b - a + 1) * BLOCK_TOTAL_SIZE);
}

static void do_partition(disc_t *d, u64 po)
{
    u8 ph[0x2C0];
    rd(d, po, ph, sizeof ph);
    mark(d, po, sizeof ph);
    u32 tmd_size = be32(ph + 0x2A4), cert_size = be32(ph + 0x2AC);
    u64 tmd_off = (u64)be32(ph + 0x2A8) << 2, cert_off = (u64)be32(ph + 0x2B0) << 2;
    u64 h3_off = (u64)be32(ph + 0x2B4) << 2, data_off = (u64)be32(ph + 0x2B8) << 2;
    mark(d, po + tmd_off, tmd_size);
    mark(d, po + cert_off, cert_size);
    mark(d, po + h3_off, 0x18000);
    /* the title key, with the common key the ticket names */
    int kidx = ph[0x1F1];
    if (kidx > 2) kidx = 0;
    if (!d->keys_loaded) { wii_keys_load(&d->keys, d->keys_path); d->keys_loaded = 1; }
    if (!d->keys.have[kidx])
        die("finding which parts of a Wii disc are used needs the Wii %s key: put it in %s (16 bytes, or a line \"common_key = <32 hex digits>\"), or give --keys <file> / CURATOR_WII_KEYS",
            kidx == 1 ? "Korean" : kidx == 2 ? "vWii" : "common", d->keys.path);
    part_t p; memset(&p, 0, sizeof p);
    p.d = d; p.dstart = po + data_off; p.cached = ~0ull;
    p.enc = xmalloc(BLOCK_TOTAL_SIZE); p.dec = xmalloc(BLOCK_DATA_SIZE);
    u8 iv[16] = { 0 };
    memcpy(iv, ph + 0x1DC, 8);
    aes_cbc(0, d->keys.key[kidx], iv, ph + 0x1BF, p.key, 16);
    {   /* the right key? the first cluster's data must match its H0 */
        hash_block_t hb; u8 h[20];
        rd(d, p.dstart, p.enc, BLOCK_TOTAL_SIZE);
        wii_decrypt_block(p.key, p.enc, p.dec, &hb);
        sha1(p.dec, 0x400, h);
        if (memcmp(h, hb.h0[0], 20)) die("the Wii key in %s doesn't decrypt the partition at 0x%llx (wrong key?)", d->keys.path, (unsigned long long)po);
    }
    u8 boot[0x480];
    pread_dec(&p, 0, boot, sizeof boot);
    u64 dol = (u64)be32(boot + 0x420) << 2, fst = (u64)be32(boot + 0x424) << 2, fst_size = (u64)be32(boot + 0x428) << 2;
    u8 apl[0x20];
    pread_dec(&p, 0x2440, apl, sizeof apl);
    u64 apl_size = 0x20ull + be32(apl + 0x14) + be32(apl + 0x18);
    if (apl_size < (16u << 20)) mark_dec(&p, 0x2440, apl_size);
    else warnx("the partition at 0x%llx has an odd apploader size: not kept", (unsigned long long)po);
    if (fst > dol && fst - dol < (64u << 20)) mark_dec(&p, dol, fst - dol);    /* main.dol up to the file table, as libwbfs */
    {   /* and main.dol by its own header */
        u8 dh[0x100];
        pread_dec(&p, dol, dh, sizeof dh);
        u64 end = 0x100;
        for (int i = 0; i < 18; i++) {
            u64 o = be32(dh + 4 * i), s = be32(dh + 0x90 + 4 * i);
            if (s && o + s > end && o + s < (64u << 20)) end = o + s;
        }
        mark_dec(&p, dol, end);
    }
    if (fst_size && fst_size < (64u << 20)) {
        u8 *f = xmalloc(fst_size);
        pread_dec(&p, fst, f, fst_size);
        fst_t t;
        fst_parse(&t, f, fst_size, 2);
        for (size_t i = 0; i < t.n; i++) mark_dec(&p, t.v[i].off, t.v[i].size);
        fst_free(&t); free(f);
    }
    free(p.enc); free(p.dec);
}

static void disc_usage(disc_t *d)
{
    u8 h[0x100];
    rd(d, 0, h, sizeof h);
    if (be32(h + 0x18) != WII_MAGIC) die("not a Wii disc (WBFS holds Wii discs only)");
    mark(d, 0, 0x100);
    u8 pt[0x20];
    rd(d, 0x40000, pt, sizeof pt);
    mark(d, 0x40000, sizeof pt);
    for (int g = 0; g < 4; g++) {
        u32 n = be32(pt + 8 * g);
        u64 to = (u64)be32(pt + 8 * g + 4) << 2;
        if (!n || n > 64) continue;
        u8 *e = xmalloc(8u * n);
        rd(d, to, e, 8u * n);
        mark(d, to, 8u * n);
        for (u32 i = 0; i < n; i++) do_partition(d, (u64)be32(e + 8 * i) << 2);
        free(e);
    }
}

/* ---------------------------------------------------------------- commands */

static int cmd_create(const char *in, const char *out, u64 split, const char *keys)
{
    size_t ol = strlen(out);
    if (ol < 5 || strcasecmp(out + ol - 5, ".wbfs")) die("the output must be a .wbfs");
    disc_t d; memset(&d, 0, sizeof d);
    d.keys_path = keys;
    d.fd = open(in, O_RDONLY);
    if (d.fd < 0) die("can't open %s: %s", in, strerror(errno));
    struct stat st; fstat(d.fd, &st);
    d.size = (u64)st.st_size;
    if (d.size > (u64)DISC_MAX_SECS * 0x8000) die("%s is bigger than a Wii disc", in);
    d.nsec = (u32)div_up(d.size, BLOCK_TOTAL_SIZE);
    d.used = xcalloc(DISC_MAX_SECS, 1);
    disc_usage(&d);
    u32 per_disc = DISC_MAX_SECS / SECS_PER_BLOCK;
    u16 *wlba = xcalloc(per_disc, 2);
    u32 n = 0;
    for (u32 b = 0; b < per_disc; b++) {
        int u = 0;
        for (u32 s = b * SECS_PER_BLOCK; s < (b + 1) * SECS_PER_BLOCK && s < d.nsec; s++) u |= d.used[s];
        if (u) wlba[b] = (u16)++n;
    }
    u64 total = (u64)(n + 1) * BLOCK;
    /* the head */
    u8 *b0 = xcalloc(BLOCK, 1);
    u32 hd_secs = (u32)(total >> HD_SHIFT);
    memcpy(b0, "WBFS", 4); put32(b0 + 4, hd_secs); b0[8] = HD_SHIFT; b0[9] = BLOCK_SHIFT; b0[12] = 1;
    u8 h[0x100]; rd(&d, 0, h, sizeof h);
    memcpy(b0 + 512, h, 0x100);
    for (u32 b = 0; b < per_disc; b++) put16(b0 + 512 + 0x100 + 2 * b, wlba[b]);
    /* the free-blocks bitmap, where libwbfs keeps it */
    u32 n_wbfs = (u32)(((u64)(hd_secs / 0x8000) * 512) >> (BLOCK_SHIFT - 15));
    u64 fb = ((BLOCK - n_wbfs / 8) >> HD_SHIFT) << HD_SHIFT;
    memset(b0 + fb, 0xff, n_wbfs / 8);
    for (u32 bl = 1; bl <= n; bl++) {
        u32 i = bl - 1;
        if (i / 8 < n_wbfs / 8) b0[fb + (i / 32) * 4 + (3 - (i % 32) / 8)] &= (u8)~(1u << (i % 8));
    }
    /* the pieces */
    u64 psize = split ? split : total;
    int np = (int)div_up(total, psize);
    if (np > 10) die("too many pieces");
    int fds[10]; char *parts[10], *finals[10];
    for (int i = 0; i < np; i++) {
        finals[i] = piece_name(out, i);
        parts[i] = xmalloc(strlen(finals[i]) + 6); sprintf(parts[i], "%s.part", finals[i]);
        fds[i] = open(parts[i], O_RDWR | O_CREAT | O_TRUNC, 0644);
        if (fds[i] < 0) die("can't write %s: %s", parts[i], strerror(errno));
    }
#define WRITE_AT(OFF, BUF, LEN) do { u64 o_ = (OFF); const u8 *b_ = (BUF); u64 l_ = (LEN); \
        while (l_) { int i_ = (int)(o_ / psize); u64 in_ = o_ % psize, k_ = min64(l_, psize - in_); \
            if (pwrite_all(fds[i_], b_, k_, in_)) die("can't write %s: %s", parts[i_], strerror(errno)); \
            o_ += k_; b_ += k_; l_ -= k_; } } while (0)
    WRITE_AT(0, b0, BLOCK);
    u8 *buf = xmalloc(BLOCK);
    for (u32 b = 0; b < per_disc; b++) {
        if (!wlba[b]) continue;
        u64 off = (u64)b * BLOCK;
        size_t len = (size_t)min64(BLOCK, d.size - off);
        rd(&d, off, buf, len);
        if (len < BLOCK) memset(buf + len, 0, BLOCK - len);
        WRITE_AT((u64)wlba[b] * BLOCK, buf, BLOCK);
        if (isatty(2)) fprintf(stderr, "\rwriting: %3d%%", (int)((u64)wlba[b] * 100 / n));
    }
    if (isatty(2)) fprintf(stderr, "\r              \r");
    for (int i = 0; i < np; i++) {
        if (ftruncate(fds[i], (off_t)min64(psize, total - (u64)i * psize))) die("can't write %s", parts[i]);
        if (fsync(fds[i]) || close(fds[i])) die("can't write %s: %s", parts[i], strerror(errno));
    }
    /* read back: every kept block is the disc's */
    {
        multi_t m; memset(&m, 0, sizeof m);
        for (int i = 0; i < np; i++) {
            m.fd[i] = open(parts[i], O_RDONLY); m.base[i] = m.total; m.size[i] = min64(psize, total - (u64)i * psize);
            m.total += m.size[i]; m.names[i] = parts[i];
        }
        m.n = np;
        u8 *a = xmalloc(BLOCK);
        for (u32 b = 0; b < per_disc; b++) {
            if (!wlba[b]) continue;
            u64 off = (u64)b * BLOCK;
            size_t len = (size_t)min64(BLOCK, d.size - off);
            rd(&d, off, buf, len);
            multi_read(&m, (u64)wlba[b] * BLOCK, a, len);
            if (memcmp(a, buf, len)) die("block %u didn't read back the same: the WBFS is not kept", b);
        }
        for (int i = 0; i < np; i++) close(m.fd[i]);
        free(a);
    }
    for (int i = 0; i < np; i++) if (rename(parts[i], finals[i])) die("can't rename %s: %s", parts[i], strerror(errno));
    fprintf(stderr, "%u of %u blocks kept (%llu MiB)\n", n, (u32)div_up(d.size, BLOCK), (unsigned long long)(total >> 20));
    return 0;
}

static int cmd_extract(const char *in, const char *out)
{
    wbfs_t w; wbfs_open(&w, in);
    char *part = xmalloc(strlen(out) + 6); sprintf(part, "%s.part", out);
    int fd = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) die("can't write %s: %s", part, strerror(errno));
    u8 *buf = xmalloc(w.blk);
    for (u64 off = 0; off < w.disc_size; off += w.blk) {
        size_t len = (size_t)min64(w.blk, w.disc_size - off);
        u64 b = off >> w.blk_shift;
        if (b < w.per_disc && w.wlba[b]) {
            wbfs_read(&w, off, buf, len);
            if (pwrite_all(fd, buf, len, off)) die("can't write %s: %s", part, strerror(errno));
        }
        if (isatty(2)) fprintf(stderr, "\rextracting: %3d%%", (int)(off * 100 / w.disc_size));
    }
    if (isatty(2)) fprintf(stderr, "\r                 \r");
    /* the unkept rest is zeros (a sparse file where the filesystem allows) */
    if (ftruncate(fd, (off_t)w.disc_size) || fsync(fd) || close(fd)) die("can't write %s: %s", part, strerror(errno));
    if (rename(part, out)) die("can't rename %s: %s", part, strerror(errno));
    return 0;
}

static void hexs(const u8 *p, int n, char *o) { for (int i = 0; i < n; i++) sprintf(o + 2 * i, "%02x", p[i]); }

static int cmd_hash(const char *in)
{
    size_t l = strlen(in);
    int is_wbfs = 0;
    { int fd = open(in, O_RDONLY); u8 m[4] = { 0 }; if (fd >= 0) { if (pread(fd, m, 4, 0) != 4) m[0] = 0; close(fd); } is_wbfs = !memcmp(m, "WBFS", 4); }
    (void)l;
    wbfs_t w; int fd = -1; u64 size;
    if (is_wbfs) { wbfs_open(&w, in); size = w.disc_size; }
    else {
        fd = open(in, O_RDONLY);
        if (fd < 0) die("can't open %s: %s", in, strerror(errno));
        struct stat st; fstat(fd, &st); size = (u64)st.st_size;
    }
    u8 *buf = xmalloc(BLOCK);
    uLong crc = crc32(0, NULL, 0);
    EVP_MD_CTX *md5 = EVP_MD_CTX_new(), *sha = EVP_MD_CTX_new();
    EVP_DigestInit_ex(md5, EVP_md5(), NULL); EVP_DigestInit_ex(sha, EVP_sha1(), NULL);
    for (u64 off = 0; off < size; off += BLOCK) {
        size_t len = (size_t)min64(BLOCK, size - off);
        if (is_wbfs) wbfs_read(&w, off, buf, len);
        else if (pread_all(fd, buf, len, off)) die("can't read %s", in);
        crc = crc32(crc, buf, (uInt)len);
        EVP_DigestUpdate(md5, buf, len); EVP_DigestUpdate(sha, buf, len);
    }
    u8 m[16], s1[20]; char x[41];
    EVP_DigestFinal_ex(md5, m, NULL); EVP_DigestFinal_ex(sha, s1, NULL);
    printf("size\t%llu\ncrc32\t%08lx\n", (unsigned long long)size, crc);
    hexs(m, 16, x); printf("md5\t%s\n", x);
    hexs(s1, 20, x); printf("sha1\t%s\n", x);
    return 0;
}

static int cmd_info(const char *in)
{
    wbfs_t w; wbfs_open(&w, in);
    char id[7] = { 0 }, title[65] = { 0 };
    memcpy(id, w.header, 6); memcpy(title, w.header + 0x20, 64);
    printf("format\twbfs\nplatform\t%s\ngame_id\t%s\ntitle\t%s\n", be32(w.header + 0x18) == WII_MAGIC ? "wii" : "unknown", id, title);
    printf("disc_number\t%u\nrevision\t%u\n", w.header[6], w.header[7]);
    printf("pieces\t%d\nfile_size\t%llu\nblock_size\t%llu\nblocks_used\t%u\n", w.m.n, (unsigned long long)w.m.total, (unsigned long long)w.blk, w.used);
    printf("iso_size\t%llu\n", (unsigned long long)w.disc_size);
    return 0;
}

static int cmd_verify(const char *in)
{
    wbfs_t w; wbfs_open(&w, in);
    int bad = 0;
    if ((u64)w.hd_secs << w.hd_shift != w.m.total) {
        fprintf(stderr, "wbfstool: the head says %llu bytes, the file%s %llu (cut short, or a piece missing?)\n",
                (unsigned long long)((u64)w.hd_secs << w.hd_shift), w.m.n > 1 ? "s are" : " is", (unsigned long long)w.m.total);
        bad = 1;
    }
    u64 nblk = w.m.total / w.blk;
    u8 *seen = xcalloc(65536, 1);
    for (u32 i = 0; i < w.per_disc; i++) {
        u16 e = w.wlba[i];
        if (!e) continue;
        if (e >= nblk) { fprintf(stderr, "wbfstool: disc block %u is in block %u, past the end\n", i, e); bad = 1; }
        else if (seen[e]++) { fprintf(stderr, "wbfstool: block %u is used twice\n", e); bad = 1; }
    }
    if (be32(w.header + 0x18) != WII_MAGIC) { fprintf(stderr, "wbfstool: the disc header isn't a Wii disc's\n"); bad = 1; }
    if (!bad) {   /* every kept block reads, and holds the disc header it says */
        u8 *buf = xmalloc(w.blk);
        for (u32 i = 0; i < w.per_disc; i++) if (w.wlba[i]) wbfs_read(&w, (u64)i * w.blk, buf, (size_t)w.blk);
        wbfs_read(&w, 0, buf, 0x100);
        if (memcmp(buf, w.header, 0x100)) { fprintf(stderr, "wbfstool: the disc's first block doesn't hold its header\n"); bad = 1; }
        free(buf);
    }
    free(seen);
    if (!bad) printf("ok\n");
    return bad;
}

static void usage(void)
{
    fputs("Usage: wbfstool create [--split | --split-size <bytes>] [--keys <file>] <in.iso> <out.wbfs>\n"
          "       wbfstool extract <in.wbfs> <out.iso>\n"
          "       wbfstool info|verify <in.wbfs>\n"
          "       wbfstool hash <in.wbfs|in.iso>\n"
          "Wii discs in WBFS files (USB loaders, Dolphin). Only the blocks the game uses\n"
          "are kept: extracting gives a scrubbed image (the rest zeros), not the original.\n"
          "create needs the Wii common key: --keys, $CURATOR_WII_KEYS or\n"
          "~/.config/curator/wii-keys.bin.\n", stderr);
    exit(2);
}

int main(int argc, char **argv)
{
    if (argc < 3) usage();
    const char *c = argv[1];
    if (!strcmp(c, "create")) {
        u64 split = 0; const char *keys = NULL; int i = 2;
        for (; i < argc && argv[i][0] == '-'; i++) {
            if (!strcmp(argv[i], "--split")) split = SPLIT_SIZE;
            else if (!strcmp(argv[i], "--split-size") && i + 1 < argc) {
                split = strtoull(argv[++i], NULL, 10);
                if (split < 0x8000 || split % 0x8000) die("--split-size must be a multiple of 32768");
            }
            else if (!strcmp(argv[i], "--keys") && i + 1 < argc) keys = argv[++i];
            else usage();
        }
        if (argc - i != 2) usage();
        return cmd_create(argv[i], argv[i + 1], split, keys);
    }
    if (!strcmp(c, "extract") && argc == 4) return cmd_extract(argv[2], argv[3]);
    if (!strcmp(c, "info") && argc == 3) return cmd_info(argv[2]);
    if (!strcmp(c, "verify") && argc == 3) return cmd_verify(argv[2]);
    if (!strcmp(c, "hash") && argc == 3) return cmd_hash(argv[2]);
    usage();
}
