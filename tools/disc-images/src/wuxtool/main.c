/* wuxtool - Wii U disc images: .wud <-> .wux.
 *
 *   wuxtool compress <in.wud> <out.wux>
 *   wuxtool decompress <in.wux> <out.wud>
 *   wuxtool info <in.wud|in.wux>
 *   wuxtool verify <in.wux>
 *   wuxtool hash <in.wud|in.wux>
 *
 * WUX (wudcompress's format, which Cemu reads; see Cemu's
 * src/Cafe/Filesystem/WUD/wud.cpp) stores each distinct 32 KiB sector of
 * the disc once. Little-endian:
 *   0   "WUX0"
 *   4   u32 0x1099d02e
 *   8   u32 sector size (0x8000)
 *   12  u32 0 (padding: the header is a C struct, sizeof 32)
 *   16  u64 the disc's size
 *   24  u32 flags (0), 28 u32 0
 *   32  u32 per sector of the disc: which stored sector it is
 *   then, from the next sector-size boundary, the stored sectors in the
 *   order they first appear.
 * Nothing is compressed beyond that, and there are no checksums: hash
 * gives the disc's size, CRC32, MD5 and SHA-1 (an image's or a WUX's
 * alike), which is how a conversion is checked.
 *
 * Output goes to <out>.part, renamed when complete. Machine-readable
 * output is key<TAB>value lines; errors go to stderr with exit status 1. */
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <openssl/evp.h>
#include <zlib.h>

#define MAGIC1 0x1099d02eu
#define SECTOR 0x8000u
#define BATCH 2048          /* sectors read at a time (64 MiB) */

static void die(const char *fmt, ...)
{
    va_list ap; va_start(ap, fmt);
    fputs("wuxtool: ", stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap); exit(1);
}
static void *xmalloc(size_t n) { void *p = malloc(n ? n : 1); if (!p) die("out of memory"); return p; }
static void *xcalloc(size_t n, size_t s) { void *p = calloc(n ? n : 1, s); if (!p) die("out of memory"); return p; }
static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t le64(const uint8_t *p) { return le32(p) | (uint64_t)le32(p + 4) << 32; }
static void put32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> 8 * i); }
static void put64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> 8 * i); }

static void rd(int fd, void *p, size_t n, uint64_t off, const char *what)
{
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, (uint8_t *)p + got, n - got, (off_t)(off + got));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) die("can't read %s%s", what, r < 0 ? strerror(errno) : ": it ends too soon");
        got += (size_t)r;
    }
}
static void wr(int fd, const void *p, size_t n, uint64_t off, const char *what)
{
    size_t done = 0;
    while (done < n) {
        ssize_t r = pwrite(fd, (const uint8_t *)p + done, n - done, (off_t)(off + done));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) die("can't write %s: %s", what, strerror(errno));
        done += (size_t)r;
    }
}

/* ---------------------------------------------------------------- a disc, either kind */

typedef struct {
    int fd;
    const char *path;
    int wux;
    uint64_t size, filesize;
    uint32_t sectorsize, count, stored;
    uint32_t *index;
    uint64_t data;          /* where the stored sectors start */
} disc_t;

static void disc_open(disc_t *d, const char *path, int need_wux)
{
    memset(d, 0, sizeof *d);
    d->path = path;
    d->fd = open(path, O_RDONLY);
    if (d->fd < 0) die("can't open %s: %s", path, strerror(errno));
    struct stat st; fstat(d->fd, &st);
    d->filesize = (uint64_t)st.st_size;
    uint8_t h[32] = { 0 };
    if (d->filesize >= 32) rd(d->fd, h, 32, 0, path);
    if (d->filesize >= 32 && !memcmp(h, "WUX0", 4) && le32(h + 4) == MAGIC1) {
        d->wux = 1;
        d->sectorsize = le32(h + 8);
        d->size = le64(h + 16);
        if (d->sectorsize < 0x100 || d->sectorsize >= 0x10000000) die("%s: a broken WUX header (sector size %u)", path, d->sectorsize);
        uint64_t n = (d->size + d->sectorsize - 1) / d->sectorsize;
        if (n > 0xffffffffu || n * 4 + 32 > d->filesize) die("%s: a broken WUX header (disc size %llu)", path, (unsigned long long)d->size);
        d->count = (uint32_t)n;
        d->index = xmalloc((size_t)n * 4);
        rd(d->fd, d->index, (size_t)n * 4, 32, path);
        for (uint32_t i = 0; i < d->count; i++) {
            d->index[i] = le32((uint8_t *)&d->index[i]);
            if (d->index[i] + 1 > d->stored) d->stored = d->index[i] + 1;
        }
        d->data = (32 + n * 4 + d->sectorsize - 1) / d->sectorsize * d->sectorsize;
    } else {
        if (need_wux) die("%s isn't a WUX file", path);
        d->sectorsize = SECTOR;
        d->size = d->filesize;
        d->count = (uint32_t)((d->size + SECTOR - 1) / SECTOR);
    }
}

