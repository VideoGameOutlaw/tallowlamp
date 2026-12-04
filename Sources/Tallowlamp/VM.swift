/// What the interpreter needs from its host. The core never touches files or clocks itself.
public struct Host {
    public var write: ([UInt8]) -> Void
    public var writeErr: ([UInt8]) -> Void
    public var readLine: () -> [UInt8]?
    public var clock: () -> Double
    public var time: () -> Int64
    public var env: (String) -> String?
    public init(write: @escaping ([UInt8]) -> Void, writeErr: @escaping ([UInt8]) -> Void = { _ in },
                readLine: @escaping () -> [UInt8]? = { nil }, clock: @escaping () -> Double = { 0 },
                time: @escaping () -> Int64 = { 0 }, env: @escaping (String) -> String? = { _ in nil }) {
        self.write = write; self.writeErr = writeErr; self.readLine = readLine
        self.clock = clock; self.time = time; self.env = env
    }
}

/// Observer hooks used to record traces for the web page. All optional; nil costs one branch.
public protocol TraceSink: AnyObject {
    func step(vm: VM, co: Coroutine, frame: Int, pc: Int)
    func gcPhase(_ phase: String, live: Int, freed: Int)
}

public final class VM {
    public let globals: LuaTable
    public var host: Host
    var stringMeta: LuaTable?
    let loaded: LuaTable
    let main: Coroutine
    var current: Coroutine
    /// Nesting depth of Swift-level calls into the interpreter (Lua's C stack).
    var cDepth = 0
    /// True while a native function body runs (cleared again inside each nested interpreter loop).
    var inNative = false
    /// warn() output is off until warn("@on"), as in lua.c.
    public var warningsOn = false
    public var trace: TraceSink?
    var rng = Xoshiro(seed: 0, 0)
    var gc = Collector()
    var libPrefix = ""
    /// Set when os.exit ran inside a coroutine; the host checks it.
    public var exitRequested: ExitRequest?

    public init(host: Host) {
        self.host = host
        globals = LuaTable()
        loaded = LuaTable()
        main = Coroutine(fn: .nil, size: 256)
        main.status = .running
        main.started = true
        current = main
        gc.register(globals); gc.register(loaded); gc.register(main)
        openLibs()
        let w = host.write
        self.host.write = { [weak self] b in self?.outputBytes += b.count; w(b) }
    }

    /// Bytes written to standard output so far (used by traces).
    public internal(set) var outputBytes = 0

    // MARK: allocation (every collectable object is registered with the collector)

    func newTable(narr: Int = 0, nhash: Int = 0) -> LuaTable {
        let t = LuaTable(narr: narr, nhash: nhash)
        gc.register(t)
        return t
    }
    func newNative(_ name: String, kind: NativeFunction.Kind = .normal, upvalues: [Value] = [], _ fn: @escaping NativeFn) -> NativeFunction {
        let f = NativeFunction(name: name, kind: kind, upvalues: upvalues, fn: fn)
        gc.register(f)
        return f
    }
    func newClosure(_ p: Proto, _ ups: [Upval]) -> LuaClosure {
        let c = LuaClosure(proto: p, upvals: ups)
        gc.register(c)
        return c
    }
    func newCoroutine(_ fn: Value) -> Coroutine {
        let c = Coroutine(fn: fn)
        gc.register(c)
        return c
    }

    // MARK: loading

    /// Compiles a chunk. `chunk` is a Lua chunk name: "@file" or "=name" (shown as is) or source text.
    public func load(_ source: [UInt8], chunk: String, env: Value? = nil) throws -> LuaClosure {
        let p: Proto
        do { p = try Compiler.compile(source: source, chunk: shortSource(chunk)) }
        catch let e as SyntaxError { throw LuaError(.string(e.message)) }
        return newClosure(p, [Upval(closed: env ?? .table(globals))])
    }

    public func compile(_ source: [UInt8], chunk: String) throws -> Proto {
        do { return try Compiler.compile(source: source, chunk: shortSource(chunk)) }
        catch let e as SyntaxError { throw LuaError(.string(e.message)) }
    }

