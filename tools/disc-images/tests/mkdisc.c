/* mkdisc.c - makes synthetic GameCube and Wii disc images for rvz_test.sh:
 * random "files" listed in an FST, padding made by the discs' own
 * generator (LFG), runs of zeroes, and for Wii an encrypted, hashed data
 * partition (made-up keys). No game data.
 *
 *   mkdisc gc <out.iso> [big]
 *   mkdisc wii <out.iso> <common key file to write> [big]
 * big: an 80 MiB Wii disc (a 40 MiB GameCube one) whose files leave whole
 * 2 MiB stretches unused, with an apploader and main.dol (for
 * wbfs_test.sh: a WBFS or CISO keeps only what's used).
 */
#include "../src/rvztool/common.h"

#include <stdlib.h>

static u64 rng_state = 0x243F6A8885A308D3ull;
static u32 rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (u32)(rng_state >> 16);
}
static void rnd_fill(u8 *p, size_t n)
{
    for (size_t i = 0; i < n; i++) p[i] = (u8)rnd();
}

/* padding as discs have it: the generator restarted at each 32 KiB block */
static void junk(u8 *base, u64 start, u64 end)
{
    while (start < end) {
        u64 blk = start / BLOCK_TOTAL_SIZE, bend = min64((blk + 1) * BLOCK_TOTAL_SIZE, end);
        u8 seed[SEED_BYTES];
        u64 st = blk * 0x9E3779B97F4A7C15ull + 12345;
        for (size_t i = 0; i < SEED_BYTES; i++) {
            st ^= st << 13;
            st ^= st >> 7;
            st ^= st << 17;
            seed[i] = (u8)(st >> 24);
        }
        lfg_t g;
        lfg_set_seed(&g, seed);
        lfg_forward_bytes(&g, start % BLOCK_TOTAL_SIZE);
        lfg_get_bytes(&g, bend - start, base + start);
        start = bend;
    }
}

static void text_fill(u8 *p, size_t n)
{
    static const char *w = "Curator synthetic test data: the quick brown fox jumps over the lazy dog. ";
    size_t l = strlen(w);
    for (size_t i = 0; i < n; i++) p[i] = (u8)w[(i * 7 + i / l) % l];
}

typedef struct {
    u64 off, size;
    int kind; /* 0 random, 1 text */
} file_t;

/* lays out files in a data area: FST at fst_off, files, padding between,
 * a few zero bytes after each file, a run of zeroes at [z0, z1) */
static void build_fs(u8 *d, u64 size, u64 fst_off, const file_t *files, int nf, int shift, u64 z0, u64 z1)
{
    junk(d, 0x440, size);
    u8 fst[12 * 16 + 256];
    memset(fst, 0, sizeof fst);
    fst[0] = 1;
    put32(fst + 8, (u32)nf + 1);
    char *names = (char *)fst + 12 * (nf + 1);
    size_t no = 0;
    for (int i = 0; i < nf; i++) {
        u8 *e = fst + 12 * (i + 1);
        put32(e, (u32)no);
        put32(e + 4, (u32)(files[i].off >> shift));
        put32(e + 8, (u32)files[i].size);
        no += (size_t)sprintf(names + no, "file%d.bin", i) + 1;
    }
    size_t fst_size = 12 * (nf + 1) + no;
    memcpy(d + fst_off, fst, fst_size);
    put32(d + 0x424, (u32)(fst_off >> shift));
    put32(d + 0x428, (u32)(fst_size >> shift) + 1);
    put32(d + 0x42C, (u32)(fst_size >> shift) + 1);
    memset(d + fst_off + fst_size, 0, 0x20);
    for (int i = 0; i < nf; i++) {
        if (files[i].kind) text_fill(d + files[i].off, files[i].size);
        else rnd_fill(d + files[i].off, files[i].size);
        memset(d + files[i].off + files[i].size, 0, 0x1C); /* zeroes after a file */
    }
    memset(d + z0, 0, z1 - z0);
}

static void write_file(const char *path, const u8 *d, size_t n)
{
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(d, 1, n, f) != n || fclose(f) != 0) die("can't write %s", path);
}

