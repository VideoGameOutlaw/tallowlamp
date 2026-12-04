/// Argument access with Lua's error messages ("bad argument #1 to 'f' (number expected, got nil)").
struct Args {
    let a: [Value]
    let fname: String
    init(_ a: [Value], _ fname: String) { self.a = a; self.fname = fname }
    var count: Int { a.count }
    subscript(_ i: Int) -> Value { i < a.count ? a[i] : .nil }
    func none(_ i: Int) -> Bool { i >= a.count }

    func error(_ i: Int, _ msg: String) -> RuntimeErr { RuntimeErr("bad argument #\(i + 1) to '\(fname)' (\(msg))") }
    func typeError(_ i: Int, _ expected: String) -> RuntimeErr {
        error(i, "\(expected) expected, got \(none(i) ? "no value" : self[i].typeName)")
    }
    func any(_ i: Int) throws -> Value {
        if none(i) { throw error(i, "value expected") }
        return a[i]
    }
    func table(_ i: Int) throws -> LuaTable {
        if case .table(let t) = self[i] { return t }
        throw typeError(i, "table")
    }
    func int(_ i: Int) throws -> Int64 {
        switch self[i] {
        case .int(let v): return v
        case .num(let d):
            if let v = exactInt(d) { return v }
            throw error(i, "number has no integer representation")
        case .str(let s):
            if let n = str2number(s.b) {
                if let v = toInteger(n) { return v }
                throw error(i, "number has no integer representation")
            }
            throw typeError(i, "number")
        default: throw typeError(i, "number")
        }
    }
    func optInt(_ i: Int, _ d: Int64) throws -> Int64 { self[i].isNil ? d : try int(i) }
    func num(_ i: Int) throws -> Value {
        switch self[i] {
        case .int, .num: return self[i]
        case .str(let s): if let n = str2number(s.b) { return n }
        default: break
        }
        throw typeError(i, "number")
    }
    func double(_ i: Int) throws -> Double { toDouble(try num(i))! }
    func str(_ i: Int) throws -> [UInt8] {
        switch self[i] {
        case .str(let s): return s.b
        case .int, .num: return numberToString(self[i])
        default: throw typeError(i, "string")
        }
    }
    func optStr(_ i: Int, _ d: [UInt8]) throws -> [UInt8] { self[i].isNil ? d : try str(i) }
    func function(_ i: Int) throws -> Value {
        switch self[i] {
        case .lfn, .nfn: return self[i]
        default: throw typeError(i, "function")
        }
    }
}

extension VM {
    /// Registers a library function. Argument errors name it "lib.name" (as Lua does when it cannot see
    /// the call site); `callNative` renames them after the call site when there is one.
    func register(_ t: LuaTable, _ name: String, _ fn: @escaping NativeFn) {
        let prefix = libPrefix
        if prefix.isEmpty { t.set(.string(name), .nfn(newNative(name, fn))); return }
        let short = "to '\(name)'", long = "to '\(prefix)\(name)'"
        t.set(.string(name), .nfn(newNative(prefix + name) { vm, a in
            do { return try fn(vm, a) } catch var e as RuntimeErr {
                if e.msg.hasPrefix("bad argument") { e.msg = e.msg.replacingAll(short, long) }
                throw e
            }
        }))
    }

