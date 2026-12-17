#!/usr/bin/env bash
# tests/split_test.sh - end-to-end test of switch-split.sh, both the
# default bin/smtool path and --pure-bash, on SYNTHETIC files built at
# runtime (no game data involved).
#
# Builds two titles with real encrypted Meta NCAs (lib/nca_build.sh's
# nca_build_meta) around random content files named by their content IDs,
# plus each title's ticket and certificate:
#   title A  0100AAAA00000000 v0      Program + Control + LegalInformation
#   title B  0100BBBB00000000 v65536  Program + Control (Program as .ncz)
# bundles them, interleaved, with a stray file into one NSP, and checks:
#   - one output per title, each byte-identical to a PFS0 packed by
#     lib/pfs0.sh's pfs0_pack from exactly that title's files, in the
#     bundle's order (so nothing is missing, extra or altered)
#   - a title holding an .ncz is written as .nsz
#   - the stray file is reported and left out
#   - -n writes nothing; existing outputs are skipped without -w
#   - a single-title NSP is skipped
#   - an XCI holding both titles in its secure partition splits the same
#   - a title with a missing NCA fails instead of writing a broken file
#   - smtool and pure bash write identical files
#
# Needs real keys (header_key, key_area_key_application_*), by default
# ~/.switch/prod.keys; skips if they're missing.
#
# Run: bash tests/split_test.sh [keys_file]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEYS="${1:-$HOME/.switch/prod.keys}"
grep -q "^header_key\s*=" "$KEYS" 2>/dev/null || { echo "SKIP: header_key not found in $KEYS"; exit 0; }
for t in xxd openssl sha256sum; do
    command -v "$t" >/dev/null || { echo "SKIP: $t not installed"; exit 0; }
done

for f in binfmt nca_header nca_content pfs0 hfs0 romfs bktr romfs_build nca_build; do
    source "$SCRIPT_DIR/lib/$f.sh"
done
source "$SCRIPT_DIR/lib/switch_ops.sh"
source "$SCRIPT_DIR/lib/ncz.sh"
source "$SCRIPT_DIR/tests/xci_builder.sh"
PURE=1

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { echo "PASS: ${MODE:+[$MODE] }$1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: ${MODE:+[$MODE] }$1"; FAIL=$((FAIL + 1)); }

# content <dir> <bytes> <ext> - a random file named by its content ID.
content() {
    local f="$1/tmp.bin" id
    head -c "$2" /dev/urandom > "$f"
    id="$(sha256sum "$f" | cut -c1-32)"
    mv "$f" "$1/$id.$3"
    echo "$1/$id.$3"
}

# meta <dir> <title_id> <version> <program> <control> <legal> - a Meta NCA
# named <content id>.cnmt.nca listing those files.
meta() {
    local id
    nca_build_meta "$1/m.tmp" "$KEYS" "$2" "$3" "$4" "$5" "$6" "" "" >/dev/null || return 1
    id="$(sha256sum "$1/m.tmp" | cut -c1-32)"
    mv "$1/m.tmp" "$1/$id.cnmt.nca"
    echo "$1/$id.cnmt.nca"
}

echo "--- building two synthetic titles"
mkdir -p "$W/f"
AP="$(content "$W/f" 70000 nca)"; AC="$(content "$W/f" 9000 nca)"; AL="$(content "$W/f" 5000 nca)"
AM="$(meta "$W/f" 0100aaaa00000000 0 "$AP" "$AC" "$AL")" || { echo "FAIL: building title A's Meta NCA"; exit 1; }
BP="$(content "$W/f" 60000 nca)"; BC="$(content "$W/f" 8000 nca)"
BM="$(meta "$W/f" 0100bbbb00000000 65536 "$BP" "$BC" "")" || { echo "FAIL: building title B's Meta NCA"; exit 1; }
mv "$BP" "${BP%.nca}.ncz"; BP="${BP%.nca}.ncz"     # B's Program as an NCZ: B must come out as .nsz
for t in 0100aaaa000000000000000000000000 0100bbbb000000000000000000000004; do
    head -c 704 /dev/urandom > "$W/f/$t.tik"; head -c 1792 /dev/urandom > "$W/f/$t.cert"
done
ATIK="$W/f/0100aaaa000000000000000000000000.tik"; ACERT="${ATIK%.tik}.cert"
BTIK="$W/f/0100bbbb000000000000000000000004.tik"; BCERT="${BTIK%.tik}.cert"
echo "stray" > "$W/f/readme.txt"

mkdir -p "$W/in"
BUNDLE_ORDER=("$BCERT" "$ATIK" "$AM" "$BP" "$W/f/readme.txt" "$AP" "$BTIK" "$ACERT" "$BM" "$AC" "$BC" "$AL")
pfs0_pack "$W/in/Pack [0100AAAA00000000][v0].nsp" "${BUNDLE_ORDER[@]}"
pfs0_pack "$W/in/Single [0100AAAA00000000][v0].nsp" "$ATIK" "$ACERT" "$AM" "$AP" "$AC" "$AL"

