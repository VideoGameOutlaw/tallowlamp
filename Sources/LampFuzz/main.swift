#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// lampfuzz: a seeded generator of random Lua 5.4 programs for differential testing.
/// Every program is deterministic (no addresses, no hash-order traversal, seeded math.random) and
/// terminates, so its standard output can be compared byte for byte between two interpreters.
///
/// usage: lampfuzz SEED            print one program
///        lampfuzz SEED COUNT DIR  write COUNT programs (seeds SEED...) as DIR/p<seed>.lua

struct SplitMix {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    mutating func range(_ a: Int, _ b: Int) -> Int { a + int(b - a + 1) }
    mutating func chance(_ p: Double) -> Bool { Double(next() >> 11) / 9007199254740992.0 < p }
    mutating func pick<T>(_ xs: [T]) -> T { xs[int(xs.count)] }
}

struct Gen {
    var r: SplitMix
    var out: [String] = []
    var uid = 0

    init(seed: UInt64) { r = SplitMix(s: seed) }

    mutating func fresh(_ p: String) -> String { uid += 1; return "\(p)\(uid)" }
    mutating func line(_ s: String) { out.append(s) }

    // MARK: numbers and arithmetic

    static let numberAtoms = [
        "0", "1", "-1", "2", "3", "7", "-7", "10", "255", "1000", "0.5", "-0.5", "1.5", "-0.0", "0.0", "3.0",
        "1e15", "1e16", "1e308", "-1e308", "2^53", "2^53+1", "2^63", "-2^63", "math.maxinteger", "math.mininteger",
        "math.huge", "-math.huge", "0x7fffffffffffffff", "0xffffffffffffffff", "0x10", "1/3", "2/3", "100/7",
        "123456789012", "9007199254740993", "4.9e-324", "0.1", "0.2", "1e-7", "12.5", "\"10\"", "\"0x10\"", "\"3.5\"",
        "\" 7 \"", "\"1e2\"", "5 // 2", "-5 // 2", "math.pi",
    ]
    static let badAtoms = ["nil", "{}", "\"abc\"", "true", "print"]
    static let binops = ["+", "-", "*", "/", "//", "%", "^", "&", "|", "~", "<<", ">>", "..", "==", "~=", "<", "<=", ">", ">="]

    mutating func numExpr(_ depth: Int, vars: [String]) -> String {
        if depth == 0 || r.chance(0.3) {
            if !vars.isEmpty && r.chance(0.3) { return r.pick(vars) }
            if r.chance(0.04) { return r.pick(Gen.badAtoms) }
            return r.pick(Gen.numberAtoms)
        }
        switch r.int(10) {
        case 0:
            let a = numExpr(depth - 1, vars: vars)
            return "(-\(a))"
        case 1:
            let a = intish(depth - 1, vars: vars)
            return "(~\(a))"
        case 2:
            let f = r.pick(["floor", "ceil", "abs", "tointeger", "type"])
            let a = numExpr(depth - 1, vars: vars)
            return "math.\(f)(\(a))"
        case 3:
            let f = r.pick(["max", "min", "fmod", "ult"])
            let a = numExpr(depth - 1, vars: vars)
            let b = numExpr(depth - 1, vars: vars)
            // PUC Lua's math_fmod checks both arguments inside one C call, so which bad argument it
            // reports depends on the C compiler's evaluation order (gcc and clang differ). Keep the
            // second argument a number so only the first can be reported.
            if f == "fmod" { return "math.fmod(\(a), (tonumber(\(b)) or 1))" }
            return "math.\(f)(\(a), \(b))"
        case 4:
            let s = r.pick(["\"0x1p4\"", "\"  12  \"", "\"1e\"", "\"0x\"", "\".5\"", "\"5.\"", "\"9223372036854775808\"", "\"-0\"", "\"inf\"", "\"1E+2\""])
            return "tonumber(\(s))"
        default:
            let op = r.pick(Gen.binops)
            let a = numExpr(depth - 1, vars: vars)
            let b = numExpr(depth - 1, vars: vars)
            return "(\(a) \(op) \(b))"
        }
    }

