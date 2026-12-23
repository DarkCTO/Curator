# Disc images

Compresses disc games, and turns them back into the original images byte
for byte:

| Image | Becomes | Played by |
|---|---|---|
| `.cue` + `.bin` tracks (PlayStation, Saturn, Sega CD, PC Engine CD, 3DO, Neo Geo CD, PS2 CD...) | CHD (CD) | DuckStation, Beetle/Mednafen, Flycast, PCSX2, MAME, most RetroArch cores |
| `.gdi` + tracks (Dreamcast) | CHD (GD-ROM) | Flycast, Redream |
| `.iso` of a PSP disc, or larger than a CD (PS2 DVD...) | CHD (DVD) | PPSSPP, PCSX2 |
| `.iso` of a CD (one 2048-byte data track) | CHD (CD) | as above |
| `.iso` / `.gcm` of a GameCube or Wii disc | RVZ | Dolphin |
| `.wud` (Wii U) | WUX | Cemu |
| `.wbfs` (Wii, from a USB loader) | RVZ (of its scrubbed disc) | Dolphin |
| `.ciso` (GameCube or Wii, from Nintendont or a USB loader) | RVZ (of its scrubbed disc) | Dolphin |
| `.cso` (PSP; also a PSP `.ciso`) | CHD (DVD) | PPSSPP |
| `.zso` (PS2 or PSP) | CHD (DVD; a PS2 disc no bigger than a CD: CD) | PCSX2, PPSSPP |

And copies in the formats real consoles' loaders read, the originals
kept: WBFS (Wii: USB Loader GX, WiiFlow), CISO (GameCube and Wii:
Nintendont, USB loaders), CSO (a PSP with custom firmware) and ZSO (a PS2
with Open PS2 Loader, a PSP with ARK). See
"Consoles" below.

Run `./tui.sh` here (or `./curator` > Tools > Disc images). It works on
its own, so this folder can be copied anywhere without the rest of
Curator.

The formats are written by this tool's own code (`src/chdtool`,
`src/rvztool`, `src/wuxtool`, `src/wbfstool`, `src/csotool`, in C), from
the formats' specifications and the reference sources (MAME's CHD code,
Dolphin's RVZ documentation and code, Cemu's WUD/WUX reader, libwbfs,
Dolphin's WBFS and CISO readers, PPSSPP's CSO reader, PCSX2's CSO/ZSO reader). It doesn't need
chdman, DolphinTool, wudcompress, wit, wbfs_file or maxcso. It needs a C compiler, `make`, and the development files of
zlib, xz (liblzma), zstd, FLAC, LZ4 and OpenSSL. `disc.sh` builds the programs into `bin/` the first time (and again when the
sources change).

## Safety

- The new file is written as `<name>.part` and renamed only when it is
  complete.
- It is then read back, and each track's size, CRC32 and SHA-1 (a
  GameCube, Wii or Wii U image's: the whole disc's) is compared with the
  original's. Only when they all match is the original deleted.
  `--keep` (or Setup > Keep the originals) never deletes it.
- A file that is already there is never overwritten: that image is
  skipped.
- Decompressing works the same way: the compressed file is deleted only
  once what came out matches it.

## CHD

CHD v5, as `chdman` makes it, which every emulator reading CHD can read:

- CDs: 2448-byte frames (2352 bytes of sector + 96 of subcode), 8 frames a
  hunk, the CD codecs `cdlz` (LZMA), `cdzl` (Deflate) and `cdfl` (FLAC, for
  audio) per hunk, whichever is smallest. A data sector's sync, header and
  ECC are dropped when they can be made again (and are made again on
  reading), as chdman does. The track list is in CHD's `CHT2` metadata
  (`CHGD` for a GD-ROM).
- DVDs: 2048-byte sectors, 4096-byte hunks, `lzma` and `zlib`.
- A hunk that repeats an earlier one is stored once.
- `cdzs`, `zstd`, `huff` and `flac` are also written and read (`-c`).
  Compressing uses every core.

A CHD's overall SHA-1 (its identity, which ROM managers check) comes from
the image's data and the track metadata, not from the compression. Both
are written as chdman writes them, so the same image should give the same
SHA-1. That hasn't been compared with chdman's own output yet; the CHDs
were checked with libchdr (the CHD reader emulators use), which read
every hunk of every kind and codec back right.

