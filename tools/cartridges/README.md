# Cartridges

Cartridge and handheld games for Curator, for 30 systems at once: Game
Boy, Game Boy Color, Game Boy Advance, Nintendo 64, Nintendo DS, Virtual
Boy, Pokémon Mini, Mega Drive / Genesis, Master System, Game Gear,
SG-1000, 32X, PC Engine / TurboGrafx-16, SuperGrafx, Atari 2600, 5200,
7800 and Lynx, Neo Geo Pocket (Color), WonderSwan (Color), ColecoVision,
Intellivision, Vectrex, MSX, MSX2 and Game.com. `systems.tsv` lists them.
NES and SNES have their own tools (`nintendo-nes`, `nintendo-snes`), which
know their headers in more depth.

Each ROM is verified against the system's No-Intro list, and the file can
be renamed to its No-Intro name. ROMs can be zipped as clean No-Intro sets
have them, grouped by game, and filtered (1G1R). It works on loose ROMs and
on `.zip` archives (`.7z` too when `7z` is installed).

Run `./tui.sh` here (or `./curator` > Tools > Cartridges). It works on its
own, so this folder can be copied anywhere without the rest of Curator.

## Systems and folders

Your games folder is a main ROM folder with one subfolder per system,
named as ES-DE names the system (any case, up to two levels down):
`ROMS/gb`, `ROMS/gba`, `ROMS/Sega/megadrive`... The menu works on every
system it finds there, or on the one you pick (**System**). The scripts
take the system from `--system <name>`, or else from the folder a file is
in. `cart-scan.sh ~/ROMS` scans every system folder it finds.

Mega Drive and Genesis are the same No-Intro list, kept once, as are PC
Engine and TurboGrafx-16. Each has its own ES-DE folder.

## The No-Intro lists

[No-Intro](https://no-intro.org) lists every known good dump of each
cartridge with its checksums. `cart-dat.sh --system gba update` downloads a
system's list from
[libretro-database](https://github.com/libretro/libretro-database) (the
No-Intro DATs in clrmamepro format, kept up to date there).
`cart-dat.sh --system gba import <file.dat>` uses one you downloaded
yourself, e.g. from [DAT-o-MATIC](https://datomatic.no-intro.org).
`cart-dat.sh status --all` shows which lists are installed. They're kept
in `~/.local/share/curator/cartridges/<list>/`, never in Curator's folder.

As in the NES tool, the newest list is fetched by itself before games are
verified, at most every 10 minutes, and downloaded only when it changed.
`CART_DAT_AUTO=0` turns that off.

A ROM is matched by its whole file first. If that fails, it is matched by
its data the way No-Intro lists it:

| System | No-Intro lists | A copy that differs |
|---|---|---|
| Atari Lynx | the data without the 64-byte `LYNX` header (`.lyx`) | `.lnx` with the header: **header differs** |
| Atari 7800 | the data without the 128-byte `ATARI7800` header | `.a78` with the header: **header differs** |
| PC Engine, TurboGrafx-16 | the data | a copier's 512-byte header in front: **header differs** |
| Nintendo 64 | big-endian dumps (`.z64`) | byte-swapped (`.v64`) or little-endian (`.n64`): **byte order differs** |

| Result | Meaning |
|---|---|
| verified | the whole file is No-Intro's dump |
| header differs | the game data is No-Intro's; the file has a header No-Intro leaves out (emulators read both) |
| byte order differs | N64: the game data is No-Intro's, in another byte order |
| unknown | not in the list: a hack, translation, homebrew, bad dump, or newer than the list |

Copies of the same game data are one game, whatever their names or
headers. The game's id is `<system>/` + the CRC32 of its data as No-Intro
lists it: `n64/1a2b3c4d`. A renamed copy keeps its own extension:
`Game (USA).n64` for a little-endian N64 dump.

## Zips, groups, filters

These work as in the NES tool (see its README) and share its code
(`lib/romset.sh`, `lib/romzip.pl`):

- **Compress** zips each ROM as a TorrentZip holding just the ROM, under
  No-Intro's name. The zip then matches a clean No-Intro set, and each new
  zip is checked against the list's checksums before the old file goes.
  **Decompress** undoes it.
- **Group** puts the versions of each game (No-Intro's Parent/Clone list)
  into one folder. **Ungroup** moves them back out.
- **Filter** moves games into `filtered/` by tag, by older revision, or by
  1G1R (one version of each game, in your region order, chosen as retool
  does with its clone lists; see the NES tool's README). retool has clone
  lists for every system here except the SuperGrafx, Neo Geo Pocket and
  Game.com, which use the Parent/Clone list. **Unfilter** puts them back.

Filter and Unfilter work on one system's folder at a time. The menu asks
which system when it's working on all of them.

The Parent/Clone lists come from the daily No-Intro pack, mirrored at
[dantob/auto-datfile-generator](https://github.com/dantob/auto-datfile-generator).
Only one system's DAT is read out of the pack. Neo Geo Pocket and Neo Geo
Pocket Color have none there, so they group by name.

## Scripts

| Script | What it does |
|---|---|
| `cart-scan.sh` | Lists your games, verified: `cart-scan.sh ~/ROMS` (every system folder in it) or `cart-scan.sh --system gba ~/somewhere`. `--tsv` gives one line per ROM (one system); `--curator` gives Curator's scan format. |
| `cart-check.sh` | Everything about a ROM: archive, header or byte order, the name in a Lynx/7800 header, CRC32/MD5/SHA-1 (also without the header or in big-endian order), and the No-Intro game, region and file name. |
| `cart-rename.sh` | Renames files to their No-Intro names (`-n` dry run). Archives keep their extension. Unknown dumps, archives with several ROMs and names already taken are skipped. Nothing is overwritten. |
| `cart-compress.sh`, `cart-decompress.sh` | Zip as No-Intro sets have them, and back (`-n`, `--check`, `--level <n>`). |
| `cart-group.sh`, `cart-ungroup.sh` | The versions of each game into one folder, and back (`-n`, `--all`). |
| `cart-filter.sh`, `cart-unfilter.sh` | Into `filtered/` by tag, `--latest`, `--one`, `--files`, and back (`--tag <why>`, `--list`). |
| `cart-dat.sh` | The lists: `--system <s> update \| status \| import <file> \| pc`, `status --all`, `systems`. |
| `tui.sh` | The menu: Setup, System, Browse, Verify, Rename, Compress, Zips, Decompress, Group, Ungroup, Filter, Unfilter (each previewed first). Logs go to `tools/cartridges/logs/`. |

Every script takes `--system <name>`. Without it, the system is the folder's.

## In Curator and ES-DE

`# curator-tool-games: yes` puts the games in Curator's Games screen
(`tui.sh --scan`, `--game`). A `# curator-esde-system:` line for each of
the 30 systems makes this the tool for those ES-DE systems. Each gets one
link per game, to its best copy, named after the game. The Other systems
tool leaves these systems to this one. Play starts a game on the system at
the start of its id.

## Tests

`bash tests/cart_test.sh` runs on synthetic ROMs: random bytes, a
hand-made Lynx header, and N64 data in all three byte orders. It uses
synthetic No-Intro lists, so there's no game data. It covers:

- the system profiles and system folders
- each match result
- copies grouped across headers and byte orders
- the check report
- renames
- compress and decompress
- filter and unfilter
- the Curator scan

`bash tests/romset_test.sh` is the same file as in the NES and SNES tools.
It runs here as Game Boy.
