# Other systems

Curator's catch-all games tool: every system ES-DE knows that has no
Curator tool of its own yet (NES, SNES, PlayStation, Mega Drive, ... 195
systems). It finds their games so they show up in Curator's **Games**
screen, and so the ES-DE tool can hand them to ES-DE.

## How games are found

A **system folder** is a folder in your games folder named after an ES-DE
system, in any case: `nes`, `snes`, `megadrive`, `psx`, `n64`, `gba`, ...
(the `name` column of `systems.tsv`). It can be the games folder's direct
subfolder (`ROMS/nes`) or one level further down (`ROMS/Nintendo/nes`).

Its **games** are the files inside it, subfolders included, with an
extension ES-DE accepts for that system (`.nes .fds .unf .unif .3dsen .zip
.7z` for the NES). Hidden files and folders are skipped. Files that a
`.cue`, `.gdi` or `.m3u` points to belong to that file, so a disc's
tracks or a multi-disc game's discs aren't listed as separate games.
Files are read only by name and size; nothing is changed.

Systems that another Curator tool handles (their `tui.sh` says
`# curator-esde-system: <system>`, e.g. the Switch and NES tools) are left
to that tool.

## Scripts

| Script | What it does |
|---|---|
| `other-scan.sh` | Lists the games: `other-scan.sh ~/ROMS` prints Curator's scan format (`GROUP`/`FILE` lines; a game's id is `<system>/<path in the system folder>`); `--systems` lists the system folders found with their number of games; `--skip`, `--only` choose systems. |
| `update-systems.sh` | Rebuilds `systems.tsv` (name, full name, extensions) from ES-DE's latest `es_systems.xml` for Linux, or from a file you give it. Needs `xmllint`. |
| `tui.sh` | The menu: **Systems** (the system folders found, then their games; pick one for its details, what a zip holds with each file's CRC32, and its CRC32/MD5/SHA-1/SHA-256) and **Setup** (games folder, update the system list). Curator's Games screen also calls `--scan`, `--game`, `--games-dir [<system>]` and `--systems`. |

## With ES-DE

The tool's header says `# curator-esde-generic: yes`, so the ES-DE tool
(Frontends > ES-DE > ROMs) lists every system folder it finds. When you
make the entries, `~/ROMs/<system>` becomes a link to that folder, which
ES-DE lists as it is. An empty folder there is replaced; one holding other
files is left alone. The link is recorded, so ES-DE's uninstall (or
"Remove Curator's entries") removes it again. Your games aren't moved or
changed. The default emulator ES-DE names for the system is set up where
Curator knows how to download it. For the others (e.g. RetroArch, ES-DE's
default for many of these systems), the ES-DE tool tells you where to put it.

## Tests

`bash tests/other_test.sh`: system folders found by name, case and depth;
folders without games left out; extensions; `.cue`/`.gdi`/`.m3u` grouping;
`--skip`/`--only`; claimed systems; `--games-dir <system>`. All synthetic
(empty files).

`systems.tsv` comes from ES-DE's `es_systems.xml` (MIT licence).
