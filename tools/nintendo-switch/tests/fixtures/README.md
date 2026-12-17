# Test fixtures

`tests/run.sh` compares the bash implementation (`lib/*.sh`) against
`bin/smtool` on the files in this folder. Any test whose fixture is missing
prints `SKIP` instead of failing.

## Tracked in git

Hand-built synthetic files that contain no game data:

| File | Used by |
| --- | --- |
| `bktr_header_section1.bin` | `bktr-headers`: a decrypted NCA header with a BKTR superblock at section 1 and none at section 0 |
| `bktr_reloc_2bucket.bin` | `bktr-relocations`: a 2-bucket relocation table (catches the fixed 0x4000 bucket-stride bug) |
| `bktr_subsec_2bucket.bin` | `bktr-subsections`: a 2-bucket subsection table |

## Local only (git-ignored)

These come from, or are modeled on, real game dumps, so they're copyrighted
and can include title keys. They're never committed. To run their tests,
put your own copies here under these names:

| File | What it is |
| --- | --- |
| `application.cnmt`, `patch.cnmt`, `addoncontent.cnmt` | Decrypted content-meta (cnmt) for a base game, an update and a DLC |
| `control.nacp`, `control_slot1.nacp` | A game's NACP; `control_slot1` has the AmericanEnglish name empty and the name only in slot 1 |
| `control.nca` | A complete Control NCA (also needs `~/.switch/prod.keys`) |
| `control.romfs`, `control_romfs_dir/` | That Control NCA's decrypted RomFs, and the same RomFs extracted to a folder |
| `control_standard.nca_header`, `program_titlekey.nca_header` | Encrypted NCA headers: one standard-crypto, one titlekey-crypto |
| `meta.pfs0` | The PFS0 partition from a Meta NCA |
| `ticket.tik` | A common ticket |
| `xci_root.hfs0` | The root HFS0 header region of an XCI |
