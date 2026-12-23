/* Disc layouts in: .cue (one session), .gdi (Dreamcast), .iso; as MAME's
 * cdrom.cpp parse_cue / parse_gdi read them, and the frames a CD CHD holds
 * (chdman's chd_cd_compressor::read_data). */
#include "chd.h"
#include <ctype.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define GDI_HIGH_DENSITY 45000

static uint64_t file_size(const char *p) { struct stat st; return stat(p, &st) ? 0 : (uint64_t)st.st_size; }

static char *dir_of(const char *path)
{
    char *d = xstrdup(path), *s = strrchr(d, '/');
    if (s) s[1] = 0; else d[0] = 0;
    return d;
}

static char *join(const char *dir, const char *name)
{
    if (name[0] == '/') return xstrdup(name);
    char *r = xmalloc(strlen(dir) + strlen(name) + 1);
    strcpy(r, dir); strcat(r, name);
    return r;
}

/* the next token: whitespace-separated, or "quoted" */
static int token(const char *line, int *i, char *out, size_t cap)
{
    size_t n = 0;
    while (line[*i] && isspace((unsigned char)line[*i])) (*i)++;
    if (line[*i] == '"') {
        (*i)++;
        while (line[*i] && line[*i] != '"') { if (n + 1 < cap) out[n++] = line[*i]; (*i)++; }
        if (line[*i] == '"') (*i)++;
    } else {
        while (line[*i] && !isspace((unsigned char)line[*i])) { if (n + 1 < cap) out[n++] = line[*i]; (*i)++; }
    }
    out[n] = 0;
    return (int)n;
}

static int msf(const char *s)
{
    int m = 0, sec = 0, f = 0;
    if (sscanf(s, "%d:%d:%d", &m, &sec, &f) == 3) return (m * 60 + sec) * 75 + f;
    return atoi(s);
}

int parse_cue(const char *path, toc_t *toc)
{
    FILE *in = fopen(path, "r");
    if (!in) return -1;
    memset(toc, 0, sizeof(*toc));
    char *dir = dir_of(path), *lastf = NULL, line[1024], tok[1024];
    int t = -1;
    while (fgets(line, sizeof(line), in)) {
        int i = 0;
        if (!token(line, &i, tok, sizeof(tok))) continue;
        if (!strcmp(tok, "REM")) {
            token(line, &i, tok, sizeof(tok));
            if (!strcmp(tok, "SESSION")) {
                token(line, &i, tok, sizeof(tok));
                if (atoi(tok) > 1) { fprintf(stderr, "chdtool: %s: more than one session isn't supported\n", path); fclose(in); return -2; }
            }
            continue;
        }
        if (!strcmp(tok, "FILE")) {
            token(line, &i, tok, sizeof(tok));
            free(lastf); lastf = join(dir, tok);
            token(line, &i, tok, sizeof(tok));
            if (strcmp(tok, "BINARY") && strcmp(tok, "MOTOROLA")) { fprintf(stderr, "chdtool: %s: FILE type %s isn't supported (BINARY only)\n", path, tok); fclose(in); return -2; }
        } else if (!strcmp(tok, "TRACK")) {
            token(line, &i, tok, sizeof(tok));
            t = atoi(tok) - 1;
            if (t < 0 || t >= CD_MAX_TRACKS || !lastf) { fclose(in); return -2; }
            track_t *k = &toc->trk[t];
            memset(k, 0, sizeof(*k));
            k->subtype = SUB_NONE; k->pgsub = SUB_NONE; k->idx0 = k->idx1 = -1;
            k->fname = xstrdup(lastf);
            token(line, &i, tok, sizeof(tok));
            int cdg = !strcmp(tok, "CDG");
            if (type_from_string(tok, &k->type, &k->datasize)) { fprintf(stderr, "chdtool: %s: unknown track type %s\n", path, tok); fclose(in); return -2; }
            token(line, &i, tok, sizeof(tok));
            if (!strcmp(tok, "RW")) { k->subtype = SUB_NORMAL; k->subsize = 96; }
            else if (!strcmp(tok, "RW_RAW") || cdg) { k->subtype = SUB_RAW; k->subsize = 96; }
            if (t + 1 > toc->numtrks) toc->numtrks = t + 1;
        } else if (!strcmp(tok, "INDEX") && t >= 0) {
            token(line, &i, tok, sizeof(tok)); int idx = atoi(tok);
            token(line, &i, tok, sizeof(tok)); int fr = msf(tok);
            track_t *k = &toc->trk[t];
            if (idx == 0) k->idx0 = fr;
            else if (idx == 1) {
                k->idx1 = fr;
                if (k->pregap == 0 && k->idx0 != -1) { k->pregap = fr - k->idx0; k->pgtype = k->type; k->pgdatasize = k->datasize; }
                else if (k->idx0 == -1) k->idx0 = fr;
            }
        } else if (!strcmp(tok, "PREGAP") && t >= 0) {
            token(line, &i, tok, sizeof(tok)); toc->trk[t].pregap = msf(tok);
        } else if (!strcmp(tok, "POSTGAP") && t >= 0) {
            token(line, &i, tok, sizeof(tok)); toc->trk[t].postgap = msf(tok);
        }
    }
    fclose(in);
    free(lastf); free(dir);
    if (!toc->numtrks) return -2;
    for (t = 0; t < toc->numtrks; t++) {
        track_t *k = &toc->trk[t];
        if (!k->fname || k->idx1 == -1) { fprintf(stderr, "chdtool: %s: track %d has no INDEX 01\n", path, t + 1); return -2; }
        if (k->type == TRK_AUDIO) k->swap = 1;
        int bpf = k->datasize + k->subsize;
        if (t + 1 >= toc->numtrks && t > 0 && !strcmp(k->fname, toc->trk[t - 1].fname)) {
            uint64_t len = file_size(k->fname);
            if (!len) { fprintf(stderr, "chdtool: can't read %s\n", k->fname); return -2; }
            track_t *p = &toc->trk[t - 1];
            k->offset = p->offset + (uint64_t)p->frames * (uint64_t)(p->datasize + p->subsize);
            k->frames = (int)((len - k->offset) / (uint64_t)bpf);
        } else if (t + 1 < toc->numtrks && !strcmp(k->fname, toc->trk[t + 1].fname)) {
            k->frames = toc->trk[t + 1].idx0 - k->idx0;
            if (k->frames <= 0) { fprintf(stderr, "chdtool: %s: can't tell the size of track %d\n", path, t + 1); return -2; }
            if (t > 0) {
                track_t *p = &toc->trk[t - 1];
                k->offset = !strcmp(p->fname, k->fname) ? p->offset + (uint64_t)p->frames * (uint64_t)(p->datasize + p->subsize) : 0;
            }
        } else {
            uint64_t len = file_size(k->fname);
            if (!len) { fprintf(stderr, "chdtool: can't read %s\n", k->fname); return -2; }
            k->frames = (int)(len / (uint64_t)bpf);
            k->offset = 0;
        }
    }
    return 0;
}

