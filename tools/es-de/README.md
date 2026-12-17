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
| `esde-roms.sh` | Builds ES-DE's ROM folder out of links: `esde-roms.sh switch=~/Games/Switch` makes `~/ROMs/switch` a link to your folder and saves the ROM folder as ES-DE's `ROMDirectory` setting. A real folder with files in it is never replaced. `-u <system>` removes a link. |
| `esde-uninstall.sh` | Undoes what the two scripts above did, from their record of it: removes the ROM folder links, the ROM folder if Curator created it (once only ES-DE's own leftovers are in it), the ES-DE AppImage it downloaded and the emulator links it made, moves emulators it moved back, and puts ES-DE's `ROMDirectory` back. Keeps ES-DE's data folder unless `--purge` (with `--backup <file.tar.gz>` to archive it first). |
| `esde-gamelist.sh` | Manages `~/ES-DE/gamelists/<system>/gamelist.xml`. `sync` fills it from a Curator scan (below); `list`, `clean` (drop entries for files that are gone) and `set <path> <tag> [<value>]` (rename, hide, favorite...). |

Every script takes `-n` for a dry run that changes nothing, and each
screen in the menu has a Preview that runs it.

### Uninstalling

`esde-install.sh` and `esde-roms.sh` record each change they make in
`~/.config/curator/es-de-installed.tsv`: the AppImage they downloaded, each
emulator link or move, each ROM folder link, a ROM folder they created, and
the `ROMDirectory` value from before their first change. Uninstall (the
menu's Uninstall screen, or `esde-uninstall.sh`) reverses exactly those
records and nothing else:

- game files are never touched: only links to them are removed;
- something changed since Curator made it (a link pointing elsewhere now,
  your own files in the ROM folder) is kept and reported;
- an ES-DE copy that was already installed before Curator is not removed;
- ES-DE's data folder (settings, gamelists, scraped media) stays unless you
  choose to delete it, and the menu offers a backup archive first.

### Gamelist sync

`esde-gamelist.sh sync switch` asks the Curator tool for the system to
scan the system's folder, then:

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

ES-DE's `switch` system doesn't list compressed `.nsz`/`.xcz` files; sync
points them out. Updates and DLC still have to be installed into the
emulator itself, as ES-DE launches only the base game.

## Systems

A Curator game tool tells this tool which ES-DE system its games are by a
header line in its `tui.sh`, and answers two calls:

```
# curator-esde-system: switch
tui.sh --games-dir     # prints the tool's games folder
tui.sh --scan <dir>    # Curator's scan format (see Curator's README)
```

`tools/nintendo-switch` provides `switch`. Each system's folder can also be
set in this tool's ROM folders screen.

## Settings and files

- Settings: `~/.config/curator/es-de.conf` (app folder, ES-DE data folder,
  ROM folder, per-system folders).
- ES-DE's data folder is `~/ES-DE` (or `$ESDE_APPDATA_DIR`): this tool
  writes only `settings/es_settings.xml` (the `ROMDirectory` line; other
  settings are kept) and `gamelists/`.
- Logs: `tools/es-de/logs/` (git-ignored).

Needs `curl` and `jq` to install, `xmllint` (libxml2) is used when present
to check gamelists before writing them.

## Scraping (planned)

Scraping metadata and media from [ScreenScraper](https://www.screenscraper.fr/)
is planned. Its API needs developer credentials, which the ScreenScraper team
issues on their forum, plus your own ScreenScraper account. They'll be kept
only in your local settings, never in this repository. Media will go to
`~/ES-DE/downloaded_media/<system>/<type>/` named after each game file, as
ES-DE expects.

## Tests

`tests/esde_test.sh` runs offline against synthetic data: a fake release
file and AppImages, a temporary ROM folder and ES-DE folder, saved scans,
and an install-then-uninstall round trip. It keeps its manifest in a
temporary config folder, never in `~/.config`.
