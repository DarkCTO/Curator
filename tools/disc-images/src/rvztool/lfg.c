/* lfg.c - the Lagged Fibonacci generator (f = xor, j = 32, k = 521) that
 * GameCube and Wii discs fill their unused space with, and the search
 * for the seed that reproduces a given run of padding. Same algorithm
 * as the RVZ format description; buffer words are kept in memory order
 * so that their bytes are the output. */
#include "common.h"

#include <stdlib.h>

static void forward(lfg_t *g)
{
    for (size_t i = 0; i < LFG_J; i++) g->buf[i] ^= g->buf[i + LFG_K - LFG_J];
    for (size_t i = LFG_J; i < LFG_K; i++) g->buf[i] ^= g->buf[i - LFG_J];
}

static void backward(lfg_t *g, size_t start, size_t end)
{
    size_t loop_end = start > LFG_J ? start : LFG_J;
    for (size_t i = end < LFG_K ? end : LFG_K; i > loop_end; i--) g->buf[i - 1] ^= g->buf[i - 1 - LFG_J];
    for (size_t i = end < LFG_J ? end : LFG_J; i > start; i--) g->buf[i - 1] ^= g->buf[i - 1 + LFG_K - LFG_J];
}

/* buf holds big-endian values (seed words, the rest computed or checked) */
static int initialize(lfg_t *g, int check)
{
    for (size_t i = SEED_WORDS; i < LFG_K; i++) {
        u32 calc = (g->buf[i - 17] << 23) ^ (g->buf[i - 16] >> 9) ^ g->buf[i - 1];
        if (check) {
            u32 actual = (g->buf[i] & 0xFF00FFFF) | (g->buf[i] << 2 & 0x00FC0000);
            if ((calc & 0xFFFCFFFF) != actual) return 0;
        }
        g->buf[i] = calc;
    }
    /* the output shifts by 18 instead of 16: done here, then byte-swapped
     * into memory order */
    for (size_t i = 0; i < LFG_K; i++) {
        u32 x = g->buf[i];
        g->buf[i] = bswap32((x & 0xFF00FFFF) | ((x >> 2) & 0x00FF0000));
    }
    for (int i = 0; i < 4; i++) forward(g);
    return 1;
}

void lfg_set_seed(lfg_t *g, const u8 seed[SEED_BYTES])
{
    g->pos = 0;
    for (size_t i = 0; i < SEED_WORDS; i++) g->buf[i] = be32(seed + 4 * i);
    initialize(g, 0);
}

void lfg_forward_bytes(lfg_t *g, size_t count)
{
    g->pos += count;
    while (g->pos >= LFG_K * 4) {
        forward(g);
        g->pos -= LFG_K * 4;
    }
}

void lfg_get_bytes(lfg_t *g, size_t count, u8 *out)
{
    while (count > 0) {
        size_t len = LFG_K * 4 - g->pos;
        if (len > count) len = count;
        memcpy(out, (u8 *)g->buf + g->pos, len);
        g->pos += len;
        count -= len;
        out += len;
        if (g->pos == LFG_K * 4) {
            forward(g);
            g->pos = 0;
        }
    }
}

static int reinitialize(lfg_t *g, u8 seed_out[SEED_BYTES])
{
    for (int i = 0; i < 4; i++) backward(g, 0, LFG_K);
    for (size_t i = 0; i < LFG_K; i++) g->buf[i] = bswap32(g->buf[i]);
    /* bits lost to the shift by 18: rebuilt from the recurrence */
    for (size_t i = 0; i < SEED_WORDS; i++)
        g->buf[i] = (g->buf[i] & 0xFF00FFFF) | (g->buf[i] << 2 & 0x00FC0000) |
                    ((g->buf[i + 16] ^ g->buf[i + 15]) << 9 & 0x00030000);
    for (size_t i = 0; i < SEED_WORDS; i++) put32(seed_out + 4 * i, g->buf[i]);
    return initialize(g, 1);
}

/* words: memory-order u32s at word offset data_offset */
static int get_seed_words(const u32 *data, size_t size, size_t data_offset, lfg_t *g, u8 seed_out[SEED_BYTES])
{
    if (size < LFG_K) return 0;
    for (size_t i = 0; i < LFG_K; i++) {
        u32 x = bswap32(data[i]);
        if ((x & 0x00C00000) != (x >> 2 & 0x00C00000)) return 0;
    }
    size_t mod = data_offset % LFG_K, div = data_offset / LFG_K;
    memcpy(g->buf + mod, data, (LFG_K - mod) * 4);
    memcpy(g->buf, data + LFG_K - mod, mod * 4);
    backward(g, 0, mod);
    for (size_t i = 0; i < div; i++) backward(g, 0, LFG_K);
    if (!reinitialize(g, seed_out)) return 0;
    for (size_t i = 0; i < div; i++) forward(g);
    return 1;
}

size_t lfg_get_seed(const u8 *data, size_t size, size_t data_offset, u8 seed_out[SEED_BYTES])
{
    size_t skip = (size_t)align_up(data_offset, 4) - data_offset;
    if (size < skip) return 0;
    size_t nwords = (size - skip) / 4;
    if (nwords < LFG_K) return 0;
    u32 *words = xmalloc(LFG_K * 4);
    memcpy(words, data + skip, LFG_K * 4);
    lfg_t g;
    int ok = get_seed_words(words, nwords, (data_offset + skip) / 4, &g, seed_out);
    free(words);
    if (!ok) return 0;
    g.pos = data_offset % (LFG_K * 4);
    size_t n = 0;
    const u8 *end = data + size;
    while (data < end) {
        u8 b = ((u8 *)g.buf)[g.pos];
        if (++g.pos == LFG_K * 4) {
            forward(&g);
            g.pos = 0;
        }
        if (b != *data) break;
        n++;
        data++;
    }
    return n;
}