    /// Runs a chunk on the main coroutine; uncaught errors come back as LuaError with a traceback string.
    public func run(_ fn: LuaClosure, args: [Value] = []) throws -> [Value] {
        var tb = ""
        let handler = newNative("traceback") { vm, a in
            tb = vm.traceback(co: vm.current, msg: nil, level: 0)
            return [a.first ?? .nil]
        }
        let r = try pcall(.lfn(fn), args, handler: .nfn(handler))
        if r.first?.truthy == true { return Array(r.dropFirst()) }
        var e = LuaError(r.count > 1 ? r[1] : .nil)
        e.handled = true
        throw TracedError(error: e, traceback: tb)
    }

    // MARK: metatables

    @inline(__always) func metatable(_ v: Value) -> LuaTable? {
        switch v {
        case .table(let t): return t.meta
        case .str: return stringMeta
        default: return nil
        }
    }

    @inline(__always) func metamethod(_ v: Value, _ ev: LuaString) -> Value {
        guard let mt = metatable(v) else { return .nil }
        return mt.getStr(ev)
    }

    // MARK: indexing

    func index(_ v: Value, _ k: Value) throws -> Value {
        var t = v
        for _ in 0..<2000 {
            let h: Value
            if case .table(let tb) = t {
                let r = tb.get(k)
                if !r.isNil { return r }
                guard let mt = tb.meta else { return .nil }
                h = mt.getStr(MM.index)
                if h.isNil { return .nil }
            } else {
                h = metamethod(t, MM.index)
                if h.isNil { throw RuntimeErr("attempt to index a \(typeNameMeta(t)) value", varInfo: true) }
            }
            switch h {
            case .lfn, .nfn: return try call(h, [t, k]).first ?? .nil
            default: t = h
            }
        }
        throw RuntimeErr("'__index' chain too long; possible loop")
    }

    func setIndex(_ v: Value, _ k: Value, _ val: Value) throws {
        var t = v
        for _ in 0..<2000 {
            let h: Value
            if case .table(let tb) = t {
                let existing = tb.get(k)
                if !existing.isNil || tb.meta == nil { try rawSet(tb, k, val); return }
                h = tb.meta!.getStr(MM.newindex)
                if h.isNil { try rawSet(tb, k, val); return }
            } else {
                h = metamethod(t, MM.newindex)
                if h.isNil { throw RuntimeErr("attempt to index a \(typeNameMeta(t)) value", varInfo: true) }
            }
            switch h {
            case .lfn, .nfn: _ = try call(h, [t, k, val]); return
            default: t = h
            }
        }
        throw RuntimeErr("'__newindex' chain too long; possible loop")
    }

    func rawSet(_ t: LuaTable, _ k: Value, _ v: Value) throws {
        switch k {
        case .nil: throw RuntimeErr("table index is nil", vm: true)
        case .num(let d) where d.isNaN: throw RuntimeErr("table index is NaN", vm: true)
        default: t.set(k, v)
        }
    }

    func typeNameMeta(_ v: Value) -> String {
        if let mt = metatable(v), case .str(let s) = mt.getStr(MM.name) { return s.string }
        return v.typeName
    }

    // MARK: calls from Swift

    /// Calls any value with arguments, returning all results. Runs Lua functions in a nested interpreter loop.
    public func call(_ f: Value, _ args: [Value]) throws -> [Value] {
        switch f {
        case .nfn(let n):
            switch n.kind {
            case .normal:
                let saved = inNative
                inNative = true
                defer { inNative = saved }
                return try n.fn(self, args)
            case .pcall:
                guard let g = args.first else { throw RuntimeErr("bad argument #1 to 'pcall' (value expected)") }
                return try pcall(g, Array(args.dropFirst()), handler: .nil)
            case .xpcall:
                guard args.count >= 2 else { throw RuntimeErr("bad argument #2 to 'xpcall' (value expected)") }
                return try pcall(args[0], Array(args.dropFirst(2)), handler: args[1])
            }
        case .lfn(let cl):
            let co = current
            let fidx = co.top
            try co.ensure(fidx + args.count + 1 + cl.proto.maxStack + 8)
            co.stack[fidx] = f
            for (i, a) in args.enumerated() { co.stack[fidx + 1 + i] = a }
            cDepth += 1
            co.nny += 1
            defer { cDepth -= 1; co.nny -= 1 }
            if cDepth > 195 { throw RuntimeErr("C stack overflow") }
            let depth = co.frames.count
            try pushLuaFrame(co, cl, funcIdx: fidx, nargs: args.count, nresults: -1)
            co.frames[co.frames.count - 1].fromC = inNative
            try execute(co, stopDepth: depth)
            let n = co.top - fidx
            var out = [Value](); out.reserveCapacity(n)
            for i in 0..<n { out.append(co.stack[fidx + i]) }
            co.top = fidx
            return out
        default:
            let h = metamethod(f, MM.call)
            if h.isNil { throw RuntimeErr("attempt to call a \(typeNameMeta(f)) value", varInfo: true) }
            return try call(h, [f] + args)
        }
    }