    func openLibs() {
        let G = globals
        G.set(.string("_G"), .table(G))
        G.set(.string("_VERSION"), .string("Lua 5.4"))
        register(G, "print") { vm, a in
            var out: [UInt8] = []
            for (i, v) in a.enumerated() {
                if i > 0 { out.append(9) }
                out += try vm.tostring(v)
            }
            out.append(10)
            vm.host.write(out)
            return []
        }
        register(G, "type") { _, a in
            let args = Args(a, "type")
            return [.string(try args.any(0).typeName)]
        }
        register(G, "tostring") { vm, a in
            let args = Args(a, "tostring")
            return [.str(LuaString(bytes: try vm.tostring(try args.any(0))))]
        }
        register(G, "tonumber") { _, a in
            let args = Args(a, "tonumber")
            if args.none(1) || args[1].isNil {
                let v = try args.any(0)
                switch v {
                case .int, .num: return [v]
                case .str(let s): return [str2number(s.b) ?? .nil]
                default: return [.nil]
                }
            }
            let base = try args.int(1)
            guard case .str(let s) = args[0] else { throw args.typeError(0, "string") }
            if base < 2 || base > 36 { throw args.error(1, "base out of range") }
            var b = s.b[...]
            while let f = b.first, isSpace(f) { b = b.dropFirst() }
            while let l = b.last, isSpace(l) { b = b.dropLast() }
            var neg = false
            if b.first == 45 { neg = true; b = b.dropFirst() }
            if b.isEmpty { return [.nil] }
            var n: Int64 = 0
            for c in b {
                var d: Int
                if isDigit(c) { d = Int(c - 48) }
                else if c | 0x20 >= 97 && c | 0x20 <= 122 { d = Int((c | 0x20) - 97) + 10 }
                else { return [.nil] }
                if d >= base { return [.nil] }
                n = n &* base &+ Int64(d)
            }
            return [.int(neg ? 0 &- n : n)]
        }
        register(G, "ipairs") { vm, a in
            let args = Args(a, "ipairs")
            let t = try args.any(0)
            let iter = vm.newNative("ipairs_iter") { vm, a in
                guard case .int(let i) = (a.count > 1 ? a[1] : .nil) else { return [.nil] }
                let v: Value
                if case .table(let tb) = a[0], tb.meta == nil { v = tb.getInt(i + 1) } else { v = try vm.index(a[0], .int(i + 1)) }
                return v.isNil ? [.nil] : [.int(i + 1), v]
            }
            return [.nfn(iter), t, .int(0)]
        }
        let nextFn = newNative("next") { _, a in
            let args = Args(a, "next")
            let t = try args.table(0)
            guard let r = t.next(args[1]) else { throw RuntimeErr("invalid key to 'next'") }
            guard let (k, v) = r else { return [.nil] }
            return [k, v]
        }
        G.set(.string("next"), .nfn(nextFn))
        register(G, "pairs") { vm, a in
            let args = Args(a, "pairs")
            let t = try args.any(0)
            let h = vm.metamethod(t, MM.pairs)
            if !h.isNil {
                let r = try vm.call(h, [t])
                return [r.count > 0 ? r[0] : .nil, r.count > 1 ? r[1] : .nil, r.count > 2 ? r[2] : .nil]
            }
            return [.nfn(nextFn), t, .nil]
        }
        register(G, "rawget") { _, a in
            let args = Args(a, "rawget")
            return [try args.table(0).get(args[1])]
        }
        register(G, "rawset") { vm, a in
            let args = Args(a, "rawset")
            let t = try args.table(0)
            _ = try args.any(1); _ = try args.any(2)
            try vm.rawSet(t, args[1], args[2])
            return [args[0]]
        }
        register(G, "rawequal") { _, a in
            let args = Args(a, "rawequal")
            return [.bool(rawEquals(try args.any(0), try args.any(1)))]
        }
        register(G, "rawlen") { _, a in
            let args = Args(a, "rawlen")
            switch args[0] {
            case .table(let t): return [.int(t.length())]
            case .str(let s): return [.int(Int64(s.b.count))]
            default: throw args.error(0, "table or string expected")
            }
        }
        register(G, "setmetatable") { vm, a in
            let args = Args(a, "setmetatable")
            let t = try args.table(0)
            let mv = args[1]
            var mt: LuaTable?
            switch mv {
            case .nil: mt = nil
            case .table(let m): mt = m
            default: throw args.typeError(1, "nil or table")
            }
            if let old = t.meta, !old.getStr(MM.metatable).isNil { throw RuntimeErr("cannot change a protected metatable") }
            t.meta = mt
            if let m = mt, !m.getStr(MM.gc).isNil, !t.finalizable {
                t.finalizable = true
                vm.gc.finobj.append(t)
            }
            return [args[0]]
        }
        register(G, "getmetatable") { vm, a in
            let args = Args(a, "getmetatable")
            guard let mt = vm.metatable(try args.any(0)) else { return [.nil] }
            let protected = mt.getStr(MM.metatable)
            return [protected.isNil ? .table(mt) : protected]
        }
        register(G, "assert") { vm, a in
            let args = Args(a, "assert")
            let v = try args.any(0)
            if v.truthy { return a }
            if a.count < 2 { throw LuaError(.string(vm.where_(vm.current, level: 1) + "assertion failed!")) }
            throw LuaError(a[1])
        }
        register(G, "error") { vm, a in
            let args = Args(a, "error")
            let level = try args.optInt(1, 1)
            var v = args[0]
            if case .str(let s) = v, level > 0 {
                v = .str(LuaString(bytes: Array(vm.where_(vm.current, level: Int(level)).utf8) + s.b))
            }
            throw LuaError(v)
        }
        G.set(.string("pcall"), .nfn(newNative("pcall", kind: .pcall) { _, _ in [] }))
        G.set(.string("xpcall"), .nfn(newNative("xpcall", kind: .xpcall) { _, _ in [] }))
        register(G, "select") { _, a in
            let args = Args(a, "select")
            if case .str(let s) = args[0], s.b == [35] { return [.int(Int64(a.count - 1))] }
            var n = try args.int(0)
            if n < 0 { n = Int64(a.count - 1) + n; if n < 0 { throw args.error(0, "index out of range") }; return Array(a[(Int(n) + 1)...]) }
            if n == 0 { throw args.error(0, "index out of range") }
            if n >= Int64(a.count) { return [] }
            return Array(a[Int(n)...])
        }
        register(G, "load") { vm, a in
            let args = Args(a, "load")
            var src: [UInt8] = []
            var chunkName: String
            switch args[0] {
            case .str(let s):
                src = s.b
                chunkName = String(decoding: try args.optStr(1, s.b), as: UTF8.self)
            case .lfn, .nfn:
                chunkName = String(decoding: try args.optStr(1, Array("=(load)".utf8)), as: UTF8.self)
                while true {
                    let piece = try vm.call(args[0], []).first ?? .nil
                    guard case .str(let p) = piece, !p.b.isEmpty else {
                        if piece.isNil { break }
                        if case .str = piece { break }
                        return [.nil, .string("reader function must return a string")]
                    }
                    src += p.b
                }
            default: throw args.typeError(0, "string")
            }
            if case .str(let m) = args[2], !m.b.contains(116) {
                return [.nil, .string("attempt to load a text chunk (mode is '\(m.string)')")]
            }
            do {
                let p = try vm.compile(src, chunk: chunkName)
                let env: Value = args.none(3) ? .table(vm.globals) : args[3]
                return [.lfn(vm.newClosure(p, [Upval(closed: env)]))]
            } catch let e as LuaError {
                return [.nil, e.value]
            }
        }
        register(G, "collectgarbage") { vm, a in
            let args = Args(a, "collectgarbage")
            let opt = String(decoding: try args.optStr(0, Array("collect".utf8)), as: UTF8.self)
            switch opt {
            case "collect": vm.collectGarbage(); return [.int(0)]
            case "count":
                let b = vm.estimatedHeapBytes()
                return [.num(Double(b) / 1024)]
            case "step": vm.collectGarbage(); return [.bool(true)]
            case "isrunning": return [.bool(vm.gc.running)]
            case "stop": vm.gc.running = false; return [.int(0)]
            case "restart": vm.gc.running = true; return [.int(0)]
            case "incremental", "generational":
                // The collector is always stop-the-world; only the requested mode name is remembered.
                let prev = vm.gc.generational ? "generational" : "incremental"
                vm.gc.generational = opt == "generational"
                return [.string(prev)]
            case "setpause", "setstepmul": return [.int(0)]
            default: throw args.error(0, "invalid option '\(opt)'")
            }
        }
        register(G, "warn") { vm, a in
            let args = Args(a, "warn")
            var msg: [UInt8] = []
            for i in 0..<max(a.count, 1) { msg += try args.str(i) }
            // Control messages switch warnings on and off; like lua.c they start off.
            if msg.first == 64 {
                if msg == Array("@on".utf8) { vm.warningsOn = true } else if msg == Array("@off".utf8) { vm.warningsOn = false }
                return []
            }
            if !vm.warningsOn { return [] }
            vm.host.writeErr(Array("Lua warning: ".utf8) + msg + [10])
            return []
        }
        libPrefix = "coroutine."; openCoroutine()
        libPrefix = "string."; openString()
        libPrefix = "table."; openTable()
        libPrefix = "math."; openMath()
        libPrefix = "utf8."; openUTF8()
        libPrefix = "os."; openOSIO()
        libPrefix = "debug."
        let debugT = newTable()
        register(debugT, "traceback") { vm, a in
            var co = vm.current
            var a = a
            if case .thread(let c) = a.first ?? .nil { co = c; a.removeFirst() }
            if let m = a.first, !m.isNil {
                guard case .str = m else { return [m] }
            }
            let msg: String? = { if case .str(let s) = a.first ?? .nil { return s.string }; return nil }()
            let lvl = a.count > 1 ? (toInteger(a[1]) ?? 1) : 1
            return [.string(vm.traceback(co: co, msg: msg, level: Int(max(lvl - 1, 0))))]
        }
        G.set(.string("debug"), .table(debugT))
        libPrefix = ""
        for name in ["string", "table", "math", "utf8", "os", "io", "coroutine", "debug"] {
            loaded.set(.string(name), G.get(.string(name)))
        }
        loaded.set(.string("_G"), .table(G))
    }

