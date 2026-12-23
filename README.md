# Curator

Curator automates cataloging all of your digital media. Curator decides
*what* needs doing; its **tools** do the actual jobs for each kind of media
(reading metadata, merging, converting, and so on).

## Status

Early setup. The first tool is `nintendo-switch`, for Nintendo Switch games. Its
jobs come in pairs that undo each other: `switch-merge` (merge base game +
update + DLC into one NSP per game) and `switch-split`, `switch-compress`
(NSP/XCI → NSZ/XCZ, a native reimplementation inspired by nsz) and
`switch-decompress`, `switch-decrypt` (decrypt a game with your keys) and
`switch-encrypt`, and `switch-group` (sort game files into a folder per
game) and `switch-ungroup`. Two more read without changing anything:
`switch-scan` lists your games grouped by title, and `switch-check` shows
everything inside a file (inspired by NxFileViewer). The **Games** screen
is the first piece of cataloging: it lists your whole library by title,
across every tool.

## Running Curator

```
./curator                  # menu: Games, Frontends, Converters, Tools, Setup, About
./curator nintendo-switch  # jump straight to a tool
```

**Setup** holds where each kind of media lives: games, movies, TV shows,
music, books and photos (saved in `~/.config/curator/curator.conf`). Tools
get them as `CURATOR_GAMES_DIR`, `CURATOR_MOVIES_DIR`, `CURATOR_TV_DIR`,
`CURATOR_MUSIC_DIR`, `CURATOR_BOOKS_DIR` and `CURATOR_PHOTOS_DIR` and use
them as their default folders; each tool can still be pointed elsewhere in
its own Setup.

**Games** uses the games folder (it asks for one if it isn't set), runs every tool's scan over it and its
subfolders, and lists every game it found, by title. Each system's games are expected in a subfolder named after its ES-DE system (the `<name>` in ES-DE's `es_systems.xml`, any case, e.g. `ROMS/switch`, `ROMS/nes`, `ROMS/psx`): each tool scans just its own subfolder, ES-DE gets each one as that system, and systems without a Curator tool of their own are found that way too (Other systems). **System** at the top of the list shows one system's games only (by its ES-DE name, with how many games each has), until you pick All systems again. Pick a game for one
menu with **Play** at the top, then its files and the operations its tool
offers for the whole game (for Switch: check, merge, group, ungroup); pick a file for
the per-file ones (check, components such as each NCA, compress, decrypt,
split...).

Play starts the game the way ES-DE would, without ES-DE running. It uses
the emulator you picked for that system in ES-DE, else ES-DE's default
one (when that isn't installed, the first other one that is, and it says
so). "Play with another emulator" lists the others that are installed.
Switch games get their base game, update and DLC merged on first play and
cached, the same way the ES-DE entries do. If no emulator for the system is
installed yet, Frontends > ES-DE > Emulators sets one up.

The terminal UI is plain bash and needs `whiptail` (Arch: `libnewt`).
`fzf` is optional; when it's installed, the folder browser can search with it.

**Every tool also works on its own.** If you only need one tool and not
Curator's automation, copy its folder (e.g. `tools/nintendo-switch/`) anywhere and run
its own menu, `./tui.sh`. No other part of Curator is needed.

For tool authors: a tool appears under Tools when it has a
`tools/<name>/tui.sh` with `# curator-tool-name:` and `# curator-tool-desc:`
header lines. Menu helpers live in `lib/tui.sh`, and each tool bundles an
identical copy at `tools/<name>/lib/tui.sh` so it stays self-contained. After
editing `lib/tui.sh`, refresh the copies:
`for d in tools/*/lib; do cp lib/tui.sh "$d/tui.sh"; done`. A tool's `tui.sh`
can tell how it was started: the `curator` launcher exports `CURATOR_ROOT`,
and it isn't set when the tool runs alone.

