/// Converts a relative initial position to an absolute 1-based one, as lstrlib's posrelatI.
func posrelatI(_ pos: Int64, _ len: Int) -> Int64 {
    if pos > 0 { return pos }
    if pos == 0 { return 1 }
    if pos < -Int64(len) { return 1 }
    return Int64(len) + pos + 1
}
/// End position, as lstrlib's getendpos.
func endPos(_ pos: Int64, _ len: Int) -> Int64 {
    if pos > Int64(len) { return Int64(len) }
    if pos >= 0 { return pos }
    if pos < -Int64(len) { return 0 }
    return Int64(len) + pos + 1
}

extension VM {
    func openString() {
        let S = newTable()
        globals.set(.string("string"), .table(S))
        let meta = newTable()
        meta.set(.string("__index"), .table(S))
        stringMeta = meta

        register(S, "len") { _, a in [.int(Int64(try Args(a, "len").str(0).count))] }
        register(S, "sub") { _, a in
            let args = Args(a, "sub")
            let s = try args.str(0)
            let i = posrelatI(try args.optInt(1, 1), s.count)
            let j = endPos(try args.optInt(2, -1), s.count)
            if i > j { return [.string("")] }
            return [.str(LuaString(bytes: Array(s[Int(i - 1)..<Int(j)])))]
        }
        register(S, "upper") { _, a in
            [.str(LuaString(bytes: try Args(a, "upper").str(0).map { ($0 >= 97 && $0 <= 122) ? $0 - 32 : $0 }))]
        }
        register(S, "lower") { _, a in
            [.str(LuaString(bytes: try Args(a, "lower").str(0).map { ($0 >= 65 && $0 <= 90) ? $0 + 32 : $0 }))]
        }
        register(S, "reverse") { _, a in [.str(LuaString(bytes: try Args(a, "reverse").str(0).reversed()))] }
        register(S, "rep") { _, a in
            let args = Args(a, "rep")
            let s = try args.str(0)
            let n = try args.int(1)
            let sep = try args.optStr(2, [])
            if n <= 0 { return [.string("")] }
            let total = (Int64(s.count) + Int64(sep.count)) * n
            if total > 1 << 31 { throw RuntimeErr("resulting string too large") }
            var out: [UInt8] = []
            out.reserveCapacity(Int(total))
            for i in 0..<Int(n) {
                if i > 0 { out += sep }
                out += s
            }
            return [.str(LuaString(bytes: out))]
        }
        register(S, "byte") { _, a in
            let args = Args(a, "byte")
            let s = try args.str(0)
            let pi = try args.optInt(1, 1)
            let i = posrelatI(pi, s.count)
            let j = endPos(try args.optInt(2, pi), s.count)
            if i > j { return [] }
            return (Int(i)...Int(j)).map { .int(Int64(s[$0 - 1])) }
        }
        register(S, "char") { _, a in
            let args = Args(a, "char")
            var out: [UInt8] = []
            for i in 0..<a.count {
                let c = try args.int(i)
                if c < 0 || c > 255 { throw args.error(i, "value out of range") }
                out.append(UInt8(c))
            }
            return [.str(LuaString(bytes: out))]
        }
        register(S, "format") { vm, a in [.str(LuaString(bytes: try vm.stringFormat(a)))] }
        register(S, "find") { _, a in try strFind(a, find: true) }
        register(S, "match") { _, a in try strFind(a, find: false) }
        register(S, "gmatch") { vm, a in
            let args = Args(a, "gmatch")
            let s = try args.str(0), p = try args.str(1)
            var pos = Int(posrelatI(try args.optInt(2, 1), s.count)) - 1
            if pos > s.count { pos = s.count + 1 }
            var lastMatch = -1
            let it = vm.newNative("gmatch_iter") { _, _ in
                var m = PatternMatcher(src: s, pat: p)
                while pos <= s.count {
                    m.level = 0
                    if let e = try m.match(pos, 0), e != lastMatch {
                        let caps = try m.captures(pos, e, wholeIfNone: true)
                        pos = e; lastMatch = e
                        return caps
                    }
                    pos += 1
                }
                return [.nil]
            }
            return [.nfn(it)]
        }
        register(S, "gsub") { vm, a in try vm.gsub(a) }
        openPack(S)
    }

