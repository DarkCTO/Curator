#!/usr/bin/env bash
# esde-uninstall.sh - undoes what esde-install.sh, esde-roms.sh and
# esde-emulators.sh did.
#
# Usage: esde-uninstall.sh [-n] [-H <ES-DE data dir>] [--purge [--backup <file>]]
#
# Reverses each change they recorded (see lib/esde.sh, "manifest"):
#   - Curator's game entries in the ROM folder (launchers or links) are
#     removed, with their folder; your games themselves are never touched;
#   - Curator's system entries in ES-DE's custom_systems/es_systems.xml and
#     its emulator entries in custom_systems/es_find_rules.xml are removed
#     (each file too, if Curator created it and nothing else is in it), and
#     the merged games cache is deleted;
#   - a ROM folder Curator created is removed once nothing but ES-DE's own
#     leftovers are in it (systems.txt, system folders holding only
#     systeminfo.txt); anything else in it is kept;
#   - ES-DE's ROMDirectory setting goes back to what it was;
#   - the ES-DE AppImage Curator downloaded is deleted;
#   - emulator links Curator made are removed, and emulators it moved go
#     back where they came from;
#   - emulators Curator downloaded (esde-emulators.sh) are deleted, with the
#     folders it made for them once empty, and the files it copied for them
#     (e.g. Switch keys) too, unless changed since; Flatpaks it installed for
#     your user are uninstalled (their settings in ~/.var/app stay);
#   - media Curator scraped from ScreenScraper (esde-scrape.sh) are deleted,
#     unless changed since. The list of games ScreenScraper identified is
#     kept (unless --purge), so scraping again needn't redo them. Scraped gamelist
#     fields stay (gamelists are ES-DE's data), and so does your login
#     (remove it in the Scrape screen).
# Something that changed since (a link repointed, a file replaced) is left
# alone and reported.
#
# ES-DE's data folder (~/ES-DE: settings, gamelists, scraped media,
# collections) is kept unless --purge is given. --backup <file> first saves
# it as a .tar.gz archive.
#
#   -n          dry run: say what would happen, change nothing
#   -H <dir>    ES-DE data folder (default ~/ES-DE or $ESDE_APPDATA_DIR)
#   --purge     also delete ES-DE's data folder, and the list of games
#               ScreenScraper identified
#   --backup f  with --purge: archive the data folder to f first
#   -f          run even though ES-DE seems to be running
set -uo pipefail

ESDE_TOOL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$ESDE_TOOL_DIR/lib/esde.sh"

DRY=0; PURGE=0; BACKUP=""; FORCE=0; HOME_DIR="$(esde_home)"
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY=1; shift ;;
        -H) HOME_DIR="$2"; shift 2 ;;
        --purge) PURGE=1; shift ;;
        --backup) BACKUP="$2"; shift 2 ;;
        -f|--force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done
HOME_DIR="$(esde_expand "$HOME_DIR")"; HOME_DIR="${HOME_DIR%/}"
[ -z "$BACKUP" ] || [ "$PURGE" -eq 1 ] || { echo "--backup goes with --purge." >&2; exit 1; }
if [ "$DRY" -eq 0 ] && [ "$FORCE" -eq 0 ] && esde_running; then
    echo "ES-DE is running: quit it first, or pass -f." >&2; exit 1
fi

MANIFEST="$(esde_manifest)"
rc=0; n=0
say()  { if [ "$DRY" -eq 1 ]; then echo "  would: $*"; else echo "  $*"; fi; n=$((n + 1)); }
keep() { echo "  kept: $*"; }
act()  { [ "$DRY" -eq 1 ] || "$@"; }
forget() { [ "$DRY" -eq 1 ] || manifest_remove "$1" "$2"; }

# rows <kind> - the manifest records of one kind (fields after the kind).
rows() { [ -f "$MANIFEST" ] && awk -F'\t' -v k="$1" '$1 == k { sub(/^[^\t]*\t/, ""); print }' "$MANIFEST"; }

[ "$DRY" -eq 1 ] && echo "Dry run: nothing will be changed."
[ -s "$MANIFEST" ] || echo "Nothing recorded as installed by Curator ($(esde_tilde "$MANIFEST") is empty or missing)."

