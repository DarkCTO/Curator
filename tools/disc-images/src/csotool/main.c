/* csotool - PSP and PS2 disc images: .iso <-> .cso / .zso (the "CISO"
 * PSPs with custom firmware and PPSSPP read, and the "ZISO" Open PS2
 * Loader, PSP ARK firmware and PCSX2 read).
 *
 *   csotool compress [-j <threads>] [-b <frame size>] <in.iso> <out.cso|out.zso>
 *   csotool decompress <in.cso|in.zso> <out.iso>
 *   csotool info <in.cso|in.zso>
 *   csotool verify <in.cso|in.zso>
 *   csotool hash <in.cso|in.zso|in.iso>
 *
 * CSO version 1 (as PPSSPP's CISOFileBlockDevice reads it), little-endian:
 *   0   "CISO"
 *   4   u32 header size (0x18)
 *   8   u64 the image's size
 *   16  u32 frame size (2048: a sector)
 *   20  u8 version (1), u8 index alignment (a shift), 2 bytes 0
 *   24  u32 per frame, and one more for the end: where the frame starts,
 *       >> alignment; the top bit set when it's stored as is
 *   then the frames: raw Deflate (zlib level 9), or stored when that
 *   isn't smaller; each starts on a 1 << alignment boundary.
 * ZSO is the same with "ZISO" first and LZ4 blocks (LZ4 HC, level 12)
 * where CSO has Deflate (as PCSX2's CsoFileReader and maxcso have it).
 * The output's extension picks which: .zso makes a ZSO.
 * Lossless: decompress gives back the exact .iso. hash gives the image's
 * size, CRC32, MD5 and SHA-1 (for a .cso or .iso alike). Output goes to
 * <out>.part, renamed when complete. */
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>
#include <openssl/evp.h>
#include <zlib.h>
#include <lz4.h>
#include <lz4hc.h>

typedef uint8_t u8; typedef uint32_t u32; typedef uint64_t u64;

static void die(const char *fmt, ...)
{
    va_list ap; va_start(ap, fmt);
    fputs("csotool: ", stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap); exit(1);
}
static void *xmalloc(size_t n) { void *p = malloc(n ? n : 1); if (!p) die("out of memory"); return p; }
static u32 le32(const u8 *p) { return p[0] | p[1] << 8 | p[2] << 16 | (u32)p[3] << 24; }
static u64 le64(const u8 *p) { return le32(p) | (u64)le32(p + 4) << 32; }
static void put32(u8 *p, u32 v) { for (int i = 0; i < 4; i++) p[i] = (u8)(v >> 8 * i); }
static void put64(u8 *p, u64 v) { for (int i = 0; i < 8; i++) p[i] = (u8)(v >> 8 * i); }

static void rd(int fd, void *p, size_t n, u64 off, const char *what)
{
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, (u8 *)p + got, n - got, (off_t)(off + got));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) die("can't read %s%s", what, r < 0 ? strerror(errno) : ": it ends too soon");
        got += (size_t)r;
    }
}
static void wr(int fd, const void *p, size_t n, u64 off, const char *what)
{
    size_t done = 0;
    while (done < n) {
        ssize_t r = pwrite(fd, (const u8 *)p + done, n - done, (off_t)(off + done));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) die("can't write %s: %s", what, strerror(errno));
        done += (size_t)r;
    }
}
static void progress(const char *what, u64 done, u64 all)
{
    static int last = -1;
    if (!isatty(2)) return;
    int p = all ? (int)(done * 100 / all) : 100;
    if (p != last) { fprintf(stderr, "\r%s: %3d%%", what, p); last = p; }
    if (done >= all) { fprintf(stderr, "\r%*s\r", 20, ""); last = -1; }
}

/* ---------------------------------------------------------------- reading */

typedef struct {
    int fd; const char *path;
    u64 size, filesize;
    u32 frame, nframes, align;
    int lz4;   /* a ZSO */
    u32 *index;
    u8 *in, *out;
} cso_t;

