# ES-DE

Sets up [ES-DE](https://es-de.org/) (EmulationStation Desktop Edition), an
emulator front end, from your Curator library. It installs ES-DE, connects
your game folders to it without moving files, manages its gamelists, and
uninstalls just as cleanly.

Run `./tui.sh` in this folder, or use Curator > Frontends > ES-DE
(`./curator es-de`). It works without the rest of Curator, but it gets its
systems from Curator's game tools (see "Systems" below).

## Scripts

| Script | What it does |
| --- | --- |
| `esde-install.sh` | Downloads the latest ES-DE AppImage (from ES-DE's own `latest_release.json`, MD5-checked) into `~/Applications`, leaving an up-to-date copy alone. `--emulator <AppImage>` links an emulator there (or `--move`s it) so ES-DE's emulator search finds it, e.g. `Eden*.AppImage` for the Switch. |
| `esde-roms.sh` | Gives ES-DE one entry per game (the menu finds each system's folder in your main ROM folder by its ES-DE name, e.g. `ROMS/switch`, `ROMS/nes`, unless you pick one): `esde-roms.sh switch=~/Games/Switch` fills `~/ROMs/switch` with a launcher per game (merge mode) or a link to each base game (`-m base`), and saves the ROM folder as ES-DE's `ROMDirectory` setting. Your games folder isn't changed. See "One entry per game" below. A system no Curator tool handles yet (e.g. `psx=~/ROMS/psx`, found by the Other systems tool) gets its folder linked as it is instead (`~/ROMs/psx -> ~/ROMS/psx`). `-u <system>` removes the entries or the link. |
| `esde-play.sh` | Plays a game the way ES-DE would start it, without ES-DE running (Curator's Games > Play): ES-DE's command for the system, the emulator picked in ES-DE or its default, found by ES-DE's find rules. See "Playing a game without ES-DE". |
| `esde-launch.sh` | What a launcher runs: gets the game's playable file from its Curator tool (merging it on first start) and starts the emulator. `--prepare` only makes the playable file. |
| `esde-emulators.sh` | Sets up each system's default emulator, as ES-DE's own system list says (e.g. Eden for the Switch): `setup switch=~/Games/Switch` downloads the latest release from the emulator's site if you don't have it, checks it, and copies the files it needs (the Switch keys); RetroArch comes as its AppImage from libretro's buildbot (or the system's package manager), and its cores from the buildbot (CRC32-checked); other emulators as their AppImage from the project's release page when there is one, else the distribution's package, else their Flatpak. `--emulator RYUJINX` sets up an alternative instead; `status` shows what's installed; `update` updates the emulators it downloaded. See "Emulators" below. |
| `esde-scrape.sh` | Scrapes ScreenScraper for each game in a system's ES-DE folder: description, rating, date, developer, publisher, genre and players into the gamelist, box art, screenshots, logos and more into `downloaded_media`. Matches Curator entries by name and plain files by their hashes; keeps to your account's limits; caches what it found. `account` checks the login. See "Scraping" below. |
| `esde-cache.sh` | Keeps the merged games cache in check: `status` lists each merged game with its size and when it was last played; `clear [<system>/<id>...]` removes some or all; `fit <bytes>` makes room before a merge (the launchers run it), following the size limit or space-saving mode. See "The cache" below. |
| `esde-uninstall.sh` | Undoes what the two scripts above did, from their record of it: removes the ROM folder links, the ROM folder if Curator created it (once only ES-DE's own leftovers are in it), the ES-DE AppImage it downloaded and the emulator links it made, moves emulators it moved back, and puts ES-DE's `ROMDirectory` back. Keeps ES-DE's data folder unless `--purge` (with `--backup <file.tar.gz>` to archive it first). |
| `esde-gamelist.sh` | Manages `~/ES-DE/gamelists/<system>/gamelist.xml`. `sync` fills it from a Curator scan (below); `list`, `clean` (drop entries for files that are gone) and `set <path> <tag> [<value>]` (rename, hide, favorite...). |

Every script takes `-n` for a dry run that changes nothing, and each
screen in the menu has a Preview that runs it.

### Uninstalling

`esde-install.sh` and `esde-roms.sh` record each change they make in
`~/.config/curator/es-de-installed.tsv`: the AppImage they downloaded, each
emulator link or move, each folder of game entries, the custom `switch`
system entry (and the custom systems file, if they created it), the merged
games cache, a ROM folder they created, and the `ROMDirectory` value from
before their first change. Uninstall (the
menu's Uninstall screen, or `esde-uninstall.sh`) reverses exactly those
records and nothing else:

- game files are never touched: only Curator's entries (launchers, links)
  and the merged copies in its cache are removed;
- something changed since Curator made it (a link pointing elsewhere now,
  your own files in the ROM folder) is kept and reported;
- an ES-DE copy that was already installed before Curator is not removed;
- ES-DE's data folder (settings, gamelists, scraped media) stays unless you
  choose to delete it, and the menu offers a backup archive first.

### One entry per game

ES-DE lists every file in its system folder, but updates and DLC can't be
started on their own. So `~/ROMs/switch` isn't your games folder or a link
to it: it's a folder Curator fills with one entry per game (games with no
base game aren't listed), from a scan by the system's Curator tool. Your
games folder, its layout and its files are only ever read. Games a tool
filtered out (files in a folder named `filtered` below the games folder,
see the NES tool's Filters) get no entry and no gamelist line.

- **Merge mode** (default): each entry is a small launcher,
  `Mario Kart 8 Deluxe [0100152000022000].sh`. Starting it from ES-DE
  asks the Switch tool for one playable file (`tui.sh --playable`, i.e.
  `switch-playable.sh`): a game with a single file plays that file; a game
  with an update or DLC gets them merged into one NSP with switch-merge,
  once, in the cache folder (default `~/.cache/curator/es-de/switch/`), and
  that merge is reused until the game's files change. Then Eden starts on
  it (or Ryujinx, picked as the alternative emulator in ES-DE). The first
  start of a game can take minutes and needs as much free space as the
  game; a desktop notification says it's merging. The menu's "Prepare all
  games now" does every merge ahead of time.
  ES-DE runs the launchers because of a `switch` entry Curator adds to
  `~/ES-DE/custom_systems/es_systems.xml` (your own entries there are kept;
  if you already have your own `switch` entry, Curator uses base mode
  instead of touching it).
- **Base mode**: each entry is a link to the game's base file (a merged
  file if there is one). It starts at once with ES-DE's own Eden command,
  but without the update or DLC.
- **Launchers**: a tool whose games start themselves says
  `# curator-esde-launchers: yes` (the eXo converter: each game is a
  script that runs it in rust-dos). Each entry is a link to the game's
  launcher. A `<system>` entry Curator adds to
  `custom_systems/es_systems.xml` (`windows3x` for eXoWin3x) has ES-DE run
  it as a script. Play in Curator runs a launcher as it is too.

Running it again brings the entries up to date: new games are added,
entries for games that are gone are removed. Files in the folder that
Curator didn't make are left alone. A whole-folder link made by an earlier
version of this tool is replaced.

Emulators are looked for where ES-DE looks: an installed `eden`/`Ryujinx`,
then `Eden*.AppImage` / `*yujinx*.AppImage` in `~/Applications`,
`~/AppImages`, `~/.local/share/applications`, `~/.local/bin`, `~/bin`, then
Flatpak. Launch messages go to `<cache>/switch/launch.log`.

### Emulators

ES-DE picks an emulator for each system: the first command for that system
in its `es_systems.xml` is the default (Eden for the Switch), and the others
are alternatives you can choose in ES-DE (Ryujinx). Curator reads that list
from the ES-DE you have installed, so the defaults always match your version
(without ES-DE installed, it downloads the list from ES-DE's sources for the
latest release). A system of your own in `custom_systems/es_systems.xml`
wins, just as it does in ES-DE.

For each system you have games for (files with ES-DE's extensions for it in
its games folder), `esde-emulators.sh setup`:

1. looks for the default emulator the way ES-DE does (`es_find_rules.xml`:
   programs on `PATH`, `~/Applications/Eden*.AppImage`, Flatpak...). If you
   already have it, yours is used as it is and never replaced;
2. otherwise downloads the latest release's AppImage from the emulator's own
   site (`emulators.tsv`: Eden from git.eden-emu.dev, Ryujinx from
   git.ryujinx.app) into `~/Applications`, where ES-DE finds it. The download
   is checked against what the release publishes (Eden: the SHA-1 and
   length in its `.zsync` file; Ryujinx: the size; a SHA-256 digest when
   there is one). If a check that should be possible can't be made, it
   isn't installed;
3. copies the files the emulator needs from the system's Curator tool
   (`tui.sh --system-files`): the Switch tool's `prod.keys` and
   `title.keys` go to `~/.local/share/eden/keys/` or
   `~/.config/Ryujinx/system/`. A file of your own already there is kept.

The menu does this by itself after installing ES-DE and after making the ROM
entries, and has an Emulators screen showing each system's default (*) and
alternatives, to add an alternative (e.g. Ryujinx), update, or preview.
`update` replaces only the emulators Curator downloaded, when a newer
release is out. Uninstalling deletes those, and the files it copied unless
you've changed them since.

**RetroArch**, ES-DE's default for most other systems (NES, SNES,
PlayStation, ...), is installed as its AppImage: the newest stable
`RetroArch.7z` from libretro's buildbot, unpacked into `~/Applications`
(`RetroArch-Linux-x86_64.AppImage` and its portable `.home` folder, where
RetroArch keeps its settings and saves). The buildbot publishes no checksum
for it and the AppImage has no update information or signature, so only
HTTPS vouches for the download; Curator records the SHA-256 of each version
and refuses a later download of the same version that differs. Unpacking
needs `bsdtar` (libarchive) or `7z`. Where there's no AppImage (only x86_64
has one) or no way to unpack it, the system's package manager installs it
instead (pacman, apt, dnf or zypper; signed packages; `sudo` asks for your
password, or the command is printed when there's no terminal). A RetroArch
you already have is used as it is.

The core that ES-DE's command loads (e.g. `mesen_libretro.so` for the NES)
is downloaded from libretro's buildbot, checked against the CRC32 the
buildbot lists for it, into the folder ES-DE looks in (the AppImage's
`.home` cores folder, the Flatpak's, or `~/.config/retroarch/cores`); with a
system RetroArch, the distribution's package (`libretro-mesen`) is used when
there is one. `update` updates Curator's AppImage, adding new assets to its
`.home` without touching your settings. Uninstalling deletes the AppImage
and the downloaded cores but keeps the `.home` folder (your settings and
saves), and prints how to remove any system packages it installed.

**Controllers.** RetroArch uses a controller only when it has a profile
for it (an autoconfig file saying which button is which, per input
driver); without one, a connected Xbox pad does nothing and only the
keyboard works. Distribution packages often ship no profiles (Arch's
doesn't), so setting up RetroArch also installs libretro's controller
profiles, the same `autoconfig.zip` RetroArch's Online Updater fetches,
into the folder the RetroArch ES-DE runs reads them from
(`joypad_autoconfig_dir`: `~/.config/retroarch/autoconfig`, the
AppImage's `.home`, or the Flatpak's). Only the Linux drivers' folders
(udev, sdl2, sdl3, linuxraw) are kept. The buildbot publishes no checksum,
so each file is checked to hold nothing but input settings before it's
installed. Profiles of yours are never replaced. RetroArch then picks the
right profile by itself whenever a controller is plugged in.
`esde-emulators.sh controllers` (Emulators > Controllers in the menu)
lists the controllers connected now and whether RetroArch maps each one;
for one it doesn't, it says how to map it once in RetroArch. It also
points out settings that stop controllers from working (autoconfiguration
off, the `null` joypad driver). `controllers setup` installs or refreshes
the profiles, and uninstalling removes them.

**Other standalone emulators.** AppImages come first: `emulators.tsv` lists
where each emulator's own release page is, and Curator downloads the
AppImage when the project publishes one (xemu, Vita3K, Cemu, EKA2L1, PCSX2,
DuckStation, PPSSPP, RPCS3, melonDS, Azahar, Flycast, shadPS4, mGBA,
Snes9x, Atari800, the Hypseus Singe AppImage, and Wine as the AppImage ES-DE
expects in `~/Applications/Wine/`). GitHub publishes a SHA-256 for each
file, checked before anything is installed (mGBA's, Snes9x's and Visual
Pinball's releases predate that: size only).
Only when a project ships no AppImage is its program taken from its
release archive, laid out where ES-DE's find rules look:
`~/Applications/ruffle/ruffle`, `simcoupe/`, `xenia/xenia_canary`,
`Mesen/Mesen`, `hypseus-singe/hypseus.bin` (with its data files),
`openmsx/bin/openmsx`, `VPinballX/VPinballX_GL` (Visual Pinball's zip holds
a `.tar.gz`, unpacked too). Where ES-DE's find rules look only on the `PATH`
(Atari800, openMSX), Curator adds the emulator to ES-DE's
`custom_systems/es_find_rules.xml`: where it put it, then a copy of ES-DE's
own rules for it (ES-DE uses a custom entry instead of its own); an entry
of yours there is left alone, and uninstalling removes Curator's. `update`
replaces them when a newer release is out, including projects that reuse
one tag for every build ("continuous"), which are told apart by digest.
Files in an unpacked folder that you have changed are kept.

Emulators with no download of their own come from the distribution's
packages when `emulators.tsv` names one that exists (MAME, DOSBox-X,
Solarus, XRoar, AdvanceMAME, sdl2trs, Dolphin, Mednafen, ScummVM, VICE,
Stella, Hatari, ...; signed, `sudo` asks
for your password). Failing that, Curator installs the Flatpak that ES-DE's
own find rules name for that emulator, from Flathub, for your user (no
password needed; around 60 emulators have one), if `flatpak` is installed.
Uninstalling deletes downloads and unpacked folders (keeping any files you
changed), uninstalls the Flatpaks (their settings in `~/.var/app` stay), and
prints how to remove the system packages.

None of these publish a Linux AppImage or program: MAME's and DOSBox-X's
releases are for Windows and macOS (their Linux builds are distribution
packages and Flathub), Solarus's Linux AppImages are its editor and launcher
rather than `solarus-run`, which ES-DE starts (the Flatpak has it), and XRoar,
AdvanceMAME and sdl2trs publish source only.

Emulators that Curator can't get (not free, e.g. PICO-8; Windows-only, e.g.
CSpect) are reported with their home
page and the folders ES-DE looks in, so you can install them yourself.
`status` shows, for each missing emulator, how Curator would get it.
Firmware isn't installed: it isn't freely downloadable. One RetroArch core
ES-DE names, `mess2015_libretro.so`, is no longer on libretro's buildbot (the `mess` system):
pick another emulator for that system in ES-DE.

### The cache

Merged games are full copies, so the cache can grow as big as your
library. The menu's Cache screen (or `esde-cache.sh`) keeps it in check:

- **Size limit** (`CACHE_LIMIT`, e.g. `100G`; none by default). Before a
  game is merged, its size is estimated from its files, and the merged
  games played longest ago are removed until the cache plus the new merge
  fits under the limit. A game bigger than the limit on its own still gets
  merged (everything else is cleared for it) and the launch log says so.
  Lowering the limit offers to apply it at once.
- **Space-saving mode** (`CACHE_MODE=saving`): only one merged game is kept.
  Starting a game that needs merging first removes every other merged
  game, so switching games means merging again.
- **Clear**: pick a merged game to remove it, or clear them all (with a
  preview of what would go).

A game being merged right now is never removed (its folder is locked while
it merges). Games with a single file aren't copied, so they never use the
cache. Removing a merged game never touches the files it was made from;
it's just merged again the next time it's started. What was removed and
why goes to `<cache>/<system>/launch.log`.

### Gamelist sync

For Curator's entries, `esde-gamelist.sh sync switch` names each entry
after its game and drops gamelist entries for files that are gone (such as
those from an older layout). For a plain folder of game files (one
Curator didn't make), it asks the system's Curator tool to scan it, then:

- names each game (its real name, not the file name);
- for a game in its own folder (`Name [TITLEID]`, as `switch-group.sh`
  makes them), names the folder and gives it a *folder link* to the game
  file, so it launches straight from the list;
- hides the files ES-DE shouldn't launch on their own: updates, DLC, and
  older copies of a base game (a merged file, base + update, is
  preferred).

What ES-DE and you add is kept: favorites, ratings, descriptions, scraped
data, play counts, unknown tags, the system's alternative emulator. Names
you changed are kept unless you pass `--names`. The previous file is kept as
`gamelist.xml.bak`, and the scripts refuse to write while ES-DE is running,
since ES-DE rewrites gamelists when it exits.

Compressed `.nsz`/`.xcz` files can't be merged and ES-DE doesn't list them;
decompress them with the Switch tool to include them.

## Playing a game without ES-DE

`esde-play.sh <system> <file>...` starts a game the way ES-DE would.
Curator's Games screen uses it for Play, through `tui.sh --play`, which
adds this tool's ES-DE data and app folder settings. The command comes
from the installed ES-DE's own `es_systems.xml` (your `custom_systems/`
entry wins, as in ES-DE). It runs the emulator you picked for the system
in ES-DE (Other settings > Alternative emulators), else ES-DE's default.
When that one isn't installed, it runs the first of the system's other
commands whose emulator and RetroArch core are there, and says so.
Emulators and cores are found with ES-DE's find rules, and ES-DE's
variables (`%ROM%`, `%CORE_RETROARCH%`, `%STARTDIR%`, `%INJECT%`,
`%BASENAME%`, `%GAMEDIR%`, `%ROMPATH%`, ...) are filled in the same way.
Commands that need Wine or Proton aren't run.

```
./esde-play.sh --list psx                       the system's emulators: ready or missing, and which is used
./esde-play.sh psx "ROMS/psx/Game (USA).cue"    play
./esde-play.sh --emulator 2 nes game.zip        another emulator (number or label, as --list shows)
./esde-play.sh -n snes game.zip                 print the command, start nothing
./esde-play.sh --tool ../nintendo-switch/tui.sh switch base.nsp update.nsp dlc.nsp
```

Given several files, it plays the one ES-DE would list for the game: a
`.m3u`, else a `.cue`/`.gdi`/`.ccd`/`.chd`, else the first one the system
accepts. With `--tool`, a game tool that makes playable files (the
Switch: base game, update and DLC merged once and cached in the merged
games cache) is asked for one first (`esde-launch.sh --prepare`). The
emulator runs in the foreground, and its output goes to
`logs/play-<date>.log`.

## Systems

A Curator game tool tells this tool which ES-DE system its games are by a
header line in its `tui.sh`, and answers these calls:

```
# curator-esde-system: switch
tui.sh --games-dir     # prints the tool's games folder
tui.sh --scan <dir>    # Curator's scan format (see Curator's README)
tui.sh --playable [-n] <cache> <file>...   # one bootable file for a game
tui.sh --system-files  # "<kind><TAB><path>" lines: files emulators need
```

`tools/nintendo-switch` provides `switch`. Each system's folder can also be
set in this tool's ROM folders screen.

## Settings and files

- Settings: `~/.config/curator/es-de.conf` (app folder, ES-DE data folder,
  ROM folder, per-system folders, entry mode, cache folder, `CACHE_LIMIT`,
  `CACHE_MODE`).
- ES-DE's data folder is `~/ES-DE` (or `$ESDE_APPDATA_DIR`): this tool
  writes only `settings/es_settings.xml` (the `ROMDirectory` line; other
  settings are kept) and `gamelists/`.
- ES-DE's system lists as Curator read them: `~/.cache/curator/es-de-resources/`.
- ScreenScraper login: `~/.config/curator/screenscraper.conf` (`DEVID`,
  `DEVPASSWORD`, `SSID`, `SSPASSWORD`; mode 600). Scrape settings (media,
  region, language, overwrite) are in `es-de.conf`. What ScreenScraper said
  about each game: `~/.cache/curator/es-de-scrape/`; the media Curator
  downloaded: `~/.config/curator/es-de-scraped.tsv`.
- Logs: `tools/es-de/logs/` (git-ignored).

Needs `curl` and `jq` to install, `xmllint` (libxml2) is used when present
to check gamelists before writing them.

## Scraping

`esde-scrape.sh` (the menu's Scrape screen) fills ES-DE in from
[ScreenScraper](https://www.screenscraper.fr/): each game's description,
rating, release date, developer, publisher, genre and players go into its
gamelist, and its media (box art front and back, 3D box, cartridge, logo,
screenshot, title screen, fan art, mix image; videos and manuals if asked)
into `~/ES-DE/downloaded_media/<system>/<type>/`, named after the entry, as
ES-DE expects.

**Login.** ScreenScraper's API needs two logins: developer credentials for
the program (ScreenScraper gives them to a scraper's developer: after your
developer account is created, log out and back in on screenscraper.fr, and
the link to your developer area is under your user name), and your own
ScreenScraper account, whose level sets how many games a day you can scrape
and how fast. The Scrape screen asks for both (passwords typed hidden),
checks them, and can remove your account or everything. They're kept in
`~/.config/curator/screenscraper.conf`, only readable by you, and never in
this repository; they reach curl through stdin (not on a command line) and
are taken out of everything written to disk or shown.

**Finding the game.** A Curator entry is searched by its real name (from the
Curator scan, e.g. "Mario Kart 8 Deluxe"), and only an exact (or very close)
match on the right ScreenScraper system is taken; updates, DLC and other
systems' games with the same name are passed over. A plain file is
identified the way ScreenScraper prefers, by its CRC32, MD5, SHA-1 and size
(read once and remembered), then by its cleaned-up file name. Games it
can't match are listed; the screen's "Pick the game" (or `--id
<entry>=<ScreenScraper game number>`) sets one yourself. ES-DE platforms map
to ScreenScraper systems through `screenscraper-systems.tsv` (from ES-DE's
own scraper).

**Running it again** is cheap: what was found is cached
(`~/.cache/curator/es-de-scrape/`), so only new games are looked up, and
media already there aren't downloaded again. Fields already in the gamelist
(yours, or from an earlier scrape) are kept, and game names too; "Existing:
replaced" (`--overwrite`, `--names`) refreshes them. Every download is
checked against ScreenScraper's MD5.

**Limits.** ScreenScraper's limits for your account (requests a minute, a
day, and unmatched lookups a day) come back with each answer; the scraper
slows down before the per-minute limit, stops at the daily ones, waits and
retries when the servers are busy, and stops with a clear message on a
refused login or a blocked version. `esde-scrape.sh account` shows today's
use.

Quit ES-DE before scraping: it rewrites gamelists when it exits.
Uninstalling deletes the media Curator downloaded (unless changed since)
and the cache; scraped gamelist fields and your login stay.

## Tests

`tests/esde_test.sh` runs offline against synthetic data: a fake release
file and AppImages, a temporary ROM folder and ES-DE folder, saved scans,
and an install-then-uninstall round trip. It keeps its manifest in a
temporary config folder, never in `~/.config`. `tests/play_test.sh` tests
`esde-play.sh` with a fake system list, fake emulators and a fake game tool.
