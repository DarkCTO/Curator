#include "chd.h"
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs("chdtool: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

void *xmalloc(size_t n) { void *p = malloc(n ? n : 1); if (!p) die("out of memory"); return p; }
void *xcalloc(size_t n, size_t m) { void *p = calloc(n ? n : 1, m ? m : 1); if (!p) die("out of memory"); return p; }
char *xstrdup(const char *s) { char *p = strdup(s); if (!p) die("out of memory"); return p; }

/* CRC-16/CCITT-FALSE, as MAME's crc16_creator */
uint16_t crc16(const uint8_t *p, size_t n)
{
    static uint16_t t[256];
    static int init;
    if (!init) {
        for (int i = 0; i < 256; i++) {
            uint16_t c = (uint16_t)(i << 8);
            for (int j = 0; j < 8; j++) c = (c & 0x8000) ? (uint16_t)((c << 1) ^ 0x1021) : (uint16_t)(c << 1);
            t[i] = c;
        }
        init = 1;
    }
    uint16_t crc = 0xffff;
    while (n--) crc = (uint16_t)((crc << 8) ^ t[(crc >> 8) ^ *p++]);
    return crc;
}

uint32_t get_u16(const uint8_t *p) { return ((uint32_t)p[0] << 8) | p[1]; }
uint32_t get_u24(const uint8_t *p) { return ((uint32_t)p[0] << 16) | ((uint32_t)p[1] << 8) | p[2]; }
uint32_t get_u32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | get_u24(p + 1); }
uint64_t get_u48(const uint8_t *p) { return ((uint64_t)get_u16(p) << 32) | get_u32(p + 2); }
uint64_t get_u64(const uint8_t *p) { return ((uint64_t)get_u32(p) << 32) | get_u32(p + 4); }
void put_u16(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
void put_u24(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 16); put_u16(p + 1, v); }
void put_u32(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 24); put_u24(p + 1, v); }
void put_u48(uint8_t *p, uint64_t v) { put_u16(p, (uint32_t)(v >> 32)); put_u32(p + 2, (uint32_t)v); }
void put_u64(uint8_t *p, uint64_t v) { put_u32(p, (uint32_t)(v >> 32)); put_u32(p + 4, (uint32_t)v); }
int bit_width(uint64_t v) { int n = 0; while (v) { n++; v >>= 1; } return n; }

static const char *TYPES[] = { "MODE1", "MODE1_RAW", "MODE2", "MODE2_FORM1", "MODE2_FORM2", "MODE2_FORM_MIX", "MODE2_RAW", "AUDIO" };
const char *type_string(int t) { return (t >= 0 && t <= TRK_AUDIO) ? TYPES[t] : "UNKNOWN"; }
const char *sub_string(int t) { return t == SUB_NORMAL ? "RW" : t == SUB_RAW ? "RW_RAW" : "NONE"; }

int type_from_string(const char *s, int *type, int *datasize)
{
    static const struct { const char *s; int t, d; } T[] = {
        { "MODE1", TRK_MODE1, 2048 }, { "MODE1/2048", TRK_MODE1, 2048 },
        { "MODE1_RAW", TRK_MODE1_RAW, 2352 }, { "MODE1/2352", TRK_MODE1_RAW, 2352 },
        { "MODE2", TRK_MODE2, 2336 }, { "MODE2/2336", TRK_MODE2, 2336 },
        { "MODE2_FORM1", TRK_MODE2_FORM1, 2048 }, { "MODE2/2048", TRK_MODE2_FORM1, 2048 },
        { "MODE2_FORM2", TRK_MODE2_FORM2, 2324 }, { "MODE2/2324", TRK_MODE2_FORM2, 2324 },
        { "MODE2_FORM_MIX", TRK_MODE2_FORM_MIX, 2336 },
        { "MODE2_RAW", TRK_MODE2_RAW, 2352 }, { "MODE2/2352", TRK_MODE2_RAW, 2352 }, { "CDI/2352", TRK_MODE2_RAW, 2352 },
        { "AUDIO", TRK_AUDIO, 2352 }, { "CDG", TRK_AUDIO, 2352 },
    };
    for (size_t i = 0; i < sizeof(T) / sizeof(T[0]); i++)
        if (!strcmp(s, T[i].s)) { *type = T[i].t; *datasize = T[i].d; return 0; }
    return -1;
}

void tag_string(uint32_t tag, char out[5])
{
    for (int i = 0; i < 4; i++) { char c = (char)(tag >> (24 - 8 * i)); out[i] = (c >= 32 && c < 127) ? c : '?'; }
    out[4] = 0;
}

int nproc(void)
{
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n < 1 ? 1 : n > 64 ? 64 : (int)n;
}
