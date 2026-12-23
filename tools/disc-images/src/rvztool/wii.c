/* wii.c - helpers: buffers, I/O, crypto, Wii block encryption and hashing,
 * the Wii keys file, and the disc file table (FST). */
#include "common.h"

#include <ctype.h>
#include <errno.h>
#include <openssl/evp.h>
#include <openssl/sha.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

/* the name errors start with (wbfstool, which shares this file, sets its own) */
__attribute__((weak)) const char *g_prog = "rvztool";

void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (!p) die("out of memory");
    return p;
}

void *xcalloc(size_t n, size_t m)
{
    void *p = calloc(n ? n : 1, m ? m : 1);
    if (!p) die("out of memory");
    return p;
}

void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "%s: ", g_prog);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

void warnx(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "%s: ", g_prog);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

void buf_reserve(buf_t *b, size_t cap)
{
    if (cap <= b->cap) return;
    size_t c = b->cap ? b->cap : 4096;
    while (c < cap) c *= 2;
    u8 *p = realloc(b->p, c);
    if (!p) die("out of memory");
    b->p = p;
    b->cap = c;
}

void buf_add(buf_t *b, const void *d, size_t n)
{
    buf_reserve(b, b->n + n);
    if (n) memcpy(b->p + b->n, d, n);
    b->n += n;
}

void buf_add32(buf_t *b, u32 v)
{
    u8 x[4];
    put32(x, v);
    buf_add(b, x, 4);
}

void buf_free(buf_t *b)
{
    free(b->p);
    memset(b, 0, sizeof *b);
}

int pread_all(int fd, void *buf, size_t n, u64 off)
{
    u8 *p = buf;
    while (n) {
        ssize_t r = pread(fd, p, n, (off_t)off);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
        off += (u64)r;
    }
    return 0;
}

int pwrite_all(int fd, const void *buf, size_t n, u64 off)
{
    const u8 *p = buf;
    while (n) {
        ssize_t r = pwrite(fd, p, n, (off_t)off);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
        off += (u64)r;
    }
    return 0;
}

void sha1(const void *d, size_t n, u8 out[20]) { SHA1(d, n, out); }

void aes_cbc(int encrypt, const u8 key[16], const u8 iv[16], const u8 *in, u8 *out, size_t n)
{
    EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
    int l1 = 0, l2 = 0;
    if (!c || EVP_CipherInit_ex(c, EVP_aes_128_cbc(), NULL, key, iv, encrypt) != 1 ||
        EVP_CIPHER_CTX_set_padding(c, 0) != 1 || EVP_CipherUpdate(c, out, &l1, in, (int)n) != 1 ||
        EVP_CipherFinal_ex(c, out + l1, &l2) != 1)
        die("AES failed");
    EVP_CIPHER_CTX_free(c);
}

void wii_decrypt_block(const u8 key[16], const u8 *enc, u8 *data_out, hash_block_t *hashes_out)
{
    static const u8 zero_iv[16];
    if (data_out) aes_cbc(0, key, enc + 0x3D0, enc + BLOCK_HEADER_SIZE, data_out, BLOCK_DATA_SIZE);
    if (hashes_out) aes_cbc(0, key, zero_iv, enc, (u8 *)hashes_out, BLOCK_HEADER_SIZE);
}

void wii_encrypt_block(const u8 key[16], const hash_block_t *hashes, const u8 *data, u8 *enc_out)
{
    static const u8 zero_iv[16];
    aes_cbc(1, key, zero_iv, (const u8 *)hashes, enc_out, BLOCK_HEADER_SIZE);
    aes_cbc(1, key, enc_out + 0x3D0, data, enc_out + BLOCK_HEADER_SIZE, BLOCK_DATA_SIZE);
}

void wii_hash_group(const u8 data[BLOCKS_PER_GROUP][BLOCK_DATA_SIZE], hash_block_t out[BLOCKS_PER_GROUP])
{
    u8 h1[8][8][20], h2[8][20];
    memset(out, 0, sizeof(hash_block_t) * BLOCKS_PER_GROUP);
    for (u32 b = 0; b < BLOCKS_PER_GROUP; b++)
        for (int i = 0; i < 31; i++) sha1(data[b] + i * 0x400, 0x400, out[b].h0[i]);
    for (int s = 0; s < 8; s++)
        for (int b = 0; b < 8; b++) sha1(out[s * 8 + b].h0, sizeof out[0].h0, h1[s][b]);
    for (int s = 0; s < 8; s++) sha1(h1[s], sizeof h1[s], h2[s]);
    for (u32 b = 0; b < BLOCKS_PER_GROUP; b++) {
        memcpy(out[b].h1, h1[b / 8], sizeof h1[0]);
        memcpy(out[b].h2, h2, sizeof h2);
    }
}

