#!/usr/bin/env bash
# dats_test.sh - offline tests for dats.sh: a fake No-Intro listing
# (file://) and a fake redump.org (a local HTTP server on 127.0.0.1).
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
listing
export DATS_NOINTRO_API="file://$W/ni.json"

# ---------------------------------------------------------------- fake Redump
RD="$W/rd"; mkdir -p "$RD"
cat > "$RD/downloads.html" <<'EOF'
<html><body><table>
<tr><th>System</th><th>Datfile</th></tr>
<tr><td>Sony - PlayStation</td><td><a href="/datfile/psx/">Datfile</a> &middot; <a href="/datfile/psx-bios/">BIOS</a></td></tr>
<tr><td>Sega - Mega CD &amp; Sega CD</td><td><a href="/datfile/mcd/">Datfile</a></td></tr>
<tr><td>Broken</td><td><a href="/datfile/broken/">Datfile</a></td></tr>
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
echo "not a zip" > "$RD/broken.zip"; printf 'Broken - Datfile (1) (2026-01-01 00-00-00).zip' > "$RD/broken.name"
mkdir -p "$W/bin"
cat > "$W/bin/srv.py" <<'EOF'
import http.server, os, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, body_too):
        p = self.path
        if p == "/downloads/":
            data = open(os.path.join(root, "downloads.html"), "rb").read()
            self.send_response(200); self.send_header("Content-Type", "text/html")
        elif p.startswith("/datfile/") and os.path.exists(os.path.join(root, p.split("/")[2] + ".zip")):
            c = p.split("/")[2]
            data = open(os.path.join(root, c + ".zip"), "rb").read()
            name = open(os.path.join(root, c + ".name")).read()
            self.send_response(200); self.send_header("Content-Type", "application/zip")
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % name)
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
export DATS_REDUMP_URL="http://127.0.0.1:$(cat "$W/port")"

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
has "$out" "from redump.org" "status origin"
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

# ---------------------------------------------------------------- systems.tsv sanity
bad_lines="$(awk -F'\t' '!/^#/ && NF && (NF != 3 || ($2 != "no-intro" && $2 != "redump"))' "$T/systems.tsv")"
[ -z "$bad_lines" ] && ok || bad "systems.tsv lines: $bad_lines"
dups="$(awk -F'\t' '!/^#/ && NF { print $1 }' "$T/systems.tsv" | sort | uniq -d)"
[ -z "$dups" ] && ok || bad "systems.tsv duplicate systems: $dups"

echo "dats: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
