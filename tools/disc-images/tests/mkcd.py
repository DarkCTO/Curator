#!/usr/bin/env python3
"""Synthetic disc images for the tests (no game data): CD sectors with real
sync, headers, EDC and ECC (written here from the CD-ROM standard, apart
from chdtool's own code), audio tracks, and cue/gdi/iso layouts.

  mkcd.py <kind> <dir> <seed>
  kinds: redump (MODE2/2352 data + 2 audio tracks, one bin per track, INDEX 00 pregaps)
         single (MODE1/2352 + audio in one bin, PREGAP command)
         iso    (MODE1/2048 .iso)
         dvd    (2048-byte-sector image, 6 MB, with repeated blocks)
         gdi    (Dreamcast .gdi: data, audio, high-density data at LBA 45000)
"""
import math, os, random, struct, sys

ecc_f = [0] * 256
ecc_b = [0] * 256
for i in range(256):
    j = ((i << 1) ^ (0x11d if i & 0x80 else 0)) & 0xff
    ecc_f[i] = j
    ecc_b[i ^ j] = i
edc_t = []
for i in range(256):
    e = i
    for _ in range(8):
        e = (e >> 1) ^ (0xD8018001 if e & 1 else 0)
    edc_t.append(e)

def edc(data):
    e = 0
    for b in data:
        e = (e >> 8) ^ edc_t[(e ^ b) & 0xff]
    return e

def ecc_block(src, major_count, minor_count, major_mult, minor_inc):
    size = major_count * minor_count
    out = bytearray(2 * major_count)
    for major in range(major_count):
        index = (major >> 1) * major_mult + (major & 1)
        a = b = 0
        for _ in range(minor_count):
            t = src[index]
            index += minor_inc
            if index >= size:
                index -= size
            a ^= t; b ^= t; a = ecc_f[a]
        a = ecc_b[ecc_f[a] ^ b]
        out[major] = a
        out[major + major_count] = a ^ b
    return out

SYNC = bytes([0] + [0xff] * 10 + [0])

def bcd(n): return ((n // 10) << 4) | (n % 10)

def header(lba, mode):
    a = lba + 150
    return bytes([bcd(a // 4500), bcd((a // 75) % 60), bcd(a % 75), mode])

def ecc_fill(s, zero_header):
    src = bytearray(s[12:])
    if zero_header:
        src[0:4] = b"\0\0\0\0"
    p = ecc_block(src, 86, 24, 2, 86)
    s[0x81C:0x81C + 172] = p
    src[0x81C - 12:0x81C - 12 + 172] = p
    q = ecc_block(src, 52, 43, 86, 88)
    s[0x8C8:0x8C8 + 104] = q

def mode1(lba, data):
    s = bytearray(2352)
    s[0:12] = SYNC; s[12:16] = header(lba, 1); s[16:16 + 2048] = data
    struct.pack_into("<I", s, 0x810, edc(s[0:0x810]))
    ecc_fill(s, False)
    return bytes(s)

def mode2_form1(lba, data):
    s = bytearray(2352)
    s[0:12] = SYNC; s[12:16] = header(lba, 2)
    s[16:20] = s[20:24] = bytes([0, 0, 8, 0])
    s[24:24 + 2048] = data
    struct.pack_into("<I", s, 0x818, edc(s[16:0x818]))
    ecc_fill(s, True)
    return bytes(s)

def mode2_form2(lba, data):
    s = bytearray(2352)
    s[0:12] = SYNC; s[12:16] = header(lba, 2)
    s[16:20] = s[20:24] = bytes([0, 0, 0x20, 0])
    s[24:24 + 2324] = data[:2324]
    struct.pack_into("<I", s, 0x92C, edc(s[16:0x92C]))
    return bytes(s)

def userdata(rnd, lba):
    # compressible but varied: text-like blocks, some zero sectors, some random
    k = lba % 7
    if k == 0:
        return bytes(2048)
    if k == 1:
        return bytes(rnd.getrandbits(8) for _ in range(2048))
    line = ("SECTOR %08d " % lba).encode() * 200
    return line[:2048]

def audio(rnd, frames, freq):
    out = bytearray()
    ph = rnd.random()
    for i in range(frames * 588):
        v = int(12000 * math.sin(2 * math.pi * (freq * i / 44100 + ph))) + rnd.randint(-40, 40)
        out += struct.pack("<hh", v, -v // 2)
    return bytes(out)

def w(path, data):
    with open(path, "wb") as f:
        f.write(data)

def main():
    kind, d, seed = sys.argv[1], sys.argv[2], int(sys.argv[3])
    rnd = random.Random(seed)
    os.makedirs(d, exist_ok=True)
    if kind == "redump":
        n1 = 301
        t1 = b"".join(mode2_form2(l, bytes(rnd.getrandbits(8) for _ in range(2324))) if l % 50 == 49 else mode2_form1(l, userdata(rnd, l)) for l in range(n1))
        w(f"{d}/Test Disc (Track 1).bin", t1)
        w(f"{d}/Test Disc (Track 2).bin", bytes(150 * 2352) + audio(rnd, 203, 440))
        w(f"{d}/Test Disc (Track 3).bin", bytes(75 * 2352) + audio(rnd, 97, 660))
        with open(f"{d}/Test Disc.cue", "w") as f:
            f.write('FILE "Test Disc (Track 1).bin" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n')
            f.write('FILE "Test Disc (Track 2).bin" BINARY\n  TRACK 02 AUDIO\n    INDEX 00 00:00:00\n    INDEX 01 00:02:00\n')
            f.write('FILE "Test Disc (Track 3).bin" BINARY\n  TRACK 03 AUDIO\n    INDEX 00 00:00:00\n    INDEX 01 00:01:00\n')
    elif kind == "single":
        n1 = 250
        t1 = b"".join(mode1(l, userdata(rnd, l)) for l in range(n1))
        a = audio(rnd, 131, 523)
        w(f"{d}/Single.bin", t1 + a)
        with open(f"{d}/Single.cue", "w") as f:
            f.write('FILE "Single.bin" BINARY\n  TRACK 01 MODE1/2352\n    INDEX 01 00:00:00\n')
            f.write('  TRACK 02 AUDIO\n    PREGAP 00:02:00\n    INDEX 01 %02d:%02d:%02d\n' % (n1 // 4500, (n1 // 75) % 60, n1 % 75))
    elif kind == "iso":
        w(f"{d}/Plain.iso", b"".join(userdata(rnd, l) for l in range(333)))
    elif kind == "dvd":
        blocks = [bytes(rnd.getrandbits(8) for _ in range(2048)) for _ in range(16)]
        w(f"{d}/Dvd.iso", b"".join(blocks[rnd.randrange(16)] if l % 3 else userdata(rnd, l) for l in range(3072)))
    elif kind == "gdi":
        t1 = b"".join(mode1(l, userdata(rnd, l)) for l in range(300))
        w(f"{d}/track01.bin", t1)
        w(f"{d}/track02.raw", audio(rnd, 160, 330))
        t3 = b"".join(mode1(45000 + l, userdata(rnd, l)) for l in range(410))
        w(f"{d}/track03.bin", t3)
        with open(f"{d}/Dream.gdi", "w") as f:
            f.write("3\n1 0 4 2352 track01.bin 0\n2 450 0 2352 track02.raw 0\n3 45000 4 2352 track03.bin 0\n")
    else:
        sys.exit("unknown kind " + kind)

main()
