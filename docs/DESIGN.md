# Tallowlamp design

Tallowlamp is a Lua 5.4 interpreter written in Swift 6. The core library (`Sources/Tallowlamp`) imports
nothing but the Swift standard library and the C math library (`Darwin`/`Glibc`, for `pow`, `sin`, `log`
and friends). Files, clocks, environment variables and standard output reach it only through a `Host`
value that the embedding program supplies, so the core runs the same on macOS and Linux.

## Pipeline

```
source bytes -> Lexer -> Parser (AST, names resolved) -> Compiler (bytecode Proto) -> VM.execute
```

### Lexer and parser

The lexer works on bytes, not Swift `String`s, because Lua strings are byte strings. It handles long
brackets of any level, all escape sequences (`\z`, `\x`, `\u{...}` up to 2^31, decimal escapes), integer
and float literals including hexadecimal floats (`0x1.8p3`), and turns decimal integer literals that
overflow into floats while hexadecimal ones wrap around, as Lua does.

The parser is a recursive-descent parser with Lua's operator priority table. It resolves every name while
parsing: each local declaration is a `VarDecl` object, each use points at its declaration, and a free name
becomes `_ENV.name` with the `_ENV` in scope. When a nested function refers to an outer local, the
declaration is marked `captured`. A block knows its own declarations, so "does leaving this block need to
close upvalues or to-be-closed variables?" is known before code generation starts. That is what lets the
compiler emit `CLOSE` exactly where Lua does, including for `break` and `goto` out of a loop body whose
local is captured by a closure created later in the body.

### Compiler

The compiler follows the shape of Lua's `lcode.c`: one `FuncState` per function, locals in fixed registers
from 0, temporaries allocated stack-wise above them, and a constant table per prototype. The instruction
set uses Lua 5.4's opcode names and operand conventions: `GETTABUP`/`GETFIELD`/`GETI`/`SELF` with constant
keys, `ADDI` and the `*K` arithmetic forms, `EQK`/`EQI`/`LTI`/`GEI` comparisons with immediates, conditional
instructions that skip the following `JMP`, `TESTSET`-free short-circuit code, `FORPREP`/`FORLOOP` with a
precomputed iteration count for integer loops, `TFORPREP`/`TFORCALL`/`TFORLOOP` with the 5.4 closing value,
`TBC` for `<close>` variables, `VARARG`, `SETLIST` flushed every 50 items, `TAILCALL` followed by a
`RETURN`, and `RETURN0`/`RETURN1`.

Differences from PUC Lua: arithmetic instructions call metamethods themselves (no `MMBIN` follow-up),
vararg adjustment happens in the call sequence (no `VARARGPREP`), `x - k` is compiled as `SUBK` rather
than `ADDI` with a negated immediate (so the `__sub` metamethod sees the original operands), constant
folding is limited to negative numeric literals, and `<const>` locals occupy a register instead of being
folded away. `tallowlamp -l` prints a `luac -l` style listing.

### Values and numbers

`Value` is a Swift enum with separate `int(Int64)` and `num(Double)` cases. Integer arithmetic wraps;
`//` and `%` follow Lua's floor rules and raise "attempt to divide by zero" and "attempt to perform
'n%%0'"; `/` and `^` always produce floats. Comparisons between integers and floats are exact (no
rounding of the integer to a double), so `math.maxinteger < 2^63` is true and
`math.maxinteger + 0.0 == math.maxinteger` is false.

Number formatting does not use the platform's `printf`. `NumberFormat.swift` expands a double into its
exact decimal digits with a small base-10^9 bignum (multiplying the 53-bit mantissa by powers of 2 or 5),
then rounds half-to-even on those exact digits. `%.14g`, `%e`, `%f`, `%g` and `%a` are built on that, so
`tostring` and `string.format` give identical bytes on macOS and Linux. String-to-number conversion
validates Lua's grammar itself, then uses the standard library's correctly rounded `Double(String)` for
decimal floats; hexadecimal floats are converted by hand.

### Tables