static int is_cso(const u8 *h)
{
    /* (a GameCube/Wii CISO has "CISO" too, then a block size of 32 KiB or more) */
    u32 hs = le32(h + 4), fs = le32(h + 16);
    return (!memcmp(h, "CISO", 4) || !memcmp(h, "ZISO", 4)) && (hs == 0 || hs == 0x18) && !(fs & (fs - 1)) && fs >= 0x800 && le32(h + 16) <= (16u << 20) && h[20] <= 1;
}

static void cso_open(cso_t *c, const char *path)
{
    memset(c, 0, sizeof *c);
    c->path = path;
    c->fd = open(path, O_RDONLY);
    if (c->fd < 0) die("can't open %s: %s", path, strerror(errno));
    struct stat st; fstat(c->fd, &st); c->filesize = (u64)st.st_size;
    u8 h[24] = { 0 };
    if (c->filesize < 24) die("%s isn't a CSO file", path);
    rd(c->fd, h, 24, 0, path);
    if (!is_cso(h)) {
        if ((!memcmp(h, "CISO", 4) || !memcmp(h, "ZISO", 4)) && h[20] > 1) die("%s: %cSO version %d isn't handled (only 1, what PPSSPP and PCSX2 read)", path, h[0], h[20]);
        die("%s isn't a CSO or ZSO file%s", path, !memcmp(h, "CISO", 4) ? " (a GameCube/Wii CISO? wbfstool handles those)" : "");
    }
    c->lz4 = h[0] == 'Z';
    c->size = le64(h + 8); c->frame = le32(h + 16); c->align = h[21];
    if (c->frame & (c->frame - 1)) die("%s: frame size %u isn't a power of two", path, c->frame);
    if (c->align > 20) die("%s: a broken header (alignment %u)", path, c->align);
    u64 n = (c->size + c->frame - 1) / c->frame;
    if (n >= 0xffffffffu || 24 + (n + 1) * 4 > c->filesize) die("%s: a broken header (image size %llu)", path, (unsigned long long)c->size);
    c->nframes = (u32)n;
    u8 *raw = xmalloc((size_t)(n + 1) * 4);
    rd(c->fd, raw, (size_t)(n + 1) * 4, 24, path);
    c->index = xmalloc((size_t)(n + 1) * 4);
    for (u64 i = 0; i <= n; i++) c->index[i] = le32(raw + 4 * i);
    free(raw);
    c->in = xmalloc((size_t)c->frame + (1u << c->align) + 64);
    c->out = xmalloc(c->frame);
}

/* frame i, decoded (frame bytes); 0, or -1 when it's damaged */
static int cso_frame(cso_t *c, u32 i, u8 *out)
{
    u64 a = (u64)(c->index[i] & 0x7fffffff) << c->align, b = (u64)(c->index[i + 1] & 0x7fffffff) << c->align;
    if (b < a || b > c->filesize) return -1;
    if (c->index[i] & 0x80000000u) {   /* stored */
        if (b - a < c->frame) return -1;
        rd(c->fd, out, c->frame, a, c->path);
        return 0;
    }
    size_t len = (size_t)(b - a);
    if (len > (size_t)c->frame + (1u << c->align) + 64) return -1;
    rd(c->fd, c->in, len, a, c->path);
    if (c->lz4) {
        /* partial: the frame may be followed by alignment padding */
        int r = LZ4_decompress_safe_partial((const char *)c->in, (char *)out, (int)len, (int)c->frame, (int)c->frame);
        return r == (int)c->frame ? 0 : -1;
    }
    z_stream z; memset(&z, 0, sizeof z);
    if (inflateInit2(&z, -15) != Z_OK) die("zlib");
    z.next_in = c->in; z.avail_in = (uInt)len; z.next_out = out; z.avail_out = c->frame;
    int r = inflate(&z, Z_FINISH);
    int ok = r == Z_STREAM_END && z.total_out == c->frame;
    inflateEnd(&z);
    return ok ? 0 : -1;
}

/* ---------------------------------------------------------------- compress */

typedef struct {
    pthread_mutex_t lock;
    u32 next, count, frame; int lz4;
    const u8 *in; u8 *out; u32 *outlen;
} pool_t;