    /// Protected call from Swift: returns [true, results...] or [false, error].
    func pcall(_ f: Value, _ args: [Value], handler: Value) throws -> [Value] {
        let co = current
        let depth = co.frames.count
        var marker = Frame(cl: nil, funcIdx: co.top, base: co.top, nresults: -1)
        marker.protected = true
        marker.handler = handler
        co.frames.append(marker)
        let savedTop = co.top
        let savedTBC = co.tbc.count
        co.top += 1
        // The marker frame already stands for pcall itself in error levels.
        let savedNative = inNative
        inNative = false
        defer { inNative = savedNative }
        do {
            let r = try call(f, args)
            co.frames.removeLast()
            co.top = savedTop
            return [.bool(true)] + r
        } catch let y as LuaYield {
            co.frames.removeLast()
            throw y
        } catch let x as ExitRequest {
            throw x
        } catch {
            var e = toLuaError(error, co: co)
            if !e.handled && !handler.isNil { e = callHandler(handler, e) }
            co.frames.removeSubrange(depth...)
            co.closeUpvals(savedTop)
            e.value = closeTBC(co, downTo: savedTop, err: e.value, keep: savedTBC)
            co.top = savedTop
            return [.bool(false), e.value]
        }
    }

    func callHandler(_ h: Value, _ e: LuaError) -> LuaError {
        var out = e
        out.handled = true
        do { out.value = try call(h, [e.value]).first ?? .nil }
        catch { out.value = toLuaError(error, co: current).value }
        return out
    }

    /// Converts any thrown error into a Lua error value, positioning bare runtime messages at the
    /// innermost Lua frame of `co`.
    func toLuaError(_ e: Error, co: Coroutine) -> LuaError {
        if let le = e as? LuaError { return le }
        if let re = e as? RuntimeErr {
            return LuaError(.string(where_(co, level: 1) + re.msg))
        }
        if let se = e as? SyntaxError { return LuaError(.string(se.message)) }
        return LuaError(.string("\(e)"))
    }

    /// "chunk:line: " for the Lua function `level` frames up (1 = innermost Lua frame), or "".
    func where_(_ co: Coroutine, level: Int) -> String {
        var lvl = level
        var i = co.frames.count - 1
        while i >= 0 {
            if co.frames[i].cl == nil {
                lvl -= 1  // a natively called pcall counts as a level, like a C function in Lua
                if lvl == 0 { return "" }
            } else {
                lvl -= 1
                if lvl == 0 {
                    let f = co.frames[i]
                    let p = f.cl!.proto
                    let pc = max(f.pc - 1, 0)
                    let line = pc < p.lines.count ? Int(p.lines[pc]) : p.lineDefined
                    return "\(p.source):\(line): "
                }
                if co.frames[i].fromC {
                    lvl -= 1
                    if lvl == 0 { return "" }
                }
            }
            i -= 1
        }
        return ""
    }

    /// Runs `__close` handlers of to-be-closed slots at or above `level`, newest first.
    func closeTBC(_ co: Coroutine, downTo level: Int, err: Value, keep: Int = 0) -> Value {
        var e = err
        while co.tbc.count > keep, let slot = co.tbc.last, slot >= level {
            co.tbc.removeLast()
            let v = co.stack[slot]
            let h = metamethod(v, MM.close)
            if h.isNil { continue }
            do { _ = try call(h, [v, e]) } catch { e = toLuaError(error, co: co).value }
        }
        return e
    }

