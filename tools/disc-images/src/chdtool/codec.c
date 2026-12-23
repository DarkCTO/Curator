/* CHD hunk codecs, as MAME's chdcodec.cpp: zlib (raw deflate), lzma (raw
 * LZMA1, no end marker, properties derived from the hunk size), zstd,
 * flac, and the CD variants (cdzl, cdlz, cdzs, cdfl) that store sector
 * data and subcode separately and drop ECC the reader can regenerate. */
#include "chd.h"
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#include <lzma.h>
#include <zstd.h>
#include <FLAC/stream_encoder.h>
#include <FLAC/stream_decoder.h>

struct codec_ctx {
    uint32_t codec, hunkbytes;
    z_stream zs; int zs_init, zi_init;
    z_stream zi;
    ZSTD_CCtx *zc; ZSTD_DCtx *zd;
    uint8_t *buf;     /* CD: sector data then subcode */
    uint8_t *buf2;
    int16_t *pcm;
};

int codec_known(uint32_t c)
{
    return c == CODEC_ZLIB || c == CODEC_LZMA || c == CODEC_ZSTD || c == CODEC_FLAC || c == CODEC_HUFF ||
           c == CODEC_CDZL || c == CODEC_CDLZ || c == CODEC_CDZS || c == CODEC_CDFL;
}

codec_ctx *codec_new(uint32_t codec, uint32_t hunkbytes)
{
    codec_ctx *c = xcalloc(1, sizeof(*c));
    c->codec = codec; c->hunkbytes = hunkbytes;
    c->buf = xmalloc(hunkbytes + hunkbytes / CD_FRAME * CD_SUB + 64);
    c->buf2 = xmalloc(hunkbytes * 2 + 4096);
    c->pcm = xmalloc((hunkbytes / 2 + 16) * sizeof(int16_t));
    return c;
}

void codec_free(codec_ctx *c)
{
    if (!c) return;
    if (c->zs_init) deflateEnd(&c->zs);
    if (c->zi_init) inflateEnd(&c->zi);
    if (c->zc) ZSTD_freeCCtx(c->zc);
    if (c->zd) ZSTD_freeDCtx(c->zd);
    free(c->buf); free(c->buf2); free(c->pcm); free(c);
}

/* ---------------------------------------------------------------- zlib */
static uint32_t zlib_c(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    if (!c->zs_init) {
        memset(&c->zs, 0, sizeof(c->zs));
        if (deflateInit2(&c->zs, Z_BEST_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) != Z_OK) die("zlib init");
        c->zs_init = 1;
    } else deflateReset(&c->zs);
    c->zs.next_in = (Bytef *)src; c->zs.avail_in = n;
    c->zs.next_out = dst; c->zs.avail_out = dlen;
    if (deflate(&c->zs, Z_FINISH) != Z_STREAM_END) return 0;
    return (uint32_t)c->zs.total_out;
}

static int zlib_d(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    if (!c->zi_init) {
        memset(&c->zi, 0, sizeof(c->zi));
        if (inflateInit2(&c->zi, -MAX_WBITS) != Z_OK) return -1;
        c->zi_init = 1;
    } else inflateReset(&c->zi);
    c->zi.next_in = (Bytef *)src; c->zi.avail_in = n;
    c->zi.next_out = dst; c->zi.avail_out = dlen;
    int r = inflate(&c->zi, Z_FINISH);
    if (r != Z_STREAM_END && !(r == Z_BUF_ERROR && c->zi.avail_out == 0)) return -1;
    return c->zi.total_out == dlen ? 0 : -1;
}

/* ---------------------------------------------------------------- lzma */
/* the dictionary size LZMA SDK's LzmaEncProps_Normalize picks for level 6
 * and reduceSize = hunkbytes, which is what CHD readers allocate */
static uint32_t lzma_dict(uint32_t hunkbytes)
{
    uint32_t d = 1u << 24;
    if (d > hunkbytes) {
        for (int i = 11; i <= 30; i++) {
            if (hunkbytes <= (2u << i)) { d = 2u << i; break; }
            if (hunkbytes <= (3u << i)) { d = 3u << i; break; }
        }
    }
    return d;
}

