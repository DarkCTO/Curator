#!/usr/bin/env bash
# dats_test.sh - offline tests for dats.sh: a fake No-Intro listing
# (file://) and a fake redump.info (a local HTTP server on 127.0.0.1).
# Everything happens in a temp folder; HOME and XDG_* point there too.
set -uo pipefail
T="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
D="$T/dats.sh"
W="$(mktemp -d)"
SRV_PID=""
trap '[ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null; rm -rf "$W"' EXIT
export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_CACHE_HOME="$W/cache" XDG_DATA_HOME="$W/data"
mkdir -p "$HOME"
export DATS_DIR="$W/dats"
pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
has() { grep -qF -- "$2" <<< "$1" && ok || bad "$3: expected \"$2\" in: $1"; }
hasnt() { grep -qF -- "$2" <<< "$1" && bad "$3: unexpected \"$2\" in: $1" || ok; }
command -v jq > /dev/null || { echo "jq is needed for these tests"; exit 1; }
command -v python3 > /dev/null || { echo "python3 is needed for these tests"; exit 1; }

# ---------------------------------------------------------------- fake No-Intro
NI="$W/ni"; mkdir -p "$NI"
mkdat() {   # mkdat <file> <name> <version>
    printf 'clrmamepro (\n\tname "%s"\n\tdescription "%s"\n\tversion "%s"\n)\n\ngame (\n\tname "Test Game (World)"\n\trom ( name "Test Game (World).bin" size 4 crc 12345678 )\n)\n' "$2" "$2" "$3" > "$1"
}
blob() { { printf 'blob %s\0' "$(stat -c %s "$1")"; cat "$1"; } | sha1sum | cut -d' ' -f1; }
listing() {   # write the API listing from the files in $NI
    local f first=1
    { echo '['
      for f in "$NI"/*.dat; do
          [ "$first" -eq 1 ] || echo ','; first=0
          jq -n --arg n "$(basename "$f")" --arg s "$(blob "$f")" --arg u "$f" '{name: $n, type: "file", sha: $s, download_url: ("file://" + ($u | gsub(" "; "%20")))}'
      done
      echo ',{"name": "README.md", "type": "file", "sha": "x", "download_url": "file:///nonexistent"}'
      echo ']'; } > "$W/ni.json"
}
mkdat "$NI/Nintendo - Super Nintendo Entertainment System.dat" "Nintendo - Super Nintendo Entertainment System" "20261201-000000"
mkdat "$NI/Nintendo - Game Boy.dat" "Nintendo - Game Boy" "20261101-000000"
mkdat "$NI/Commodore - Amiga.dat" "Commodore - Amiga" "20261101-000000"
listing
export DATS_NOINTRO_API="file://$W/ni.json"

# ---------------------------------------------------------------- fake Redump
RD="$W/rd"; mkdir -p "$RD"
cat > "$RD/downloads.html" <<'EOF'
<html><body><table>
<tr><th>System</th><th>Datfile</th></tr>
<tr>   <td>Sony - PlayStation</td>  <td><time>2026-12-01</time></td><td><a href="/datfile/PSX">Datfile</a> <a href="/cues/PSX">Cuesheets</a> <a href="/bios/PSX">BIOS</a></td></tr>
<tr>   <td>Sega - Mega CD &amp; Sega CD</td><td><a href="/datfile/MCD">Datfile</a> <a href="/bios/MCD">BIOS</a></td></tr>
<tr>   <td>Broken</td><td><a href="/datfile/BROKEN">Datfile</a></td></tr>
</table></body></html>
EOF
mkrd() {   # mkrd <code> <system name> <stamp>  -> $RD/<code>.zip + its name
    local d="$W/mk/$1"; rm -rf "$d"; mkdir -p "$d"
    printf '<?xml version="1.0"?>\n<datafile>\n\t<header>\n\t\t<name>%s</name>\n\t\t<version>%s</version>\n\t\t<homepage>redump.org</homepage>\n\t</header>\n</datafile>\n' "$2" "$3" > "$d/$2 ($3).dat"
    python3 -I -c 'import sys, zipfile, os
with zipfile.ZipFile(sys.argv[1], "w") as z: z.write(sys.argv[2], os.path.basename(sys.argv[2]))' "$RD/$1.zip" "$d/$2 ($3).dat"
    printf '%s - Datfile (1) (%s).zip' "$2" "$3" > "$RD/$1.name"
}
mkrd psx "Sony - PlayStation" "2026-12-01 10-00-00"
mkrd mcd "Sega - Mega CD & Sega CD" "2026-11-01 10-00-00"
# redump.info serves BIOS DATs unzipped, at /bios/<CODE>
printf '<?xml version="1.0"?>\n<datafile>\n\t<header>\n\t\t<name>Sega - Mega CD - BIOS Images</name>\n\t\t<version>2026-06-16</version>\n\t\t<author>redump</author>\n\t</header>\n</datafile>\n' > "$RD/mcd-bios.dat"
printf 'Sega - Mega CD & Sega CD - BIOS Images (3) (2026-06-16).dat' > "$RD/mcd-bios.name"
echo "not a zip" > "$RD/broken.zip"; printf 'Broken - Datfile (1) (2026-01-01 00-00-00).zip' > "$RD/broken.name"
mkdir -p "$W/bin"
cat > "$W/bin/srv.py" <<'EOF'
import http.server, os, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, body_too):
        p = self.path
        if "?download=" in p and os.path.exists(os.path.join(root, "tosec.zip")):   # TOSEC's pack
            data = open(os.path.join(root, "tosec.zip"), "rb").read()
            self.send_response(200); self.send_header("Content-Type", "application/x-zip")
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % open(os.path.join(root, "tosec.name")).read())
        elif p == "/downloads":                                                    # TOSEC's releases
            data = open(os.path.join(root, "tosec.html"), "rb").read()
            self.send_response(200); self.send_header("Content-Type", "text/html")
        elif p.startswith("/downloads/category/") and os.path.exists(os.path.join(root, "cat-" + p.split("/")[3] + ".html")):
            data = open(os.path.join(root, "cat-" + p.split("/")[3] + ".html"), "rb").read()
            self.send_response(200); self.send_header("Content-Type", "text/html")
        elif p == "/rd/downloads":                                                 # Redump's downloads
            data = open(os.path.join(root, "downloads.html"), "rb").read()
            self.send_response(200); self.send_header("Content-Type", "text/html")
        elif p.startswith("/rd/datfile/") and os.path.exists(os.path.join(root, p.split("/")[3].lower() + ".zip")):
            c = p.split("/")[3].lower()                                            # redump.info: /datfile/PSX
            data = open(os.path.join(root, c + ".zip"), "rb").read()
            name = open(os.path.join(root, c + ".name")).read()
            self.send_response(200); self.send_header("Content-Type", "application/zip")
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % name)
        elif p.startswith("/rd/bios/") and os.path.exists(os.path.join(root, p.split("/")[3].lower() + "-bios.dat")):
            c = p.split("/")[3].lower() + "-bios"
            data = open(os.path.join(root, c + ".dat"), "rb").read()
            self.send_response(200); self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % open(os.path.join(root, c + ".name")).read())
        else:
            data = b"not found"; self.send_response(404)
        self.send_header("Content-Length", str(len(data))); self.end_headers()
        if body_too: self.wfile.write(data)
    def do_GET(self): self.send(True)
    def do_HEAD(self): self.send(False)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2], "w").write(str(s.server_address[1]))
s.serve_forever()
EOF
python3 -I "$W/bin/srv.py" "$RD" "$W/port" & SRV_PID=$!
for _ in $(seq 50); do [ -s "$W/port" ] && break; sleep 0.1; done
[ -s "$W/port" ] || { echo "the test server didn't start"; exit 1; }
export DATS_REDUMP_URL="http://127.0.0.1:$(cat "$W/port")/rd" DATS_TOSEC_URL="http://127.0.0.1:$(cat "$W/port")"
export DATS_PACK_DIR="$W/packs"

# ---------------------------------------------------------------- fake TOSEC
tosec_release() {   # tosec_release <category> <date> <dat names...> - a release page and its pack
    local cat="$1" date="$2" d="$W/mkt/$1" n; shift 2
    rm -rf "$d"; mkdir -p "$d"
    for n in "$@"; do
        mkdir -p "$d/$(dirname "$n")"
        printf '<?xml version="1.0"?>\n<datafile>\n\t<header>\n\t\t<name>%s</name>\n\t\t<category>TOSEC</category>\n\t\t<version>%s</version>\n\t</header>\n</datafile>\n' "$(basename "$n" .dat)" "$date" > "$d/$n"
    done
    echo "readme" > "$d/readme.txt"
    ( cd "$d" && python3 -I -c 'import sys, zipfile, os
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for r, _, fs in os.walk("."):
        for f in fs: z.write(os.path.join(r, f), os.path.relpath(os.path.join(r, f), "."))' "$RD/tosec.zip" )
    printf 'TOSEC - DAT Pack - Complete (%s) (TOSEC-v%s).zip' "$#" "$date" > "$RD/tosec.name"
    printf '<html><a href="/downloads/category/%s?download=1:tosec-dat-pack-complete-%s">pack</a></html>' "$cat" "$date" > "$RD/cat-$cat.html"
    { printf '<html>'; for c in "$RD"/cat-*.html; do c="$(basename "$c" .html)"; printf '<a href="/downloads/category/%s">r</a>' "${c#cat-}"; done
      printf '<a href="/downloads/category/22-datfiles">dats</a></html>'; } > "$RD/tosec.html"
}
tosec_release 59-2025-03-13 2025-03-13 \
    "TOSEC/Commodore Amiga - Games - [ADF] (TOSEC-v2025-01-30_CM).dat" \
    "TOSEC/Commodore Amiga - Demos (TOSEC-v2024-01-01_CM).dat" \
    "TOSEC/Commodore Amiga CD32 - Games (TOSEC-v2024-01-01_CM).dat" \
    "TOSEC-ISO/Commodore Amiga - Games - [ISO] (TOSEC-v2023-01-01_CM).dat" \
    "TOSEC-PIX/Commodore Amiga - Manuals (TOSEC-v2020-01-01_CM).dat"

# ---------------------------------------------------------------- list
out="$(bash "$D" list 2>&1)"
has "$out" "Nintendo - Game Boy" "list no-intro"
has "$out" "Sony - PlayStation" "list redump"
has "$out" "psx-bios" "list redump bios"
has "$out" "Sega - Mega CD & Sega CD" "list unescapes &amp;"
hasnt "$out" "README" "list only DATs"
out="$(bash "$D" list --tsv redump)"
has "$out" $'redump\tpsx\tSony - PlayStation\t0' "tsv redump"

# ---------------------------------------------------------------- get
out="$(bash "$D" -n get snes 2>&1)"
has "$out" "would: download No-Intro: Nintendo - Super Nintendo Entertainment System" "dry run"
[ ! -e "$DATS_DIR/no-intro" ] && ok || bad "dry run wrote files"
out="$(bash "$D" get snes 2>&1)"; r=$?
[ "$r" -eq 0 ] && ok || bad "get snes exit $r: $out"
has "$out" "got: No-Intro Nintendo - Super Nintendo Entertainment System (20261201-000000)" "get snes"
[ -f "$DATS_DIR/no-intro/Nintendo - Super Nintendo Entertainment System.dat" ] && ok || bad "snes DAT file"
out="$(bash "$D" get snes 2>&1)"
has "$out" "up to date: Nintendo - Super Nintendo Entertainment System" "second get"
out="$(bash "$D" get "nintendo - game boy" 2>&1)"
has "$out" "got: No-Intro Nintendo - Game Boy" "get by DAT name (any case)"
out="$(bash "$D" get psx 2>&1)"
has "$out" "got: Redump Sony - PlayStation (2026-12-01 10-00-00" "get psx"
[ -f "$DATS_DIR/redump/Sony - PlayStation.dat" ] && ok || bad "psx DAT file"
out="$(bash "$D" get psx 2>&1)"
has "$out" "up to date: Sony - PlayStation" "second psx"
out="$(bash "$D" get redump:psx-bios 2>&1)"; r=$?
[ "$r" -ne 0 ] && ok || bad "missing redump DAT should fail"
out="$(bash "$D" get redump:mcd-bios 2>&1)"; r=$?
[ "$r" -eq 0 ] && ok || bad "redump BIOS DAT (unzipped): $out"
[ -f "$DATS_DIR/redump/Sega - Mega CD & Sega CD - BIOS.dat" ] && ok || bad "redump BIOS DAT file: $(ls "$DATS_DIR/redump")"
out="$(bash "$D" get redump:broken 2>&1)"; r=$?
has "$out" "isn't a zip holding a Redump DAT" "broken zip"
[ ! -e "$DATS_DIR/redump/Broken.dat" ] && ok || bad "broken zip kept"
out="$(bash "$D" get nosuchthing 2>&1)"; r=$?
[ "$r" -ne 0 ] && ok || bad "unknown target should fail"
has "$out" "Don't know \"nosuchthing\"" "unknown target"

# a tampered download is discarded
cp "$NI/Nintendo - Game Boy.dat" "$W/gb.bak"
mkdat "$NI/Nintendo - Game Boy.dat" "Nintendo - Game Boy" "20261215-000000"; listing
echo "tampered" >> "$NI/Nintendo - Game Boy.dat"
out="$(bash "$D" get gb 2>&1)"; r=$?
has "$out" "doesn't match GitHub's checksum" "tampered"
grep -q 20261101 "$DATS_DIR/no-intro/Nintendo - Game Boy.dat" && ok || bad "tampered replaced the old DAT"

# ---------------------------------------------------------------- update
mkdat "$NI/Nintendo - Game Boy.dat" "Nintendo - Game Boy" "20261215-000000"; listing
mkrd psx "Sony - PlayStation" "2026-12-15 10-00-00"
out="$(bash "$D" -n update 2>&1)"
has "$out" "would: download No-Intro: Nintendo - Game Boy" "update dry gb"
has "$out" "would: download Redump: Sony - PlayStation" "update dry psx"
has "$out" "up to date: Nintendo - Super Nintendo Entertainment System" "update dry snes"
out="$(bash "$D" update 2>&1)"
has "$out" "updated: No-Intro Nintendo - Game Boy (20261215-000000)" "update gb"
has "$out" "updated: Redump Sony - PlayStation (2026-12-15 10-00-00" "update psx"
grep -q 20261215 "$DATS_DIR/no-intro/Nintendo - Game Boy.dat" && ok || bad "gb file updated"

# ---------------------------------------------------------------- status / path
out="$(bash "$D" status 2>&1)"
has "$out" "Nintendo - Game Boy  (20261215-000000" "status gb"
has "$out" "from redump.info" "status origin"
out="$(bash "$D" path sfc)"
[ "$out" = "$DATS_DIR/no-intro/Nintendo - Super Nintendo Entertainment System.dat" ] && ok || bad "path sfc: $out"
bash "$D" path saturn > /dev/null 2>&1 && bad "path for a DAT not had" || ok

# ---------------------------------------------------------------- --mine
G="$W/games"; mkdir -p "$G/Nintendo/SNES" "$G/segacd" "$G/notasystem" "$G/.hidden/psx"
out="$(bash "$D" -n get --mine "$G" 2>&1)"
has "$out" "snes: no-intro Nintendo - Super Nintendo Entertainment System" "mine snes (depth 2, any case)"
has "$out" "would: download Redump: Sega - Mega CD & Sega CD" "mine segacd"
hasnt "$out" "notasystem" "mine skips unknown"
hasnt "$out" "Sony" "mine skips hidden"
mkdir -p "$XDG_CONFIG_HOME/curator"; echo "GAMES_DIR=$G" > "$XDG_CONFIG_HOME/curator/curator.conf"
out="$(bash "$D" -n get --mine 2>&1)"
has "$out" "DATs for the systems in $G" "mine default folder"

# ---------------------------------------------------------------- --all
out="$(bash "$D" -n get --all redump 2>&1)"
has "$out" "would: download Redump: Sega - Mega CD" "all redump"
hasnt "$out" "No-Intro" "all redump only"

# ---------------------------------------------------------------- import
mkdat "$W/imp.dat" "Nintendo - Game Boy (20261216-123456)" "20261216-123456"
out="$(bash "$D" import "$W/imp.dat" 2>&1)"
has "$out" "imported: no-intro Nintendo - Game Boy (20261216-123456)" "import strips the date"
grep -q 20261216 "$DATS_DIR/no-intro/Nintendo - Game Boy.dat" && ok || bad "import replaced the file"
out="$(bash "$D" update 2>&1)"
has "$out" "kept: Nintendo - Game Boy (you imported it" "update keeps imports"
python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z: z.write(sys.argv[2], "x/pack.dat")' "$W/pack.zip" "$W/imp.dat"
out="$(bash "$D" import "$W/pack.zip" 2>&1)"
has "$out" "imported: no-intro Nintendo - Game Boy" "import zip"
echo "hello" > "$W/no.dat"
out="$(bash "$D" import "$W/no.dat" 2>&1)"; r=$?
has "$out" "not a DAT" "import junk"
out="$(bash "$D" get gb --force 2>&1)"
has "$out" "updated: No-Intro Nintendo - Game Boy" "--force replaces an import"

# ---------------------------------------------------------------- TOSEC
out="$(bash "$D" list 2>&1)"
has "$out" "TOSEC: dats.sh list tosec (downloads" "list mentions TOSEC without downloading"
[ ! -e "$DATS_PACK_DIR" ] && ok || bad "list downloaded the TOSEC pack"
out="$(bash "$D" -n get amiga 2>&1)"
has "$out" "would: download the TOSEC DAT pack of 2025-03-13" "dry run pack"
has "$out" "would: get TOSEC: Commodore Amiga (from the pack of 2025-03-13)" "dry run platform"
out="$(bash "$D" list tosec 2>&1)"
has "$out" "TOSEC (tosecdev.org, pack of 2025-03-13)" "list tosec"
has "$out" "  Commodore Amiga  (3)" "list tosec counts TOSEC and TOSEC-ISO, not PIX"
has "$out" "  Commodore Amiga CD32  (1)" "list tosec CD32"
[ -f "$DATS_PACK_DIR/TOSEC-2025-03-13.zip" ] && ok || bad "pack kept"
out="$(bash "$D" get amiga 2>&1)"; r=$?
[ "$r" -eq 0 ] && ok || bad "get amiga exit $r: $out"
has "$out" "got: TOSEC Commodore Amiga (3 DATs, 2025-03-13)" "get amiga"
has "$out" "got: No-Intro Commodore - Amiga" "get amiga gets every source"
A="$DATS_DIR/tosec/Commodore Amiga"
[ -f "$A/Commodore Amiga - Games - [ADF].dat" ] && [ -f "$A/Commodore Amiga - Games - [ISO].dat" ] && [ -f "$A/Commodore Amiga - Demos.dat" ] && ok || bad "amiga DATs: $(ls "$A")"
[ ! -e "$A/Commodore Amiga - Manuals.dat" ] && ok || bad "PIX DAT taken"
[ ! -e "$DATS_DIR/tosec/Commodore Amiga CD32" ] && ok || bad "CD32 taken for amiga"
rm -f "$RD/tosec.zip"   # from now on the pack can't be downloaded again
out="$(bash "$D" get amiga 2>&1)"
has "$out" "up to date: TOSEC Commodore Amiga" "second get amiga"
out="$(bash "$D" get "tosec:commodore amiga cd32" 2>&1)"
has "$out" "got: TOSEC Commodore Amiga CD32 (1 DATs" "another platform from the kept pack"
out="$(bash "$D" path amiga)"
[ "$(wc -l <<< "$out")" -eq 4 ] && ok || bad "path amiga: $out"
out="$(bash "$D" status)"
has "$out" "tosec     Commodore Amiga  (3 DATs; pack of 2025-03-13" "status tosec"
out="$(bash "$D" list 2>&1)"
has "$out" "  Commodore Amiga  (3)  [have]" "list shows the kept pack"
out="$(bash "$D" get tosec:Nope 2>&1)"; r=$?
[ "$r" -ne 0 ] && ok || bad "unknown platform should fail"
has "$out" "TOSEC has no platform named \"Nope\"" "unknown platform"

# a newer release: downloaded once, platforms updated, the old pack removed
tosec_release 60-2025-09-01 2025-09-01 \
    "TOSEC/Commodore Amiga - Games - [ADF] (TOSEC-v2025-08-30_CM).dat" \
    "TOSEC/Commodore Amiga - Demos (TOSEC-v2025-08-01_CM).dat" \
    "TOSEC/Commodore Amiga - Applications (TOSEC-v2025-08-01_CM).dat" \
    "TOSEC/Commodore Amiga CD32 - Games (TOSEC-v2025-08-01_CM).dat" \
    "TOSEC-ISO/Commodore Amiga - Games - [ISO] (TOSEC-v2025-08-01_CM).dat"
out="$(bash "$D" update 2>&1)"
has "$out" "updated: TOSEC Commodore Amiga (4 DATs, 2025-09-01)" "update amiga"
has "$out" "updated: TOSEC Commodore Amiga CD32 (1 DATs, 2025-09-01)" "update cd32"
[ "$(grep -c 'Downloading the TOSEC DAT pack' <<< "$out")" -eq 1 ] && ok || bad "pack downloaded more than once: $out"
[ ! -e "$DATS_PACK_DIR/TOSEC-2025-03-13.zip" ] && [ -f "$DATS_PACK_DIR/TOSEC-2025-09-01.zip" ] && ok || bad "old pack not replaced: $(ls "$DATS_PACK_DIR")"

# a broken newer pack is discarded; offline, the kept pack is used
tosec_release 61-2026-01-01 2026-01-01 "TOSEC/Commodore Amiga - Demos (TOSEC-v2026-01-01_CM).dat"
echo "not a zip" > "$RD/tosec.zip"
out="$(bash "$D" update 2>&1)"
has "$out" "isn't a whole zip of TOSEC DATs: discarded" "broken pack"
[ -f "$A/Commodore Amiga - Applications.dat" ] && ok || bad "broken pack changed the DATs"
out="$(DATS_TOSEC_URL="http://127.0.0.1:1" bash "$D" get tosec:"Commodore Amiga" --force 2>&1)"
has "$out" "Using the TOSEC pack here (2025-09-01)" "offline uses the kept pack"
has "$out" "updated: TOSEC Commodore Amiga (4 DATs, 2025-09-01)" "offline --force"

# import: TOSEC's pack zip, and a single TOSEC DAT
cp "$DATS_PACK_DIR/TOSEC-2025-09-01.zip" "$W/TOSEC - DAT Pack - Complete (5) (TOSEC-v2025-09-01).zip"
out="$(DATS_PACK_DIR="$W/packs2" bash "$D" import "$W/TOSEC - DAT Pack - Complete (5) (TOSEC-v2025-09-01).zip" 2>&1)"
has "$out" "The TOSEC pack of 2025-09-01 is ready" "import pack"
[ -f "$W/packs2/TOSEC-2025-09-01.zip" ] && ok || bad "imported pack kept"
printf '<?xml version="1.0"?>\n<datafile>\n\t<header>\n\t\t<name>Sinclair ZX Spectrum - Games - [TZX]</name>\n\t\t<category>TOSEC</category>\n\t\t<version>2026-02-02</version>\n\t</header>\n</datafile>\n' > "$W/zx.dat"
out="$(bash "$D" import "$W/zx.dat" 2>&1)"
has "$out" "imported: TOSEC Sinclair ZX Spectrum - Games - [TZX] (2026-02-02)" "import TOSEC DAT"
[ -f "$DATS_DIR/tosec/Sinclair ZX Spectrum/Sinclair ZX Spectrum - Games - [TZX].dat" ] && ok || bad "imported TOSEC DAT file"
out="$(DATS_TOSEC_URL="http://127.0.0.1:1" bash "$D" update 2>&1)"
has "$out" "kept: TOSEC Sinclair ZX Spectrum (you imported it" "update keeps a TOSEC import"

# ---------------------------------------------------------------- systems.tsv sanity
bad_lines="$(awk -F'\t' '!/^#/ && NF && (NF != 3 || ($2 != "no-intro" && $2 != "redump" && $2 != "tosec"))' "$T/systems.tsv")"
[ -z "$bad_lines" ] && ok || bad "systems.tsv lines: $bad_lines"
dups="$(awk -F'\t' '!/^#/ && NF { print $1 "\t" $2 "\t" $3 }' "$T/systems.tsv" | sort | uniq -d)"
[ -z "$dups" ] && ok || bad "systems.tsv duplicate lines: $dups"

echo "dats: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
