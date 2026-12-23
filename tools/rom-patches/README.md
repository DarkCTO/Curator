# ROM patches

Applies IPS, UPS and BPS patches: fan translations, hacks and bug fixes.
It also tells what a patch is for, finds that ROM in your games folder, and
makes patches. The ROM is never changed: the patched copy goes next to it,
as `<ROM's name> [<patch's name>].<ext>`, and nothing is overwritten.

Run `./tui.sh` here (or `./curator` > Tools > ROM patches). It works on its
own, so this folder can be copied anywhere without the rest of Curator.
It needs Perl, with nothing beyond its standard modules.

## The formats

| Format | Checks | Notes |
|---|---|---|
| IPS | none | The oldest and most common. It can't tell which ROM it's for, so a wrong ROM (another region or revision, or one with or without a header) is patched anyway, usually into something broken. The patch's readme names the ROM. Up to 16 MiB. |
| UPS | the ROM's and the result's size and CRC32 | It also undoes itself: given the patched ROM, it gives back the original. |
| BPS | the ROM's and the result's size and CRC32 | The one to use today: any size, small patches, and metadata. |

With UPS and BPS, a ROM that isn't the one the patch is for is refused, and
the result is checked against the checksum the patch promises.

A ROM may carry a header that the patch's ROM doesn't have. When a UPS or
BPS patch is for the ROM without that header, it's patched without it:

- A copier's 512 bytes (SNES, PC Engine...) stay off. No-Intro's ROMs don't
  have them, and emulators don't need them.
- An iNES header (NES) is put back on, since emulators need it.

For an IPS patch made for a headerless ROM, `--unheadered` takes a 512-byte
copier header off first.

`info` and `find` can name the ROM a UPS/BPS patch is for: they look its
checksum up in the No-Intro lists the NES, SNES and Cartridges tools
installed ("For: ... - Chrono Trigger (USA) (No-Intro)"). `find` looks
through your games folder by checksum. It reads loose ROMs, ROMs inside
`.zip` archives (from their listing, without unpacking them), `.7z`
archives when `7z` is installed, and ROMs behind a header.

## Patches in archives

Patches usually come zipped, often with a readme. A `.zip` or `.7z`
holding one patch can be given as it is. When an archive holds several
(one per ROM version, or headered and unheadered ones), name the one to
use as `pack.zip#Patch (Headerless).bps`; the menu asks. A ROM inside an
archive works the same way.

## Scripts

| Script | What it does |
|---|---|
| `patch.sh apply [-o <out>] [--unheadered] <rom> <patch>...` | Patches a copy of the ROM. Several patches are applied in turn (a translation, then its addendum). Exit status 2: not the ROM the patch is for. 3: a broken patch. |
| `patch.sh info <patch>` | The format, the ROM it's for (size, CRC32, No-Intro name), what it makes, its metadata. |
| `patch.sh find <patch> <folder>...` | Where that ROM is: loose, in archives, or behind a header. |
| `patch.sh create <original> <modified> <out.bps>` | Makes a patch (`.ips`, `.ups` or `.bps` by the name). It is applied once to check that it gives the modified file back before it's kept. BPS patches are made "linear": unchanged stretches are read from the ROM, the rest is in the patch. |
| `patch.sh batch [-n] [--roms <folder>]... [--out-dir <dir>] <patch-or-folder>...` | Applies every patch found (folders are searched, zips included), each to the ROM it's for. `-n` only says what would be done. See below. |
| `lib/patch.pl` | The patcher itself, written from the format specifications: `info`, `apply`, `create`. |
| `lib/romhash.pl` | Lists the ROMs in folders and zips with size, CRC32, SHA-1 and MD5, also without a copier or iNES header. Zip members are listed from the zip's own directory, unpacked only when a hash beyond CRC32 is needed. |
| `tui.sh` | The menu. **Apply** picks a patch and, for UPS/BPS, finds its ROM in your games folder; you pick the ROM for an IPS. **Info**, **Find**, **Create**, **Batch** (previewed first), and **Setup** (games folder, patches folder, logs). Logs go to `tools/rom-patches/logs/`. |

## Batch

`patch.sh batch` matches each patch to its ROM by checksum, so a folder of
downloads can be applied in one go:

- **UPS and BPS** patches carry the source ROM's size and CRC32.
- **IPS** patches carry nothing, so the readme next to them is read (in
  the same zip, or a `.txt`/`.nfo` of the same name). romhacking.net
  readmes have a "ROM / ISO Information" block: its SHA-1, CRC32 or MD5,
  or its "Database match" No-Intro name (looked up in the installed
  No-Intro lists), names the ROM.
- The games folder (or `--roms`) is listed once. Only ROMs of a size some
  patch wants are read; a hash without a size reads every ROM up to
  256 MB, which takes about half a minute for a large collection.
- A ROM with a copier header is patched without it when the checksum is
  for the headerless ROM. An IPS for an iNES ROM without its header is
  skipped: patch it by hand.
- Skipped, with the reason: an IPS with no readme naming its ROM, and a
  zip of several IPS variants (choose one with `apply`). Addenda that must
  follow a main patch also need `apply`, which takes several patches.
- The copy is named `<ROM> [<patch>].<ext>` next to the ROM (or in
  `--out-dir`). One that's already there is left alone, so a second run
  does nothing new.

A patched ROM in a system folder shows up in Curator's Games screen and in
ES-DE like any other. To No-Intro it's an unknown dump, which is right for
a hack or translation.

## Tests

`bash tests/patch_test.sh` uses random bytes and patches made in the test,
so there's no game data. It covers:

- making and applying all three formats, for files that grow and shrink
- IPS run records, the cut-length extension, and a change at offset
  0x454F46 (which reads as "EOF")
- UPS undoing itself
- the wrong ROM and damaged patches refused
- a BPS patch built by hand from the spec, using source copy and an
  overlapping target copy
- zips, packs of patches, and headers (copier and iNES)
- batch: UPS/BPS checksums, romhacking.net readme hashes and Database
  match names, zipped ROMs, headers, skips, `--out-dir`, a second run
- `info` naming the game from a No-Intro index
- `find` in loose files, zips, and ROMs behind a header
- nothing ever overwritten