/* disc_read - n sectors from sector s (the last one zero-padded); returns bytes of disc */
static size_t disc_read(disc_t *d, uint32_t s, uint32_t n, uint8_t *buf)
{
    uint64_t off = (uint64_t)s * d->sectorsize;
    size_t len = (size_t)n * d->sectorsize;
    if (off + len > d->size) { len = (size_t)(d->size - off); memset(buf + len, 0, (size_t)n * d->sectorsize - len); }
    if (!d->wux) { rd(d->fd, buf, len, off, d->path); return len; }
    for (uint32_t i = 0; i < n; i++) {
        uint32_t k = d->index[s + i];
        uint64_t at = d->data + (uint64_t)k * d->sectorsize;
        size_t want = d->sectorsize;
        if ((uint64_t)i * d->sectorsize + want > len) want = len - (size_t)i * d->sectorsize;
        if (at + want > d->filesize) die("%s: sector %u is past the end of the file (cut short?)", d->path, s + i);
        rd(d->fd, buf + (size_t)i * d->sectorsize, want, at, d->path);
    }
    return len;
}

static void progress(const char *what, uint64_t done, uint64_t all)
{
    static int last = -1;
    if (!isatty(2)) return;
    int p = all ? (int)(done * 100 / all) : 100;
    if (p != last) { fprintf(stderr, "\r%s: %3d%%", what, p); last = p; }
    if (done >= all) { fprintf(stderr, "\r%*s\r", 20, ""); last = -1; }
}

/* ---------------------------------------------------------------- commands */

typedef struct { uint32_t crc, sector; } slot_t;   /* sector + 1; 0 = empty */

static int cmd_compress(const char *in, const char *out)
{
    disc_t d; disc_open(&d, in, 0);
    if (d.wux) die("%s is a WUX already", in);
    if (d.size == 0) die("%s is empty", in);
    char *part = xmalloc(strlen(out) + 6); sprintf(part, "%s.part", out);
    int fd = open(part, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) die("can't write %s: %s", part, strerror(errno));
    uint64_t data = (32 + (uint64_t)d.count * 4 + SECTOR - 1) / SECTOR * SECTOR;
    uint8_t *idx = xcalloc(d.count, 4);
    /* distinct sectors, found by CRC32 and confirmed byte by byte */
    size_t cap = 1; while (cap < (size_t)d.count * 2) cap <<= 1;
    slot_t *tab = xcalloc(cap, sizeof(slot_t));
    uint8_t *buf = xmalloc((size_t)BATCH * SECTOR), *cmp = xmalloc(SECTOR);
    uint32_t stored = 0;
    for (uint32_t s = 0; s < d.count; s += BATCH) {
        uint32_t n = d.count - s < BATCH ? d.count - s : BATCH;
        disc_read(&d, s, n, buf);
        for (uint32_t i = 0; i < n; i++) {
            uint8_t *sec = buf + (size_t)i * SECTOR;
            uint32_t crc = (uint32_t)crc32(0, sec, SECTOR);
            size_t h = (crc * 2654435761u) & (cap - 1);
            uint32_t found = 0;
            for (; tab[h].sector; h = (h + 1) & (cap - 1)) {
                if (tab[h].crc != crc) continue;
                uint32_t k = tab[h].sector - 1;
                /* it may be in this batch, not written yet: written as we go, so always on disk */
                rd(fd, cmp, SECTOR, data + (uint64_t)k * SECTOR, part);
                if (!memcmp(cmp, sec, SECTOR)) { found = tab[h].sector; break; }
            }
            if (!found) {
                tab[h].crc = crc; tab[h].sector = ++stored; found = stored;
                wr(fd, sec, SECTOR, data + (uint64_t)(stored - 1) * SECTOR, part);
            }
            put32(idx + (size_t)(s + i) * 4, found - 1);
        }
        progress("compressing", (uint64_t)s + n, d.count);
    }
    uint8_t h[32] = { 0 };
    memcpy(h, "WUX0", 4); put32(h + 4, MAGIC1); put32(h + 8, SECTOR); put64(h + 16, d.size);
    wr(fd, h, 32, 0, part);
    wr(fd, idx, (size_t)d.count * 4, 32, part);
    /* the gap before the sectors is zeros (written, so the file isn't sparse) */
    uint64_t gap = data - 32 - (uint64_t)d.count * 4;
    if (gap) { uint8_t *z = xcalloc(gap, 1); wr(fd, z, gap, 32 + (uint64_t)d.count * 4, part); free(z); }
    if (fsync(fd) || close(fd)) die("can't write %s: %s", part, strerror(errno));
    if (rename(part, out)) die("can't rename %s: %s", part, strerror(errno));
    fprintf(stderr, "%u of %u sectors stored (%u repeats)\n", stored, d.count, d.count - stored);
    free(tab); free(buf); free(cmp); free(idx); free(part);
    return 0;
}