    func gsub(_ a: [Value]) throws -> [Value] {
        let args = Args(a, "gsub")
        let src = try args.str(0)
        var p = try args.str(1)
        let repl = args[2]
        switch repl {
        case .str, .int, .num, .table, .lfn, .nfn: break
        default: throw args.typeError(2, "string/function/table")
        }
        let maxN = args.none(3) || args[3].isNil ? Int64(src.count + 1) : try args.int(3)
        let anchor = p.first == 94
        if anchor { p.removeFirst() }
        var m = PatternMatcher(src: src, pat: p)
        var out: [UInt8] = []
        var s = 0, n: Int64 = 0, lastMatch = -1
        while n < maxN {
            m.level = 0
            if let e = try m.match(s, 0), e != lastMatch {
                n += 1
                // Replacement value for the match src[s..<e].
                let whole = Array(src[s..<e])
                var value: Value
                switch repl {
                case .str, .int, .num:
                    let r = try Args([repl], "gsub").str(0)
                    var buf: [UInt8] = []
                    var i = 0
                    while i < r.count {
                        let c = r[i]
                        if c == 37 {
                            i += 1
                            guard i < r.count else { throw RuntimeErr("invalid use of '%' in replacement string") }
                            let d = r[i]
                            if d == 37 { buf.append(37) }
                            else if isDigit(d) {
                                if d == 48 { buf += whole }
                                else {
                                    let cv = try m.capture(Int(d - 49), s, e)
                                    buf += try Args([cv], "gsub").str(0)
                                }
                            } else { throw RuntimeErr("invalid use of '%' in replacement string") }
                        } else { buf.append(c) }
                        i += 1
                    }
                    value = .str(LuaString(bytes: buf))
                case .table:
                    value = try index(repl, try m.capture(0, s, e))
                default:
                    value = try call(repl, try m.captures(s, e, wholeIfNone: true)).first ?? .nil
                }
                switch value {
                case .nil, .bool(false): out += whole
                case .str(let v): out += v.b
                case .int, .num: out += numberToString(value)
                default: throw RuntimeErr("invalid replacement value (a \(value.typeName))")
                }
                s = e; lastMatch = e
            } else if s < src.count {
                out.append(src[s]); s += 1
            } else { break }
            if anchor { break }
        }
        if s < src.count { out += src[s...] }
        return [.str(LuaString(bytes: out)), .int(n)]
    }
}

func strFind(_ a: [Value], find: Bool) throws -> [Value] {
    let args = Args(a, find ? "find" : "match")
    let s = try args.str(0)
    var p = try args.str(1)
    let initPos = posrelatI(try args.optInt(2, 1), s.count)
    if initPos > Int64(s.count) + 1 { return [.nil] }
    let start = Int(initPos) - 1
    if find && (args[3].truthy || !PatternMatcher.hasSpecials(p)) {
        if p.isEmpty { return [.int(Int64(start + 1)), .int(Int64(start))] }
        if p.count <= s.count - start {
            var i = start
            while i + p.count <= s.count {
                if s[i] == p[0] && s[i..<(i + p.count)].elementsEqual(p) {
                    return [.int(Int64(i + 1)), .int(Int64(i + p.count))]
                }
                i += 1
            }
        }
        return [.nil]
    }
    let anchor = p.first == 94
    if anchor { p.removeFirst() }
    var m = PatternMatcher(src: s, pat: p)
    var pos = start
    repeat {
        m.level = 0
        if let e = try m.match(pos, 0) {
            if find { return [.int(Int64(pos + 1)), .int(Int64(e))] + (try m.captures(pos, e, wholeIfNone: false)) }
            return try m.captures(pos, e, wholeIfNone: true)
        }
        pos += 1
    } while pos <= s.count && !anchor
    return [.nil]
}
