# DATs

Gets the latest **No-Intro** and **Redump** DATs and keeps them up to date.
A DAT lists every known good dump of a system's games (names, sizes and
checksums), and games are verified against it. No-Intro covers cartridge
and download systems (NES, SNES, Game Boy, ...). Redump covers disc systems
(PlayStation, Saturn, Mega CD, GameCube, ...).

Run `./tui.sh` here, or `./curator` > Tools > DATs. Like every Curator
tool, it works on its own.

| Menu | |
|---|---|
| Status | the DATs you have: version, when fetched, where from |
| Yours | the DATs for the system folders in your games folder (previewed first) |
| No-Intro / Redump | tick the DATs you want from what each source offers |
| Everything | every DAT of both (about 150 files) |
| Update | refresh the ones you have |
| Import | a DAT or zip you downloaded yourself |

## From the command line

```
./dats.sh list [no-intro | redump]       what each source offers, marking the ones you have
./dats.sh get snes psx                   by ES-DE system (see systems.tsv)
./dats.sh get "Nintendo - Game Boy"      by No-Intro DAT name
./dats.sh get redump:ss                  by Redump code (no-intro:<name> works too)
./dats.sh get --mine [<games folder>]    the DATs for the systems in your games folder
./dats.sh get --all [no-intro | redump]  everything
./dats.sh update                         refresh every DAT you have
./dats.sh status
./dats.sh import <file.dat | file.zip>   e.g. DAT-o-MATIC's daily No-Intro pack
./dats.sh path <system>                  the DAT file(s) you have for an ES-DE system
./dats.sh -n ...                         dry run
```

A DAT you have is downloaded again only when it changed, so `get` and
`update` cost a small request per DAT when nothing is new.

`--mine` looks at the folders in your games folder (Curator's, from Setup,
unless you name one), directly inside it or one level down. A folder named
after an ES-DE system (`snes`, `psx`, `segacd`, any case) gets that
system's DAT. `systems.tsv` maps 104 ES-DE systems to their DAT. Systems
with no No-Intro or Redump DAT (arcade, computers with no dump project)
are left out.

## Sources

- **No-Intro**: [libretro-database](https://github.com/libretro/libretro-database)'s
  copy of the No-Intro DATs, kept up to date there. One request to GitHub
  lists them all with each file's git checksum. A DAT is downloaded only
  when that checksum changed, and the download is checked against it.
  No-Intro's own site ([DAT-o-MATIC](https://datomatic.no-intro.org)) has
  no direct download links. For its newest lists, download its daily pack
  there and import it.
- **Redump**: [redump.org](http://redump.org/downloads/)'s own DATs, the
  newest there are. The DAT's dated file name (from the server) tells
  whether it changed. redump.org serves only plain HTTP and publishes no
  checksums, so each download is checked to be a zip holding a Redump DAT,
  and its SHA-256 is recorded. A few Redump DATs need a redump.org login.
  Download those there and import them. redump.org is sometimes slow or
  busy (HTTP 503); requests are retried twice.

A DAT you imported is kept by `update`. `get <it> --force` replaces it with
the downloaded one.

## Where things are

- DATs: `~/.local/share/curator/dats/no-intro/` and `.../redump/` (or
  `$DATS_DIR`), with `state.tsv` recording each one's version, fetch time
  and origin. Never in Curator's folder.
- Logs: `tools/dats/logs/` (git-ignored).

Needs `curl`, `jq` and `unzip`. Tests: `tests/dats_test.sh` (offline: a fake
GitHub listing and a fake redump.org on 127.0.0.1).