int parse_gdi(const char *path, toc_t *toc)
{
    FILE *in = fopen(path, "r");
    if (!in) return -1;
    memset(toc, 0, sizeof(*toc));
    toc->gdrom = 1;
    char *dir = dir_of(path), line[1024], tok[1024];
    int lba[CD_MAX_TRACKS] = { 0 };
    if (!fgets(line, sizeof(line), in)) { fclose(in); return -2; }
    int i = 0; token(line, &i, tok, sizeof(tok));
    int num = atoi(tok);
    if (num <= 0 || num > CD_MAX_TRACKS) { fclose(in); return -2; }
    while (fgets(line, sizeof(line), in)) {
        i = 0;
        if (!token(line, &i, tok, sizeof(tok))) continue;
        int t = atoi(tok) - 1;
        if (t < 0 || t >= num) { fclose(in); return -2; }
        track_t *k = &toc->trk[t];
        memset(k, 0, sizeof(*k));
        k->subtype = SUB_NONE; k->pgsub = SUB_NONE;
        token(line, &i, tok, sizeof(tok)); lba[t] = atoi(tok);
        token(line, &i, tok, sizeof(tok)); int type = atoi(tok);
        token(line, &i, tok, sizeof(tok)); int size = atoi(tok);
        if (type == 4 && size == 2352) { k->type = TRK_MODE1_RAW; k->datasize = 2352; }
        else if (type == 4 && size == 2048) { k->type = TRK_MODE1; k->datasize = 2048; }
        else if (type == 0) { k->type = TRK_AUDIO; k->datasize = 2352; k->swap = 1; }
        else { fprintf(stderr, "chdtool: %s: track %d: type %d, size %d isn't supported\n", path, t + 1, type, size); fclose(in); return -2; }
        if (!token(line, &i, tok, sizeof(tok))) { fclose(in); return -2; }
        k->fname = join(dir, tok);
        token(line, &i, tok, sizeof(tok));
        k->offset = (uint64_t)atoll(tok);   /* (always 0 in practice) */
        if (k->offset) { fprintf(stderr, "chdtool: %s: track %d: a file offset isn't supported\n", path, t + 1); fclose(in); return -2; }
        uint64_t len = file_size(k->fname);
        if (!len) { fprintf(stderr, "chdtool: can't read %s\n", k->fname); fclose(in); return -2; }
        k->frames = (int)(len / (uint64_t)size);
        if (t + 1 > toc->numtrks) toc->numtrks = t + 1;
    }
    fclose(in); free(dir);
    if (toc->numtrks != num) return -2;
    /* pregaps from the LBA gaps; the jump to the high-density area pads the track before it */
    for (int t = 1; t < num; t++) {
        int dif = lba[t] - (toc->trk[t - 1].frames + lba[t - 1]);
        if (lba[t] != GDI_HIGH_DENSITY) { toc->trk[t].pregap = dif; toc->trk[t].pgdatasize = 0; lba[t] -= dif; }
        else { toc->trk[t - 1].frames += dif; toc->trk[t - 1].padframes = dif; }
    }
    return 0;
}