static uint32_t lzma_c(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    lzma_options_lzma opt;
    if (lzma_lzma_preset(&opt, 6)) die("lzma preset");
    opt.dict_size = lzma_dict(c->hunkbytes);
    if (opt.dict_size < LZMA_DICT_SIZE_MIN) opt.dict_size = LZMA_DICT_SIZE_MIN;
    opt.lc = 3; opt.lp = 0; opt.pb = 2;
    opt.ext_flags = 0; opt.ext_size_low = UINT32_MAX; opt.ext_size_high = UINT32_MAX;
    lzma_filter f[2] = { { LZMA_FILTER_LZMA1EXT, &opt }, { LZMA_VLI_UNKNOWN, NULL } };
    size_t out = 0;
    if (lzma_raw_buffer_encode(f, NULL, src, n, dst, &out, dlen) != LZMA_OK) return 0;
    return (uint32_t)out;
}

static int lzma_d(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    lzma_options_lzma opt;
    memset(&opt, 0, sizeof(opt));
    opt.dict_size = lzma_dict(c->hunkbytes);
    if (opt.dict_size < LZMA_DICT_SIZE_MIN) opt.dict_size = LZMA_DICT_SIZE_MIN;
    opt.lc = 3; opt.lp = 0; opt.pb = 2;
    opt.ext_flags = LZMA_LZMA1EXT_ALLOW_EOPM;
    lzma_set_ext_size(opt, dlen);
    lzma_filter f[2] = { { LZMA_FILTER_LZMA1EXT, &opt }, { LZMA_VLI_UNKNOWN, NULL } };
    lzma_stream s = LZMA_STREAM_INIT;
    if (lzma_raw_decoder(&s, f) != LZMA_OK) return -1;
    s.next_in = src; s.avail_in = n; s.next_out = dst; s.avail_out = dlen;
    lzma_ret r = lzma_code(&s, LZMA_FINISH);
    size_t got = dlen - s.avail_out;
    lzma_end(&s);
    return (r == LZMA_STREAM_END || r == LZMA_OK) && got == dlen ? 0 : -1;
}

/* ---------------------------------------------------------------- zstd */
static uint32_t zstd_c(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    if (!c->zc) {
        c->zc = ZSTD_createCCtx();
        ZSTD_CCtx_setParameter(c->zc, ZSTD_c_compressionLevel, ZSTD_maxCLevel());
    }
    size_t r = ZSTD_compress2(c->zc, dst, dlen, src, n);
    return ZSTD_isError(r) ? 0 : (uint32_t)r;
}

static int zstd_d(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    if (!c->zd) c->zd = ZSTD_createDCtx();
    size_t r = ZSTD_decompressDCtx(c->zd, dst, dlen, src, n);
    return (!ZSTD_isError(r) && r == dlen) ? 0 : -1;
}

/* ---------------------------------------------------------------- flac */
/* CHD keeps FLAC frames only: the encoder's "fLaC" marker and metadata
 * blocks are dropped (MAME's flac_encoder with strip_metadata), and the
 * reader puts a STREAMINFO in front again. */
typedef struct { uint8_t *dst; uint32_t dlen, off; int ignore, found; } fenc_t;

static FLAC__StreamEncoderWriteStatus fenc_write(const FLAC__StreamEncoder *e, const FLAC__byte buf[], size_t bytes, uint32_t samples, uint32_t frame, void *cd)
{
    (void)e; (void)samples; (void)frame;
    fenc_t *f = cd;
    size_t off = 0;
    while (off < bytes) {
        if (f->ignore) {
            size_t k = bytes - off; if (k > (size_t)f->ignore) k = (size_t)f->ignore;
            off += k; f->ignore -= (int)k;
        } else if (!f->found) {
            if (bytes - off < 4) return FLAC__STREAM_ENCODER_WRITE_STATUS_FATAL_ERROR;
            f->found = (buf[off] & 0x80) != 0;
            f->ignore = (int)get_u24(&buf[off + 1]);
            off += 4;
        } else {
            size_t k = bytes - off;
            if (f->off + k <= f->dlen) memcpy(f->dst + f->off, buf + off, k);
            f->off += (uint32_t)k; off += k;
        }
    }
    return FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
}

