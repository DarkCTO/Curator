/* MSB-first bit streams and the Huffman coder CHD v5 maps use (MAME's
 * bitstream.h / huffman.cpp: RLE-exported code lengths, canonical codes). */
#include "chd.h"
#include <stdlib.h>
#include <string.h>

void bo_init(bitout_t *b, uint8_t *buf, size_t len) { b->buf = buf; b->len = len; b->off = 0; b->acc = 0; b->bits = 0; }

void bo_write(bitout_t *b, uint32_t v, int n)
{
    for (int i = n - 1; i >= 0; i--) {
        b->acc = (b->acc << 1) | ((v >> i) & 1);
        if (++b->bits == 8) {
            if (b->off < b->len) b->buf[b->off] = (uint8_t)b->acc;
            b->off++; b->bits = 0; b->acc = 0;
        }
    }
}

size_t bo_flush(bitout_t *b)
{
    if (b->bits) {
        if (b->off < b->len) b->buf[b->off] = (uint8_t)(b->acc << (8 - b->bits));
        b->off++; b->bits = 0; b->acc = 0;
    }
    return b->off;
}

void bi_init(bitin_t *b, const uint8_t *buf, size_t len) { b->buf = buf; b->len = len; b->off = 0; b->acc = 0; b->bits = 0; b->over = 0; }

static void bi_fill(bitin_t *b, int n)
{
    while (b->bits < n) {
        uint8_t c = 0;
        if (b->off < b->len) c = b->buf[b->off];
        b->off++;
        b->acc = (b->acc << 8) | c; b->bits += 8;
    }
}

static uint32_t bi_peek(bitin_t *b, int n)
{
    if (n == 0) return 0;
    bi_fill(b, n);
    return (uint32_t)((b->acc >> (b->bits - n)) & ((1ULL << n) - 1));
}

uint32_t bi_read(bitin_t *b, int n)
{
    uint32_t v = bi_peek(b, n);
    b->bits -= n;
    return v;
}

/* more bits used than there are (looking ahead past the end is fine) */
int bi_overflow(const bitin_t *b) { return b->off * 8 - (size_t)b->bits > b->len * 8; }

void huff_init(huff_t *h, int numcodes, int maxbits)
{
    memset(h, 0, sizeof(*h));
    h->numcodes = numcodes; h->maxbits = maxbits;
}

void huff_free(huff_t *h) { free(h->lookup); h->lookup = NULL; }

static int canonical(huff_t *h)
{
    uint32_t bithisto[33] = { 0 };
    for (int i = 0; i < h->numcodes; i++) {
        if (h->len[i] > h->maxbits) return -1;
        bithisto[h->len[i]]++;
    }
    uint32_t curstart = 0;
    for (int codelen = 32; codelen > 0; codelen--) {
        uint32_t nextstart = (curstart + bithisto[codelen]) >> 1;
        if (codelen != 1 && nextstart * 2 != curstart + bithisto[codelen]) return -1;
        bithisto[codelen] = curstart;
        curstart = nextstart;
    }
    for (int i = 0; i < h->numcodes; i++)
        if (h->len[i] > 0) h->code[i] = bithisto[h->len[i]]++;
    return 0;
}

/* tree lengths from the histogram, as MAME's build_tree (weights scaled
 * until the longest code fits maxbits) */