static void *worker(void *arg)
{
    pool_t *p = arg;
    for (;;) {
        pthread_mutex_lock(&p->lock);
        u32 i = p->next++;
        pthread_mutex_unlock(&p->lock);
        if (i >= p->count) return NULL;
        if (p->lz4) {
            /* (room for frame - 1 bytes: anything bigger is stored) */
            int r = LZ4_compress_HC((const char *)p->in + (size_t)i * p->frame, (char *)p->out + (size_t)i * p->frame,
                                    (int)p->frame, (int)p->frame - 1, LZ4HC_CLEVEL_MAX);
            p->outlen[i] = r > 0 ? (u32)r : 0;
            continue;
        }
        z_stream z; memset(&z, 0, sizeof z);
        if (deflateInit2(&z, 9, Z_DEFLATED, -15, 9, Z_DEFAULT_STRATEGY) != Z_OK) die("zlib");
        z.next_in = (u8 *)p->in + (size_t)i * p->frame; z.avail_in = p->frame;
        z.next_out = p->out + (size_t)i * p->frame; z.avail_out = p->frame;
        int r = deflate(&z, Z_FINISH);
        p->outlen[i] = r == Z_STREAM_END && z.total_out < p->frame ? (u32)z.total_out : 0;   /* 0: store it */
        deflateEnd(&z);
    }
}

static int ends_with(const char *s, const char *e) { size_t a = strlen(s), b = strlen(e); return a >= b && !strcasecmp(s + a - b, e); }