A table has an array part (`[Value]` for keys 1...n) and a hash part. The hash part is three arrays
(keys, values, and an index dictionary from key to slot), which keeps insertion order and makes
traversal deterministic. Setting a hash field to nil leaves a tombstone: the key stays and only the value
becomes nil, so `next` can continue from a key that was just cleared; tombstones are compacted only when a
new key is inserted, which Lua does not allow during traversal anyway. Appending key n+1 moves any
following integer keys out of the hash part, so n is always a border when the last array slot is
non-nil; otherwise `#` does the same binary search as `luaH_getn`. Float keys with integral values are
normalised to integers.

### The interpreter loop and calls

Each coroutine owns a value stack (`UnsafeMutablePointer<Value>`, grown by doubling, capped at one
million slots) and an array of `Frame`s. `execute` runs instructions of the top frame; a Lua-to-Lua call
pushes a frame and continues the same loop, so Lua recursion depth is limited by the frame count
(200,000) and never by the Swift stack. Native functions are called directly with an argument array.
Metamethods and natives that call back into Lua (`table.sort` comparators, `gsub` callbacks, `__index`
functions) run a nested `execute` that stops when its own frame returns; that nesting is limited to 195
levels ("C stack overflow").

Varargs use Lua 5.4's layout: the function and its fixed parameters are copied above the extra
arguments. Open upvalues point at a stack slot of their coroutine (`Upval.co` + index) and are kept in a
sorted list; `CLOSE`, `RETURN` and error unwinding copy the value into the upvalue and detach it.

`pcall` and `xpcall` of a Lua function do not recurse in Swift either: they push the callee as a
*protected* frame. When an error propagates out of an instruction, the loop's `catch` first calls the
message handler of the nearest protected frame while the stack is still intact (so `debug.traceback`
sees the failing frames), then unwinds to that frame, closes its upvalues and to-be-closed variables with
the error object, and stores `false, err` where the `pcall` was. Because nothing is left on the Swift stack,
a coroutine can yield from inside a `pcall`, and resume into it later.

Errors are positioned the way Lua does: VM type errors name the variable (`(local 'x')`, `(global
'f')`, `(field 'y')`, `(upvalue 't')`, `(method 'm')`, `(constant 'abc')`) by a simplified version of
`getobjname`; library argument errors are renamed after the call site (`bad argument #1 to 'rep'`,
`calling 'rep' on bad self`), and errors raised by the VM inside a native function carry no position.

### Coroutines

`coroutine.yield` throws a Swift error that unwinds the Swift stack back to `resume`. Nothing of the
coroutine's Lua state lives on the Swift stack, so its frames, registers and the pending call (which
register receives the values passed to the next `resume`) are simply left in place. A yield from a
nested `execute` (inside a metamethod or a `table.sort` comparator) is refused with "attempt to yield
across a C-call boundary", the same rule Lua applies to C functions without continuations; unlike PUC
Lua, metamethods therefore cannot yield.

## Garbage collection

Swift's reference counting frees acyclic garbage on its own but cannot free cycles, and Lua programs
create cycles all the time (a table that refers to itself, a closure stored in a table its upvalue also
reaches). Tallowlamp therefore runs its own **stop-the-world mark-and-sweep** collector over its own
object registry:

* Every table, Lua closure, native function and coroutine is registered with the collector when it is
  created. Strings are immutable value types and cannot form cycles, so they are left to reference
  counting (they also count as values, not objects, for weak tables, as in Lua).
* **Mark** starts at the roots (globals, the loaded-modules table, the string metatable, the main
  coroutine, and the running coroutine and every coroutine that resumed it) and traces values in stack
  slots below each coroutine's `top`, frame closures and message handlers, closure upvalues, native
  functions' captured values, metatables, and table contents.
* **Weak tables** (`__mode`) are honoured: weak-value tables are not traversed for values, and weak-key
  tables are treated as ephemerons (a value is marked only once its key is), iterated to a fixed point.