**Games** (for tool authors): a tool that knows games adds
`# curator-tool-games: yes` to its `tui.sh` header and handles two
non-interactive calls:
- `tui.sh --scan <dir>`: list the games under `<dir>` (subfolders
  included) on stdout, tab-separated, using the tool's own settings:
  `GROUP<TAB>id<TAB>name<TAB>summary[<TAB>title]` for each game, then
  `FILE<TAB>id<TAB>path<TAB>summary` for each of its files (a file may
  belong to several games), and `ERROR<TAB>message` for unreadable files.
  The optional `title` names the game that several entries are versions
  of (regions, revisions). Games lists entries of one tool that share a
  title as one game, and picking it lists the versions. The NES and SNES
  tools take it from No-Intro's Parent/Clone list.
  The Switch tool runs `switch-scan.sh --curator` for this.
- `tui.sh --game <id> <name> <summary> <file>...`: the tool's own menu
  for that game. Exit status 10 means files were moved or created, and
  Curator scans again. Curator's own items for the game (Play...) come in
  `CURATOR_GAME_ITEMS` (`key<TAB>label` lines, keys starting with `@`): the
  tool shows them first (`tui_game_items items` from `lib/tui.sh`). When one
  is picked, it writes the key to the file in `CURATOR_GAME_PICK`
  (`tui_game_pick "$choice"`) and exits with status 20. Curator acts on it
  and opens the game menu again.

A game's ES-DE system comes from its tool's `# curator-esde-system: <system>`
header. A tool covering many systems says `# curator-esde-generic: yes`, and
its game ids start with `<system>/`. Play needs a tool with
`# curator-tool-player: yes` (the ES-DE tool), whose `tui.sh` handles
`--play [--list] [--emulator <label|n>] [-n] <system> [--tool <tui.sh>] <file>...`.

Filtered games: a game tool's filter moves games the user doesn't want
(by No-Intro tag: Pirate, Beta, older revisions...) into a folder named
`filtered` in its games folder. A file in a folder named `filtered` below
the games folder is filtered out: Curator lists such games apart, under
Games > Filtered, so they can be put back, and front ends leave them out
(the ES-DE tool makes no entry for them; `filtered/noload.txt` makes ES-DE
skip the folder where it lists a games folder as it is).

Progress: long jobs say how far along they are ("reading 120/1000"). Curator
and the tool menus set `CURATOR_PROGRESS` to a file. A job writes its latest
progress there as one line, `n<TAB>total<TAB>what<TAB>item`, by writing a
`.part` file and renaming it, and removes the file when it's done. The
menus show it as a progress bar (`tui_run_gauge`, `tui_gauge_wait`, or `tui_gauge_open`/`tui_gauge_set`/`tui_gauge_close` for one bar over several steps, in
`lib/tui.sh`), or as the bottom line of the screen while a job's output
scrolls above it (`tui_status_start`/`tui_status_stop`). The NES and SNES
tools do this in `lib/progress.sh`. Without the variable, on a terminal
whose output goes elsewhere, it's one line on stderr that updates in place.
Tools that run several workers take their number from `CURATOR_JOBS`
(default: the number of CPUs).

**Frontends**: emulator front ends set up from your library, starting with
ES-DE (`tools/es-de`): it installs ES-DE, gives it one entry per game made
from your game folders without changing them (a launcher that merges the
game's base, update and DLC on first start, or a link to the base game),
downloads and sets up each system's default emulator as ES-DE names it (Eden
for the Switch, with the keys; alternatives like Ryujinx on request),
scrapes metadata and media from ScreenScraper,
keeps the cache of merged games in check (size limit, removing the games
played longest ago first, or space-saving mode with one at a time), and
keeps its gamelists named. Uninstalling
reverses exactly what it set up. A front end
tool adds `# curator-tool-frontend: yes` to its `tui.sh` header. A game
tool that maps to an ES-DE system adds `# curator-esde-system: <system>`
and answers `tui.sh --games-dir` with its games folder and
`tui.sh --system-files` with the files emulators need, such as keys (see
`tools/es-de/README.md`).

**Converters**: turn a game preservation collection into your library: one
ready-to-run entry per game in your games folder, without changing the
collection. A converter tool adds `# curator-tool-converter: yes` to its
`tui.sh` header. The first is `tools/exo`, for eXoWin3x (Windows 3.x
games). Each game gets a launcher that runs it in rust-dos with eXo's own
configuration, the game left in the collection's zip. A tool whose games
are launchers like these adds `# curator-esde-launchers: yes`, and the
ES-DE tool then runs each one as it is. eXoDOS and eXoWin9x are listed as
planned until they've been tried on their collections.