    mutating func intish(_ depth: Int, vars: [String]) -> String {
        if r.chance(0.7) { return r.pick(["0", "1", "-1", "3", "255", "64", "63", "-64", "math.maxinteger", "math.mininteger", "2^40", "0x7f"]) }
        return numExpr(depth, vars: vars)
    }

    mutating func arithSection() {
        let vars = (0..<3).map { _ in fresh("n") }
        for v in vars {
            let e = numExpr(1, vars: [])
            line("local \(v) = \(e)")
        }
        for _ in 0..<r.range(4, 10) {
            let e = numExpr(r.range(1, 3), vars: vars)
            line("print(S(pcall(function() return \(e) end)))")
        }
        if r.chance(0.5) {
            let e = numExpr(2, vars: vars)
            line("do local ok, v = pcall(function() return \(e) end) if ok and type(v) == 'number' then print(math.type(v), string.format('%.17g', v), SUB(v) == 'subnormal' and 'subnormal' or string.format('%a', v)) end end")
        }
    }

    // MARK: for loops and boundaries

    mutating func loopSection() {
        let a = r.pick(["1", "0", "-3", "1.0", "0.5", "math.maxinteger - 3", "math.mininteger", "2^53 - 2", "10", "-1"])
        let st = r.pick(["1", "2", "-1", "-2", "0.25", "3", "math.maxinteger", "-0.5", "1.5"])
        let b = r.pick(["5", "-5", "math.maxinteger", "math.mininteger", "3.7", "-2.5", "2^53", "0", "1e300"])
        let v = fresh("i"), c = fresh("c")
        line("do local \(c) = 0 for \(v) = \(a), \(b), \(st) do \(c) = \(c) + 1 if \(c) <= 4 then io.write(tostring(\(v)), ' ') end if \(c) > 50 then break end end print('loop', \(c)) end")
    }

    // MARK: strings and patterns

    static let alphabet = ["a", "b", "c", "x", " ", "1", "2", ".", "(", ")", "[", "]", "%", "-", "=", ",", "A", "Z", "\\n", "_"]

    mutating func subject() -> String {
        let n = r.range(0, 14)
        var s = ""
        for _ in 0..<n { s += r.pick(Gen.alphabet) }
        return s
    }

    mutating func patternPiece() -> String {
        let single = r.pick(["a", "b", "x", ".", "%a", "%d", "%s", "%w", "%p", "%A", "%S", "[abc]", "[^a]", "[%d.]", "[a-c]", "%%", "%.", "%(", "1", " "])
        switch r.int(8) {
        case 0: return single + r.pick(["*", "+", "-", "?"])
        case 1:
            let q = r.pick(["", "*", "+"])
            return "(" + single + q + ")"
        case 2: return "()"
        case 3: return r.pick(["%b()", "%b[]", "%f[%a]", "%f[%A]", "%f[%d]"])
        default: return single
        }
    }

    mutating func pattern() -> String {
        var p = r.chance(0.15) ? "^" : ""
        let n = r.range(1, 4)
        for _ in 0..<n { p += patternPiece() }
        if r.chance(0.1) { p += "$" }
        if r.chance(0.03) { p += r.pick(["(", "%", "[a", "%1"]) }  // malformed on purpose: errors must match too
        return p
    }

    mutating func stringSection() {
        let s = fresh("s")
        let subj = subject()
        line("local \(s) = \"\(subj)\"")
        for _ in 0..<r.range(3, 7) {
            let p = pattern()
            switch r.int(6) {
            case 0:
                let i = r.range(-3, 4)
                line("print(pcall(string.find, \(s), \"\(p)\", \(i)))")
            case 1: line("print(pcall(string.match, \(s), \"\(p)\"))")
            case 2:
                let repl = r.pick(["\"<%0>\"", "\"%1\"", "\"\"", "\"#\"", "{a = 'A', x = 1}", "function(c) return c:upper() end", "\"%%\"", "function() return nil end"])
                let n = r.pick(["nil", "1", "2", "0"])
                line("print(pcall(string.gsub, \(s), \"\(p)\", \(repl), \(n)))")
            case 3: line("print(pcall(function() local t = {} for a, b in string.gmatch(\(s), \"\(p)\") do t[#t + 1] = tostring(a) .. '/' .. tostring(b) end return table.concat(t, '|') end))")
            case 4:
                let i = r.range(-6, 6), j = r.range(-6, 6), k = r.range(-3, 3), n = r.range(0, 3)
                line("print(\(s):sub(\(i), \(j)), \(s):byte(\(k)), #\(s), \(s):rep(\(n), '-'), \(s):upper(), \(s):reverse())")
            default: line("print(pcall(string.find, \(s), \"\(p)\", 1, true))")
            }
        }
    }

