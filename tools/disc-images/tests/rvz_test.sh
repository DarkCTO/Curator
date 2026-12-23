#!/usr/bin/env bash
# rvztool tests: synthetic GameCube and Wii images only (no game data, no real keys).
# Run with: bash tests/rvz_test.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# Sandbox HOME and every XDG dir so nothing touches the real user config.
export HOME="$T/home" XDG_CONFIG_HOME="$T/config" XDG_DATA_HOME="$T/data" \
       XDG_CACHE_HOME="$T/cache" XDG_STATE_HOME="$T/state" XDG_RUNTIME_DIR="$T/run"
unset CURATOR_WII_KEYS
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

pass=0 fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

make -s -C "$root/src/rvztool" >/dev/null || { echo "build failed"; echo "0 passed, 1 failed"; exit 1; }
R="$root/bin/rvztool"
cc -O2 -std=c11 -D_DEFAULT_SOURCE -I"$root/src/rvztool" "$here/mkdisc.c" \
   "$root/src/rvztool/lfg.c" "$root/src/rvztool/wii.c" -lcrypto -o "$T/mkdisc" \
   || { echo "mkdisc build failed"; echo "0 passed, 1 failed"; exit 1; }

"$T/mkdisc" gc "$T/gc.iso"
"$T/mkdisc" wii "$T/wii.iso" "$T/wii-keys.bin"

field() { "$R" info "$1" | awk -F'\t' -v k="$2" '$1==k{print $2}'; }
sz() { stat -c %s "$1"; }
flip() { # flip one byte at offset $2 of file $1
  local b; b=$(od -An -tu1 -j "$2" -N1 "$1" | tr -d ' ')
  printf "$(printf '\\%03o' $(( b ^ 0xff )))" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}

roundtrip() { # name iso extra-args...
  local name=$1 iso=$2; shift 2
  local out="$T/$name.rvz" back="$T/$name.back.iso"
  check "$name: compress" "$R" compress "$@" "$iso" "$out"
  check "$name: no .part left" test ! -e "$out.part"
  check "$name: decompress" "$R" decompress "$out" "$back"
  check "$name: byte-identical" cmp -s "$iso" "$back"
  check "$name: under 10% of input" test $(( $(sz "$out") * 10 )) -lt "$(sz "$iso")"
  check "$name: verify" bash -c '"$0" verify "$1" >/dev/null' "$R" "$out"
  check "$name: hash matches ISO" test "$("$R" hash "$iso")" = "$("$R" hash "$out")"
  rm -f "$back"
}

for c in 32K 128K 2M 4M; do roundtrip "gc-$c" "$T/gc.iso" -c "$c" -j 3; done
for c in 32K 128K 2M 4M; do roundtrip "wii-$c" "$T/wii.iso" --keys "$T/wii-keys.bin" -c "$c" -j 3; done
roundtrip "gc-l19-j1" "$T/gc.iso" -l 19 -j 1

# Same output regardless of thread count.
"$R" compress -j 1 --keys "$T/wii-keys.bin" "$T/wii.iso" "$T/w1.rvz" 2>/dev/null
"$R" compress -j 8 --keys "$T/wii-keys.bin" "$T/wii.iso" "$T/w8.rvz" 2>/dev/null
check "wii: -j1 and -j8 output identical" cmp -s "$T/w1.rvz" "$T/w8.rvz"

# Key from env and from the default config path.
check "wii: key via CURATOR_WII_KEYS" env CURATOR_WII_KEYS="$T/wii-keys.bin" "$R" compress "$T/wii.iso" "$T/env.rvz"
mkdir -p "$XDG_CONFIG_HOME/curator"
printf 'common_key = %s\n' "$(od -An -tx1 "$T/wii-keys.bin" | tr -d ' \n')" > "$XDG_CONFIG_HOME/curator/wii-keys.bin"
check "wii: key via default path (text form)" "$R" compress "$T/wii.iso" "$T/def.rvz"
check "wii: env/default outputs identical" cmp -s "$T/env.rvz" "$T/def.rvz"
rm -f "$XDG_CONFIG_HOME/curator/wii-keys.bin"

# info fields.
g="$T/gc-128K.rvz" w="$T/wii-128K.rvz"
check "info gc: format"   test "$(field "$g" format)" = rvz
check "info gc: platform" test "$(field "$g" platform)" = gamecube
check "info gc: game_id"  test "$(field "$g" game_id)" = GTSE01
check "info gc: iso_size" test "$(field "$g" iso_size)" = "$(sz "$T/gc.iso")"
check "info gc: chunk"    test "$(field "$g" chunk_size)" = 131072
check "info wii: platform" test "$(field "$w" platform)" = wii
check "info wii: game_id"  test "$(field "$w" game_id)" = RTSP01
check "info wii: disc_number" test "$(field "$w" disc_number)" = 2
check "info wii: partitions" test "$(field "$w" partitions)" = 1
check "info wii: compression" test "$(field "$w" compression)" = zstd
check "info iso: format"  test "$(field "$T/gc.iso" format)" = iso

# verify catches damage (header, and a byte inside compressed data).
for what in header data; do
  for k in gc wii; do
    cp "$T/$k-128K.rvz" "$T/dmg.rvz"
    if [ $what = header ]; then off=0x30; else off=$(( $(sz "$T/dmg.rvz") - 5000 )); fi
    flip "$T/dmg.rvz" $((off))
    check "$k: verify fails on flipped $what byte" bash -c '! "$0" verify "$1" 2>/dev/null' "$R" "$T/dmg.rvz"
  done
done

# Wrong and missing keys are refused cleanly (exit 1, message, no output left).
head -c 16 /dev/urandom > "$T/wrong.bin"
msg=$("$R" compress --keys "$T/wrong.bin" "$T/wii.iso" "$T/k.rvz" 2>&1); rc=$?
check "wrong key: exit 1" test $rc = 1
check "wrong key: message" grep -q "wrong key" <<<"$msg"
check "wrong key: no output" test ! -e "$T/k.rvz" -a ! -e "$T/k.rvz.part"
msg=$("$R" compress "$T/wii.iso" "$T/k.rvz" 2>&1); rc=$?
check "missing key: exit 1" test $rc = 1
check "missing key: message" grep -q "needs the Wii common key" <<<"$msg"
check "missing key: no output" test ! -e "$T/k.rvz" -a ! -e "$T/k.rvz.part"
check "garbage key file refused" bash -c 'echo nope > "$1/g.txt"; ! "$0" compress --keys "$1/g.txt" "$1/wii.iso" "$1/k.rvz" 2>/dev/null' "$R" "$T"
check "decompress needs no key" "$R" decompress "$T/wii-128K.rvz" "$T/nokey.iso"
check "GC needs no key" "$R" compress "$T/gc.iso" "$T/gck.rvz"
check "refuses RVZ as compress input" bash -c '! "$0" compress "$1" "$2" 2>/dev/null' "$R" "$T/gck.rvz" "$T/x.rvz"

echo "$pass passed, $fail failed"
[ $fail = 0 ]
