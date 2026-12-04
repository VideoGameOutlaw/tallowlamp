# Tallowlamp

Tallowlamp is an implementation of Lua 5.4 in Swift 6: a lexer, parser and register-based bytecode compiler,
a virtual machine with coroutines and its own tracing garbage collector, and the standard library, with no
dependencies.

**[Open the live demo](https://videogameoutlaw.github.io/tallowlamp/)**: a stepper that replays bytecode,
registers and collector phases recorded from the native engine.

![The trace stepper showing the garbage-collection example](docs/web.png)

> Built by Claude Opus 5.5, published as an experiment.

The interpreter is tested by differential testing against the reference interpreter, PUC Lua 5.4.7: a
seeded random program generator writes thousands of programs, and their output must match byte for byte.

## Features

- **Full Lua 5.4 syntax**: long strings and comments, integer and float literals (hexadecimal floats too),
  `goto` and labels, `<const>` and `<close>` locals, integer division, bitwise operators, methods, varargs.
- **A register-based compiler modelled on the Lua VM**: Lua 5.4's opcode set and operand conventions,
  upvalues that are open while their variable lives on the stack and closed when it leaves scope, proper
  tail calls, multiple returns, and a `luac -l` style listing (`tallowlamp -l file.lua`).
- **Exact number semantics**: separate integer and float subtypes, wrapping integer overflow, Lua's floor
  division and modulo rules, exact comparisons between integers and floats, string coercion, and float
  formatting (`%.14g`, `%e`, `%f`, `%g`, `%a`) written from scratch so the output is identical on every
  platform.
- **Tables** with an array part and an insertion-ordered hash part, Lua's border rules for `#`, and `next`
  that keeps working while fields are updated or cleared during traversal.
- **Metatables**: `__index`/`__newindex` chains, every arithmetic, bitwise, concatenation and comparison
  event, `__call`, `__close`, `__gc`, `__mode`, `__len`, `__eq`, `__tostring`, `__name`, `__pairs`,
  `__metatable`.
- **Coroutines** (`create`, `resume`, `yield`, `status`, `wrap`, `isyieldable`, `running`, `close`),
  including yields from inside `pcall`. Errors carry Lua's positions and variable names
  (`attempt to index a nil value (local 'x')`), with `error` levels, `xpcall` handlers and tracebacks.
- **Its own garbage collector**: stop-the-world mark and sweep over a registry of every table, closure and
  coroutine, with weak tables, ephemerons, finalisers with resurrection, and a `--gc-stress` mode.
- **Standard library**: base, `string` (Lua patterns, `format`, `pack`/`unpack`), `table`, `math`
  (`random` is xoshiro256** seeded like Lua 5.4, so sequences match), `utf8`, `coroutine`, and a sandboxed
  `os`/`io` subset with no file or process access.
- **Command line**: run scripts, a REPL, `-e`, `-l` listings, `--gc-stress`, `--trace` for the web page.

## Quick start

```sh
swift build -c release
.build/release/tallowlamp script.lua arg1 arg2
.build/release/tallowlamp                  # REPL
.build/release/tallowlamp -l script.lua    # bytecode listing
.build/release/tallowlamp --gc-stress script.lua
```

```
$ tallowlamp -e 'local t = setmetatable({}, {__index = function(_, k) return k * 2 end}) print(t[21], 7 // 2, 2^53 + 1, math.maxinteger + 1)'
42	3	9.007199254741e+15	-9223372036854775808
```

Embedding:

```swift
import Tallowlamp

var out: [UInt8] = []
let vm = VM(host: Host(write: { out += $0 }))
let chunk = try vm.load(Array("print(('lamp'):rep(2, '-'))".utf8), chunk: "=demo")
_ = try vm.run(chunk)   // out == "lamp-lamp\n"
```

## How it works

Source bytes go through a lexer and a recursive-descent parser that resolves every name to its
declaration and marks locals captured by inner functions. The compiler then emits Lua 5.4 style
instructions: locals sit in fixed registers, temporaries above them, conditions compile to
compare-and-skip instructions followed by jumps, and a block whose locals are captured ends with `CLOSE`.

The virtual machine runs every Lua-to-Lua call inside one loop: a call pushes a frame instead of
recursing in Swift. `pcall` of a Lua function pushes a *protected* frame; when an error unwinds, the loop
calls the nearest message handler while the stack is intact, then drops frames back to the protected one,
closing upvalues and `<close>` variables. Since a coroutine's state lives entirely in its own stack and
frame list, `coroutine.yield` simply unwinds the Swift stack back to `resume` (with a thrown Swift error)
and leaves the coroutine ready to continue, from any depth of Lua calls and through `pcall`.

Swift's reference counting cannot free cycles, so every table, closure, native function and coroutine is
registered with Tallowlamp's own collector. A collection marks from the globals and the running
coroutines, treats weak tables and ephemerons as Lua does, resurrects unreachable objects that have
`__gc` for one more cycle, and then sweeps each dead object by dropping all its references, which breaks
the cycles so reference counting can release the memory. Collections happen only at safe points
(allocation instructions and `collectgarbage`), after twice as many allocations as there were live
objects. The details, including what differs from PUC Lua, are in [docs/DESIGN.md](docs/DESIGN.md).

The web page does not run Lua in the browser: a WebAssembly build of a Swift program is heavy, so
`tallowlamp --trace` records instruction-by-instruction traces of example programs (bytecode, registers,
call depth, collector phases, output) and the page replays them.

## Testing

```sh
swift test                                      # unit tests + every conformance file, normal and GC-stress
sh scripts/conformance.sh .build/release/tallowlamp
LUA=$(sh scripts/build-oracle.sh /tmp/oracle) sh scripts/fuzz.sh 2000 1
sh scripts/planted-bugs.sh                      # each deliberate bug must be caught
sh scripts/bench.sh                             # needs LUA for the comparison column
```

With only the Command Line Tools on macOS, point `swift test` at the bundled Testing framework:

```sh
F=$(xcode-select -p)/Library/Developer/Frameworks
L=$(xcode-select -p)/Library/Developer/usr/lib
swift test -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L
```

- `conformance/` holds eleven feature suites (arithmetic, strings, patterns, tables, metatables,
  closures, coroutines, errors, goto, garbage collection, the rest of the standard library). Their
  `.expected` output was recorded from Lua 5.4.7, so CI checks against the reference without needing it.
- `lampfuzz` generates deterministic random programs: arithmetic over boundary values and coercions,
  `for` loops at integer limits, string patterns (some deliberately malformed), `string.format`, table
  library calls, metatables with random metamethods, closures in loops, coroutines with `pcall`, `goto`.
  `scripts/fuzz.sh` runs each under both interpreters and compares standard output byte for byte,
  error messages included.
- `scripts/build-oracle.sh` builds the reference interpreter from the official tarball (checksum
  verified) outside the repository; it is only a test oracle.

## Measured results

All numbers below were measured on one machine: an Intel Xeon E5-1680 v2 (x86_64) Mac running macOS 15,
Swift 6.2.4, release builds, with a busy system (expect some noise).

- **Differential fuzzing**: 2,000 generated programs (seeds 1 to 2000) produced byte-identical output
  under Tallowlamp and PUC Lua 5.4.7. Getting there was not free: the first run of 300 seeds had 76
  mismatches, which led to fixes in float modulo with a negative divisor, bitwise operations on numeric
  strings (5.4.7 refuses them), `math.max`/`min`/`fmod`/`abs` argument handling, the `__le` fallback to
  `__lt`, `%a` of subnormals, `%s` with embedded zeros, `string.byte(s, 0)`, and the positions and
  variable names in error messages.
- **Conformance**: 11 suites, each passing normally and under `--gc-stress` (22 of 22 runs).
- **`swift test`**: 23 tests in 6 suites (the conformance files run inside the test process too).
- **Planted bugs** (`scripts/planted-bugs.sh`): seven deliberate bugs, each planted alone in a scratch copy.
  The suite caught six on the first run: upvalues never closed in loops (6 failing runs), a wrong `#`
  border (2), 15-digit float formatting (4), an inverted `%f` frontier (2), truncating instead of floor
  division (4), and `resume` dropping the values passed to a yield (2). The seventh, a collector that
  forgets to mark closure upvalues, slipped through; a conformance case for a table reachable only from a
  closed upvalue was added to `gc.lua`, and it now fails the gc suite in both modes.
- **Benchmarks** (`scripts/bench.sh 1`, wall time in seconds, one run each):

| benchmark | Lua 5.4.7 | Tallowlamp | slower by |
|---|---:|---:|---:|
| fib(30) | 0.15 | 1.04 | 6.9x |
| binary-trees 14 | 1.41 | 5.64 | 4.0x |
| n-body 200,000 steps | 1.01 | 6.87 | 6.8x |
| spectral-norm 200 | 0.21 | 1.07 | 5.1x |
| string building | 0.42 | 1.39 | 3.3x |

Every benchmark prints the same output under both interpreters.

## Limitations

- **Speed**: Tallowlamp is a straightforward Swift interpreter. Values are a Swift enum with reference
  counted payloads, so every register copy costs retain and release traffic; it is several times slower
  than PUC Lua (see the table above).
- **Metamethods cannot yield**, and neither can `table.sort` comparators or `gsub` callbacks: they run in a
  nested interpreter loop, and yielding from one raises "attempt to yield across a C-call boundary".
  PUC Lua 5.4 allows yields from metamethods.
- **Garbage collection** is stop-the-world, not incremental or generational; `collectgarbage("step")`
  always runs a full cycle and `collectgarbage("count")` is an estimate. Errors in finalisers are ignored.
- **Missing pieces**: `require`/`package`, `string.dump`, binary chunks, most of `debug` (only
  `traceback`), the `X` option of `string.pack`, file access in `io`, and local time zones in `os.date`
  and `os.time` (always UTC).
- **Messages**: error messages match the reference in the cases the conformance suite and the fuzzer
  cover; variable names come from a simplified version of Lua's symbolic execution and can be missing in
  code with jumps. Tracebacks list Lua frames only.
- `table.sort` follows the reference algorithm but never randomises its pivot, so a hostile input can make
  it quadratic. `pairs` visits hash keys in insertion order, which is valid Lua but differs from PUC Lua's
  order.
- NaN prints as `nan` whatever its sign bit, and `%a` writes subnormal numbers normalised
  (`0x1p-1074`), both like Apple's libc; glibc builds of Lua print `-nan` and `0x0.0000000000001p-1022`.
  `scripts/fuzz.sh` folds `-nan` into `nan`, and the generator keeps subnormals away from `%a`.
- The compiler has no limit on registers, locals or upvalues per function (PUC Lua stops at 255
  registers and 200 locals), so some programs the reference rejects still load. Nesting of statements and
  expressions is limited to about 195 levels, like the reference ("C stack overflow").

## Licence

MIT, see [LICENSE](LICENSE).