    static let formats = ["%d", "%5d", "%-5d|", "%05d", "%+d", "%x", "%X", "%#x", "%o", "%c", "%s", "%10s|", "%-8s|", "%.3s", "%q",
                          "%f", "%.3f", "%10.2f", "%e", "%.0e", "%g", "%.3g", "%#g", "%a", "%G", "%5.1f%%", "%i", "%.10g"]

    mutating func formatSection() {
        for _ in 0..<r.range(2, 5) {
            let f = r.pick(Gen.formats)
            var arg: String
            if f.contains("s") || f.contains("q") {
                let subj = subject()
                arg = r.pick(["\"hi\"", "\"a\\0b\\n\"", "12", "1.5", "nil", "true", "\"\(subj)\""])
            } else {
                arg = numExpr(1, vars: [])
            }
            if f == "%a" { arg = "SUB(\(arg))" }
            line("print(pcall(string.format, \"\(f)\", \(arg)))")
        }
    }

    // MARK: tables

    mutating func tableSection() {
        let t = fresh("t")
        let n = r.range(0, 12)
        var items: [String] = []
        for _ in 0..<n { items.append(String(r.range(-20, 20))) }
        line("local \(t) = {\(items.joined(separator: ", "))}")
        for _ in 0..<r.range(2, 6) {
            switch r.int(7) {
            case 0:
                let v = r.range(-9, 9)
                line("table.insert(\(t), \(v))")
            case 1:
                let p = r.range(0, 14), v = r.range(-9, 9)
                line("print(pcall(table.insert, \(t), \(p), \(v)))")
            case 2:
                let p = r.range(0, 13)
                let arg = r.chance(0.5) ? ", \(p)" : ""
                line("print(pcall(table.remove, \(t)\(arg)))")
            case 3:
                let cmp = r.chance(0.5) ? ", function(a, b) return a > b end" : ""
                line("table.sort(\(t)\(cmp))")
            case 4: line("table.sort(\(t), function(a, b) return a % 5 < b % 5 end)")
            case 5:
                let i = r.range(-1, 3), j = r.range(2, 6)
                line("print(table.unpack(\(t), \(i), \(j)))")
            default:
                let v = r.range(0, 99)
                line("\(t)[#\(t) + 1] = \(v)")
            }
        }
        line("print(#\(t), table.concat(\(t), ','))")
        if r.chance(0.5) {
            let k = fresh("k")
            line("do local \(k) = {} for k, v in pairs({x = 1, y = 2, z = 3, w = 4}) do \(k)[#\(k) + 1] = k .. v end table.sort(\(k)) print(table.concat(\(k), ' ')) end")
        }
    }

    // MARK: metatables