A CD's `.cue` comes back in Redump's layout: one `.bin` per track,
`<name> (Track N).bin` (just `<name>.bin` for one track), with `INDEX 00`
pregaps. A disc that was one `.bin` for all its tracks comes back split
per track. Each track is byte for byte the same, and so is the CHD made
from it. A CHD made from a CD `.iso` goes back to the `.iso`.

## RVZ

Dolphin's RVZ, Zstandard level 5, 128 KiB chunks (Dolphin's defaults):

- The disc's padding ("junk" data, which Nintendo's mastering fills from
  a pseudo-random generator) is stored as the generator's seed, a few
  bytes.
- A Wii disc's partitions are decrypted before compressing, and their
  hash tables are made again on reading; RVZ stores only what can't be
  worked out.
- The RVZ holds the partitions' keys, so decompressing needs nothing
  else.

The RVZ code follows Dolphin's format documentation and source; it hasn't
been opened in Dolphin itself yet (the tests round-trip synthetic discs).

**Compressing a Wii image needs the Wii common key**: 16 bytes, which
isn't included (it's Nintendo's). Put it in
`~/.config/curator/wii-keys.bin` (Setup > Wii common key copies it
there), or give its path in `CURATOR_WII_KEYS`. The file can be the raw
16 bytes, or a text keys file with a line `common_key = <32 hex
digits>`. A wrong key is caught before anything is written.

## WUX

wudcompress's format, which Cemu reads directly: the disc in 32 KiB
sectors, each distinct sector stored once, plus a table of which stored
sector each one is. A Wii U disc is encrypted, so only the empty and
repeated sectors go: how much a 25 GB `.wud` shrinks depends on how full
the disc is. That's all there is to it, so it needs no keys and turns back
into the exact `.wud`. WUX carries no checksums: `verify` checks its
structure and reads it all through, and a conversion is checked by the
whole disc's SHA-1, as for the others. (Cemu still needs the disc's key in
its `keys.txt` to play a `.wud` or `.wux`. Cemu's newer `.wua` holds
installed titles rather than the disc, so a disc can't come back from one.)

## Consoles: WBFS, CISO, CSO

### WBFS