# Expected outputs: each title's files in bundle order, packed by pfs0_pack.
in_title() { local f; for f in "${BUNDLE_ORDER[@]}"; do case " $* " in *" $f "*) echo "$f" ;; esac; done; }
mkdir -p "$W/exp"
mapfile -t A_FILES < <(in_title "$ATIK" "$ACERT" "$AM" "$AP" "$AC" "$AL")
mapfile -t B_FILES < <(in_title "$BTIK" "$BCERT" "$BM" "$BP" "$BC")
A_OUT="Pack [0100AAAA00000000][v0].nsp"; B_OUT="Pack [0100BBBB00000000][v65536].nsz"
pfs0_pack "$W/exp/$A_OUT" "${A_FILES[@]}"
pfs0_pack "$W/exp/$B_OUT" "${B_FILES[@]}"

mkdir -p "$W/xp/update" "$W/xp/normal" "$W/xp/secure"
cp "${BUNDLE_ORDER[@]}" "$W/xp/secure/"
xb_xci "$W/in/Card [0100AAAA00000000].xci" "$W" "$W/xp/update" "$W/xp/normal" "$W/xp/secure"
# The XCI builder stores files sorted by name, so expect that order there.
sorted() { printf '%s\n' "$@" | sort; }
mapfile -t AX < <(sorted "${A_FILES[@]}"); mapfile -t BX < <(sorted "${B_FILES[@]}")
mkdir -p "$W/expx"
pfs0_pack "$W/expx/Card [0100AAAA00000000][v0].nsp" "${AX[@]}"
pfs0_pack "$W/expx/Card [0100BBBB00000000][v65536].nsz" "${BX[@]}"

MODE=""
run() {
    local -a m=()
    [ "$MODE" = "pure" ] && m=(--pure-bash)
    bash "$SCRIPT_DIR/switch-split.sh" "${m[@]}" -k "$KEYS" "$@" >"$W/log" 2>&1
}

suite() {
    MODE="$1"
    local R="$W/$MODE"
    mkdir -p "$R"
    echo "=== $MODE path"
    if run -n -o "$R/dry" "$W/in/Pack [0100AAAA00000000][v0].nsp"; then
        [ ! -e "$R/dry" ] && grep -q "Pack \[0100BBBB00000000\]\[v65536\].nsz" "$W/log" \
            && ok "-n shows the plan and writes nothing" || bad "-n wrote files or showed no plan"
    else
        bad "-n failed (log below)"; cat "$W/log"
    fi
    if run -o "$R/out" "$W/in/Pack [0100AAAA00000000][v0].nsp"; then
        cmp -s "$W/exp/$A_OUT" "$R/out/$A_OUT" && ok "title A: exactly its 6 files, byte for byte" || bad "title A output differs"
        cmp -s "$W/exp/$B_OUT" "$R/out/$B_OUT" && ok "title B: exactly its 5 files, written as .nsz" || bad "title B output differs"
        [ "$(find "$R/out" -type f | wc -l)" -eq 2 ] && ok "one output per title" || bad "unexpected outputs: $(ls "$R/out")"
        grep -q "readme.txt isn't part of any title" "$W/log" && ok "stray file reported and left out" || bad "stray file not reported"
    else
        bad "split failed (log below)"; cat "$W/log"
    fi
    run -o "$R/out" "$W/in/Pack [0100AAAA00000000][v0].nsp"
    grep -q "already exists" "$W/log" && ok "existing outputs skipped without -w" || bad "existing outputs not skipped"
    run -o "$R/single" "$W/in/Single [0100AAAA00000000][v0].nsp"
    grep -q "only one title" "$W/log" && [ ! -e "$R/single/Single [0100AAAA00000000][v0].nsp" ] \
        && ok "single-title NSP skipped" || bad "single-title NSP not skipped"
    if run -o "$R/xci" "$W/in/Card [0100AAAA00000000].xci"; then
        cmp -s "$W/expx/Card [0100AAAA00000000][v0].nsp" "$R/xci/Card [0100AAAA00000000][v0].nsp" \
            && cmp -s "$W/expx/Card [0100BBBB00000000][v65536].nsz" "$R/xci/Card [0100BBBB00000000][v65536].nsz" \
            && ok "XCI secure partition splits the same way" || bad "XCI split output differs"
    else
        bad "XCI split failed (log below)"; cat "$W/log"
    fi
    mkdir -p "$R/broken"
    pfs0_pack "$R/broken/Broken.nsp" "$AM" "$AP" "$AL" "$BM" "$BP" "$BC"    # A's Control NCA missing
    if run -o "$R/brokenout" "$R/broken/Broken.nsp"; then
        bad "a title with a missing NCA should fail"
    else
        grep -q "Control NCA .* is missing" "$W/log" && [ -z "$(ls "$R/brokenout" 2>/dev/null | grep 0100AAAA)" ] \
            && ok "missing NCA fails that file, nothing broken written" || { bad "unexpected result for a missing NCA"; cat "$W/log"; }
    fi
}

if [ -x "$SCRIPT_DIR/bin/smtool" ]; then
    suite smtool
else
    echo "SKIP: smtool path (bin/smtool missing - run make -C src/smtool)"
fi
suite pure

if [ -d "$W/smtool/out" ]; then
    MODE=""
    echo "=== smtool vs pure bash"
    for f in "$A_OUT" "$B_OUT"; do
        cmp -s "$W/smtool/out/$f" "$W/pure/out/$f" && ok "identical output from both paths: $f" || bad "outputs differ: $f"
    done
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
