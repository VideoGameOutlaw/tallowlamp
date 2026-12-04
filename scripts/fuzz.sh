#!/bin/sh
# Differential fuzzing: run lampfuzz programs under the reference Lua and under Tallowlamp, compare stdout.
# usage: scripts/fuzz.sh [COUNT] [FIRST_SEED]
# env:   LUA (reference interpreter), BIN (directory with tallowlamp and lampfuzz), OUT (work directory)
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
COUNT=${1:-1000}
FIRST=${2:-1}
BIN=${BIN:-$ROOT/.build/release}
OUT=${OUT:-${TMPDIR:-/tmp}/tallowlamp-fuzz}
if [ -z "${LUA:-}" ]; then
  for c in lua5.4 lua; do
    if command -v "$c" >/dev/null 2>&1; then LUA=$(command -v "$c"); break; fi
  done
fi
if [ -z "${LUA:-}" ]; then echo "no reference interpreter: set LUA or run scripts/build-oracle.sh" >&2; exit 2; fi
"$LUA" -v 2>&1 | grep -q "Lua 5.4" || { echo "$LUA is not Lua 5.4" >&2; exit 2; }
rm -rf "$OUT"; mkdir -p "$OUT/progs" "$OUT/fail"
"$BIN/lampfuzz" "$FIRST" "$COUNT" "$OUT/progs"
pass=0; fail=0
for p in "$OUT"/progs/*.lua; do
  name=$(basename "$p" .lua)
  # glibc's printf writes NaN with its sign ("-nan" for 0/0 on x86-64); Tallowlamp, like Apple's libc,
  # always writes "nan". That one documented difference is normalised away before comparing.
  "$LUA" "$p" 2>/dev/null | sed 's/-nan/nan/g; s/-NAN/NAN/g' > "$OUT/ref.txt" || true
  "$BIN/tallowlamp" "$p" > "$OUT/got.txt" 2>/dev/null || true
  if cmp -s "$OUT/ref.txt" "$OUT/got.txt"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    cp "$p" "$OUT/fail/$name.lua"
    diff "$OUT/ref.txt" "$OUT/got.txt" > "$OUT/fail/$name.diff" || true
  fi
done
echo "fuzz: $pass passed, $fail mismatched out of $COUNT programs (seeds $FIRST..$((FIRST + COUNT - 1)))"
if [ "$fail" -ne 0 ]; then
  echo "mismatches kept in $OUT/fail; the first ones:"
  for d in $(ls "$OUT"/fail/*.diff | head -3); do echo "== $(basename "$d" .diff)"; head -20 "$d"; done
  exit 1
fi
