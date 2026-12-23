/* rvztool - GameCube and Wii disc images <-> RVZ.
 *
 *   rvztool compress [-l <zstd level>] [-c <chunk size>] [-j <threads>] [--keys <file>] <in.iso> <out.rvz>
 *   rvztool decompress <in.rvz> <out.iso>
 *   rvztool info <file>
 *   rvztool verify <in.rvz>
 *   rvztool hash <file>
 *
 * Output goes to <out>.part and is renamed when complete. Machine-readable
 * output is key<TAB>value lines; errors go to stderr with exit status 1. */
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <openssl/evp.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

static void usage(void)
{
    fputs("Usage: rvztool compress [-l <zstd level, 5>] [-c <chunk size, 128K>] [-j <threads>] [--keys <file>] <in.iso> <out.rvz>\n"
          "       rvztool decompress <in.rvz> <out.iso>\n"
          "       rvztool info <file>\n"
          "       rvztool verify <in.rvz>\n"
          "       rvztool hash <file>\n"
          "GameCube and Wii disc images. A Wii disc's title keys are read with the Wii\n"
          "common key from --keys, $CURATOR_WII_KEYS or ~/.config/curator/wii-keys.bin\n"
          "(compressing only; an RVZ file carries what it needs).\n",
          stderr);
    exit(2);
}

static long parse_size(const char *s)
{
    char *end;
    double v = strtod(s, &end);
    if (end == s) usage();
    switch (*end) {
    case 'k': case 'K': v *= 1024; break;
    case 'm': case 'M': v *= 1024 * 1024; break;
    case 0: break;
    default: usage();
    }
    return (long)v;
}

static void sink_init(sink_t *k, int fd, int hashing)
{
    memset(k, 0, sizeof *k);
    k->fd = fd;
    k->hashing = hashing;
    if (hashing) {
        k->crc = (u32)crc32(0, NULL, 0);
        k->md5 = EVP_MD_CTX_new();
        k->sha = EVP_MD_CTX_new();
        EVP_DigestInit_ex(k->md5, EVP_md5(), NULL);
        EVP_DigestInit_ex(k->sha, EVP_sha1(), NULL);
    }
}

static void sink_print(sink_t *k)
{
    u8 m[16], s[20];
    unsigned ml, sl;
    EVP_DigestFinal_ex(k->md5, m, &ml);
    EVP_DigestFinal_ex(k->sha, s, &sl);
    EVP_MD_CTX_free(k->md5);
    EVP_MD_CTX_free(k->sha);
    printf("size\t%llu\ncrc32\t%08x\nmd5\t", (unsigned long long)k->pos, k->crc);
    for (int i = 0; i < 16; i++) printf("%02x", m[i]);
    printf("\nsha1\t");
    for (int i = 0; i < 20; i++) printf("%02x", s[i]);
    printf("\n");
}

int main(int argc, char **argv)
{
    if (argc < 2) usage();
    const char *cmd = argv[1];
    if (!strcmp(cmd, "compress")) {
        compress_opts_t o = {.level = 5, .chunk = 128 * 1024, .threads = 0, .keys = NULL};
        long n = sysconf(_SC_NPROCESSORS_ONLN);
        o.threads = n > 0 ? (int)n : 1;
        int i = 2;
        for (; i < argc && argv[i][0] == '-' && argv[i][1]; i++) {
            if (!strcmp(argv[i], "-l") && i + 1 < argc) o.level = atoi(argv[++i]);
            else if (!strcmp(argv[i], "-c") && i + 1 < argc) o.chunk = (int)parse_size(argv[++i]);
            else if (!strcmp(argv[i], "-j") && i + 1 < argc) o.threads = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--keys") && i + 1 < argc) o.keys = argv[++i];
            else usage();
        }
        if (argc - i != 2) usage();
        if (o.level < -22 || o.level > 22) die("zstd level must be from -22 to 22");
        if (o.threads < 1) o.threads = 1;
        if (is_rvz(argv[i])) die("%s is already RVZ/WIA", argv[i]);
        return rvz_compress(argv[i], argv[i + 1], &o);
    }
    if (!strcmp(cmd, "decompress")) {
        int i = 2;
        if (i + 1 < argc && !strcmp(argv[i], "--keys")) i += 2; /* accepted, not needed */
        if (argc - i != 2) usage();
        const char *out = argv[i + 1];
        char *part = xmalloc(strlen(out) + 6);
        sprintf(part, "%s.part", out);
        int fd = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) die("can't create %s: %s", part, strerror(errno));
        sink_t k;
        sink_init(&k, fd, 0);
        int bad = 0;
        rvz_decode(argv[i], &k, &bad);
        if (bad) {
            unlink(part);
            die("%s: %d Wii hash group(s) don't match the partition's H3 table (damaged file?)", argv[i], bad);
        }
        if (fsync(fd) != 0 || close(fd) != 0) die("can't write %s: %s", part, strerror(errno));
        if (rename(part, out) != 0) die("can't rename %s: %s", part, strerror(errno));
        free(part);
        return 0;
    }
    if (!strcmp(cmd, "info")) {
        if (argc != 3) usage();
        return rvz_info(argv[2]);
    }
    if (!strcmp(cmd, "verify")) {
        if (argc != 3) usage();
        if (!is_rvz(argv[2])) die("%s isn't an RVZ/WIA file", argv[2]);
        sink_t k;
        sink_init(&k, -1, 0);
        int bad = 0;
        rvz_decode(argv[2], &k, &bad);
        if (bad) die("%s: %d Wii hash group(s) don't match the partition's H3 table", argv[2], bad);
        if (rvz_scrubbed_groups) printf("scrubbed_groups\t%u\n", rvz_scrubbed_groups);
        printf("verify\tok\n");
        return 0;
    }
    if (!strcmp(cmd, "hash")) {
        if (argc != 3) usage();
        sink_t k;
        sink_init(&k, -1, 1);
        if (is_rvz(argv[2])) {
            int bad = 0;
            rvz_decode(argv[2], &k, &bad);
            if (bad) die("%s: %d Wii hash group(s) don't match the partition's H3 table", argv[2], bad);
        } else {
            int fd = open(argv[2], O_RDONLY);
            if (fd < 0) die("can't open %s: %s", argv[2], strerror(errno));
            u8 *b = xmalloc(1 << 22);
            for (;;) {
                ssize_t r = read(fd, b, 1 << 22);
                if (r < 0 && errno == EINTR) continue;
                if (r < 0) die("can't read %s: %s", argv[2], strerror(errno));
                if (r == 0) break;
                k.crc = (u32)crc32(k.crc, b, (uInt)r);
                EVP_DigestUpdate(k.md5, b, (size_t)r);
                EVP_DigestUpdate(k.sha, b, (size_t)r);
                k.pos += (u64)r;
            }
            free(b);
            close(fd);
        }
        sink_print(&k);
        return 0;
    }
    usage();
}
