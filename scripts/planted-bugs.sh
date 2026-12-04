#!/bin/sh
# Plants deliberate bugs one at a time in a scratch copy of the sources and checks that the
# conformance suite catches each one. The repository itself is never modified.
# usage: scripts/planted-bugs.sh [WORKDIR]
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=${1:-${TMPDIR:-/tmp}/tallowlamp-planted}
rm -rf "$WORK/src"
mkdir -p "$WORK/src"
cp -R "$ROOT/Package.swift" "$ROOT/Sources" "$ROOT/conformance" "$ROOT/scripts" "$WORK/src/"
mkdir -p "$WORK/src/Tests/TallowlampTests"
echo 'import Testing' > "$WORK/src/Tests/TallowlampTests/Empty.swift"
S="$WORK/src/Sources/Tallowlamp"

# plant NAME FILE OLD NEW: replaces the first OLD line fragment with NEW (fixed strings, via awk).
plant() {
  name=$1; file=$S/$2; old=$3; new=$4
  cp "$file" "$file.orig"
  awk -v old="$old" -v new="$new" 'BEGIN{done=0} { if (!done) { i = index($0, old); if (i > 0) { $0 = substr($0, 1, i-1) new substr($0, i+length(old)); done=1 } } print } END { if (!done) exit 3 }' "$file.orig" > "$file" || { echo "could not plant $name"; exit 2; }
  printf '%-34s ' "$name"
  if ! (cd "$WORK/src" && swift build -j 3 --scratch-path "$WORK/build" --product tallowlamp >/dev/null 2>&1); then
    echo "build failed"; mv "$file.orig" "$file"; exit 2
  fi
  if sh "$WORK/src/scripts/conformance.sh" "$WORK/build/debug/tallowlamp" > "$WORK/$name.log" 2>&1; then
    echo "NOT CAUGHT"; missed=$((missed + 1))
  else
    echo "caught: $(grep -c '^FAIL' "$WORK/$name.log") failing runs, e.g. $(grep '^FAIL' "$WORK/$name.log" | head -1 | cut -c6-)"
  fi
  mv "$file.orig" "$file"
}

missed=0
plant upvalue-closed-too-early Compiler.swift 'if closes && fs.nactive > ctx.entry' 'if false && fs.nactive > ctx.entry'
plant length-border-wrong Table.swift 'if n > 0 && arr[n - 1].isNil {' 'if n < 0 {'
plant float-format-15-digits Value.swift 'formatG(d, precision: 14' 'formatG(d, precision: 15'
plant frontier-pattern-inverted LuaPattern.swift 'if !matchBracket(prev, p, ep - 1) && matchBracket(cur, p, ep - 1)' 'if matchBracket(prev, p, ep - 1) && !matchBracket(cur, p, ep - 1)'
plant floor-division-truncates Arith.swift 'if (a % b != 0) && ((a ^ b) < 0) { q -= 1 }' ''
plant coroutine-loses-resume-values VM.swift 'placeResults(co, args, at: pend.dest, wanted: pend.wanted)' 'placeResults(co, [], at: pend.dest, wanted: pend.wanted)'
plant gc-forgets-closure-upvalues GC.swift 'for u in c.upvals { markValue(u.get) }' ''
echo "planted bugs missed: $missed"
[ "$missed" -eq 0 ]
