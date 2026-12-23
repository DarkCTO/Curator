/* CD-ROM sector ECC (P and Q parity), as MAME's cdrom.cpp: CHD's CD codecs
 * drop the sync header and ECC of sectors whose ECC checks out, and the
 * reader puts them back. */
#include "chd.h"
#include <string.h>

const uint8_t cd_sync[12] = { 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 };

#define ECC_P_OFFSET 0x81c
#define ECC_P_NUM 86
#define ECC_P_COMP 24
#define ECC_Q_OFFSET (ECC_P_OFFSET + 2 * ECC_P_NUM)
#define ECC_Q_NUM 52
#define ECC_Q_COMP 43

static uint8_t ecclow[256], ecchigh[256];
static uint16_t poff[ECC_P_NUM][ECC_P_COMP], qoff[ECC_Q_NUM][ECC_Q_COMP];
static int ready;

static void init(void)
{
    for (int i = 0; i < 256; i++) {
        int j = (i << 1) ^ ((i & 0x80) ? 0x11d : 0);
        ecclow[i] = (uint8_t)j;
        ecchigh[i ^ (uint8_t)j] = (uint8_t)i;
    }
    for (int b = 0; b < ECC_P_NUM; b++)
        for (int c = 0; c < ECC_P_COMP; c++) poff[b][c] = (uint16_t)(b + 86 * c);
    for (int b = 0; b < ECC_Q_NUM; b++)
        for (int c = 0; c < ECC_Q_COMP; c++) qoff[b][c] = (uint16_t)(((b >> 1) * 86 + (b & 1) + c * 88) % 2236);
    ready = 1;
}

static inline uint8_t src_byte(const uint8_t *s, uint32_t off)
{
    return (s[0x0f] == 2 && off < 4) ? 0 : s[12 + off];
}

static void compute(const uint8_t *s, const uint16_t *row, int n, uint8_t *v1, uint8_t *v2)
{
    uint8_t a = 0, b = 0;
    for (int i = 0; i < n; i++) {
        uint8_t x = src_byte(s, row[i]);
        a ^= x; b ^= x; a = ecclow[a];
    }
    a = ecchigh[ecclow[a] ^ b];
    b ^= a;
    *v1 = a; *v2 = b;
}

int ecc_verify(const uint8_t *s)
{
    if (!ready) init();
    uint8_t a, b;
    for (int i = 0; i < ECC_P_NUM; i++) {
        compute(s, poff[i], ECC_P_COMP, &a, &b);
        if (s[ECC_P_OFFSET + i] != a || s[ECC_P_OFFSET + ECC_P_NUM + i] != b) return 0;
    }
    for (int i = 0; i < ECC_Q_NUM; i++) {
        compute(s, qoff[i], ECC_Q_COMP, &a, &b);
        if (s[ECC_Q_OFFSET + i] != a || s[ECC_Q_OFFSET + ECC_Q_NUM + i] != b) return 0;
    }
    return 1;
}

void ecc_generate(uint8_t *s)
{
    if (!ready) init();
    for (int i = 0; i < ECC_P_NUM; i++) compute(s, poff[i], ECC_P_COMP, &s[ECC_P_OFFSET + i], &s[ECC_P_OFFSET + ECC_P_NUM + i]);
    for (int i = 0; i < ECC_Q_NUM; i++) compute(s, qoff[i], ECC_Q_COMP, &s[ECC_Q_OFFSET + i], &s[ECC_Q_OFFSET + ECC_Q_NUM + i]);
}

void ecc_clear(uint8_t *s)
{
    memset(&s[ECC_P_OFFSET], 0, 2 * ECC_P_NUM);
    memset(&s[ECC_Q_OFFSET], 0, 2 * ECC_Q_NUM);
}