## Tools

Self-contained utilities live under `tools/`, each in its own folder with
its own README.

| Tool | What it does |
| --- | --- |
| [`cartridges`](tools/cartridges/README.md) | 30 cartridge and handheld systems in one tool: Game Boy (Color, Advance), N64, DS, Virtual Boy, Pokémon Mini, Mega Drive/Genesis, Master System, Game Gear, SG-1000, 32X, PC Engine/TurboGrafx-16, SuperGrafx, Atari 2600/5200/7800/Lynx, Neo Geo Pocket (Color), WonderSwan (Color), ColecoVision, Intellivision, Vectrex, MSX/MSX2, Game.com. `cart-scan.sh` lists the games in each system folder (named as ES-DE names the system), verified against that system's No-Intro list (`cart-dat.sh` downloads it). It also recognizes dumps whose header (Lynx, 7800, a PC Engine copier's) or N64 byte order differs from No-Intro's. `cart-check.sh` shows a ROM's details and `cart-rename.sh` gives files their No-Intro names. Compress/decompress (TorrentZip, as No-Intro sets have them), group/ungroup (Parent/Clone) and filter/unfilter (tags, 1G1R chosen as retool does, with its clone lists) work as in the NES tool. ES-DE gets one entry per game for each of the 30 systems. |
| [`disc-images`](tools/disc-images/README.md) | Compresses disc games with its own C code (no chdman, DolphinTool, wudcompress, wit or maxcso): `.cue`/`.bin`, `.gdi` and `.iso` to CHD (CD, GD-ROM or DVD, chdman's layout and codecs), GameCube and Wii images to RVZ (Dolphin's format; Wii needs your Wii common key), Wii U `.wud` to WUX (Cemu's, each sector stored once). For real consoles it makes WBFS (Wii USB loaders; FAT32 pieces on request) and CISO (Nintendont, GameCube/Wii loaders) files holding only the blocks a game uses, and lossless CSO (PSP) and ZSO (PS2 Open PS2 Loader, PSP) files, keeping the originals; `.wbfs`/`.ciso` from a loader's drive compress to RVZ and `.cso`/`.zso` to CHD. `disc.sh compress` / `decompress` work on files or whole folders and turn images back byte for byte; each original is deleted only after the new file has been read back and its track checksums match (`--keep` never deletes). `verify` checks CHD/RVZ files, `info` shows what an image holds. |
| [`dats`](tools/dats/README.md) | No-Intro, Redump and TOSEC DATs (the lists of known good dumps games are verified against): `dats.sh` gets the latest ones (by ES-DE system, by name, the ones for the systems in your games folder, or all of them), downloads a DAT again only when it changed, checks each download, and imports DATs you downloaded yourself (DAT-o-MATIC's daily pack). |
| [`es-de`](tools/es-de/README.md) | Sets up the ES-DE emulator front end: `esde-install.sh` installs or updates ES-DE and links emulator AppImages where it finds them, `esde-roms.sh` gives it one entry per game (a launcher that merges base, update and DLC on first start, or a link to the base game) without changing your game folders, `esde-emulators.sh` downloads and sets up each system's default emulator (per ES-DE's own system list: Eden for the Switch) and alternatives on request, `esde-cache.sh` keeps the merged games cache under a size limit (or one game at a time) and clears it, `esde-gamelist.sh` syncs, cleans and edits its gamelists from Curator scans, `esde-scrape.sh` scrapes descriptions, ratings, box art, screenshots and logos from ScreenScraper (with your ScreenScraper login, kept only on your machine), and `esde-uninstall.sh` undoes all of it (keeping ES-DE's data unless asked). |
| [`exo`](tools/exo/README.md) | Converter for eXo collections (eXoWin3x so far). `exo-convert.sh` gives each game a launcher in your games folder (`windows3x/`) that starts it in rust-dos with eXo's own `dosbox.conf`. The game stays in the collection's zip: the collection is only read, never changed or copied, and it doesn't need eXo's setup run. `exo-scan.sh` lists the converted games for Curator's Games screen and ES-DE (one entry per game). Running it again brings the launchers up to date, and `--remove` takes them out. |
| [`nintendo-nes`](tools/nintendo-nes/README.md) | Nintendo Entertainment System. `nes-scan.sh` lists NES games (loose or in .zip/.7z) verified against the No-Intro list (`nes-dat.sh` downloads it), grouping copies of the same dump; `nes-check.sh` shows a ROM's header (iNES/NES 2.0/UNIF/FDS, mapper, PRG/CHR, mirroring, battery, TV system), checksums and No-Intro match; `nes-rename.sh` renames files to their No-Intro names. ES-DE gets one entry per game. `nes-compress.sh` / `nes-decompress.sh` zip ROMs as clean No-Intro sets have them (TorrentZip, just the ROM: the zip matches too) and back; `nes-group.sh` / `nes-ungroup.sh` put the regional versions of each game (No-Intro's Parent/Clone list) into one folder and back. |
| [`nintendo-snes`](tools/nintendo-snes/README.md) | Super Nintendo. `snes-scan.sh` lists SNES games (loose or in .zip/.7z) verified against the No-Intro list (`snes-dat.sh` downloads it), with or without a 512-byte copier header, grouping copies of the same dump; `snes-check.sh` shows a ROM's cartridge header (title, LoROM/HiROM/ExHiROM, speed, chips such as SA-1 or Super FX, ROM and save RAM sizes, region, version), works out its checksum and compares it with the header's, and gives checksums and the No-Intro match; `snes-rename.sh` renames files to their No-Intro names. ES-DE gets one entry per game. `snes-compress.sh` / `snes-decompress.sh` zip ROMs as clean No-Intro sets have them (TorrentZip, just the ROM: the zip matches too) and back; `snes-group.sh` / `snes-ungroup.sh` put the regional versions of each game (No-Intro's Parent/Clone list) into one folder and back. |
| [`nintendo-switch`](tools/nintendo-switch/README.md) | Nintendo Switch utilities. `switch-scan.sh` lists game files (NSP/NSZ/XCI/XCZ) grouped by game, `switch-check.sh` shows everything inside one (titles, names, tickets, NCAs, sections, problems; `-V` verifies hashes), and `switch-group.sh` / `switch-ungroup.sh` move files into a folder per game and back. `switch-merge.sh` merges base game + update + DLC files (`.nsp`/`.xci`) into one installable NSP per title. `switch-split.sh` splits files holding several titles into one NSP per title. `switch-decrypt.sh` decrypts the NCAs inside NSP/XCI files with your keys and `switch-encrypt.sh` restores the exact original. `switch-compress.sh` compresses NSP/XCI to NSZ/XCZ and `switch-decompress.sh` turns them back, with their own implementation (no nsz needed); like merge, it has a fast compiled path and `--pure-bash`. `switch-bundle.sh` makes each game one executable for Linux (an AppImage holding the game, Eden and your keys, with saves next to it), like nes-bundler. Requires your own `prod.keys`. Build the fast path once with `make -C tools/nintendo-switch/src/smtool` (needs OpenSSL and zstd dev headers), or run either script with `--pure-bash`. |
| [`other-systems`](tools/other-systems/README.md) | Every other system ES-DE knows (PlayStation, Saturn, Amiga, ...: ES-DE's own list of 195 systems): finds the games in system folders named after them (`psx`, `saturn`, `amiga`, ...) by file extension, so they show up in Games with their details and checksums, and the ES-DE tool links those folders into its ROM folder. Systems with their own Curator tool are left to it. |
| [`rom-patches`](tools/rom-patches/README.md) | IPS, UPS and BPS patches (translations, hacks, fixes), handled by its own Perl patcher. `patch.sh apply` patches a copy next to the ROM and never overwrites anything. UPS/BPS checksums are checked, and the wrong ROM is refused. A ROM with a copier or iNES header the patch doesn't expect is patched without it. ROMs and patches can be inside zips. `info` names the game a patch is for (from the No-Intro lists installed), `find` locates that ROM in your games folder by checksum, `batch` applies a whole folder of patches, each to the ROM its checksum or romhacking.net readme names, and `create` makes patches. |