echo "==> ROM folder links"
while IFS=$'\t' read -r link target; do
    [ -n "$link" ] || continue
    if [ -L "$link" ] && [ "$(readlink -f "$link")" = "$(readlink -f "$target" 2>/dev/null || echo "$target")" ]; then
        say "remove link $(esde_tilde "$link") -> $(esde_tilde "$target")"
        act rm -f "$link"; forget romlink "$link"
    elif [ -L "$link" ]; then
        keep "$(esde_tilde "$link") now points elsewhere ($(esde_tilde "$(readlink "$link")"))"; forget romlink "$link"
    elif [ -e "$link" ]; then
        keep "$(esde_tilde "$link") is no longer a link"; forget romlink "$link"
    else
        forget romlink "$link"
    fi
done < <(rows romlink)

echo "==> Curator's game entries"
while IFS= read -r d; do
    [ -n "$d" ] || continue
    if [ ! -d "$d" ] || [ -L "$d" ] || [ ! -f "$d/.curator-entries" ]; then forget romsys "$d"; continue; fi
    cnt=0; other=0
    while IFS= read -r -d '' f; do
        if [ -L "$f" ] || { [ -f "$f" ] && head -n 3 "$f" | grep -q '^# curator-entry:'; }; then
            cnt=$((cnt + 1)); act rm -f "$f"
        elif [ "$(basename "$f")" != systeminfo.txt ]; then
            other=$((other + 1))
        fi
    done < <(find "$d" -mindepth 1 -maxdepth 1 ! -name .curator-entries -print0)
    if [ "$other" -eq 0 ]; then
        say "remove $(esde_tilde "$d") ($cnt game entr$([ "$cnt" -eq 1 ] && echo y || echo ies); the games themselves stay where they are)"
        act rm -f "$d/.curator-entries" "$d/systeminfo.txt"; act rmdir "$d"
    else
        say "remove $cnt game entr$([ "$cnt" -eq 1 ] && echo y || echo ies) from $(esde_tilde "$d")"
        act rm -f "$d/.curator-entries"
        keep "$(esde_tilde "$d"): $other file(s) in it aren't Curator's"
    fi
    forget romsys "$d"
done < <(rows romsys)

while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    [ -d "$dir" ] || { forget romdir "$dir"; continue; }
    # ES-DE's own leftovers: systems.txt and folders with only systeminfo.txt
    others=0
    while IFS= read -r -d '' e; do
        b="$(basename "$e")"
        if [ "$b" = systems.txt ] && [ -f "$e" ] && [ ! -L "$e" ]; then continue; fi
        if [ -d "$e" ] && [ ! -L "$e" ] && [ -z "$(find "$e" -mindepth 1 -maxdepth 1 ! -name systeminfo.txt -print -quit)" ]; then continue; fi
        if [ "$DRY" -eq 1 ] && [ -L "$e" ] && rows romlink | cut -f1 | grep -qxF "$e"; then continue; fi
        if [ "$DRY" -eq 1 ] && [ -d "$e" ] && rows romsys | grep -qxF "$e"; then continue; fi
        others=$((others + 1))
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
    if [ "$others" -eq 0 ]; then
        say "remove the ROM folder $(esde_tilde "$dir") (Curator created it; only ES-DE's own files are left)"
        if [ "$DRY" -eq 0 ]; then
            find "$dir" -mindepth 1 -maxdepth 2 -type f \( -name systeminfo.txt -o -name systems.txt \) -delete
            find "$dir" -mindepth 1 -maxdepth 1 -type d -empty -delete
            rmdir "$dir" 2>/dev/null || { keep "$(esde_tilde "$dir") (couldn't remove it)"; rc=1; }
        fi
        forget romdir "$dir"
    else
        keep "$(esde_tilde "$dir"): it has $others other thing(s) in it"; forget romdir "$dir"
    fi
done < <(rows romdir)

if [ "$PURGE" -eq 0 ]; then
    echo "==> ES-DE settings"
    while IFS=$'\t' read -r file name old; do
        [ -n "$file" ] || continue
        if [ ! -f "$file" ]; then forget setting "$file"; continue; fi
        if [ "$old" = "-" ]; then
            say "remove $name from $(esde_tilde "$file") (it wasn't set before)"
            act esde_setting_remove "$file" "$name"
        else
            say "set $name back to $old in $(esde_tilde "$file")"
            act esde_setting_set "$file" string "$name" "$old"
        fi
        forget setting "$file"
    done < <(rows setting)
fi

echo "==> ES-DE systems"
while IFS= read -r key; do
    [ -n "$key" ] || continue
    file="${key%:*}"; sys="${key##*:}"
    if [ "$(esde_override_state "$file" "$sys")" = curator ]; then
        say "remove Curator's $sys entry from $(esde_tilde "$file")"
        act esde_override_remove "$file" "$sys"
    fi
    forget customsys "$key"