The format of USB loaders on a Wii: one disc in a file (or in pieces of
4 GiB, `x.wbfs`, `x.wbf1`..., for a FAT32 drive), in blocks of 2 MiB, of
which only the ones the game uses are kept. Most Wii games fill only part of
the disc, so a WBFS is usually smaller than the 4.4 GB image, often by
gigabytes. The used blocks
are found the way libwbfs (the loaders' own library) finds them: the disc
header and partition table, each partition's ticket, TMD, certificates
and hash table, and the clusters holding its boot block, apploader,
`main.dol`, file table and files. Finding the files means decrypting the
partition, so **making a WBFS needs the Wii common key** (as for RVZ).

A WBFS isn't the whole disc: the blocks left out come back as zeros. Such
a "scrubbed" disc plays the same, but it isn't Redump's image, and the
original can't be made again from it. So:

- `disc.sh wbfs` (menu: Consoles > WBFS) makes a `.wbfs` from each Wii
  `.iso` or `.rvz` and always
  keeps the original. Every kept block is read back and compared with
  the disc before the file is kept. `--split` makes FAT32-sized pieces.
- `disc.sh compress` turns a `.wbfs` you have (from a loader's drive) into
  an RVZ of its scrubbed disc: smaller, and what Dolphin prefers. The
  RVZ is checked against the WBFS's disc (size, CRC32, MD5 and SHA-1) and
  the WBFS (all its pieces) deleted only then. `decompress` turns a
  `.wbfs` into its scrubbed `.iso` the same way. Neither needs a key.
- In a scrubbed disc's RVZ some hash groups can't match the disc's hash
  table, because their blocks are zeros. `verify` counts those as
  scrubbed, not damaged (only a group with zeroed 32 KiB blocks can be
  one).
- An extracted disc is a single-layer one (4,699,979,776 bytes) unless
  blocks lie past that, then a dual-layer one (8,511,160,320), as wit
  does; a WBFS doesn't record which.

### CISO (GameCube and Wii)

A "compact ISO": a 32 KiB header holding the block size (2 MiB here) and
a byte per block saying whether it's kept, then the kept blocks. It's
what Nintendont and USB loaders use for GameCube games, and Dolphin reads
it. Like WBFS it keeps only the blocks the game uses (the same ones, for
a Wii disc; for a GameCube disc its header, apploader, `main.dol`, file
table and files, which needs no key: GameCube discs aren't encrypted), so
it's a scrubbed disc too:

- `disc.sh ciso` (Consoles > CISO) makes a `.ciso` from each GameCube or
  Wii `.iso`/`.gcm`/`.rvz`, keeping the original. A Wii disc needs the Wii
  common key.
- `disc.sh compress` turns a `.ciso` into an RVZ of its scrubbed disc,
  `decompress` into its `.iso` (a GameCube one is a full GameCube disc,
  1,459,978,240 bytes), each checked as for WBFS. No key needed.
- CISO carries no checksums: `verify` checks its block map and size and
  reads it all through.

### CSO (PSP)

The PSP's compressed ISO (version 1, as PPSSPP and custom firmware read
it; its magic word is "CISO" too, so a PSP `.ciso` is recognized as one):
2 KiB frames, each Deflate-compressed, or stored when that isn't
smaller, and an index of where each starts. It's lossless.

- `disc.sh cso` (Consoles > CSO) makes a `.cso` from each PSP `.iso` (or
  DVD `.chd`), keeping the original; the `.cso` is checked against it.
- `disc.sh compress` turns a `.cso` into a CHD (DVD), which PPSSPP plays
  and which is smaller (LZMA); `decompress` into the exact `.iso`. Both
  are checked against the CSO's disc before it's deleted.
- CSO carries no checksums either. `verify` decompresses every frame:
  damage in a compressed frame shows, damage in a stored one can't.

### ZSO (PS2 and PSP)

CSO's layout with "ZISO" first and LZ4 blocks instead of Deflate (as
maxcso writes it and PCSX2 reads it). LZ4 decompresses several times faster,
which is what a PS2 reading from USB or SMB with Open PS2 Loader needs; the
file is a little bigger than a CSO. Lossless.

- `disc.sh zso` (Consoles > ZSO) makes a `.zso` from each PS2 or PSP
  `.iso` (or `.chd`), keeping the original; the `.zso` is checked against
  it. A PS2 disc is told from a PS1 one by its `SYSTEM.CNF` (`BOOT2`). A
  PS2 CD has to be one 2048-byte data track: a CD CHD of `.cue`/`.bin`
  (MODE2) tracks is skipped.
- `disc.sh compress` turns a `.zso` into a CHD (DVD, or CD for a PS2 disc
  no bigger than a CD; `--cd`/`--dvd` decide); `decompress` into the
  exact `.iso`. `verify` decompresses every frame, as for CSO.

NKit images (`.nkit.iso`) are skipped: they are not the real disc. Restore
them with NKit first.

## Scripts

| Script | What it does |
|---|---|
| `disc.sh compress [-n] [--keep] [--cd\|--dvd] [-j <threads>] <file-or-folder>...` | Compresses every image given or found in the folders (subfolders too). A track a `.cue`/`.gdi` names isn't treated as an image of its own. `--cd`/`--dvd` decides every non-GameCube/Wii `.iso` (PS2 discs can be either: Redump's list says which). `-n` only says what it would do. |
| `disc.sh decompress [-n] [--keep] <file-or-folder>...` | `.chd`/`.rvz`/`.wux`/`.cso`/`.zso` back to `.cue`+`.bin`, `.gdi`+tracks, `.iso` or `.wud`; a `.wbfs`/`.ciso` to its scrubbed `.iso`. |
| `disc.sh wbfs [-n] [--split] <file-or-folder>...` | Wii `.iso`/`.rvz` to `.wbfs` next to it, for a USB loader; the original is kept. GameCube discs are skipped (WBFS is for Wii discs). |
| `disc.sh ciso [-n] <file-or-folder>...` | GameCube/Wii `.iso`/`.gcm`/`.rvz` to `.ciso` next to it; the original is kept. |
| `disc.sh cso [-n] [-j <threads>] <file-or-folder>...` | PSP `.iso`/`.chd` to `.cso` next to it; the original is kept. Other discs are skipped. |
| `disc.sh zso [-n] [-j <threads>] <file-or-folder>...` | PS2 and PSP `.iso`/`.chd` to `.zso` next to it; the original is kept. Other discs are skipped. |
| `disc.sh verify <file-or-folder>...` | Reads each `.chd`/`.rvz`/`.wux`/`.wbfs`/`.ciso`/`.cso`/`.zso` all through and checks every checksum it carries (each hunk's CRC and the CHD's SHA-1s; RVZ's hashes and Zstandard checksums; a WUX, WBFS or CISO has none, so its structure: sizes, pieces, block table; a CSO's or ZSO's frames must decompress). |
| `disc.sh info <file>` | What an image holds: for a CHD its kind, size, codecs, SHA-1s and tracks; for an RVZ or GameCube/Wii `.iso` the game ID, title, disc, revision and sizes; for a `.wbfs`/`.ciso` the game, its blocks and pieces; for a `.cso`/`.zso` its sizes, frames and the PSP or PS2 volume ID; for a `.wud`/`.wux` the product code, sizes and stored sectors; for a `.cue`/`.gdi` its tracks' checksums. |
| `bin/chdtool` | `create-cd`, `create-dvd`, `extract`, `info`, `verify` and `hash` (each track's size, CRC32 and SHA-1, as a `.bin` of it would have them, for an image or a CHD alike). |
| `bin/wuxtool` | `compress`, `decompress`, `info` (Wii U product code, sizes, stored sectors), `verify` and `hash` (the disc's size, CRC32, MD5 and SHA-1, for a `.wud` or a WUX alike). |
| `bin/wbfstool` | `create` (`--split`), `create-ciso`, `extract`, `info`, `verify` and `hash` (the disc's size, CRC32, MD5 and SHA-1, for a `.wbfs`, `.ciso` or `.iso` alike). It shares rvztool's Wii code (`src/rvztool/wii.c`). |
| `bin/csotool` | `compress` (`-j` threads, `-b` frame size; a `.zso` output makes a ZSO), `decompress`, `info`, `verify` and `hash` (as wbfstool's, for a `.cso`, `.zso` or `.iso` alike). |
| `bin/rvztool` | `compress`, `decompress`, `info`, `verify` and `hash` (the disc's size, CRC32, MD5 and SHA-1, for an `.iso` or an RVZ alike). |
| `tui.sh` | The menu. **Compress** and **Decompress** take a folder or one image and preview what they'll do first; **Consoles** (WBFS in one file or FAT32 pieces, CISO, CSO, ZSO); **Verify**, **Info**, and **Setup** (games folder, keep the originals, the Wii key, logs). Logs go to `tools/disc-images/logs/`. |

## Tests

```
bash tests/chd_test.sh   # chdtool and disc.sh: every codec, CD/GD-ROM/DVD round trips, damage, the safety rules
bash tests/rvz_test.sh   # rvztool: GameCube and Wii round trips, chunk sizes, threads, damage, keys
bash tests/wux_test.sh   # wuxtool and disc.sh: Wii U round trips, checked by a reader written from Cemu's
bash tests/wbfs_test.sh  # wbfstool and disc.sh: WBFS and CISO, which blocks are kept, pieces, Dolphin's reading, scrubbed RVZ (about a minute)
bash tests/cso_test.sh   # csotool and disc.sh: CSO round trips, frame sizes, threads, damage, checked by a reader written from PPSSPP's
bash tests/zso_test.sh   # csotool and disc.sh: ZSO round trips, PS2/PS1/PSP discs, CD/DVD CHDs, checked by a reader (and LZ4 decoder) written from PCSX2's
```

They make their own discs: `tests/mkcd.py` writes CD, GD-ROM and DVD
images with real sector headers, EDC and ECC (its own implementation, so it
also checks chdtool's), and `tests/mkdisc.c` writes GameCube and Wii
images with junk data, encrypted partitions, hash tables and a made-up
key. No game data, and no real keys.

## Not handled

- CHDs of hard disks and LaserDiscs (MAME's arcade and computer games),
  and CHDs that need a parent CHD.
- Multi-session CDs (CD-Extra, some PC discs): the `.cue` of one is
  refused.
- WIA and NKit images, and CSO version 2 (rare; PPSSPP doesn't read it
  either). A WIA can be turned into an `.iso` with Dolphin
  first.
- Restoring a scrubbed disc (from a WBFS or CISO) to the original: the left-out
  padding would have to be made again, as NKit does.