    /// Normal (non-error) close: errors propagate.
    func closeTBCNormal(_ co: Coroutine, downTo level: Int) throws {
        while let slot = co.tbc.last, slot >= level {
            co.tbc.removeLast()
            let v = co.stack[slot]
            let h = metamethod(v, MM.close)
            if !h.isNil { _ = try call(h, [v, .nil]) }
        }
    }

    // MARK: tostring

    public func tostring(_ v: Value) throws -> [UInt8] {
        let h = metamethod(v, MM.tostring)
        if !h.isNil {
            let r = try call(h, [v]).first ?? .nil
            guard case .str(let s) = r else {
                if case .int = r { return numberToString(r) }
                if case .num = r { return numberToString(r) }
                throw RuntimeErr("'__tostring' must return a string")
            }
            return s.b
        }
        if let mt = metatable(v), case .str(let n) = mt.getStr(MM.name), case .table(let t) = v {
            return n.b + Array(": \(addressString(t))".utf8)
        }
        return rawToString(v)
    }

    // MARK: coroutines

    func resume(_ co: Coroutine, _ args: [Value]) -> (Bool, [Value]) {
        if co.status == .dead { return (false, [.string("cannot resume dead coroutine")]) }
        if co.status != .suspended || co === current {
            return (false, [.string("cannot resume non-suspended coroutine")])
        }
        if cDepth > 195 { return (false, [.string("C stack overflow")]) }
        let prev = current
        prev.status = .normal
        co.status = .running
        co.resumer = prev
        current = co
        cDepth += 1
        defer { cDepth -= 1; current = prev; prev.status = .running; co.resumer = nil }
        do {
            if !co.started {
                co.started = true
                switch co.fn {
                case .lfn(let cl):
                    try co.ensure(args.count + 1 + cl.proto.maxStack + 8)
                    co.stack[0] = co.fn
                    for (i, a) in args.enumerated() { co.stack[1 + i] = a }
                    try pushLuaFrame(co, cl, funcIdx: 0, nargs: args.count, nresults: -1)
                    try execute(co, stopDepth: 0)
                default:
                    co.top = 0
                    let r = try call(co.fn, args)
                    co.status = .dead
                    return (true, r)
                }
            } else {
                guard let pend = co.pending else { throw RuntimeErr("cannot resume non-suspended coroutine") }
                co.pending = nil
                try co.ensure(pend.dest + args.count + 8)
                if pend.prefixTrue { co.stack[pend.dest - 1] = .bool(true) }
                placeResults(co, args, at: pend.dest, wanted: pend.wanted)
                try execute(co, stopDepth: 0)
            }
            co.status = .dead
            var out: [Value] = []
            for i in 0..<co.top { out.append(co.stack[i]) }
            co.top = 0
            return (true, out)
        } catch let y as LuaYield {
            co.status = .suspended
            return (true, y.values)
        } catch let x as ExitRequest {
            co.status = .dead
            exitRequested = x
            return (false, [.string("exit")])
        } catch {
            co.status = .dead
            let e = toLuaError(error, co: co)
            co.deathError = e.value
            return (false, [e.value])
        }
    }

    func placeResults(_ co: Coroutine, _ vals: [Value], at dest: Int, wanted: Int) {
        if wanted < 0 {
            for (i, v) in vals.enumerated() { co.stack[dest + i] = v }
            co.top = dest + vals.count
        } else {
            for i in 0..<wanted { co.stack[dest + i] = i < vals.count ? vals[i] : .nil }
        }
    }
}

/// An uncaught error together with the traceback captured where it was raised.
public struct TracedError: Error, @unchecked Sendable {
    public let error: LuaError
    public let traceback: String
}

func shortSource(_ s: String) -> String {
    if s.hasPrefix("@") || s.hasPrefix("=") { return String(s.dropFirst()) }
    var line = s
    if let nl = line.firstIndex(of: "\n") { line = String(line[..<nl]) + "..." }
    if line.count > 45 { line = String(line.prefix(42)) + "..." }
    return "[string \"\(line)\"]"
}