/* ---- the keys file: 16*n raw bytes (common, Korean, vWii) or text lines
 * "common_key = <32 hex>", "korean_key = ...", "vwii_key = ..." (a bare
 * 32-hex line is the common key) */
static int hexkey(const char *s, u8 out[16])
{
    int n = 0;
    while (*s && n < 32) {
        if (isxdigit((unsigned char)*s)) {
            int v = isdigit((unsigned char)*s) ? *s - '0' : (tolower((unsigned char)*s) - 'a' + 10);
            if (n % 2 == 0) out[n / 2] = (u8)(v << 4);
            else out[n / 2] |= (u8)v;
            n++;
        } else if (n > 0) {
            return 0;
        }
        s++;
    }
    while (*s && isspace((unsigned char)*s)) s++;
    return n == 32 && !isxdigit((unsigned char)*s);
}

int wii_keys_load(wii_keys_t *k, const char *explicit_path)
{
    memset(k, 0, sizeof *k);
    const char *p = explicit_path;
    if (!p || !*p) p = getenv("CURATOR_WII_KEYS");
    if (!p || !*p) {
        const char *x = getenv("XDG_CONFIG_HOME"), *h = getenv("HOME");
        if (x && *x) snprintf(k->path, sizeof k->path, "%s/curator/wii-keys.bin", x);
        else snprintf(k->path, sizeof k->path, "%s/.config/curator/wii-keys.bin", h ? h : ".");
    } else {
        snprintf(k->path, sizeof k->path, "%s", p);
    }
    FILE *f = fopen(k->path, "rb");
    if (!f) return 0;
    u8 raw[4096];
    size_t n = fread(raw, 1, sizeof raw - 1, f);
    fclose(f);
    int text = 0;
    for (size_t i = 0; i < n; i++)
        if (raw[i] == '\n' || raw[i] == '=') text = 1;
    if (!text && n % 16 == 0 && n >= 16 && n <= 48) {
        for (size_t i = 0; i < n / 16; i++) {
            memcpy(k->key[i], raw + 16 * i, 16);
            k->have[i] = 1;
        }
        return 1;
    }
    raw[n] = 0;
    char *save = NULL;
    for (char *line = strtok_r((char *)raw, "\r\n", &save); line; line = strtok_r(NULL, "\r\n", &save)) {
        while (isspace((unsigned char)*line)) line++;
        if (*line == '#' || *line == ';' || !*line) continue;
        int slot = 0;
        char *v = line;
        char *eq = strchr(line, '=');
        if (eq) {
            for (char *c = line; c < eq; c++) *c = (char)tolower((unsigned char)*c);
            if (strstr(line, "korea")) slot = 1;
            else if (strstr(line, "vwii")) slot = 2;
            else if (strstr(line, "common")) slot = 0;
            else continue;
            v = eq + 1;
        }
        while (isspace((unsigned char)*v)) v++;
        if (hexkey(v, k->key[slot])) k->have[slot] = 1;
    }
    return k->have[0] || k->have[1] || k->have[2];
}

/* ---- FST */
static int cmp_extent(const void *a, const void *b)
{
    const extent_t *x = a, *y = b;
    return x->off < y->off ? -1 : x->off > y->off;
}

void fst_parse(fst_t *f, const u8 *fst, size_t size, int shift)
{
    memset(f, 0, sizeof *f);
    if (size < 12) return;
    u32 count = be32(fst + 8);
    if (count == 0 || (u64)count * 12 > size) return;
    f->v = xcalloc(count, sizeof(extent_t));
    for (u32 i = 1; i < count; i++) {
        const u8 *e = fst + 12 * i;
        if (e[0] != 0) continue; /* directory */
        u64 off = (u64)be32(e + 4) << shift, len = be32(e + 8);
        if (len == 0) continue;
        f->v[f->n].off = off;
        f->v[f->n].size = len;
        f->n++;
    }
    qsort(f->v, f->n, sizeof(extent_t), cmp_extent);
}

const extent_t *fst_find(const fst_t *f, u64 off)
{
    size_t lo = 0, hi = f->n;
    while (lo < hi) { /* the last file starting at or before off */
        size_t mid = (lo + hi) / 2;
        if (f->v[mid].off <= off) lo = mid + 1;
        else hi = mid;
    }
    if (lo == 0) return NULL;
    const extent_t *e = &f->v[lo - 1];
    return off < e->off + e->size ? e : NULL;
}

void fst_free(fst_t *f)
{
    free(f->v);
    memset(f, 0, sizeof *f);
}
