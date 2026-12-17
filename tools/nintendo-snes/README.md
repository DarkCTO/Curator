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

## Scripts

| Script | What it does |
|---|---|
| `snes-scan.sh` | Lists your games: `snes-scan.sh ~/ROMS`. Copies of the same game data are one game whatever their names (the id is `snes-` + the CRC32 of the data without a copier header), named from No-Intro, best copy first, with the cartridge's layout and any extra chip. `--tsv` gives one line per ROM; `--curator` Curator's scan format. |
| `snes-check.sh` | Everything about a ROM: archive, copier header, the cartridge header (title, LoROM/HiROM/ExHiROM and where the header is, SlowROM/FastROM, the chips: DSP, Super FX, SA-1, S-DD1, SPC7110, ...; ROM size against the data's, save RAM, region and TV system, version), the checksum worked out from the data (mirroring a ROM whose size isn't a power of two, like the console does) against the header's, CRC32/MD5/SHA-1 with and without the copier header, and the No-Intro game, region and file name. |
| `snes-rename.sh` | Renames files to their No-Intro names (`-n` for a dry run). An archive keeps its extension (`Game (USA).zip`); the ROM inside isn't renamed, since rewriting the archive would change its checksums. A loose ROM with a copier header keeps its own extension (`Game (USA).smc`), since it isn't No-Intro's `.sfc` byte for byte. Unknown dumps, archives holding several ROMs, and names already taken are skipped; a verified copy gets the name before other copies; nothing is overwritten. |
| `snes-dat.sh` | The No-Intro list: `update` (only downloads a changed list; `--auto` is what the other scripts run first), `status`, `import <file>`. |
| `tui.sh` | The menu: Setup (games folder, No-Intro list, logs), Browse (games by title; check and rename each), Verify (report for the whole folder), Rename (preview, then rename). Logs are saved in `tools/nintendo-snes/logs/`. |

## In Curator and ES-DE

`# curator-tool-games: yes` puts SNES games in Curator's Games screen
(`tui.sh --scan`, `--game`; in a main ROM folder, just its `snes`
subfolder). `# curator-esde-system: snes` makes this the tool for ES-DE's
`snes` system: `~/ROMs/snes` gets one link per game, to its best copy,
named after the game. Without this tool, the Other systems tool would link
the whole folder instead.

## Tests

`bash tests/snes_test.sh`: synthetic ROMs (random bytes behind hand-made
LoROM and HiROM cartridge headers with right and wrong checksums) and a
synthetic No-Intro list, so no game data: header parsing (layout, speed,
chips, sizes, region), the checksum of a mirrored 1.5 MiB ROM, copier
headers, each match result, zips, a two-ROM zip, grouping of copies, the
check report, renames (dry run, skips, collisions, nothing overwritten),
and the main-ROM-folder narrowing. Needs `python3` to build the test ROMs.