static uint32_t flac_blocksize(uint32_t bytes, uint32_t cap)
{
    uint32_t b = bytes / 4;
    while (b > cap) b /= 2;
    return b;
}

/* pcm: interleaved stereo samples; returns bytes written to dst (0: failed) */
static uint32_t flac_encode(const int16_t *pcm, uint32_t nsamples, uint32_t blocksize, uint8_t *dst, uint32_t dlen)
{
    FLAC__StreamEncoder *e = FLAC__stream_encoder_new();
    if (!e) return 0;
    FLAC__stream_encoder_set_verify(e, false);
    FLAC__stream_encoder_set_compression_level(e, 8);
    FLAC__stream_encoder_set_channels(e, 2);
    FLAC__stream_encoder_set_bits_per_sample(e, 16);
    FLAC__stream_encoder_set_sample_rate(e, 44100);
    FLAC__stream_encoder_set_total_samples_estimate(e, 0);
    FLAC__stream_encoder_set_streamable_subset(e, false);
    FLAC__stream_encoder_set_blocksize(e, blocksize);
    fenc_t f = { dst, dlen, 0, 4, 0 };
    if (FLAC__stream_encoder_init_stream(e, fenc_write, NULL, NULL, NULL, &f) != FLAC__STREAM_ENCODER_INIT_STATUS_OK) { FLAC__stream_encoder_delete(e); return 0; }
    FLAC__int32 tmp[2 * 1024];
    uint32_t done = 0, ok = 1;
    while (done < nsamples && ok) {
        uint32_t k = nsamples - done; if (k > 1024) k = 1024;
        for (uint32_t i = 0; i < 2 * k; i++) tmp[i] = pcm[2 * done + i];
        ok = FLAC__stream_encoder_process_interleaved(e, tmp, k);
        done += k;
    }
    ok = ok && FLAC__stream_encoder_finish(e);
    FLAC__stream_encoder_delete(e);
    return (ok && f.off <= dlen) ? f.off : 0;
}

typedef struct { const uint8_t *src; uint32_t len, pos; int16_t *out; uint32_t want, got; } fdec_t;

static FLAC__StreamDecoderReadStatus fdec_read(const FLAC__StreamDecoder *d, FLAC__byte buf[], size_t *bytes, void *cd)
{
    (void)d;
    fdec_t *f = cd;
    size_t k = f->len - f->pos;
    if (k > *bytes) k = *bytes;
    memcpy(buf, f->src + f->pos, k); f->pos += (uint32_t)k; *bytes = k;
    return k ? FLAC__STREAM_DECODER_READ_STATUS_CONTINUE : FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM;
}
static FLAC__StreamDecoderTellStatus fdec_tell(const FLAC__StreamDecoder *d, FLAC__uint64 *pos, void *cd)
{
    (void)d; *pos = ((fdec_t *)cd)->pos; return FLAC__STREAM_DECODER_TELL_STATUS_OK;
}
static FLAC__StreamDecoderWriteStatus fdec_write(const FLAC__StreamDecoder *d, const FLAC__Frame *fr, const FLAC__int32 *const buf[], void *cd)
{
    (void)d;
    fdec_t *f = cd;
    for (uint32_t i = 0; i < fr->header.blocksize && f->got < f->want; i++, f->got++) {
        f->out[2 * f->got] = (int16_t)buf[0][i];
        f->out[2 * f->got + 1] = (int16_t)buf[fr->header.channels > 1 ? 1 : 0][i];
    }
    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}
static void fdec_err(const FLAC__StreamDecoder *d, FLAC__StreamDecoderErrorStatus s, void *cd) { (void)d; (void)s; (void)cd; }