static int cmd_compress(const char *in, const char *out, int threads, u32 frame)
{
    int lz4 = ends_with(out, ".zso");
    int fd = open(in, O_RDONLY);
    if (fd < 0) die("can't open %s: %s", in, strerror(errno));
    struct stat st; fstat(fd, &st);
    u64 size = (u64)st.st_size;
    if (!size) die("%s is empty", in);
    { u8 h[24]; if (size >= 24 && pread(fd, h, 24, 0) == 24 && is_cso(h)) die("%s is a %cSO already", in, h[0]); }
    u64 n64 = (size + frame - 1) / frame;
    if (n64 >= 0x7fffffff) die("%s is too big", in);
    u32 n = (u32)n64;
    /* the alignment: offsets must fit in 31 bits (a stored frame is the worst case) */
    u32 align = 0;
    while (((24 + (n64 + 1) * 4 + n64 * ((u64)frame + (1u << align))) >> align) > 0x7fffffffu) align++;
    char *part = xmalloc(strlen(out) + 6); sprintf(part, "%s.part", out);
    int o = open(part, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (o < 0) die("can't write %s: %s", part, strerror(errno));
    u32 *index = xmalloc(((size_t)n + 1) * 4);
    u64 pos = 24 + ((u64)n + 1) * 4;
    pos = (pos + (1u << align) - 1) >> align << align;
    u32 batch = 8192;
    pool_t p; memset(&p, 0, sizeof p);
    pthread_mutex_init(&p.lock, NULL);
    p.frame = frame; p.lz4 = lz4;
    u8 *ib = xmalloc((size_t)batch * frame), *ob = xmalloc((size_t)batch * frame);
    p.in = ib; p.out = ob; p.outlen = xmalloc(batch * sizeof(u32));
    pthread_t *th = xmalloc(sizeof(pthread_t) * (size_t)threads);
    u8 zero[64] = { 0 };
    for (u32 f = 0; f < n; f += batch) {
        u32 k = n - f < batch ? n - f : batch;
        u64 off = (u64)f * frame;
        size_t len = (size_t)((u64)k * frame);
        if (off + len > size) { size_t have = (size_t)(size - off); rd(fd, ib, have, off, in); memset(ib + have, 0, len - have); }
        else rd(fd, ib, len, off, in);
        p.next = 0; p.count = k;
        for (int t = 0; t < threads; t++) pthread_create(&th[t], NULL, worker, &p);
        for (int t = 0; t < threads; t++) pthread_join(th[t], NULL);
        for (u32 i = 0; i < k; i++) {
            u32 l = p.outlen[i];
            index[f + i] = (u32)(pos >> align) | (l ? 0 : 0x80000000u);
            if (l) wr(o, ob + (size_t)i * frame, l, pos, part);
            else { l = frame; wr(o, ib + (size_t)i * frame, l, pos, part); }
            pos += l;
            u64 pad = ((pos + (1u << align) - 1) >> align << align) - pos;
            if (pad) { wr(o, zero, (size_t)pad, pos, part); pos += pad; }
        }
        progress("compressing", (u64)f + k, n);
    }
    index[n] = (u32)(pos >> align);
    u8 h[24] = { 0 };
    memcpy(h, lz4 ? "ZISO" : "CISO", 4); put32(h + 4, 0x18); put64(h + 8, size); put32(h + 16, frame); h[20] = 1; h[21] = (u8)align;
    wr(o, h, 24, 0, part);
    u8 *raw = xmalloc(((size_t)n + 1) * 4);
    for (u32 i = 0; i <= n; i++) put32(raw + 4 * i, index[i]);
    wr(o, raw, ((size_t)n + 1) * 4, 24, part);
    { u64 gap = (((24 + ((u64)n + 1) * 4) + (1u << align) - 1) >> align << align) - (24 + ((u64)n + 1) * 4);
      if (gap) wr(o, zero, (size_t)gap, 24 + ((u64)n + 1) * 4, part); }
    if (fsync(o) || close(o)) die("can't write %s: %s", part, strerror(errno));
    if (rename(part, out)) die("can't rename %s: %s", part, strerror(errno));
    free(raw); free(ib); free(ob); free(index); free(p.outlen); free(th); free(part);
    close(fd);
    return 0;
}

/* ---------------------------------------------------------------- the rest */

static int cmd_decompress(const char *in, const char *out)
{
    cso_t c; cso_open(&c, in);
    char *part = xmalloc(strlen(out) + 6); sprintf(part, "%s.part", out);
    int o = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (o < 0) die("can't write %s: %s", part, strerror(errno));
    for (u32 i = 0; i < c.nframes; i++) {
        if (cso_frame(&c, i, c.out)) { unlink(part); die("%s: frame %u is damaged", in, i); }
        u64 off = (u64)i * c.frame;
        size_t len = off + c.frame > c.size ? (size_t)(c.size - off) : c.frame;
        wr(o, c.out, len, off, part);
        if (!(i & 4095)) progress("decompressing", i, c.nframes);
    }
    progress("decompressing", c.nframes, c.nframes);
    if (fsync(o) || close(o)) die("can't write %s: %s", part, strerror(errno));
    if (rename(part, out)) die("can't rename %s: %s", part, strerror(errno));
    return 0;
}

static void hexs(const u8 *p, int n, char *o) { for (int i = 0; i < n; i++) sprintf(o + 2 * i, "%02x", p[i]); }

static int cmd_hash(const char *in)
{
    int fd = open(in, O_RDONLY);
    if (fd < 0) die("can't open %s: %s", in, strerror(errno));
    u8 h[24] = { 0 }; int cso = pread(fd, h, 24, 0) == 24 && is_cso(h);
    struct stat st; fstat(fd, &st);
    cso_t c; u64 size = (u64)st.st_size; u32 bs = 1u << 20;
    if (cso) { close(fd); cso_open(&c, in); size = c.size; bs = c.frame; }
    u8 *buf = xmalloc(bs);
    uLong crc = crc32(0, NULL, 0);
    EVP_MD_CTX *md5 = EVP_MD_CTX_new(), *sha = EVP_MD_CTX_new();
    EVP_DigestInit_ex(md5, EVP_md5(), NULL); EVP_DigestInit_ex(sha, EVP_sha1(), NULL);
    for (u64 off = 0, i = 0; off < size; off += bs, i++) {
        size_t len = off + bs > size ? (size_t)(size - off) : bs;
        if (cso) { if (cso_frame(&c, (u32)i, buf)) die("%s: frame %llu is damaged", in, (unsigned long long)i); }
        else rd(fd, buf, len, off, in);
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
    cso_t c; cso_open(&c, in);
    u32 stored = 0;
    for (u32 i = 0; i < c.nframes; i++) stored += (c.index[i] >> 31);
    printf("format\t%s\nversion\t1\niso_size\t%llu\nfile_size\t%llu\nframe_size\t%u\nframes\t%u\nstored_frames\t%u\nalignment\t%u\n",
           c.lz4 ? "zso" : "cso", (unsigned long long)c.size, (unsigned long long)c.filesize, c.frame, c.nframes, stored, c.align);
    /* the game: PSP_GAME/PARAM.SFO would say; the volume ID at 0x8028 is quick */
    if (c.size > 0x8080) {
        u8 *b = xmalloc(c.frame > 0x800 ? c.frame : 0x800);
        u32 f = 0x8000 / c.frame;
        if (!cso_frame(&c, f, b)) {
            const u8 *v = b + (0x8000 - (u64)f * c.frame);
            char id[33] = { 0 }; memcpy(id, v + 40, 32);
            for (int i = 31; i >= 0 && (id[i] == ' ' || !id[i]); i--) id[i] = 0;
            if (!memcmp(v + 1, "CD001", 5) && !memcmp(v + 8, "PSP GAME", 8)) printf("platform\tpsp\nvolume_id\t%s\n", id);
            else if (!memcmp(v + 1, "CD001", 5) && !memcmp(v + 8, "PLAYSTATION", 11)) printf("platform\tps2\nvolume_id\t%s\n", id);
        }
        free(b);
    }
    return 0;
}

static int cmd_verify(const char *in)
{
    cso_t c; cso_open(&c, in);
    int bad = 0;
    u64 end = (u64)(c.index[c.nframes] & 0x7fffffff) << c.align;
    if (end > c.filesize) { fprintf(stderr, "csotool: %s is cut short: %llu bytes, %llu needed\n", in, (unsigned long long)c.filesize, (unsigned long long)end); bad = 1; }
    for (u32 i = 0; i < c.nframes && !bad; i++) {
        if (cso_frame(&c, i, c.out)) { fprintf(stderr, "csotool: frame %u is damaged\n", i); bad = 1; }
        if (!(i & 4095)) progress("reading", i, c.nframes);
    }
    progress("reading", c.nframes, c.nframes);
    if (!bad) printf("ok\n");
    return bad;
}

static void usage(void)
{
    fputs("Usage: csotool compress [-j <threads>] [-b <frame size, 2048>] <in.iso> <out.cso|out.zso>\n"
          "       csotool decompress <in.cso|in.zso> <out.iso>\n"
          "       csotool info|verify <in.cso|in.zso>\n"
          "       csotool hash <in.cso|in.zso|in.iso>\n"
          "Disc images as CSO (version 1: PSPs with custom firmware, PPSSPP) or ZSO\n"
          "(LZ4: Open PS2 Loader, PSP ARK, PCSX2); .zso output makes a ZSO. Lossless.\n", stderr);
    exit(2);
}

int main(int argc, char **argv)
{
    if (argc < 3) usage();
    const char *c = argv[1];
    if (!strcmp(c, "compress")) {
        long np = sysconf(_SC_NPROCESSORS_ONLN);
        int threads = np > 0 ? (int)np : 1; u32 frame = 2048; int i = 2;
        for (; i < argc && argv[i][0] == '-'; i++) {
            if (!strcmp(argv[i], "-j") && i + 1 < argc) threads = atoi(argv[++i]);
            else if (!strcmp(argv[i], "-b") && i + 1 < argc) frame = (u32)atoi(argv[++i]);
            else usage();
        }
        if (argc - i != 2) usage();
        if (threads < 1) threads = 1;
        if (frame < 2048 || frame > (1u << 20) || (frame & (frame - 1))) die("the frame size must be a power of two from 2048 to 1 MiB");
        return cmd_compress(argv[i], argv[i + 1], threads, frame);
    }
    if (!strcmp(c, "decompress") && argc == 4) return cmd_decompress(argv[2], argv[3]);
    if (!strcmp(c, "info") && argc == 3) return cmd_info(argv[2]);
    if (!strcmp(c, "verify") && argc == 3) return cmd_verify(argv[2]);
    if (!strcmp(c, "hash") && argc == 3) return cmd_hash(argv[2]);
    usage();
}