done < <(rows customsys)
while IFS= read -r key; do
    [ -n "$key" ] || continue
    file="${key%:*}"; name="${key##*:}"
    if [ "$(esde_findrule_state "$file" "$name")" = curator ]; then
        say "remove Curator's find rule for $name from $(esde_tilde "$file")"
        act esde_findrule_remove "$file" "$name"
    fi
    forget customrule "$key"
done < <(rows customrule)
while IFS= read -r file; do
    [ -n "$file" ] || continue
    if [ -f "$file" ] && { esde_override_empty "$file" || [ "$DRY" -eq 1 ]; }; then
        if [ "$DRY" -eq 1 ] && ! esde_override_empty "$file" \
            && [ -n "$(awk -v m="$CURATOR_OVERRIDE_MARK" '/<system>|<emulator / { s = 1; o = 0 } s && index($0, m) { o = 1 } /<\/system>|<\/emulator>/ { if (s && !o) print "x"; s = 0 }' "$file")" ]; then
            keep "$(esde_tilde "$file"): it has your own entries"
        else
            say "delete $(esde_tilde "$file") (Curator created it)"
            act rm -f "$file"
            [ "$DRY" -eq 1 ] || rmdir "$(dirname "$file")" 2>/dev/null || true
        fi
    elif [ -f "$file" ]; then
        keep "$(esde_tilde "$file"): it has your own entries"
    fi
    forget customfile "$file"
done < <(rows customfile)

echo "==> Merged games cache"
while IFS= read -r c; do
    [ -n "$c" ] || continue
    if [ -d "$c" ]; then
        size="$(du -sh "$c" 2>/dev/null | cut -f1)"
        say "delete the merged games in $(esde_tilde "$c") ($size; made from your files, which stay)"
        if [ "$DRY" -eq 0 ]; then
            find "$c" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9a-f]{16}' -exec rm -rf -- {} +
            rm -f "$c/launch.log"
            rmdir "$c" 2>/dev/null || keep "$(esde_tilde "$c"): other files are in it"
            rmdir "$(dirname "$c")" 2>/dev/null || true
        fi
    fi
    forget cache "$c"
done < <(rows cache)

echo "==> ES-DE"
while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -f "$f" ] && [ ! -L "$f" ]; then
        say "delete $(esde_tilde "$f")"
        act rm -f "$f" "$f.part"
    fi
    forget appimage "$f"
done < <(rows appimage)

echo "==> Scraped media"
while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    if [ -f "$idx" ]; then
        cnt=0; kept=0
        while IFS=$'\t' read -r f sum; do
            [ -f "$f" ] || continue
            if [ "$(md5sum < "$f" | cut -d' ' -f1)" = "$sum" ]; then
                cnt=$((cnt + 1))
                if [ "$DRY" -eq 0 ]; then rm -f "$f"; rmdir "$(dirname "$f")" "$(dirname "$(dirname "$f")")" 2>/dev/null || true; fi
            else kept=$((kept + 1)); fi
        done < <(sort -u "$idx")
        [ "$cnt" -eq 0 ] || say "delete $cnt media file(s) Curator downloaded from ScreenScraper"
        [ "$kept" -eq 0 ] || keep "$kept media file(s) changed since Curator downloaded them"
        act rm -f "$idx"
    fi
    forget scraped "$idx"
done < <(rows scraped)
# the games ScreenScraper identified (and each ROM's checksums): kept, so
# scraping again needn't read every file and ask again; --purge deletes it
d="${XDG_DATA_HOME:-$HOME/.local/share}/curator/es-de-scrape"
if [ -d "$d" ]; then
    if [ "$PURGE" -eq 1 ]; then say "delete $(esde_tilde "$d") (the games ScreenScraper identified)"; act rm -rf -- "$d"
    else keep "$(esde_tilde "$d") (the games ScreenScraper identified and your ROMs' checksums, so a later scrape needn't redo them; --purge deletes it)"; fi
fi
d="${XDG_CACHE_HOME:-$HOME/.cache}/curator/es-de-scrape"   # where earlier versions kept it
if [ -d "$d" ]; then say "delete $(esde_tilde "$d") (old location of ScreenScraper's answers)"; act rm -rf -- "$d"; fi

