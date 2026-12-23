/* chdtool - CHD v5 (MAME's Compressed Hunks of Data) writer and reader,
 * written from MAME's format (src/lib/util/chd.cpp, chdcodec.cpp,
 * cdrom.cpp, huffman.cpp): what chdman createcd / createdvd /
 * extractcd / extractdvd do, without chdman. */
#ifndef CHDTOOL_CHD_H
#define CHDTOOL_CHD_H
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

#define CHD_TAG(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (uint32_t)(d))
#define CODEC_NONE 0
#define CODEC_ZLIB CHD_TAG('z', 'l', 'i', 'b')
#define CODEC_LZMA CHD_TAG('l', 'z', 'm', 'a')
#define CODEC_ZSTD CHD_TAG('z', 's', 't', 'd')
#define CODEC_FLAC CHD_TAG('f', 'l', 'a', 'c')
#define CODEC_HUFF CHD_TAG('h', 'u', 'f', 'f')
#define CODEC_CDZL CHD_TAG('c', 'd', 'z', 'l')
#define CODEC_CDLZ CHD_TAG('c', 'd', 'l', 'z')
#define CODEC_CDZS CHD_TAG('c', 'd', 'z', 's')
#define CODEC_CDFL CHD_TAG('c', 'd', 'f', 'l')

#define META_CHT2 CHD_TAG('C', 'H', 'T', '2')
#define META_CHTR CHD_TAG('C', 'H', 'T', 'R')
#define META_CHGD CHD_TAG('C', 'H', 'G', 'D')
#define META_DVD  CHD_TAG('D', 'V', 'D', ' ')

/* CD geometry */
#define CD_SECTOR 2352
#define CD_SUB 96
#define CD_FRAME (CD_SECTOR + CD_SUB)
#define CD_FRAMES_PER_HUNK 8
#define CD_TRACK_PADDING 4
#define CD_MAX_TRACKS 99

/* map entry types (chd.cpp) */
enum { MAP_TYPE0 = 0, MAP_TYPE1, MAP_TYPE2, MAP_TYPE3, MAP_NONE, MAP_SELF, MAP_PARENT,
       MAP_RLE_SMALL, MAP_RLE_LARGE, MAP_SELF_0, MAP_SELF_1, MAP_PARENT_SELF, MAP_PARENT_0, MAP_PARENT_1 };

/* track types and subcode types (cdrom.h) */
enum { TRK_MODE1 = 0, TRK_MODE1_RAW, TRK_MODE2, TRK_MODE2_FORM1, TRK_MODE2_FORM2, TRK_MODE2_FORM_MIX, TRK_MODE2_RAW, TRK_AUDIO };
enum { SUB_NORMAL = 0, SUB_RAW, SUB_NONE };

typedef struct {
    int type, subtype, datasize, subsize;
    int frames;          /* frames in the CHD for this track, pregap data included */
    int extraframes;     /* padding to a multiple of 4 frames */
    int pregap, pgtype, pgsub, pgdatasize, postgap;
    int padframes;       /* GD-ROM: frames between areas, not in any file */
    /* input / output side */
    char *fname;         /* the file holding it */
    uint64_t offset;     /* where the track starts there */
    int swap;            /* audio: bytes swapped (bin is little-endian, the CHD big-endian) */
    int idx0, idx1;
} track_t;

typedef struct {
    int numtrks;
    int gdrom;
    track_t trk[CD_MAX_TRACKS];
} toc_t;

/* util.c */
void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
void *xmalloc(size_t n);
void *xcalloc(size_t n, size_t m);
char *xstrdup(const char *s);
uint16_t crc16(const uint8_t *p, size_t n);
uint32_t get_u16(const uint8_t *p); uint32_t get_u24(const uint8_t *p); uint32_t get_u32(const uint8_t *p);
uint64_t get_u48(const uint8_t *p); uint64_t get_u64(const uint8_t *p);
void put_u16(uint8_t *p, uint32_t v); void put_u24(uint8_t *p, uint32_t v); void put_u32(uint8_t *p, uint32_t v);
void put_u48(uint8_t *p, uint64_t v); void put_u64(uint8_t *p, uint64_t v);
int bit_width(uint64_t v);
const char *type_string(int t);
const char *sub_string(int t);
int type_from_string(const char *s, int *type, int *datasize);
void tag_string(uint32_t tag, char out[5]);
int nproc(void);

/* bitstream + huffman (huffman.c) */
typedef struct { uint8_t *buf; size_t len, off; uint32_t acc; int bits; } bitout_t;
typedef struct { const uint8_t *buf; size_t len, off; uint64_t acc; int bits; int over; } bitin_t;
void bo_init(bitout_t *b, uint8_t *buf, size_t len);
void bo_write(bitout_t *b, uint32_t v, int n);
size_t bo_flush(bitout_t *b);
void bi_init(bitin_t *b, const uint8_t *buf, size_t len);
uint32_t bi_read(bitin_t *b, int n);
int bi_overflow(const bitin_t *b);
typedef struct { int numcodes, maxbits; uint32_t histo[256]; uint8_t len[256]; uint32_t code[256]; uint16_t *lookup; } huff_t;
void huff_init(huff_t *h, int numcodes, int maxbits);
void huff_free(huff_t *h);
int huff_build(huff_t *h);                    /* from histo: lengths + canonical codes */
void huff_export_rle(huff_t *h, bitout_t *b);
int huff_import_rle(huff_t *h, bitin_t *b);
int huff_import_huffman(huff_t *h, bitin_t *b);
void huff_export_huffman(huff_t *h, bitout_t *b);
void huff_encode(huff_t *h, bitout_t *b, int v);
int huff_decode(huff_t *h, bitin_t *b);

/* ecc.c */
int ecc_verify(const uint8_t *sector);
void ecc_generate(uint8_t *sector);
void ecc_clear(uint8_t *sector);
extern const uint8_t cd_sync[12];

/* codec.c: one hunk; return the compressed length, 0 if it doesn't fit */
typedef struct codec_ctx codec_ctx;
codec_ctx *codec_new(uint32_t codec, uint32_t hunkbytes);
void codec_free(codec_ctx *c);
uint32_t codec_compress(codec_ctx *c, const uint8_t *src, uint8_t *dst, uint32_t dstlen);
int codec_decompress(codec_ctx *c, const uint8_t *src, uint32_t srclen, uint8_t *dst);
int codec_known(uint32_t codec);

/* cue.c: input images */
int parse_cue(const char *path, toc_t *toc);
int parse_gdi(const char *path, toc_t *toc);
void toc_iso(const char *path, toc_t *toc);   /* a 2048-byte-sector image as one MODE1 track */
void toc_finish(toc_t *toc);                  /* extraframes, sizes */
uint64_t toc_total_frames(const toc_t *toc);
void toc_read_frames(toc_t *toc, uint64_t frame, uint32_t count, uint8_t *dst);  /* CHD frames */
void toc_close(void);
int toc_from_metadata(toc_t *toc, uint32_t tag, const char *text, int idx);
#endif