static int build_tree(huff_t *h, uint32_t totaldata, uint32_t totalweight)
{
    struct node { int parent; uint64_t weight; int sym; };
    struct node nd[512];
    int list[512], items = 0;
    memset(nd, 0, sizeof(nd));
    for (int i = 0; i < 512; i++) nd[i].parent = -1;
    for (int i = 0; i < h->numcodes; i++)
        if (h->histo[i]) {
            nd[i].sym = i;
            nd[i].weight = (uint64_t)h->histo[i] * totalweight / totaldata;
            if (!nd[i].weight) nd[i].weight = 1;
            list[items++] = i;
        }
    /* sort by weight, largest first; ties by symbol */
    for (int a = 1; a < items; a++) {
        int x = list[a], b = a - 1;
        while (b >= 0 && (nd[list[b]].weight < nd[x].weight || (nd[list[b]].weight == nd[x].weight && nd[list[b]].sym > nd[x].sym))) { list[b + 1] = list[b]; b--; }
        list[b + 1] = x;
    }
    int next = h->numcodes;
    while (items > 1) {
        int n1 = list[--items], n0 = list[--items];
        int nn = next++;
        nd[nn].weight = nd[n0].weight + nd[n1].weight;
        nd[n0].parent = nd[n1].parent = nn;
        int cur;
        for (cur = 0; cur < items; cur++)
            if (nd[nn].weight > nd[list[cur]].weight) { memmove(&list[cur + 1], &list[cur], (size_t)(items - cur) * sizeof(int)); break; }
        list[cur] = nn; items++;
    }
    int maxbits = 0;
    for (int i = 0; i < h->numcodes; i++) {
        h->len[i] = 0;
        if (h->histo[i]) {
            int n = 0;
            for (int c = i; nd[c].parent >= 0; c = nd[c].parent) n++;
            if (!n) n = 1;
            h->len[i] = (uint8_t)n;
            if (n > maxbits) maxbits = n;
        }
    }
    return maxbits;
}

int huff_build(huff_t *h)
{
    uint32_t total = 0;
    for (int i = 0; i < h->numcodes; i++) total += h->histo[i];
    if (!total) { memset(h->len, 0, sizeof(h->len)); return canonical(h); }
    uint32_t lower = 0, upper = total * 2;
    for (;;) {
        uint32_t cur = (upper + lower) / 2;
        int mb = build_tree(h, total, cur);
        if (mb <= h->maxbits) {
            lower = cur;
            if (cur == total || upper - lower <= 1) break;
        } else upper = cur;
    }
    build_tree(h, total, lower);
    return canonical(h);
}

static void build_lookup(huff_t *h)
{
    free(h->lookup);
    h->lookup = xcalloc((size_t)1 << h->maxbits, sizeof(uint16_t));
    for (int i = 0; i < h->numcodes; i++)
        if (h->len[i]) {
            int shift = h->maxbits - h->len[i];
            uint32_t s = h->code[i] << shift, e = ((h->code[i] + 1) << shift) - 1;
            for (uint32_t k = s; k <= e; k++) h->lookup[k] = (uint16_t)((i << 5) | h->len[i]);
        }
}

static int rle_bits(huff_t *h) { return h->maxbits >= 16 ? 5 : h->maxbits >= 8 ? 4 : 3; }

static void write_rle(bitout_t *b, int value, int rep, int nb)
{
    while (rep > 0) {
        if (value == 1) { bo_write(b, 1, nb); bo_write(b, 1, nb); rep--; }
        else if (rep <= 2) { bo_write(b, (uint32_t)value, nb); rep--; }
        else {
            int cur = rep - 3; if (cur > (1 << nb) - 1) cur = (1 << nb) - 1;
            bo_write(b, 1, nb); bo_write(b, (uint32_t)value, nb); bo_write(b, (uint32_t)cur, nb);
            rep -= cur + 3;
        }
    }
}

void huff_export_rle(huff_t *h, bitout_t *b)
{
    int nb = rle_bits(h), last = -1, rep = 0;
    for (int i = 0; i < h->numcodes; i++) {
        int v = h->len[i];
        if (v == last) rep++;
        else { if (rep) write_rle(b, last, rep, nb); last = v; rep = 1; }
    }
    write_rle(b, last, rep, nb);
}

int huff_import_rle(huff_t *h, bitin_t *b)
{
    int nb = rle_bits(h), cur = 0;
    while (cur < h->numcodes) {
        int v = (int)bi_read(b, nb);
        if (v != 1) h->len[cur++] = (uint8_t)v;
        else {
            v = (int)bi_read(b, nb);
            if (v == 1) h->len[cur++] = 1;
            else {
                int rep = (int)bi_read(b, nb) + 3;
                while (rep--) { if (cur >= h->numcodes) return -1; h->len[cur++] = (uint8_t)v; }
            }
        }
    }
    if (canonical(h)) return -1;
    build_lookup(h);
    return bi_overflow(b) ? -1 : 0;
}