static int cmd_decompress(const char *in, const char *out)
{
    disc_t d; disc_open(&d, in, 1);
    for (uint32_t i = 0; i < d.count; i++)
        if ((uint64_t)d.data + (uint64_t)(d.index[i] + 1) * d.sectorsize > d.filesize + d.sectorsize)
            die("%s: sector %u points past the end of the file (cut short?)", in, i);
    char *part = xmalloc(strlen(out) + 6); sprintf(part, "%s.part", out);
    int fd = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) die("can't write %s: %s", part, strerror(errno));
    uint8_t *buf = xmalloc((size_t)BATCH * d.sectorsize);
    uint64_t off = 0;
    for (uint32_t s = 0; s < d.count; s += BATCH) {
        uint32_t n = d.count - s < BATCH ? d.count - s : BATCH;
        size_t len = disc_read(&d, s, n, buf);
        wr(fd, buf, len, off, part);
        off += len;
        progress("decompressing", (uint64_t)s + n, d.count);
    }
    if (fsync(fd) || close(fd)) die("can't write %s: %s", part, strerror(errno));
    if (rename(part, out)) die("can't rename %s: %s", part, strerror(errno));
    free(buf); free(part);
    return 0;
}

static void hexs(const uint8_t *p, int n, char *o) { for (int i = 0; i < n; i++) sprintf(o + 2 * i, "%02x", p[i]); }

static int cmd_hash(const char *in)
{
    disc_t d; disc_open(&d, in, 0);
    uint8_t *buf = xmalloc((size_t)BATCH * d.sectorsize);
    uLong crc = crc32(0, NULL, 0);
    EVP_MD_CTX *md5 = EVP_MD_CTX_new(), *sha = EVP_MD_CTX_new();
    EVP_DigestInit_ex(md5, EVP_md5(), NULL); EVP_DigestInit_ex(sha, EVP_sha1(), NULL);
    for (uint32_t s = 0; s < d.count; s += BATCH) {
        uint32_t n = d.count - s < BATCH ? d.count - s : BATCH;
        size_t len = disc_read(&d, s, n, buf);
        for (size_t o = 0; o < len; o += 1u << 30) {
            size_t m = len - o < (1u << 30) ? len - o : (1u << 30);
            crc = crc32(crc, buf + o, (uInt)m);
        }
        EVP_DigestUpdate(md5, buf, len); EVP_DigestUpdate(sha, buf, len);
        progress("hashing", (uint64_t)s + n, d.count);
    }
    uint8_t m[16], s1[20]; char x[41];
    EVP_DigestFinal_ex(md5, m, NULL); EVP_DigestFinal_ex(sha, s1, NULL);
    printf("size\t%llu\ncrc32\t%08lx\n", (unsigned long long)d.size, crc);
    hexs(m, 16, x); printf("md5\t%s\n", x);
    hexs(s1, 20, x); printf("sha1\t%s\n", x);
    EVP_MD_CTX_free(md5); EVP_MD_CTX_free(sha); free(buf);
    return 0;
}