* **Finalisers**: `setmetatable` with a `__gc` field registers the object, as in Lua (adding `__gc` later
  has no effect). Unreachable finalisable objects are resurrected for one more cycle, weak values that
  pointed to them are cleared first and weak keys after, and their `__gc` runs after the sweep, newest
  first. Weak tables first reached through a resurrected object are cleared of dead values too, as in
  Lua's second `clearbyvalues` pass. Errors in finalisers are ignored (Lua 5.4 turns them into warnings).
  An object is finalised at most once; if it is still unreachable at the next cycle it is freed.
  `VM.close()` (called by the command line when the script ends, or by `os.exit(code, true)`) runs the
  finalisers of every object that still has one, newest first, as `lua_close` does.
* **Sweep** does not free memory directly: it drops every outgoing reference of each unmarked object
  (empties the table, clears the closure's upvalues, nils the coroutine's stack), which breaks every
  cycle so that reference counting releases the memory.

Collections run only at safe points: the `NEWTABLE`, `CLOSURE` and `CONCAT` instructions (after setting
`top` to the frame's extent) and `collectgarbage()`. A native function that is running has its arguments
in Swift arrays, but its caller's registers are untouched until it returns, and `top` marks exactly the
end of its arguments; values a native creates are returned before the next safe point. The next
collection is triggered after twice as many allocations as there were live objects (Lua's default pause
of 200%). `--gc-stress` (or `vm.gcStress = true`) runs a full collection at every safe point; the whole
conformance suite also runs in that mode, which would expose a missing root as a table suddenly empty.

Stop-the-world was chosen over incremental collection for simplicity and because the sweep-by-clearing
trick needs the whole graph to be marked at once; the cost is pauses proportional to the heap, and
`collectgarbage("step")` always completes a full cycle. `collectgarbage("count")` is an estimate from
object sizes, not a measurement.

## Standard library

* **base**: `print`, `type`, `tostring`/`tonumber` (with bases), `pairs` (`__pairs`), `ipairs`, `next`,
  `select`, `rawget`/`rawset`/`rawequal`/`rawlen`, `setmetatable`/`getmetatable` (`__metatable`),
  `assert`, `error` with levels, `pcall`, `xpcall`, `load` (strings or reader functions, custom `_ENV`),
  `collectgarbage`, `warn`.
* **string**: everything except `dump`, including the full pattern language (written from the
  semantics of `lstrlib.c`: classes, sets, `*`, `+`, `-`, `?`, captures, position captures, `%b`, `%f`,
  back-references), `format` (all conversions including `%q` and `%a`), and `pack`/`unpack`/`packsize`
  (all options except `X`).
* **table**: `insert`, `remove`, `concat`, `unpack`, `pack`, `move`, and `sort`, which reproduces
  `ltablib.c`'s quicksort and comparison order (without its pivot randomisation for large arrays), so
  results agree with the reference even for comparators that are not strict orders.
* **math**: all functions; `random` is xoshiro256** seeded exactly like Lua 5.4, so seeded sequences match.
* **utf8**: all functions.
* **os/io (sandboxed)**: `os.time`, `os.clock`, `os.date` (UTC only, every C99 conversion in the C locale), `os.difftime`, `os.getenv`,
  `os.exit`; `io.write`, `io.read`, `io.lines` (standard input), `io.stdout`/`io.stderr` with `write`.
  There are no files and no processes: `io.open` returns nil and a message.
* **coroutine**: all functions. **debug**: `traceback` only.

There is no `require`/`package` and no `string.dump`.

## Testing

* `conformance/*.lua`: eleven feature suites. Their `.expected` files were recorded from the reference
  interpreter (PUC Lua 5.4.7), so CI checks against the reference without needing it. Each runs twice,
  normally and with `--gc-stress`.
* `lampfuzz` generates seeded random programs (arithmetic on boundary values and coercions, `for` loops
  at integer limits, string patterns including malformed ones, `string.format`, table library calls,
  metatables, closures in loops, coroutines with `pcall`, `goto`), each deterministic, and
  `scripts/fuzz.sh` compares their output byte for byte with the reference.
* `scripts/planted-bugs.sh` plants deliberate bugs in a scratch copy and checks that the suite fails.