/* decodes nsamples stereo samples; *used: the compressed bytes they took */
static int flac_decode(const uint8_t *src, uint32_t len, uint32_t blocksize, int16_t *out, uint32_t nsamples, uint32_t *used)
{
    /* a stream header in front: "fLaC" + STREAMINFO (last block) */
    uint8_t *s = xmalloc(len + 42);
    memcpy(s, "fLaC", 4);
    s[4] = 0x80; put_u24(s + 5, 34);
    uint8_t *si = s + 8;
    memset(si, 0, 34);
    put_u16(si, blocksize); put_u16(si + 2, blocksize);
    /* 20 bits rate, 3 bits channels-1, 5 bits bps-1, 36 bits total samples */
    uint32_t rate = 44100;
    si[10] = (uint8_t)(rate >> 12); si[11] = (uint8_t)(rate >> 4);
    si[12] = (uint8_t)(((rate & 15) << 4) | (1 << 1) | ((15 >> 4) & 1));
    si[13] = (uint8_t)((15 & 15) << 4);
    memcpy(s + 42, src, len);
    fdec_t f = { s, len + 42, 0, out, nsamples, 0 };
    FLAC__StreamDecoder *d = FLAC__stream_decoder_new();
    int rc = -1;
    if (d && FLAC__stream_decoder_init_stream(d, fdec_read, NULL, fdec_tell, NULL, NULL, fdec_write, NULL, fdec_err, &f) == FLAC__STREAM_DECODER_INIT_STATUS_OK) {
        while (f.got < nsamples) {
            if (!FLAC__stream_decoder_process_single(d)) break;
            if (FLAC__stream_decoder_get_state(d) == FLAC__STREAM_DECODER_END_OF_STREAM) break;
        }
        FLAC__uint64 pos = 0;
        if (f.got == nsamples && FLAC__stream_decoder_get_decode_position(d, &pos)) { *used = (uint32_t)(pos - 42); rc = 0; }
        FLAC__stream_decoder_finish(d);
    }
    if (d) FLAC__stream_decoder_delete(d);
    free(s);
    return rc;
}

/* generic flac (DVD/raw): 1 byte endianness flag ('L'/'B') then frames */
static uint32_t flac_c(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    if (n % 4) return 0;
    uint32_t ns = n / 4;
    for (uint32_t i = 0; i < 2 * ns; i++) c->pcm[i] = (int16_t)(src[2 * i] | (src[2 * i + 1] << 8));
    if (dlen < 2) return 0;
    dst[0] = 'L';
    uint32_t k = flac_encode(c->pcm, ns, flac_blocksize(n, 2048), dst + 1, dlen - 1);
    return k ? k + 1 : 0;
}

static int flac_d(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst, uint32_t dlen)
{
    if (n < 1 || dlen % 4) return -1;
    uint32_t ns = dlen / 4, used;
    if (flac_decode(src + 1, n - 1, flac_blocksize(dlen, 2048), c->pcm, ns, &used)) return -1;
    for (uint32_t i = 0; i < 2 * ns; i++) {
        uint16_t v = (uint16_t)c->pcm[i];
        if (src[0] == 'L') { dst[2 * i] = (uint8_t)v; dst[2 * i + 1] = (uint8_t)(v >> 8); }
        else { dst[2 * i] = (uint8_t)(v >> 8); dst[2 * i + 1] = (uint8_t)v; }
    }
    return 0;
}

/* ---------------------------------------------------------------- CD wrappers */
static uint32_t base_c(uint32_t codec, codec_ctx *c, const uint8_t *s, uint32_t n, uint8_t *d, uint32_t dl)
{
    switch (codec) {
    case CODEC_ZLIB: return zlib_c(c, s, n, d, dl);
    case CODEC_LZMA: return lzma_c(c, s, n, d, dl);
    case CODEC_ZSTD: return zstd_c(c, s, n, d, dl);
    }
    return 0;
}
static int base_d(uint32_t codec, codec_ctx *c, const uint8_t *s, uint32_t n, uint8_t *d, uint32_t dl)
{
    switch (codec) {
    case CODEC_ZLIB: return zlib_d(c, s, n, d, dl);
    case CODEC_LZMA: return lzma_d(c, s, n, d, dl);
    case CODEC_ZSTD: return zstd_d(c, s, n, d, dl);
    }
    return -1;
}

