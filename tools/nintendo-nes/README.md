# NES

Nintendo Entertainment System games for Curator: each ROM verified against
the No-Intro list, its header read and checked, and the file named
properly. Works on loose ROMs and on `.zip` archives (`.7z` too when `7z`
is installed), anywhere in your games folder.

Run `./tui.sh` here (or `./curator` > Tools > NES). It works on its own,
so this folder can be copied anywhere without the rest of Curator.

## The No-Intro list

[No-Intro](https://no-intro.org) lists every known good dump of each
cartridge with its checksums. `nes-dat.sh update` downloads the NES list
from [libretro-database](https://github.com/libretro/libretro-database)
(the No-Intro DAT in clrmamepro format, kept up to date there);
`nes-dat.sh import <file.dat>` uses one you downloaded yourself, e.g. from
[DAT-o-MATIC](https://datomatic.no-intro.org). It's kept in
`~/.local/share/curator/nintendo-nes/` with an index built from it, never in
Curator's folder.

The newest list is fetched by itself before games are verified: the scan,
check and rename scripts (so Verify, Browse, Rename, Curator's Games
screen and ES-DE's ROM sync) first ask libretro-database whether the list
changed, at most once every 10 minutes. The list is downloaded only when
it changed (the server's ETag is kept), so the check costs one small
request. Offline, the installed list is used and the scripts say so. A
list you imported yourself is kept until you run `nes-dat.sh update`.
`NES_DAT_AUTO=0` turns the check off.

The list has each dump twice: with its 16-byte iNES header (`.nes`, the
whole file) and without it (`.unh`). A ROM is matched by the whole file
first, then by its data without the header:

| Result | Meaning |
|---|---|
| verified | the whole file is No-Intro's dump, header included |
| header differs | the game data is right but the header isn't No-Intro's (an old or hand-made header; it may still run, or pick the wrong mapper) |
| no header | the game data is right, with no header (most emulators need one) |
| unknown | not in the list: a hack, translation, homebrew, bad dump, or newer than the list |

## Scripts

| Script | What it does |
|---|---|
| `nes-scan.sh` | Lists your games: `nes-scan.sh ~/ROMS`. Copies of the same game data are one game whatever their names (the id is `nes-` + the CRC32 of the data without the header), named from No-Intro, best copy first. `--tsv` gives one line per ROM; `--curator` Curator's scan format. |
| `nes-check.sh` | Everything about a ROM: archive, format (iNES, NES 2.0, UNIF, FDS), mapper and submapper (with the board family for common ones), PRG/CHR sizes, mirroring, battery, TV system, trainer, header junk (e.g. "DiskDude!"), size vs header, CRC32/MD5/SHA-1 with and without the header, and the No-Intro game, region and file name. |
| `nes-rename.sh` | Renames files to their No-Intro names (`-n` for a dry run). An archive keeps its extension (`Game (USA).zip`); the ROM inside isn't renamed, since rewriting the archive would change its checksums (e.g. TorrentZip). Unknown dumps, archives holding several ROMs, and names already taken are skipped; a verified copy gets the name before other copies; nothing is overwritten. |
| `nes-dat.sh` | The No-Intro list: `update` (only downloads a changed list; `--auto` is what the other scripts run first), `status`, `import <file>`. |
| `tui.sh` | The menu: Setup (games folder, No-Intro list, logs), Browse (games by title; check and rename each), Verify (report for the whole folder), Rename (preview, then rename). Logs are saved in `tools/nintendo-nes/logs/`. |

## In Curator and ES-DE

`# curator-tool-games: yes` puts NES games in Curator's Games screen
(`tui.sh --scan`, `--game`). `# curator-esde-system: nes` makes this the
tool for ES-DE's `nes` system: `~/ROMs/nes` gets one link per game, to its
best copy, named after the game (No-Intro names suit ES-DE's scrapers).
Without this tool, the Other systems tool would link the whole folder
instead.

## Tests

`bash tests/nes_test.sh`: synthetic ROMs (random bytes behind hand-made
iNES and NES 2.0 headers) and a synthetic No-Intro list, so no game data:
header parsing (sizes, mapper nibbles, battery, PAL, CHR RAM, junk bytes),
each match result, zips, a two-ROM zip, grouping of copies, the check
report, and renames (dry run, skips, collisions, nothing overwritten).
Needs `python3` to build the test zips.