void toc_iso(const char *path, toc_t *toc)
{
    memset(toc, 0, sizeof(*toc));
    toc->numtrks = 1;
    track_t *k = &toc->trk[0];
    k->type = TRK_MODE1; k->datasize = 2048; k->subtype = SUB_NONE; k->pgsub = SUB_NONE;
    k->fname = xstrdup(path);
    k->frames = (int)(file_size(path) / 2048);
}

void toc_finish(toc_t *toc)
{
    for (int t = 0; t < toc->numtrks; t++) {
        track_t *k = &toc->trk[t];
        int padded = (k->frames + CD_TRACK_PADDING - 1) / CD_TRACK_PADDING;
        k->extraframes = padded * CD_TRACK_PADDING - k->frames;
    }
}

uint64_t toc_total_frames(const toc_t *toc)
{
    uint64_t n = 0;
    for (int t = 0; t < toc->numtrks; t++) n += (uint64_t)(toc->trk[t].frames + toc->trk[t].extraframes);
    return n;
}

static FILE *cur_f;
static char *cur_name;

void toc_close(void) { if (cur_f) fclose(cur_f); cur_f = NULL; free(cur_name); cur_name = NULL; }

void toc_read_frames(toc_t *toc, uint64_t frame, uint32_t count, uint8_t *dst)
{
    memset(dst, 0, (size_t)count * CD_FRAME);
    uint64_t start = 0;
    for (int t = 0; t < toc->numtrks && count; t++) {
        track_t *k = &toc->trk[t];
        uint64_t end = start + (uint64_t)(k->frames + k->extraframes);
        while (count && frame >= start && frame < end) {
            uint64_t f = frame - start;
            int bpf = k->datasize + k->subsize;
            if (f < (uint64_t)(k->frames - k->padframes)) {
                if (!cur_name || strcmp(cur_name, k->fname)) {
                    toc_close();
                    cur_f = fopen(k->fname, "rb");
                    if (!cur_f) die("can't open %s", k->fname);
                    cur_name = xstrdup(k->fname);
                }
                if (fseeko(cur_f, (off_t)(k->offset + f * (uint64_t)bpf), SEEK_SET) || fread(dst, 1, (size_t)bpf, cur_f) != (size_t)bpf)
                    die("can't read %s", k->fname);
                if (k->swap)
                    for (int i = 0; i < CD_SECTOR; i += 2) { uint8_t x = dst[i]; dst[i] = dst[i + 1]; dst[i + 1] = x; }
            }
            frame++; count--; dst += CD_FRAME;
        }
        start = end;
    }
}

/* a track from CHT2 / CHGD metadata ("TRACK:1 TYPE:MODE2_RAW SUBTYPE:NONE FRAMES:1234 ...") */
int toc_from_metadata(toc_t *toc, uint32_t tag, const char *text, int idx)
{
    (void)idx;
    int num = 0, frames = 0, pregap = 0, postgap = 0, pad = 0, n;
    char type[32], sub[32], pgtype[32], pgsub[32];
    if (tag == META_CHGD)
        n = sscanf(text, "TRACK:%d TYPE:%31s SUBTYPE:%31s FRAMES:%d PAD:%d PREGAP:%d PGTYPE:%31s PGSUB:%31s POSTGAP:%d", &num, type, sub, &frames, &pad, &pregap, pgtype, pgsub, &postgap) == 9;
    else if (tag == META_CHT2)
        n = sscanf(text, "TRACK:%d TYPE:%31s SUBTYPE:%31s FRAMES:%d PREGAP:%d PGTYPE:%31s PGSUB:%31s POSTGAP:%d", &num, type, sub, &frames, &pregap, pgtype, pgsub, &postgap) == 8;
    else if (tag == META_CHTR) {
        n = sscanf(text, "TRACK:%d TYPE:%31s SUBTYPE:%31s FRAMES:%d", &num, type, sub, &frames) == 4;
        strcpy(pgtype, "MODE1"); strcpy(pgsub, "NONE");
    } else return -1;
    if (!n || num < 1 || num > CD_MAX_TRACKS) return -1;
    track_t *k = &toc->trk[num - 1];
    memset(k, 0, sizeof(*k));
    if (type_from_string(type, &k->type, &k->datasize)) return -1;
    k->subtype = !strcmp(sub, "RW") ? SUB_NORMAL : !strcmp(sub, "RW_RAW") ? SUB_RAW : SUB_NONE;
    k->subsize = k->subtype == SUB_NONE ? 0 : 96;
    k->frames = frames; k->pregap = pregap; k->postgap = postgap; k->padframes = pad;
    const char *pg = pgtype;
    int pgd = 0;
    if (pg[0] == 'V') { pg++; pgd = 1; }
    int dummy;
    if (type_from_string(pg, &k->pgtype, &dummy)) k->pgtype = TRK_MODE1;
    k->pgdatasize = pgd ? dummy : 0;
    k->pgsub = !strcmp(pgsub, "RW") ? SUB_NORMAL : !strcmp(pgsub, "RW_RAW") ? SUB_RAW : SUB_NONE;
    k->swap = k->type == TRK_AUDIO;
    if (tag == META_CHGD) toc->gdrom = 1;
    if (num > toc->numtrks) toc->numtrks = num;
    return 0;
}