static uint32_t cd_c(codec_ctx *c, uint32_t bc, uint32_t sc, const uint8_t *src, uint8_t *dst, uint32_t dlen)
{
    uint32_t n = c->hunkbytes, frames = n / CD_FRAME;
    uint32_t clb = n < 65536 ? 2 : 3, eccb = (frames + 7) / 8, hb = eccb + clb;
    if (dlen < hb) return 0;
    memset(dst, 0, hb);
    uint8_t *sec = c->buf, *sub = c->buf + frames * CD_SECTOR;
    for (uint32_t f = 0; f < frames; f++) {
        memcpy(sec + f * CD_SECTOR, src + f * CD_FRAME, CD_SECTOR);
        memcpy(sub + f * CD_SUB, src + f * CD_FRAME + CD_SECTOR, CD_SUB);
        uint8_t *s = sec + f * CD_SECTOR;
        if (!memcmp(s, cd_sync, 12) && ecc_verify(s)) {
            dst[f / 8] |= (uint8_t)(1 << (f % 8));
            memset(s, 0, 12);
            ecc_clear(s);
        }
    }
    uint32_t cl = base_c(bc, c, sec, frames * CD_SECTOR, dst + hb, dlen - hb);
    if (!cl || cl >= n) return 0;
    if (clb > 2) put_u24(dst + eccb, cl); else put_u16(dst + eccb, cl);
    uint32_t sl = base_c(sc, c, sub, frames * CD_SUB, dst + hb + cl, dlen - hb - cl);
    if (!sl) return 0;
    return hb + cl + sl;
}

static int cd_d(codec_ctx *c, uint32_t bc, uint32_t sc, const uint8_t *src, uint32_t n, uint8_t *dst)
{
    uint32_t hbytes = c->hunkbytes, frames = hbytes / CD_FRAME;
    uint32_t clb = hbytes < 65536 ? 2 : 3, eccb = (frames + 7) / 8, hb = eccb + clb;
    if (n < hb) return -1;
    uint32_t cl = clb > 2 ? get_u24(src + eccb) : get_u16(src + eccb);
    if (hb + cl > n) return -1;
    uint8_t *sec = c->buf, *sub = c->buf + frames * CD_SECTOR;
    if (base_d(bc, c, src + hb, cl, sec, frames * CD_SECTOR)) return -1;
    if (base_d(sc, c, src + hb + cl, n - hb - cl, sub, frames * CD_SUB)) return -1;
    for (uint32_t f = 0; f < frames; f++) {
        uint8_t *o = dst + f * CD_FRAME;
        memcpy(o, sec + f * CD_SECTOR, CD_SECTOR);
        memcpy(o + CD_SECTOR, sub + f * CD_SUB, CD_SUB);
        if (src[f / 8] & (1 << (f % 8))) { memcpy(o, cd_sync, 12); ecc_generate(o); }
    }
    return 0;
}

/* cdfl: the sector data as big-endian 16-bit stereo FLAC, subcode deflated */
static uint32_t cdfl_c(codec_ctx *c, const uint8_t *src, uint8_t *dst, uint32_t dlen)
{
    uint32_t frames = c->hunkbytes / CD_FRAME, ns = frames * CD_SECTOR / 4;
    uint8_t *sub = c->buf + frames * CD_SECTOR;
    for (uint32_t f = 0; f < frames; f++) {
        const uint8_t *s = src + f * CD_FRAME;
        for (uint32_t i = 0; i < CD_SECTOR / 2; i++) c->pcm[f * CD_SECTOR / 2 + i] = (int16_t)((s[2 * i] << 8) | s[2 * i + 1]);
        memcpy(sub + f * CD_SUB, s + CD_SECTOR, CD_SUB);
    }
    uint32_t cl = flac_encode(c->pcm, ns, flac_blocksize(frames * CD_SECTOR, CD_SECTOR), dst, dlen);
    if (!cl) return 0;
    uint32_t sl = zlib_c(c, sub, frames * CD_SUB, dst + cl, dlen - cl);
    if (!sl) return 0;
    return cl + sl;
}