int main(int argc, char **argv)
{
    if (argc >= 3 && !strcmp(argv[1], "gc")) {
        int big = argc >= 4 && !strcmp(argv[3], "big");
        u64 size = big ? 40u * 1024 * 1024 + 0x5000 : 6u * 1024 * 1024 + 0x5000;
        u8 *d = xcalloc(1, size);
        file_t files[] = {{0x20000, 0x23456, 0}, {0x50000, 0x18000, 1}, {0x100123 & ~3ull, 0x1001, 0}, {0x180000, 0x2345, 1},
                          {0x1000000, 0x234560, 0}, {0x2400000, 0x1000, 1}};
        build_fs(d, size, 0x10000, files, big ? 6 : 4, 0, 0x300000, 0x400000);
        memset(d, 0, 0x440);
        memcpy(d, "GTSE01", 6);
        d[6] = 0;
        d[7] = 1;
        put32(d + 0x1C, GC_MAGIC);
        strcpy((char *)d + 0x20, "Curator Test Disc (GameCube)");
        put32(d + 0x424, 0x10000);
        /* (FST size fields were set by build_fs before the header was cleared) */
        put32(d + 0x428, big ? 12 * 7 + 60 : 12 * 5 + 40);
        put32(d + 0x42C, big ? 12 * 7 + 60 : 12 * 5 + 40);
        if (big) {   /* an apploader (0x1000 bytes) and a main.dol at 0x8000 */
            memset(d + 0x2440, 0, 0x20);
            put32(d + 0x2440 + 0x14, 0x1000);
            put32(d + 0x420, 0x8000);
            memset(d + 0x8000, 0, 0x100);
            put32(d + 0x8000, 0x100);
            put32(d + 0x8000 + 0x90, 0x2000);
        }
        write_file(argv[2], d, size);
        return 0;
    }
    if (argc >= 4 && !strcmp(argv[1], "wii")) {
        int big = argc >= 5 && !strcmp(argv[4], "big");
        const u64 nblocks = big ? 64 * 40 + 20 : 64 * 3 + 20, poff = 0x50000, doff = 0x20000;
        u64 dstart = poff + doff, dsize = nblocks * BLOCK_TOTAL_SIZE;
        u64 size = dstart + dsize + 0x40000 + 0x123 * 4;
        u8 *d = xcalloc(1, size);
        junk(d, dstart + dsize, size);
        memcpy(d, "RTSP01", 6);
        d[6] = 1; /* disc 2 */
        put32(d + 0x18, WII_MAGIC);
        strcpy((char *)d + 0x20, "Curator Test Disc (Wii)");
        memset(d + 0x80, 0, 0x40000 - 0x80);
        put32(d + 0x40000, 1);
        put32(d + 0x40004, 0x40020 >> 2);
        put32(d + 0x40020, (u32)(poff >> 2));
        put32(d + 0x40024, 0);
        junk(d, 0x48000, poff);
        /* keys: a made-up common key and title key */
        u8 common[16], tkey[16], iv[16] = {0};
        rnd_fill(common, 16);
        rnd_fill(tkey, 16);
        u8 *ph = d + poff;
        memset(ph, 0, doff);
        put32(ph, 0x10001);
        memcpy(ph + 0x1DC, "\0\1\0\0RTSP", 8);
        memcpy(iv, ph + 0x1DC, 8);
        aes_cbc(1, common, iv, tkey, ph + 0x1BF, 16);
        ph[0x1F1] = 0;
        put32(ph + 0x2A4, 0x208);
        put32(ph + 0x2A8, 0x2C0 >> 2);
        put32(ph + 0x2B4, 0x8000 >> 2);
        put32(ph + 0x2B8, (u32)(doff >> 2));
        put32(ph + 0x2BC, (u32)(dsize >> 2));
        /* the decrypted partition */
        u64 dec_size = nblocks * BLOCK_DATA_SIZE;
        u8 *dec = xcalloc(1, dec_size);
        file_t files[] = {{0x10000, 0x30000, 0}, {0x48000, 0x12345 & ~3ull, 1}, {0x200000, 0x5000, 0}, {0x5F0000, 0x3333, 0},
                          {0x2000000, 0x123456 & ~3ull, 0}, {0x4400000, 0x1000, 1}};
        build_fs(dec, dec_size, 0x8000, files, big ? 6 : 4, 2, 0x300000, 0x3C0000);
        memcpy(dec, "RTSP01", 6);
        put32(dec + 0x18, WII_MAGIC);
        if (big) {   /* an apploader (0x2440: 0x1000 bytes of code) and a main.dol at 0x4000 */
            memset(dec + 0x2440, 0, 0x20);
            put32(dec + 0x2440 + 0x14, 0x1000);
            put32(dec + 0x420, 0x4000 >> 2);
            memset(dec + 0x4000, 0, 0x100);
            put32(dec + 0x4000, 0x100);          /* text0 at +0x100, 0x2000 bytes */
            put32(dec + 0x4000 + 0x90, 0x2000);
        }
        /* hash, add irregularities (a wrong H0, a non-zero padding byte), encrypt */
        u64 groups = div_up(nblocks, BLOCKS_PER_GROUP);
        u8(*gd)[BLOCK_DATA_SIZE] = xmalloc(BLOCKS_PER_GROUP * BLOCK_DATA_SIZE);
        hash_block_t *hb = xmalloc(sizeof(hash_block_t) * BLOCKS_PER_GROUP);
        u8 *h3 = ph + 0x8000;
        for (u64 g = 0; g < groups; g++) {
            u64 n = min64(BLOCKS_PER_GROUP, nblocks - g * BLOCKS_PER_GROUP);
            memset(gd, 0, BLOCKS_PER_GROUP * BLOCK_DATA_SIZE);
            memcpy(gd, dec + g * GROUP_DATA_SIZE, n * BLOCK_DATA_SIZE);
            wii_hash_group((const u8(*)[BLOCK_DATA_SIZE])gd, hb);
            if (g == 0) hb[5].h0[3][7] ^= 0x55;
            if (g == 1) hb[6].pad1[30] = 0x42;
            sha1(hb[0].h2, sizeof hb[0].h2, h3 + g * 20);
            for (u64 b = 0; b < n; b++)
                wii_encrypt_block(tkey, &hb[b], gd[b], d + dstart + (g * BLOCKS_PER_GROUP + b) * BLOCK_TOTAL_SIZE);
        }
        write_file(argv[2], d, size);
        write_file(argv[3], common, 16);
        return 0;
    }
    fputs("usage: mkdisc gc <out> | mkdisc wii <out> <keyfile> [big]\n", stderr);
    return 2;
}