/* a tree sent Huffman-coded itself (MAME's import_tree_huffman; the "huff"
 * codec's hunks start with one) */
int huff_import_huffman(huff_t *h, bitin_t *b)
{
    huff_t sm; huff_init(&sm, 24, 6);
    sm.len[0] = (uint8_t)bi_read(b, 3);
    int start = (int)bi_read(b, 3) + 1, count = 0;
    for (int i = 1; i < 24; i++) {
        if (i < start || count == 7) sm.len[i] = 0;
        else { count = (int)bi_read(b, 3); sm.len[i] = (uint8_t)(count == 7 ? 0 : count); }
    }
    if (canonical(&sm)) return -1;
    build_lookup(&sm);
    int fullbits = 0;
    for (uint32_t t = (uint32_t)h->numcodes - 9; t; t >>= 1) fullbits++;
    int last = 0, cur = 0;
    while (cur < h->numcodes) {
        int v = huff_decode(&sm, b);
        if (bi_overflow(b)) { huff_free(&sm); return -1; }
        if (v) h->len[cur++] = (uint8_t)(last = v - 1);
        else {
            int n = (int)bi_read(b, 3) + 2;
            if (n == 7 + 2) n += (int)bi_read(b, fullbits);
            for (; n && cur < h->numcodes; n--) h->len[cur++] = (uint8_t)last;
        }
    }
    huff_free(&sm);
    if (canonical(h)) return -1;
    build_lookup(h);
    return bi_overflow(b) ? -1 : 0;
}

/* MAME's export_tree_huffman: the code lengths RLE-coded through a small
 * Huffman tree of their own */
void huff_export_huffman(huff_t *h, bitout_t *b)
{
    uint8_t rle[256], *dest = rle;
    uint16_t lens[256], *lp = lens;
    int last = -1, rep = 0;
    huff_t sm; huff_init(&sm, 24, 6);
    for (int i = 0; i < h->numcodes; i++) {
        int v = h->len[i];
        if (v != last && rep > 0) {
            if (rep == 1) sm.histo[*dest++ = (uint8_t)(last + 1)]++;
            else { sm.histo[*dest++ = 0]++; *lp++ = (uint16_t)(rep - 2); }
        }
        if (v == last) rep++;
        else { sm.histo[*dest++ = (uint8_t)(v + 1)]++; last = v; rep = 0; }
    }
    if (rep > 0) {
        if (rep == 1) sm.histo[*dest++ = (uint8_t)(last + 1)]++;
        else { sm.histo[*dest++ = 0]++; *lp++ = (uint16_t)(rep - 2); }
    }
    huff_build(&sm);
    int first = 31, lastnz = 0;
    for (int i = 1; i < sm.numcodes; i++)
        if (sm.len[i]) { if (first == 31) first = i; lastnz = i; }
    if (first > 8) first = 8;
    bo_write(b, sm.len[0], 3);
    bo_write(b, (uint32_t)(first - 1), 3);
    for (int i = first; i <= lastnz; i++) bo_write(b, sm.len[i], 3);
    bo_write(b, 7, 3);
    int fullbits = 0;
    for (uint32_t t = (uint32_t)h->numcodes - 9; t; t >>= 1) fullbits++;
    lp = lens;
    for (uint8_t *s = rle; s < dest; s++) {
        huff_encode(&sm, b, *s);
        if (*s == 0) {
            int n = *lp++;
            if (n < 7) bo_write(b, (uint32_t)n, 3);
            else { bo_write(b, 7, 3); bo_write(b, (uint32_t)(n - 7), fullbits); }
        }
    }
}

void huff_encode(huff_t *h, bitout_t *b, int v) { bo_write(b, h->code[v], h->len[v]); }

int huff_decode(huff_t *h, bitin_t *b)
{
    uint32_t bits = bi_peek(b, h->maxbits);
    uint16_t e = h->lookup[bits];
    b->bits -= e & 31;
    return e >> 5;
}
