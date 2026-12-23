/* rvztool - GameCube/Wii disc images <-> RVZ (Dolphin's compressed format).
 * Written from Dolphin's format description (docs/WiaAndRvz.md) and its
 * reader/writer behaviour; Dolphin itself is neither called nor needed. */
#ifndef RVZTOOL_COMMON_H
#define RVZTOOL_COMMON_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "rvztool assumes a little-endian host"
#endif

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;

static inline u16 be16(const u8 *p) { return (u16)(p[0] << 8 | p[1]); }
static inline u32 be32(const u8 *p) { return (u32)p[0] << 24 | (u32)p[1] << 16 | (u32)p[2] << 8 | p[3]; }
static inline u64 be64(const u8 *p) { return (u64)be32(p) << 32 | be32(p + 4); }
static inline void put16(u8 *p, u16 v) { p[0] = v >> 8; p[1] = (u8)v; }
static inline void put32(u8 *p, u32 v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = (u8)v; }
static inline void put64(u8 *p, u64 v) { put32(p, (u32)(v >> 32)); put32(p + 4, (u32)v); }
static inline u32 bswap32(u32 x) { return __builtin_bswap32(x); }
static inline u64 align_up(u64 x, u64 a) { return (x + a - 1) / a * a; }
static inline u64 align_down(u64 x, u64 a) { return x / a * a; }
static inline u64 div_up(u64 x, u64 a) { return (x + a - 1) / a; }
static inline u64 min64(u64 a, u64 b) { return a < b ? a : b; }
static inline u64 max64(u64 a, u64 b) { return a > b ? a : b; }

/* Wii disc geometry */
#define BLOCK_HEADER_SIZE 0x400u
#define BLOCK_DATA_SIZE 0x7C00u
#define BLOCK_TOTAL_SIZE 0x8000u
#define BLOCKS_PER_GROUP 64u
#define GROUP_TOTAL_SIZE (BLOCK_TOTAL_SIZE * BLOCKS_PER_GROUP)
#define GROUP_DATA_SIZE (BLOCK_DATA_SIZE * BLOCKS_PER_GROUP)

#define GC_MAGIC 0xC2339F3Du
#define WII_MAGIC 0x5D1C9EA3u

/* growable byte buffer */
typedef struct {
    u8 *p;
    size_t n, cap;
} buf_t;
void buf_reserve(buf_t *b, size_t cap);
void buf_add(buf_t *b, const void *d, size_t n);
void buf_add32(buf_t *b, u32 v);
void buf_free(buf_t *b);

void *xmalloc(size_t n);
void *xcalloc(size_t n, size_t m);
void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
void warnx(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

/* exact positional I/O */
int pread_all(int fd, void *buf, size_t n, u64 off);
int pwrite_all(int fd, const void *buf, size_t n, u64 off);

/* crypto (libcrypto) */
void sha1(const void *d, size_t n, u8 out[20]);
void aes_cbc(int encrypt, const u8 key[16], const u8 iv[16], const u8 *in, u8 *out, size_t n);

/* lfg.c - the Lagged Fibonacci generator behind GameCube/Wii padding */
#define LFG_K 521u
#define LFG_J 32u
#define SEED_WORDS 17u
#define SEED_BYTES (SEED_WORDS * 4u)
typedef struct {
    u32 buf[LFG_K]; /* memory-order words: their bytes are the output */
    size_t pos;     /* byte position in buf */
} lfg_t;
void lfg_set_seed(lfg_t *g, const u8 seed[SEED_BYTES]);
void lfg_forward_bytes(lfg_t *g, size_t count);
void lfg_get_bytes(lfg_t *g, size_t count, u8 *out);
/* how many bytes at data (whose offset mod 0x8000 is data_offset) the
 * generator reproduces; 0 when none; seed_out gets the block's seed */
size_t lfg_get_seed(const u8 *data, size_t size, size_t data_offset, u8 seed_out[SEED_BYTES]);

/* wii.c */
typedef struct {
    u8 h0[31][20];
    u8 pad0[20];
    u8 h1[8][20];
    u8 pad1[32];
    u8 h2[8][20];
    u8 pad2[32];
} hash_block_t;
_Static_assert(sizeof(hash_block_t) == 0x400, "hash block");
/* decrypt one 0x8000 block: data (0x7C00) and the hash block */
void wii_decrypt_block(const u8 key[16], const u8 *enc, u8 *data_out, hash_block_t *hashes_out);
/* hash 64 blocks of decrypted data (missing blocks: zeroes) */
void wii_hash_group(const u8 data[BLOCKS_PER_GROUP][BLOCK_DATA_SIZE], hash_block_t out[BLOCKS_PER_GROUP]);
void wii_encrypt_block(const u8 key[16], const hash_block_t *hashes, const u8 *data, u8 *enc_out);

typedef struct {
    u8 key[3][16];
    int have[3]; /* 0 common, 1 Korean, 2 vWii */
    char path[4096];
} wii_keys_t;
/* loads the keys from --keys, CURATOR_WII_KEYS or the default file;
 * returns 0 if no file was found */
int wii_keys_load(wii_keys_t *k, const char *explicit_path);

/* fst.c - a disc's file table: file extents, sorted */
typedef struct {
    u64 off, size;
} extent_t;
typedef struct {
    extent_t *v;
    size_t n;
} fst_t;
/* parse an FST (shift 0 for GameCube, 2 for Wii) */
void fst_parse(fst_t *f, const u8 *fst, size_t size, int shift);
/* the file whose extent holds off, or NULL */
const extent_t *fst_find(const fst_t *f, u64 off);
void fst_free(fst_t *f);

/* rvz.c */
typedef struct {
    int level, chunk, threads;
    const char *keys;
} compress_opts_t;
int rvz_compress(const char *in, const char *out, const compress_opts_t *o);

/* a sink for decoded ISO data, fed in order */
typedef struct sink sink_t;
struct sink {
    int fd;      /* -1: none */
    int hashing; /* crc32/md5/sha1 */
    void *md5, *sha;
    u32 crc;
    u64 pos;
};
/* groups whose hashes don't match because blocks were zeroed (scrubbed), counted by rvz_decode */
extern u32 rvz_scrubbed_groups;
int rvz_decode(const char *in, sink_t *s, int *h3_bad);
int rvz_info(const char *in);
int is_rvz(const char *in);

#endif
