# eXo

Makes an [eXo](https://www.retro-exo.com) collection part of your games
folder. So far that's eXoWin3x, 1,138 Windows 3.x games. Each game gets a
launcher, `<Game (year)>.sh`, in your games folder's `windows3x/`. The
launcher starts the game in [rust-dos](https://github.com/dividebysandwich/rust-dos)
with eXo's own configuration. The game stays in the collection's zip, so
the collection is only read, never changed or copied, and eXo's setup
doesn't need to have been run.

Run `./tui.sh` here (or `./curator` > Converters > eXo). It works on its
own, so this folder can be copied anywhere without the rest of Curator.

## What it makes

```
<games folder>/windows3x/
    101 Dalmatians - Escape From DeVil Manor (1997).sh   one launcher per game
    ...
    eXoWin3x/                     what the launchers need (ES-DE skips it)
        run.sh                    finds rust-dos and starts a game
        eXo/eXoWin3x/!win3x/...   eXo's configurations and each game's extras
        eXo/eXoWin3x/*.zip        links to the collection's game zips
```

A launcher runs `rust-dos --import eXo/eXoWin3x/!win3x/<game>/dosbox.conf`.
rust-dos reads eXo's configuration and runs the game from its zip. It
keeps its own copy of the game's settings, and the game's saves, in its
own folders. Options given to a launcher go to rust-dos
(`"Game (1993).sh" --fullscreen`).

The configurations come from the collection's `Content/!Win3Xmetadata.zip`,
or from `eXo/eXoWin3x/!win3x` once eXo's setup has unpacked it. They
include each game's extras: manuals, and the alternate launchers eXo
offers in its menus. Together they take about 700 MB. The game zips
(346 GB) stay where they are.

Converting again brings it up to date. New games are added, and games
gone from the collection lose their launcher. Launchers and folders that
aren't the converter's are never touched. `--remove` takes out what it
made.

## rust-dos

The launchers look for rust-dos in this order:

1. `RUSTDOS=` in the environment
2. the setting in `~/.config/curator/exo.conf` (Setup)
3. `rust-dos` on the PATH
4. a `rust-dos*.AppImage` in `~/Applications`, `~/AppImages`,
   `~/.local/bin` or `~/bin`
5. `~/.cargo/bin/rust-dos`

eXo games need a rust-dos that imports eXo configurations with the games
left in their zips, and knows eXo's own fixes. Until that is part of a
rust-dos release, it's the `exo/combined` branch of the
[DarkCTO/rust-dos](https://github.com/DarkCTO/rust-dos) fork, where
eXoWin3x's games and menu paths have been checked one by one. Its issues
list each game's state.

## In Curator and ES-DE

The tool's games show up in Curator's Games screen (`tui.sh --scan`,
`--game`). Each one lists its launcher, the game zip in the collection,
and its extras. `# curator-esde-system: windows3x` with
`# curator-esde-launchers: yes` tells the ES-DE tool that each game is a
launcher that starts itself. ES-DE's `windows3x` folder gets one entry per
game, and a `windows3x` entry in `custom_systems/es_systems.xml` runs the
launchers. Play in Curator runs the launcher too. ES-DE's scraper finds
the games by their eXo names (`Name (year)`).

The Other systems tool leaves `windows3x` to this one. Other Windows 3.x
files in that folder are no longer listed in ES-DE.

## Other eXo collections

`packs.tsv` lists the collections the converter knows. eXoDOS is laid out
the same way (`eXo/eXoDOS/!dos/<game>/dosbox.conf`, games in
`eXo/eXoDOS/<Game (year)>.zip`). Adding it takes one line there and a
`curator-esde-system: dos` line in `tui.sh`, once it's been tried on the
real collection. eXoWin9x is laid out differently (`!win9x/<year>/<game>`).

## Scripts

| Script | What it does |
|---|---|
| `exo-convert.sh [-n] <collection> <games folder>` | Converts every known collection in `<collection>/eXo/`, or brings it up to date (`-n`: a dry run). `--remove <games folder> [<pack>]` takes it out. `--packs` lists the known collections. |
| `exo-scan.sh [--curator] <folder>...` | The converted games: in a games folder (its system folders) or a system folder. |
| `lib/run.sh` | Copied into each converted collection. It finds rust-dos and starts a game. |
| `tui.sh` | The menu: **Setup** (the collection, your games folder, rust-dos, logs), **Convert** (with a preview first), **Browse** (play a game, see its configuration, open its extras), and **Remove**. Logs go to `tools/exo/logs/`. |

## Tests

`bash tests/exo_test.sh` builds a made-up collection laid out like
eXoWin3x: configurations in a `Content/` zip, and games that are a few
bytes. It uses a fake rust-dos that records how it was started. It checks:

- the dry run
- the launchers, and the links to the collection's zips (including a zip
  spelled differently from its launcher)
- that the collection is never changed
- that your own files are left alone
- the launchers run from a link (as ES-DE starts them), and finding
  rust-dos
- the scan
- converting again after a game is gone
- a collection where eXo's setup has been run
- remove
