---
name: switch-merge
description: Merge Nintendo Switch base game + update + DLC NSPs into single installable NSP(s), one per title (1G1R). Use when the user asks to merge/combine Switch game files, build an installable NSP from base+update+DLC, or troubleshoot a switch-merge.sh run (BKTR errors, digest errors, titlekey errors, wrong output name/version).
argument-hint: [extra switch-merge.sh flags, e.g. -o <dir> or specific files/dirs]
allowed-tools: Bash(*/tools/nintendo-switch/switch-merge.sh *) Bash(find *) Bash(ls *)
---

Run `${CLAUDE_PROJECT_DIR}/tools/nintendo-switch/switch-merge.sh $ARGUMENTS`.
The tool lives in Curator's `tools/nintendo-switch/` directory.

With no arguments, it auto-scans its own directory (`tools/nintendo-switch/`)
for `.nsp`/`.xci` files, groups them by title, and writes merged output to
`tools/nintendo-switch/merged/`. Usually you'll want to pass the user's input
directory and an `-o` output directory explicitly instead.

The default path needs `tools/nintendo-switch/bin/smtool`, built once with
`make -C tools/nintendo-switch/src/smtool` (gcc + OpenSSL dev headers). If it
isn't built, either build it or pass `--pure` (slower, bash-only).

## What it does

Classifies every input NSP by its own cnmt content-meta type
(`Application`/`Patch`/`AddOnContent`) — not filename — groups them by base
title ID, and merges each group (base + optional update + any DLC) into one
installable NSP: `<Name> [<TitleId>][<DisplayVersion>][<DLC count>].nsp`.
Handles multiple different games in one run (1G1R: one game, one ROM per
title). One group failing doesn't stop the others; a summary at the end
reports per-title success/failure.

## After running

Report the batch summary (succeeded/failed per title) plainly. For any
failed title, read the group's own log lines above the summary (prefixed
`==> [<title_id>] ...`) before speculating about the cause.

## Troubleshooting known failure modes

If a group fails, check the error against these **before** proposing new
theories — full technical detail and the story behind each is in
`tools/nintendo-switch/README.md`'s "The debugging story" section:

- **"The titlekey for this Rights ID could not be found"** on later
  install (not from the script itself) — a titlekey-crypto NCA got
  packed without its ticket. Already handled for base-only/standalone
  Program NCAs; if it resurfaces, check whether a new code path is
  copying NCAs without also copying `.tik`/`.cert`.
- **"Game updates cannot be loaded directly. Load the base game
  instead."** on install — either a zero cnmt digest (shouldn't happen,
  the script always builds the Meta NCA twice to set a real one) or an
  update whose Program NCA is BKTR-delta-encoded and wasn't reconstructed
  against the base. Check the group's log for whether the "reconstructing
  full romfs/exefs against base" line appears when the input has an update.
- **Wrong/missing output filename, or `[0]` DLC count when DLC was
  given** — the merged Control NCA's NACP couldn't be read for
  `Name`/`DisplayVersion`. The script falls back to the raw
  `<titleid>.nsp` name and prints a warning; check that warning rather
  than assuming the merge itself failed.
- **"No base (Application) NSP found"**, **"Multiple base/update NSPs
  found"** — classification/grouping issue, not a merge bug.

If an error doesn't match any of these, investigate the actual NCA/cnmt
before editing `switch-merge.sh` — see `tools/nintendo-switch/CLAUDE.md` for
the established investigation approach and prior findings.

## Requirements

`~/.switch/prod.keys` must exist (or pass `-k <keys>`). The pipeline
doesn't use `nstool`/`hacpack`/`hactool`. Curator doesn't include those
prebuilt binaries. If you need them for manual debugging, build them from
source as described in `tools/nintendo-switch/README.md` ("Requirements"),
applying `tools/nintendo-switch/bin/patches/hactool-1.4.0-bktr-layout-fix.patch`
to hactool.