    mutating func metaSection() {
        let mt = fresh("mt"), mk = fresh("mk")
        line("local \(mt) = {}")
        line("\(mt).__index = function(t, k) return tostring(k) .. '?' end")
        for ev in ["__add", "__sub", "__mul", "__div", "__mod", "__idiv", "__pow", "__concat", "__band", "__shl"] where r.chance(0.5) {
            line("\(mt).\(ev) = function(a, b) return '\(ev)(' .. type(a) .. ',' .. type(b) .. ')' end")
        }
        if r.chance(0.6) { line("\(mt).__eq = function(a, b) return rawget(a, 'v') == rawget(b, 'v') end") }
        if r.chance(0.6) { line("\(mt).__lt = function(a, b) return rawget(a, 'v') < rawget(b, 'v') end") }
        if r.chance(0.6) { line("\(mt).__le = function(a, b) return rawget(a, 'v') <= rawget(b, 'v') end") }
        if r.chance(0.5) { line("\(mt).__len = function(a) return rawget(a, 'v') * 2 end") }
        if r.chance(0.5) { line("\(mt).__call = function(self, x) return 'called', x end") }
        if r.chance(0.5) { line("\(mt).__tostring = function(a) return 'obj' .. rawget(a, 'v') end") }
        line("local function \(mk)(v) return setmetatable({v = v}, \(mt)) end")
        let va = r.range(1, 5), vb = r.range(1, 5)
        let a = "\(mk)(\(va))", b = "\(mk)(\(vb))"
        for _ in 0..<r.range(3, 7) {
            let other = r.pick([b, "1", "'s'", "2.5", a])
            let op = r.pick(["+", "-", "*", "/", "%", "//", "^", "..", "&", "<<", "==", "<", "<=", ">", "~="])
            line("print(pcall(function() return \(a) \(op) \(other) end))")
        }
        line("print(pcall(function() return #\(a), \(a).foo, \(a)[1] end))")
        let x = r.range(0, 9)
        line("print(pcall(function() return \(a)(\(x)) end))")
        line("print((tostring(\(a)):gsub('0x%x+', 'ADDR')))")
        if r.chance(0.5) {
            let p = fresh("proxy"), log = fresh("log")
            line("local \(log) = {}")
            line("local \(p) = setmetatable({}, {__newindex = function(t, k, v) \(log)[#\(log) + 1] = tostring(k) rawset(t, k, v) end, __index = {base = 'b'}})")
            line("\(p).a = 1 \(p).a = 2 \(p)[1] = 3 print(\(p).a, \(p).base, table.concat(\(log), ','))")
        }
    }

    // MARK: closures

    mutating func closureSection() {
        let fs = fresh("fs"), n = r.range(2, 5)
        switch r.int(4) {
        case 0:
            let m = r.range(1, 9)
            line("local \(fs) = {} for i = 1, \(n) do \(fs)[i] = function() return i * \(m) end end")
        case 1:
            line("local \(fs) = {} do local j = 0 while j < \(n) do j = j + 1 local c = j \(fs)[j] = function() c = c + 1 return c end end end")
        case 2:
            var vals: [String] = []
            for _ in 0..<n { vals.append(String(r.range(0, 50))) }
            line("local \(fs) = {} for _, v in ipairs({\(vals.joined(separator: ","))}) do \(fs)[#\(fs) + 1] = function() return v end end")
        default:
            let s0 = r.range(0, 9)
            line("local \(fs) = {} do local shared = \(s0) for i = 1, \(n) do \(fs)[i] = function() shared = shared + i return shared end end end")
        }
        line("do local out = {} for i = 1, #\(fs) do out[i] = \(fs)[i]() end for i = 1, #\(fs) do out[#out + 1] = \(fs)[i]() end print(table.concat(out, ' ')) end")
        let mk = fresh("counter")
        let start = r.range(-5, 5), d = r.range(1, 4)
        line("local function \(mk)(start) local x = start return function(d) x = x + (d or 1) return x end, function() return x end end")
        line("do local inc, get = \(mk)(\(start)) inc() inc(\(d)) print(get(), inc(), get()) end")
        var args: [String] = []
        for _ in 0..<r.range(0, 4) { args.append(r.pick(["nil", "1", "'x'", "2.5"])) }
        line("print((function(...) return select('#', ...), ... end)(\(args.joined(separator: ", "))))")
        let rec = fresh("rec")
        let k1 = r.range(0, 200), k2 = r.range(0, 5000)
        line("local function \(rec)(k) if k <= 0 then return 0 end return k + \(rec)(k - 1) end print(\(rec)(\(k1)))")
        line("local function \(rec)t(k, acc) if k == 0 then return acc end return \(rec)t(k - 1, acc + k) end print(\(rec)t(\(k2), 0))")
    }

    // MARK: coroutines

