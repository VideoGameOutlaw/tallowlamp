#!/bin/sh
# Times each benchmark under the reference Lua (if available) and Tallowlamp; best wall time of RUNS runs.
# usage: scripts/bench.sh [RUNS]     env: LUA (reference), BIN (directory with tallowlamp)
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RUNS=${1:-3}
BIN=${BIN:-$ROOT/.build/release}
if [ -z "${LUA:-}" ]; then
  for c in lua5.4 lua; do command -v "$c" >/dev/null 2>&1 && { LUA=$(command -v "$c"); break; }; done
fi
TMP=${TMPDIR:-/tmp}/tallowlamp-bench.$$
mkdir -p "$TMP"
best() {  # best() CMD... -> prints best real time in seconds
  b=""
  i=0
  while [ "$i" -lt "$RUNS" ]; do
    /usr/bin/time -p "$@" > "$TMP/out" 2> "$TMP/time" || { echo "failed: $*" >&2; cat "$TMP/time" >&2; exit 1; }
    t=$(awk '/^real/ {print $2}' "$TMP/time")
    if [ -z "$b" ] || awk "BEGIN {exit !($t < $b)}"; then b=$t; fi
    i=$((i + 1))
  done
  echo "$b"
}
printf "%-16s %10s %12s %8s\n" benchmark "lua 5.4" tallowlamp ratio
for f in "$ROOT"/bench/*.lua; do
  name=$(basename "$f" .lua)
  tl=$(best "$BIN/tallowlamp" "$f")
  cp "$TMP/out" "$TMP/tl.out"
  if [ -n "${LUA:-}" ]; then
    ref=$(best "$LUA" "$f")
    cmp -s "$TMP/out" "$TMP/tl.out" || echo "warning: $name output differs from the reference" >&2
    ratio=$(awk "BEGIN {printf \"%.1fx\", $tl / $ref}")
  else
    ref="-"; ratio="-"
  fi
  printf "%-16s %10s %12s %8s\n" "$name" "$ref" "$tl" "$ratio"
done
rm -rf "$TMP"