static int cmd_info(const char *in)
{
    disc_t d; disc_open(&d, in, 0);
    uint8_t first[16] = { 0 };
    if (d.size) { uint8_t *b = xmalloc(d.sectorsize); disc_read(&d, 0, 1, b); memcpy(first, b, 16); free(b); }
    printf("format\t%s\n", d.wux ? "wux" : "wud");
    /* a Wii U disc starts with its product code: WUP-P-ARDE */
    if (!memcmp(first, "WUP-", 4)) {
        char code[11] = { 0 }; memcpy(code, first, 10);
        for (int i = 0; i < 10; i++) if (code[i] < 0x20 || code[i] > 0x7e) code[i] = 0;
        printf("product_code\t%s\n", code);
        if (strlen(code) == 10) printf("game_id\t%s\n", code + 6);
    } else printf("product_code\t(none: not a Wii U disc?)\n");
    printf("disc_size\t%llu\nfile_size\t%llu\nsector_size\t%u\nsectors\t%u\n",
           (unsigned long long)d.size, (unsigned long long)d.filesize, d.sectorsize, d.count);
    if (d.wux) printf("stored_sectors\t%u\n", d.stored);
    return 0;
}

static int cmd_verify(const char *in)
{
    disc_t d; disc_open(&d, in, 1);
    int bad = 0;
    uint64_t need = d.data + (uint64_t)d.stored * d.sectorsize;
    if (d.size % d.sectorsize) need -= d.sectorsize - d.size % d.sectorsize;   /* (a short last sector may be stored short) */
    if (d.filesize < need) { fprintf(stderr, "wuxtool: %s is cut short: %llu bytes, %llu needed\n", in, (unsigned long long)d.filesize, (unsigned long long)need); bad = 1; }
    /* every stored sector is used, in the order of first use (as written) */
    uint32_t next = 0;
    for (uint32_t i = 0; i < d.count && !bad; i++) {
        if (d.index[i] > next) { fprintf(stderr, "wuxtool: sector %u's entry (%u) skips stored sectors\n", i, d.index[i]); bad = 1; }
        else if (d.index[i] == next) next++;
    }
    if (!bad) {   /* and the whole file reads */
        uint8_t *buf = xmalloc((size_t)BATCH * d.sectorsize);
        for (uint32_t k = 0; k < d.stored; k += BATCH) {
            uint32_t n = d.stored - k < BATCH ? d.stored - k : BATCH;
            uint64_t at = d.data + (uint64_t)k * d.sectorsize, len = (uint64_t)n * d.sectorsize;
            if (at + len > d.filesize) len = d.filesize - at;
            rd(d.fd, buf, (size_t)len, at, in);
            progress("reading", (uint64_t)k + n, d.stored);
        }
        free(buf);
    }
    if (!bad) printf("ok\n");
    return bad;
}

static void usage(void)
{
    fputs("Usage: wuxtool compress <in.wud> <out.wux>\n"
          "       wuxtool decompress <in.wux> <out.wud>\n"
          "       wuxtool info|hash <in.wud|in.wux>\n"
          "       wuxtool verify <in.wux>\n"
          "Wii U disc images. WUX stores each distinct 32 KiB sector once (Cemu reads it).\n", stderr);
    exit(2);
}

int main(int argc, char **argv)
{
    if (argc < 3) usage();
    const char *c = argv[1];
    if (!strcmp(c, "compress") && argc == 4) return cmd_compress(argv[2], argv[3]);
    if (!strcmp(c, "decompress") && argc == 4) return cmd_decompress(argv[2], argv[3]);
    if (!strcmp(c, "info") && argc == 3) return cmd_info(argv[2]);
    if (!strcmp(c, "hash") && argc == 3) return cmd_hash(argv[2]);
    if (!strcmp(c, "verify") && argc == 3) return cmd_verify(argv[2]);
    usage();
}