static int cdfl_d(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst)
{
    uint32_t frames = c->hunkbytes / CD_FRAME, ns = frames * CD_SECTOR / 4, used = 0;
    if (flac_decode(src, n, flac_blocksize(frames * CD_SECTOR, CD_SECTOR), c->pcm, ns, &used)) return -1;
    uint8_t *sub = c->buf;
    if (used > n || zlib_d(c, src + used, n - used, sub, frames * CD_SUB)) return -1;
    for (uint32_t f = 0; f < frames; f++) {
        uint8_t *o = dst + f * CD_FRAME;
        for (uint32_t i = 0; i < CD_SECTOR / 2; i++) {
            uint16_t v = (uint16_t)c->pcm[f * CD_SECTOR / 2 + i];
            o[2 * i] = (uint8_t)(v >> 8); o[2 * i + 1] = (uint8_t)v;
        }
        memcpy(o + CD_SECTOR, sub + f * CD_SUB, CD_SUB);
    }
    return 0;
}

uint32_t codec_compress(codec_ctx *c, const uint8_t *src, uint8_t *dst, uint32_t dlen)
{
    uint32_t n = c->hunkbytes;
    switch (c->codec) {
    case CODEC_ZLIB: case CODEC_LZMA: case CODEC_ZSTD: return base_c(c->codec, c, src, n, dst, dlen);
    case CODEC_FLAC: return flac_c(c, src, n, dst, dlen);
    case CODEC_HUFF: {
        huff_t hf; huff_init(&hf, 256, 16);
        for (uint32_t i = 0; i < n; i++) hf.histo[src[i]]++;
        if (huff_build(&hf)) return 0;
        bitout_t b; bo_init(&b, dst, dlen);
        huff_export_huffman(&hf, &b);
        for (uint32_t i = 0; i < n; i++) huff_encode(&hf, &b, src[i]);
        size_t k = bo_flush(&b);
        huff_free(&hf);
        return k <= dlen ? (uint32_t)k : 0;
    }
    case CODEC_CDZL: return cd_c(c, CODEC_ZLIB, CODEC_ZLIB, src, dst, dlen);
    case CODEC_CDLZ: return cd_c(c, CODEC_LZMA, CODEC_ZLIB, src, dst, dlen);
    case CODEC_CDZS: return cd_c(c, CODEC_ZSTD, CODEC_ZSTD, src, dst, dlen);
    case CODEC_CDFL: return cdfl_c(c, src, dst, dlen);
    }
    return 0;
}

int codec_decompress(codec_ctx *c, const uint8_t *src, uint32_t n, uint8_t *dst)
{
    uint32_t h = c->hunkbytes;
    switch (c->codec) {
    case CODEC_ZLIB: case CODEC_LZMA: case CODEC_ZSTD: return base_d(c->codec, c, src, n, dst, h);
    case CODEC_FLAC: return flac_d(c, src, n, dst, h);
    case CODEC_HUFF: {   /* read only: an 8-bit Huffman tree, then the bytes */
        huff_t hf; huff_init(&hf, 256, 16);
        bitin_t b; bi_init(&b, src, n);
        int r = huff_import_huffman(&hf, &b);
        for (uint32_t i = 0; !r && i < h; i++) dst[i] = (uint8_t)huff_decode(&hf, &b);
        if (bi_overflow(&b)) r = -1;
        huff_free(&hf);
        return r;
    }
    case CODEC_CDZL: return cd_d(c, CODEC_ZLIB, CODEC_ZLIB, src, n, dst);
    case CODEC_CDLZ: return cd_d(c, CODEC_LZMA, CODEC_ZLIB, src, n, dst);
    case CODEC_CDZS: return cd_d(c, CODEC_ZSTD, CODEC_ZSTD, src, n, dst);
    case CODEC_CDFL: return cdfl_d(c, src, n, dst);
    }
    return -1;
}
