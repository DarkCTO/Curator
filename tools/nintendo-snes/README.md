# SNES

Super Nintendo games for Curator: each ROM verified against the No-Intro
list, its cartridge header read and its checksum checked, and the file
named properly. Works on loose ROMs (`.sfc`, `.smc`, `.swc`, `.fig`, `.bs`)
and on `.zip` archives (`.7z` too when `7z` is installed), anywhere in your
games folder.

Run `./tui.sh` here (or `./curator` > Tools > SNES). It works on its own,
so this folder can be copied anywhere without the rest of Curator.

## The No-Intro list

[No-Intro](https://no-intro.org) lists every known good dump of each
cartridge with its checksums. `snes-dat.sh update` downloads the SNES list
from [libretro-database](https://github.com/libretro/libretro-database)
(the No-Intro DAT in clrmamepro format, kept up to date there);
`snes-dat.sh import <file.dat>` uses one you downloaded yourself, e.g. from
[DAT-o-MATIC](https://datomatic.no-intro.org). It's kept in
`~/.local/share/curator/nintendo-snes/` with an index built from it, never
in Curator's folder.

The newest list is fetched by itself before games are verified: the scan,
check and rename scripts (so Verify, Browse, Rename, Curator's Games
screen and ES-DE's ROM sync) first ask libretro-database whether the list
changed, at most once every 10 minutes. The list is downloaded only when
it changed (the server's ETag is kept), so the check costs one small
request. Offline, the installed list is used and the scripts say so. A
list you imported yourself is kept until you run `snes-dat.sh update`.
`SNES_DAT_AUTO=0` turns the check off.

No-Intro lists the cartridge's data as it is (`.sfc`). Many older dumps
carry a 512-byte header from a copier (Super Magicom, Super Wild Card...)
in front of it; a file whose size is 512 bytes past a whole number of KiB
has one, and is matched without it:

| Result | Meaning |
|---|---|
| verified | the file is No-Intro's dump, byte for byte |
| copier header | the game data is right, behind a copier header (emulators skip it; No-Intro's dump has none) |
| unknown | not in the list: a hack, translation, homebrew, bad dump, overdump, or newer than the list |

## Zips and game folders

**Compress** (`snes-compress.sh`) makes each ROM's zip the one a clean
No-Intro set has. That's a **TorrentZip** holding just the ROM, under
No-Intro's file name for a verified dump. TorrentZip always makes the same
zip of the same ROM, byte for byte, so the zip itself matches everyone
else's. A loose ROM is zipped. A zip that isn't like that is made again:
one that isn't a TorrentZip, that holds other files (such as a download
site's note), or whose ROM is named differently. What it leaves out is
listed. Each new zip is read back and its CRC32 checked before the old file
is removed, and nothing is overwritten. No-Intro lists the ROM's checksums, not the zip's,
so for a dump in the list the ROM is read back out of the new zip and its
size, CRC32, MD5, SHA-1 and name must be the list's. Otherwise the new zip
is thrown away and the old file kept. `--check` (the menu's **Zips**)
reports how each zip and loose ROM stands, changing nothing: ok (a
TorrentZip holding just the ROM, which matches the list), to fix, not
matching the list, or not in it. `--level <1-9>` makes a plain zip at that
level instead, which won't match No-Intro sets. **Decompress**
(`snes-decompress.sh`) turns zips holding one ROM back into loose ROMs,
checked the same way.

The zips are written by `lib/romzip.pl`, which uses only Perl and its
standard modules. Perl's `Compress::Raw::Zlib` carries the classic zlib
that TorrentZip's output is defined by. A system zlib may be zlib-ng
(CachyOS ships it), which compresses differently, so tools built on it
can't make matching TorrentZips.

**Group** (`snes-group.sh`) puts the regional versions and revisions of a
game into one folder. No-Intro's Parent/Clone list says which dumps are
the same game: "Super Mario World - Super Mario Bros. 4 (Japan)" and "Super Mario World (USA)" are the same game, so both go into `snes/Super Mario World/`. The folder is named after the game's USA release,
else World, else Europe, else the parent. By default only games you have
two or more files of are grouped (`--all`: every known game), and only
files directly in the folder are moved. **Ungroup** (`snes-ungroup.sh`)
moves the files of such game folders back up and removes the empty
folders. It leaves other folders alone.

The Parent/Clone list is No-Intro's own (DAT-o-MATIC's "Parent/Clone XML").
libretro's copy of the No-Intro lists leaves the parent/clone links out, so
it comes from a public mirror that rebuilds DAT-o-MATIC's daily pack on
GitHub ([dantob/auto-datfile-generator](https://github.com/dantob/auto-datfile-generator)).
The pack holds every system (about 100 MB), so only the SNES DAT is read out
of it, with HTTP range requests (about 3 MB), and only when the mirror's
list shows a newer version. The list is checked to be the SNES one and to
agree with the No-Intro list in use, since the mirror is a third party.
`snes-dat.sh pc` gets it, and Group and Ungroup fetch it by themselves
first (at most every 10 minutes). It's kept next to the No-Intro list.

## Filters

Filter moves the games you don't want out of the way, into `filtered/` in
the games folder, and Unfilter puts them back: both are menu items, each
previewed first. No-Intro names carry tags, and the Filter screen lists the
tags your files have, with how many files have each: tick `Pirate`,
`Beta`, `Proto`, `Demo`, `Unl`, a region... A file goes when any of its tags
is ticked. Numbered tags count as one (`Proto` covers "(Proto 2)", `Rev`
any revision), "(v1.1)" counts as `Version`, and `[...]` tags keep their
brackets (`[b]`, `[BIOS]`). The name used is No-Intro's for a known dump,
else the file's.

"Older revisions: keep just the latest" moves the revisions you have a
newer one of: "(Rev 1)" when "(Rev 2)" of the same game and region is
there, the first release when a "(Rev 1)" is, "(v1.0)" when "(v1.10)" is.
Your ticks are remembered (Pirate, Beta, Proto, Demo, Sample, Alpha and
the latest revision are ticked the first time).

"One game, one ROM (1G1R)" keeps one version of each game, choosing it
the way [retool](https://github.com/unexpectedpanda/retool) does.

- **What is one game:** retool's hand-made clone lists
  ([retool-clonelists-metadata](https://github.com/unexpectedpanda/retool-clonelists-metadata),
  downloaded at most once a day, the clone list checked against its
  published sha256). They join a game's differently named releases
  ("Takahashi Meijin no Bouken-jima (Japan)" and "Adventure Island (USA)"),
  pirate rebrands included, and keep apart what only looks alike (Tengen's
  Tetris isn't Nintendo's). Other titles are grouped by their name up to
  the first "(". Without retool's data, No-Intro's Parent/Clone list
  groups, else the names without tags.
- **Which one is kept**, in order: a release before a pre-release (Beta,
  Proto, Demo...), a Pirate or a bad dump ("Aladdin (Europe)" over
  "Aladdin (USA) (Proto)"); the tag earliest in your preference order,
  asked next (default "USA, World, Europe, En, Japan", with the region and
  language tags your files have as a hint); the clone list's priority; the
  original before a rerelease ("Mega Man 2 (USA)" over "Mega Man 2 (USA)
  (Virtual Console)"); licensed before unlicensed; not a budget edition;
  the newest revision; retool's promoted editions before its demoted ones;
  the shortest name.

A game with none of your tags still keeps one version; copies of the kept
version stay. Tags you tick go first, then 1G1R chooses among what's left.
Your order is remembered.

A filtered file keeps its path: `Adventure Island/X.zip` becomes
`filtered/Adventure Island/X.zip` (a game folder left empty goes; Unfilter
makes it again). Why each file was filtered is kept in
`filtered/.curator-filtered.tsv`, so Unfilter can put back just one reason
(Pirate, older revision, 1G1R, by hand) or all. Nothing is overwritten: a file
whose place has been taken meanwhile stays in `filtered/`. A game's own
menu (Browse, or Curator > Games) has Filter it / Unfilter it too.

Front ends leave filtered games out: the ES-DE tool makes no entry for a
file in a folder named `filtered` below the games folder, and
`filtered/noload.txt` tells ES-DE itself to skip the folder (where it lists
a games folder as it is). Curator > Games lists them apart, under
"Filtered", to put back. Group and Ungroup leave `filtered/` alone.

## Speed

Files are read several at once (one per CPU; `CURATOR_JOBS=<n>` to
change it), and the scan remembers what each file held, by its path,
size, time and inode, in `~/.cache/curator/nintendo-snes/scan.cache`. A
scan reads only new and changed files (on a 7,000-file NES folder: 24
seconds the first time, under 4 after). Matching against the No-Intro list
is done every time, so a new list needs no new read; a changed script
starts the cache over. `CURATOR_SCAN_CACHE=0` reads every file again.
Compress, Decompress and the zip check also work on several files at
once; files that would become the same name are done one after the other,
so nothing is overwritten.

## Scripts

| Script | What it does |
|---|---|
| `snes-scan.sh` | Lists your games: `snes-scan.sh ~/ROMS`. Copies of the same game data are one game whatever their names (the id is `snes-` + the CRC32 of the data without a copier header), named from No-Intro, best copy first, with the cartridge's layout and any extra chip. `--tsv` gives one line per ROM; `--curator` Curator's scan format. |
| `snes-check.sh` | Everything about a ROM: archive, copier header, the cartridge header (title, LoROM/HiROM/ExHiROM and where the header is, SlowROM/FastROM, the chips: DSP, Super FX, SA-1, S-DD1, SPC7110, ...; ROM size against the data's, save RAM, region and TV system, version), the checksum worked out from the data (mirroring a ROM whose size isn't a power of two, like the console does) against the header's, CRC32/MD5/SHA-1 with and without the copier header, and the No-Intro game, region and file name. |
| `snes-rename.sh` | Renames files to their No-Intro names (`-n` for a dry run). An archive keeps its extension (`Game (USA).zip`); the ROM inside isn't renamed, since rewriting the archive would change its checksums. A loose ROM with a copier header keeps its own extension (`Game (USA).smc`), since it isn't No-Intro's `.sfc` byte for byte. Unknown dumps, archives holding several ROMs, and names already taken are skipped; a verified copy gets the name before other copies; nothing is overwritten. |
| `snes-compress.sh` | Zips ROMs as clean No-Intro sets have them: TorrentZip, just the ROM, No-Intro's name, each ROM checked against the list's size, CRC32, MD5 and SHA-1; rezips other zips (`-n` dry run, `--level <n>`, `--check` report). |
| `snes-decompress.sh` | Unzips zips holding one ROM (`-n` dry run). |
| `snes-group.sh` | Puts the versions of each game (No-Intro's Parent/Clone list) into one folder (`-n`, `--all`). |
| `snes-ungroup.sh` | Moves them back out (`-n`). |
| `snes-filter.sh` | Moves games into `filtered/` by tag: `snes-filter.sh --tag Pirate --tag Beta --latest ~/ROMS/snes` (`-n` dry run, `--latest` older revisions, `--one [--prefer "USA, World, Europe"]` one version of each game, `--files` by hand, `--list` the tags there). |
| `snes-unfilter.sh` | Puts them back: all, `--tag <why>` (a tag, `older revision`, `by hand`), or the given files (`-n`, `--list` the reasons). |
| `snes-dat.sh` | The No-Intro list: `update` (only downloads a changed list; `--auto` is what the other scripts run first), `status`, `import <file>`, `pc` (the Parent/Clone list). |
| `tui.sh` | The menu: Setup (games folder, No-Intro list, logs), Browse (games by title; check and rename each), Verify (report for the whole folder), Rename (preview, then rename), Compress, Decompress, Group, Ungroup, Filter, Unfilter (each previewed first). Long jobs show how far along they are (a progress bar for previews and Browse, the bottom line of the screen while a job runs: "zipping 120/1000: <file>"). Logs are saved in `tools/nintendo-snes/logs/`. |

## In Curator and ES-DE

`# curator-tool-games: yes` puts SNES games in Curator's Games screen
(`tui.sh --scan`, `--game`; in a main ROM folder, just its `snes`
subfolder). `# curator-esde-system: snes` makes this the tool for ES-DE's
`snes` system: `~/ROMs/snes` gets one link per game, to its best copy,
named after the game. Without this tool, the Other systems tool would link
the whole folder instead.

## Tests

`bash tests/romset_test.sh` (the same file in both tools) covers compress, decompress, group and ungroup. It uses synthetic ROMs, a synthetic No-Intro list and a synthetic Parent/Clone pack served from `file://`, so there's no game data. It checks the TorrentZip format with Python's zipfile (the sorting, the comment's CRC32, the fixed date and flags), that the same ROM gives the same zip, rezipping a site's zip, the round trip, refused overwrites, a Parent/Clone list that disagrees, and folders that aren't game folders.

`bash tests/snes_test.sh`: synthetic ROMs (random bytes behind hand-made
LoROM and HiROM cartridge headers with right and wrong checksums) and a
synthetic No-Intro list, so no game data: header parsing (layout, speed,
chips, sizes, region), the checksum of a mirrored 1.5 MiB ROM, copier
headers, each match result, zips, a two-ROM zip, grouping of copies, the
check report, renames (dry run, skips, collisions, nothing overwritten),
and the main-ROM-folder narrowing. Needs `python3` to build the test ROMs.