echo "==> Emulators"
while IFS=$'\t' read -r f name tag _; do
    [ -n "$f" ] || continue
    if [ -f "$f" ] && [ ! -L "$f" ]; then
        say "delete $(esde_tilde "$f") ($name $tag, downloaded by Curator)"
        act rm -f "$f" "$f.part"
    fi
    [ -d "$f.home" ] && keep "$(esde_tilde "$f.home") ($name's settings, saves and assets: delete it yourself if you don't need them)"
    forget emulator "$f"
done < <(rows emulator)
# files in a folder Curator made for an emulator (an unpacked release) are
# counted per folder rather than listed
declare -A UNPACKED=()
EMUDIRS=()
while IFS=$'\t' read -r d _; do [ -n "$d" ] && EMUDIRS+=("$d"); done < <(rows emudir)
in_emudir() { local d; for d in "${EMUDIRS[@]}"; do [[ "$1" == "$d"/* ]] && { printf '%s\n' "$d"; return 0; }; done; return 1; }
while IFS=$'\t' read -r f sum; do
    [ -n "$f" ] || continue
    if [ -f "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$sum" ]; then
        if ud="$(in_emudir "$f")"; then UNPACKED[$ud]=$(( ${UNPACKED[$ud]:-0} + 1 ))
        else say "delete $(esde_tilde "$f") (put there by Curator)"; fi
        if [ "$DRY" -eq 0 ]; then rm -f "$f"; rmdir "$(dirname "$f")" "$(dirname "$(dirname "$f")")" 2>/dev/null || true; fi
    elif [ -e "$f" ]; then
        keep "$(esde_tilde "$f") changed since Curator copied it"
    fi
    forget emufile "$f"
done < <(rows emufile)
# folders Curator made for emulators: removed once only empty folders are left
while IFS=$'\t' read -r d name; do
    [ -n "$d" ] || continue
    [ -z "${UNPACKED[$d]:-}" ] || say "delete ${UNPACKED[$d]} file(s) Curator unpacked in $(esde_tilde "$d")"
    if [ -d "$d" ] && [ ! -L "$d" ]; then
        if [ "$DRY" -eq 1 ]; then say "delete the folder $(esde_tilde "$d") ($name) once empty"
        else
            find "$d" -depth -type d -empty -delete 2>/dev/null
            if [ -d "$d" ]; then keep "$(esde_tilde "$d") ($name: files of yours, or changed since Curator put them there)"
            else say "delete the folder $(esde_tilde "$d") ($name)"; fi
        fi
    fi
    forget emudir "$d"
done < <(rows emudir)
# Flatpaks Curator installed for your user (no password needed to remove them)
FLATPAK="${ESDE_FLATPAK:-flatpak}"
while IFS=$'\t' read -r id _; do
    [ -n "$id" ] || continue
    if command -v "$FLATPAK" > /dev/null && "$FLATPAK" info --user "$id" > /dev/null 2>&1; then
        say "run: flatpak uninstall --user $id"
        act "$FLATPAK" uninstall --user -y --noninteractive "$id" > /dev/null || keep "$id (flatpak uninstall failed)"
        [ -d "$HOME/.var/app/$id" ] && keep "$(esde_tilde "$HOME/.var/app/$id") ($id's settings and saves: delete it yourself if you don't need them)"
    fi
    forget flatpak "$id"
done < <(rows flatpak)
while IFS=$'\t' read -r r _; do
    [ -n "$r" ] || continue
    if command -v "$FLATPAK" > /dev/null; then
        if [ "$DRY" -eq 0 ] && [ -n "$("$FLATPAK" list --user --app --columns=origin 2>/dev/null | grep -x "$r")" ]; then
            keep "the $r Flatpak remote (other apps of yours come from it)"
        else
            say "run: flatpak remote-delete --user $r (runtimes left over: flatpak uninstall --user --unused)"
            act "$FLATPAK" remote-delete --user "$r" > /dev/null 2>&1 || keep "the $r Flatpak remote (still in use: flatpak uninstall --user --unused, then flatpak remote-delete --user $r)"
        fi
    fi
    forget flatpakremote "$r"
done < <(rows flatpakremote)
while IFS=$'\t' read -r k _; do [ -n "$k" ] && forget seen "$k"; done < <(rows seen)
# system packages: other programs may use them, and removing them needs
# your password, so they're left to you
declare -A PKGS=()
while IFS=$'\t' read -r name pm; do
    [ -n "$name" ] || continue
    PKGS[$pm]+="${PKGS[$pm]:+ }$name"
    forget package "$name"
done < <(rows package)
for pm in "${!PKGS[@]}"; do
    case "$pm" in
        pacman) cmd="sudo pacman -Rs" ;; apt-get) cmd="sudo apt-get remove" ;; dnf) cmd="sudo dnf remove" ;; zypper) cmd="sudo zypper remove" ;; *) cmd="($pm) remove" ;;
    esac
    keep "system packages Curator installed with $pm: ${PKGS[$pm]} (remove them yourself if nothing else uses them: $cmd ${PKGS[$pm]})"
done
while IFS= read -r d; do
    [ -n "$d" ] || continue
    if [ -d "$d" ] && [ "$(basename "$d")" = es-de-resources ]; then
        say "delete $(esde_tilde "$d") (ES-DE's system lists, as read by Curator)"
        act rm -rf -- "$d"
    fi
    forget resources "$d"
done < <(rows resources)
while IFS=$'\t' read -r link src; do
    [ -n "$link" ] || continue
    if [ -L "$link" ] && [ "$(readlink -f "$link")" = "$(readlink -f "$src" 2>/dev/null || echo "$src")" ]; then
        say "remove link $(esde_tilde "$link") (the emulator stays at $(esde_tilde "$src"))"
        act rm -f "$link"
    elif [ -e "$link" ] || [ -L "$link" ]; then
        keep "$(esde_tilde "$link") changed since Curator linked it"
    fi
    forget link "$link"
done < <(rows link)
while IFS=$'\t' read -r f orig; do
    [ -n "$f" ] || continue
    if [ ! -f "$f" ]; then forget moved "$f"; continue; fi
    if [ -e "$orig" ]; then
        keep "$(esde_tilde "$f"): $(esde_tilde "$orig") exists, so it can't go back"; rc=1; forget moved "$f"; continue
    fi
    say "move $(esde_tilde "$f") back to $(esde_tilde "$orig")"
    if [ "$DRY" -eq 0 ]; then
        mkdir -p "$(dirname "$orig")" && mv -n "$f" "$orig" || { keep "$(esde_tilde "$f") (move failed)"; rc=1; }
    fi
    forget moved "$f"
done < <(rows moved)

if [ "$PURGE" -eq 1 ]; then
    echo "==> ES-DE data"
    if [ ! -d "$HOME_DIR" ]; then
        echo "  no data folder at $(esde_tilde "$HOME_DIR")"
    elif [ "$(readlink -f "$HOME_DIR")" = "$(readlink -f "$HOME")" ] || [ "$(readlink -f "$HOME_DIR")" = / ] \
        || { [ ! -e "$HOME_DIR/settings/es_settings.xml" ] && [ ! -d "$HOME_DIR/gamelists" ]; }; then
        echo "  $(esde_tilde "$HOME_DIR") doesn't look like ES-DE's data folder (no settings/es_settings.xml or gamelists/): not deleted" >&2
        rc=1
    else
        size="$(du -sh "$HOME_DIR" 2>/dev/null | cut -f1)"
        if [ -n "$BACKUP" ]; then
            BACKUP="$(esde_expand "$BACKUP")"
            say "save $(esde_tilde "$HOME_DIR") ($size) to $(esde_tilde "$BACKUP")"
            if [ "$DRY" -eq 0 ]; then
                if [ -e "$BACKUP" ]; then echo "  $(esde_tilde "$BACKUP") already exists: nothing deleted" >&2; exit 1; fi
                tar -czf "$BACKUP" -C "$(dirname "$HOME_DIR")" "$(basename "$HOME_DIR")" \
                    || { rm -f "$BACKUP"; echo "  backup failed: nothing deleted" >&2; exit 1; }
            fi
        fi
        say "delete ES-DE's data folder $(esde_tilde "$HOME_DIR") ($size: settings, gamelists, media)"
        act rm -rf -- "$HOME_DIR"
    fi
fi

[ "$DRY" -eq 1 ] || { [ -f "$MANIFEST" ] && [ ! -s "$MANIFEST" ] && rm -f "$MANIFEST"; }
if [ "$PURGE" -eq 0 ] && [ -d "$HOME_DIR" ]; then
    echo "ES-DE's data folder $(esde_tilde "$HOME_DIR") was kept (use --purge to delete it)."
fi
echo "$n change(s) $([ "$DRY" -eq 1 ] && echo "would be made" || echo made)$([ "$rc" -eq 0 ] || echo ", with problems (see above)")."
exit "$rc"
