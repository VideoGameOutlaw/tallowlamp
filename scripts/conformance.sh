#!/bin/sh
# Runs every conformance/*.lua and compares stdout with the checked-in .expected file
# (recorded from the reference Lua 5.4.7). Each file also runs with --gc-stress.
# usage: scripts/conformance.sh [TALLOWLAMP_BINARY]
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TL=${1:-$ROOT/.build/release/tallowlamp}
# The script changes into conformance/, so a relative binary path (as CI passes it) is made absolute.
case "$TL" in /*) ;; *) TL=$(pwd)/$TL ;; esac
TMP=${TMPDIR:-/tmp}/tallowlamp-conf.$$
mkdir -p "$TMP"
pass=0; fail=0
cd "$ROOT/conformance" || exit 2
for f in *.lua; do
  name=${f%.lua}
  for mode in normal stress; do
    if [ "$mode" = stress ]; then "$TL" --gc-stress "$f" > "$TMP/out" 2>/dev/null; else "$TL" "$f" > "$TMP/out" 2>/dev/null; fi
    if cmp -s "$name.expected" "$TMP/out"; then
      pass=$((pass + 1))
    else
      fail=$((fail + 1))
      echo "FAIL $name ($mode)"
      diff "$name.expected" "$TMP/out" | head -5
    fi
  done
done
rm -rf "$TMP"
echo "conformance: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