    func openCoroutine() {
        let co = newTable()
        globals.set(.string("coroutine"), .table(co))
        register(co, "create") { vm, a in
            let args = Args(a, "create")
            return [.thread(vm.newCoroutine(try args.function(0)))]
        }
        register(co, "resume") { vm, a in
            let args = Args(a, "resume")
            guard case .thread(let c) = args[0] else { throw args.typeError(0, "coroutine") }
            let (ok, vals) = vm.resume(c, Array(a.dropFirst()))
            if let x = vm.exitRequested { throw x }  // os.exit inside the coroutine ends the program
            return [.bool(ok)] + vals
        }
        register(co, "yield") { vm, a in
            if vm.current === vm.main { throw RuntimeErr("attempt to yield from outside a coroutine") }
            if vm.current.nny > 0 { throw RuntimeErr("attempt to yield across a C-call boundary") }
            throw LuaYield(values: a)
        }
        register(co, "status") { vm, a in
            let args = Args(a, "status")
            guard case .thread(let c) = args[0] else { throw args.typeError(0, "coroutine") }
            return [.string(c === vm.current ? "running" : c.status.rawValue)]
        }
        register(co, "running") { vm, _ in
            [.thread(vm.current), .bool(vm.current === vm.main)]
        }
        register(co, "isyieldable") { vm, a in
            var c = vm.current
            if case .thread(let t) = a.first ?? .nil { c = t }
            return [.bool(c !== vm.main && c.nny == 0)]
        }
        register(co, "wrap") { vm, a in
            let args = Args(a, "wrap")
            let c = vm.newCoroutine(try args.function(0))
            let f = vm.newNative("wrap", upvalues: [.thread(c)]) { vm, a in
                let (ok, vals) = vm.resume(c, a)
                if let x = vm.exitRequested { throw x }
                if ok { return vals }
                var e = vals.first ?? .nil
                if case .str(let s) = e { e = .str(LuaString(bytes: Array(vm.where_(vm.current, level: 1).utf8) + s.b)) }
                if c.status == .dead { _ = vm.closeTBC(c, downTo: 0, err: e) }
                throw LuaError(e)
            }
            return [.nfn(f)]
        }
        register(co, "close") { vm, a in
            let args = Args(a, "close")
            guard case .thread(let c) = args[0] else { throw args.typeError(0, "coroutine") }
            switch c.status {
            case .suspended, .dead:
                let err = c.deathError
                let saved = vm.current
                vm.current = c
                c.top = max(c.top, 1)
                let e = vm.closeTBC(c, downTo: 0, err: err ?? .nil)
                vm.current = saved
                c.closeUpvals(0)
                c.status = .dead
                c.frames = []
                c.pending = nil
                if let er = err { return [.bool(false), er] }
                if !e.isNil { return [.bool(false), e] }
                return [.bool(true)]
            default:
                throw RuntimeErr("cannot close a \(c === vm.current ? "running" : c.status.rawValue) coroutine")
            }
        }
    }
}
