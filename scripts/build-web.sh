#!/bin/sh
# Records execution traces of the example programs with the native engine and assembles web/dist.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ -n "${TALLOWLAMP:-}" ]; then BIN=$TALLOWLAMP
elif [ -x "$ROOT/.build/release/tallowlamp" ]; then BIN=$ROOT/.build/release/tallowlamp
elif [ -x "$ROOT/.build/debug/tallowlamp" ]; then BIN=$ROOT/.build/debug/tallowlamp
else echo "build-web.sh: build tallowlamp first (swift build -c release) or set TALLOWLAMP" >&2; exit 1
fi
case "$BIN" in /*) ;; *) BIN=$(pwd)/$BIN ;; esac  # the traces are recorded from web/examples
OUT=$ROOT/web/dist
rm -rf "$OUT"
mkdir -p "$OUT/traces"
cp "$ROOT"/web/src/* "$OUT/"
LIST=""
for f in "$ROOT"/web/examples/*.lua; do
  name=$(basename "$f" .lua)
  (cd "$ROOT/web/examples" && "$BIN" --trace "$OUT/traces/$name.json" "$name.lua" > "$OUT/traces/$name.txt")
  title=$(sed -n '1s/^-- *//p' "$f" | sed 's/\\/\\\\/g; s/"/\\"/g')
  if [ -n "$LIST" ]; then LIST="$LIST,"; fi
  LIST="$LIST{\"name\":\"$name\",\"title\":\"$title\"}"
done
printf '[%s]\n' "$LIST" > "$OUT/traces/index.json"
echo "web/dist built with $(ls "$OUT/traces" | wc -l | tr -d ' ') trace files"