    mutating func coroutineSection() {
        let co = fresh("co"), n = r.range(1, 5)
        switch r.int(4) {
        case 0:
            line("local \(co) = coroutine.wrap(function(a) for i = 1, \(n) do a = coroutine.yield(a * i) or a end return 'end' end)")
            line("do local out = {} for i = 1, \(n + 1) do out[i] = tostring(\(co)(i)) end print(table.concat(out, ' ')) end")
            line("print(pcall(\(co)))")
        case 1:
            let bad = r.range(0, 3), x = r.range(0, 9), y = r.range(0, 3)
            line("local \(co) = coroutine.create(function(x) local ok, v = pcall(function() local y = coroutine.yield(x + 1) if y == \(bad) then error('bad y', 0) end return y * 2 end) coroutine.yield(ok, v) return 'done' end)")
            line("print(coroutine.resume(\(co), \(x)))")
            line("print(coroutine.resume(\(co), \(y)))")
            line("print(coroutine.resume(\(co)))")
            line("print(coroutine.status(\(co)), coroutine.resume(\(co)))")
        case 2:
            line("local \(co) = coroutine.create(function() local t = {} for i = 1, \(n) do t[i] = coroutine.yield(i) end error('after ' .. #t) end)")
            line("do local out = {} for i = 1, \(n + 2) do out[#out + 1] = tostring(select(2, coroutine.resume(\(co), i * 10))) end print(table.concat(out, ' '), coroutine.status(\(co))) end")
        default:
            line("local function gen\(co)(k) return coroutine.wrap(function() for i = 1, k do coroutine.yield(i, i * i) end end) end")
            line("do local s = 0 for a, b in gen\(co)(\(n)) do s = s + a * b end print('gen', s, coroutine.isyieldable()) end")
        }
    }

    // MARK: goto

    mutating func gotoSection() {
        let n = r.range(2, 6)
        let m = r.range(1, n)
        line("do local out = {} for i = 1, \(n) do if i % \(m) == 0 then goto cont end out[#out + 1] = i ::cont:: end print('goto', table.concat(out, ',')) end")
        line("do local k = 0 ::top:: k = k + 1 if k < \(n) then goto top end print('back', k) end")
        if r.chance(0.5) {
            let f = r.range(1, 5)
            line("do local fs = {} local i = 1 ::again:: local v = i * \(f) fs[#fs + 1] = function() return v end i = i + 1 if i <= \(n) then goto again end print(fs[1](), fs[#fs]()) end")
        }
    }

    mutating func program() -> String {
        line("-- generated by lampfuzz")
        // glibc writes subnormals in %a as 0x0.xxxp-1022 and Apple's libc as 0x1.xxxp-10xx: keep them out.
        line("local function SUB(v) if type(v) == 'number' and v ~= 0 and v > -2.2250738585072014e-308 and v < 2.2250738585072014e-308 then return 'subnormal' end return v end")
        line("local function S(...) local t = table.pack(...) for i = 1, t.n do local ty = type(t[i]) if ty == 'table' or ty == 'function' or ty == 'thread' then t[i] = ty end end return table.unpack(t, 1, t.n) end")
        let seed = r.range(0, 1000), lo = r.range(-50, 0), hi = r.range(1, 50)
        line("math.randomseed(\(seed))")
        line("print(math.random(1, 100), math.random(\(lo), \(hi)), math.random(0) % 1000)")
        for _ in 0..<r.range(4, 9) {
            switch r.int(9) {
            case 0, 1: arithSection()
            case 2: loopSection()
            case 3: stringSection()
            case 4: formatSection()
            case 5: tableSection()
            case 6: metaSection()
            case 7: closureSection()
            default: if r.chance(0.5) { coroutineSection() } else { gotoSection() }
            }
        }
        return out.joined(separator: "\n") + "\n"
    }
}

let argv = CommandLine.arguments
guard argv.count >= 2, let seed = UInt64(argv[1]) else {
    print("usage: lampfuzz SEED [COUNT DIR]")
    exit(2)
}
if argv.count >= 4, let count = UInt64(argv[2]) {
    let dir = argv[3]
    for s in seed..<(seed + count) {
        var g = Gen(seed: s)
        let text = g.program()
        let path = "\(dir)/p\(s).lua"
        guard let f = fopen(path, "w") else { print("cannot write \(path)"); exit(1) }
        fputs(text, f)
        fclose(f)
    }
} else {
    var g = Gen(seed: seed)
    print(g.program(), terminator: "")
}
