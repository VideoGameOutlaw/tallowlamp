#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// xoshiro256**, seeded exactly like Lua 5.4's math.randomseed so sequences match the reference.
struct Xoshiro {
    var s: (UInt64, UInt64, UInt64, UInt64)
    init(seed n1: UInt64, _ n2: UInt64) {
        s = (n1, 0xff, n2, 0)
        for _ in 0..<16 { _ = next() }
    }
    @inline(__always) static func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 { (x << n) | (x >> (64 - n)) }
    mutating func next() -> UInt64 {
        let s0 = s.0, s1 = s.1, s2 = s.2 ^ s0, s3 = s.3 ^ s1
        let res = Xoshiro.rotl(s1 &* 5, 7) &* 9
        s.0 = s0 ^ s3
        s.1 = s1 ^ s2
        s.2 = s2 ^ (s1 << 17)
        s.3 = Xoshiro.rotl(s3, 45)
        return res
    }
    /// Projects a random value into [0, n] without bias, as lmathlib's `project`.
    mutating func project(_ ran: UInt64, _ n: UInt64) -> UInt64 {
        if n & (n &+ 1) == 0 { return ran & n }
        var lim = n
        lim |= lim >> 1; lim |= lim >> 2; lim |= lim >> 4; lim |= lim >> 8; lim |= lim >> 16; lim |= lim >> 32
        var r = ran & lim
        while r > n { r = next() & lim }
        return r
    }
}

extension VM {
    // MARK: table

    func openTable() {
        let T = newTable()
        globals.set(.string("table"), .table(T))
        func lenOf(_ v: Value) throws -> Int64 {
            if case .table(let t) = v, t.meta == nil { return t.length() }
            guard let n = toInteger(try length(v)) else { throw RuntimeErr("object length is not an integer") }
            return n
        }
        func geti(_ t: Value, _ i: Int64) throws -> Value {
            if case .table(let tb) = t, tb.meta == nil { return tb.getInt(i) }
            return try index(t, .int(i))
        }
        func seti(_ t: Value, _ i: Int64, _ v: Value) throws {
            if case .table(let tb) = t, tb.meta == nil { tb.setInt(i, v); return }
            try setIndex(t, .int(i), v)
        }
        register(T, "insert") { _, a in
            let args = Args(a, "insert")
            let t = Value.table(try args.table(0))
            let e = try lenOf(t) &+ 1
            switch a.count {
            case 2: try seti(t, e, a[1])
            case 3:
                let pos = try args.int(1)
                if UInt64(bitPattern: pos &- 1) >= UInt64(bitPattern: e) { throw args.error(1, "position out of bounds") }
                var i = e
                while i > pos { try seti(t, i, try geti(t, i - 1)); i -= 1 }
                try seti(t, pos, a[2])
            default: throw RuntimeErr("wrong number of arguments to 'insert'")
            }
            return []
        }
        register(T, "remove") { _, a in
            let args = Args(a, "remove")
            let t = Value.table(try args.table(0))
            let size = try lenOf(t)
            var pos = try args.optInt(1, size)
            if !args.none(1) && pos != size && UInt64(bitPattern: pos &- 1) > UInt64(bitPattern: size) {
                throw args.error(1, "position out of bounds")
            }
            let r = try geti(t, pos)
            while pos < size { try seti(t, pos, try geti(t, pos + 1)); pos += 1 }
            try seti(t, pos, .nil)
            return [r]
        }
        register(T, "concat") { _, a in
            let args = Args(a, "concat")
            let t = Value.table(try args.table(0))
            let sep = try args.optStr(1, [])
            let i = try args.optInt(2, 1)
            let j = args[3].isNil ? try lenOf(t) : try args.int(3)
            var out: [UInt8] = []
            if i > j { return [.string("")] }
            var k = i
            while true {
                let v = try geti(t, k)
                switch v {
                case .str(let s): out += s.b
                case .int, .num: out += numberToString(v)
                default: throw RuntimeErr("invalid value (\(v.typeName)) at index \(k) in table for 'concat'")
                }
                if k == j { break }
                out += sep
                k += 1
            }
            return [.str(LuaString(bytes: out))]
        }
        register(T, "unpack") { _, a in
            let args = Args(a, "unpack")
            let t = a.first ?? .nil
            let i = try args.optInt(1, 1)
            let j = args[2].isNil ? try lenOf(t) : try args.int(2)
            if i > j { return [] }
            if j &- i >= 1_000_000 || j &- i < 0 { throw RuntimeErr("too many results to unpack") }
            var out: [Value] = []
            var k = i
            while true { out.append(try geti(t, k)); if k == j { break }; k += 1 }
            return out
        }
        register(T, "pack") { vm, a in
            let t = vm.newTable(narr: a.count, nhash: 1)
            for (i, v) in a.enumerated() { t.setInt(Int64(i + 1), v) }
            t.set(.string("n"), .int(Int64(a.count)))
            return [.table(t)]
        }
        register(T, "move") { _, a in
            let args = Args(a, "move")
            let a1 = Value.table(try args.table(0))
            let f = try args.int(1), e = try args.int(2), tpos = try args.int(3)
            let a2 = args.none(4) || args[4].isNil ? a1 : Value.table(try args.table(4))
            if e >= f {
                if !(f > 0 || e < Int64.max + f) { throw args.error(2, "too many elements to move") }
                if tpos > Int64.max - (e - f) { throw args.error(3, "destination wrap around") }
                if tpos > e || tpos <= f || !rawEquals(a1, a2) {
                    for i in 0...(e - f) { try seti(a2, tpos + i, try geti(a1, f + i)) }
                } else {
                    var i = e - f
                    while i >= 0 { try seti(a2, tpos + i, try geti(a1, f + i)); i -= 1 }
                }
            }
            return [a2]
        }
        register(T, "sort") { vm, a in
            let args = Args(a, "sort")
            let t = Value.table(try args.table(0))
            let n = try lenOf(t)
            if n > 1 {
                if n >= Int64(Int32.max) { throw args.error(0, "array too big") }
                let cmp = args[1]
                if !cmp.isNil { _ = try args.function(1) }
                func less(_ x: Value, _ y: Value) throws -> Bool {
                    if cmp.isNil { return try vm.lessThan(x, y) }
                    return (try vm.call(cmp, [x, y]).first ?? .nil).truthy
                }
                try vm.auxSort(t, 1, n, less: less, get: geti, set: seti)
            }
            return []
        }
    }

    /// Quicksort with median-of-three pivots, the same algorithm and comparison order as ltablib.c
    /// (without pivot randomisation), so results match the reference even for unstable orders.
    func auxSort(_ t: Value, _ lo0: Int64, _ up0: Int64, less: (Value, Value) throws -> Bool,
                 get: (Value, Int64) throws -> Value, set: (Value, Int64, Value) throws -> Void) throws {
        var lo = lo0, up = up0
        while lo < up {
            var a = try get(t, lo), b = try get(t, up)
            if try less(b, a) { try set(t, lo, b); try set(t, up, a) }
            if up - lo == 1 { break }
            var p = lo + (up - lo) / 2
            a = try get(t, p); b = try get(t, lo)
            if try less(a, b) { try set(t, p, b); try set(t, lo, a) }
            else {
                let c = try get(t, up)
                if try less(c, a) { try set(t, p, c); try set(t, up, a) }
            }
            if up - lo == 2 { break }
            let pivot = try get(t, p)
            let x = try get(t, up - 1)
            try set(t, p, x); try set(t, up - 1, pivot)
            // Partition.
            var i = lo, j = up - 1
            while true {
                i += 1
                var ai = try get(t, i)
                while try less(ai, pivot) {
                    if i == up - 1 { throw RuntimeErr("invalid order function for sorting") }
                    i += 1; ai = try get(t, i)
                }
                j -= 1
                var aj = try get(t, j)
                while try less(pivot, aj) {
                    if j < i { throw RuntimeErr("invalid order function for sorting") }
                    j -= 1; aj = try get(t, j)
                }
                if j < i {
                    try set(t, up - 1, ai); try set(t, i, pivot)
                    break
                }
                try set(t, i, aj); try set(t, j, ai)
            }
            p = i
            if p - lo < up - p {
                try auxSort(t, lo, p - 1, less: less, get: get, set: set)
                lo = p + 1
            } else {
                try auxSort(t, p + 1, up, less: less, get: get, set: set)
                up = p - 1
            }
        }
    }

    // MARK: math

    func openMath() {
        let M = newTable()
        globals.set(.string("math"), .table(M))
        M.set(.string("pi"), .num(Double.pi))
        M.set(.string("huge"), .num(.infinity))
        M.set(.string("maxinteger"), .int(.max))
        M.set(.string("mininteger"), .int(.min))
        func f1(_ name: String, _ f: @escaping (Double) -> Double) {
            register(M, name) { _, a in [.num(f(try Args(a, name).double(0)))] }
        }
        f1("sqrt") { $0.squareRoot() }
        f1("sin", sin); f1("cos", cos); f1("tan", tan); f1("asin", asin); f1("acos", acos); f1("exp", exp)
        register(M, "atan") { _, a in
            let args = Args(a, "atan")
            return [.num(atan2(try args.double(0), args.none(1) ? 1 : try args.double(1)))]
        }
        register(M, "log") { _, a in
            let args = Args(a, "log")
            let x = try args.double(0)
            if args.none(1) || args[1].isNil { return [.num(log(x))] }
            let b = try args.double(1)
            if b == 2 { return [.num(log2(x))] }
            if b == 10 { return [.num(log10(x))] }
            return [.num(log(x) / log(b))]
        }
        func roundTo(_ name: String, _ rule: FloatingPointRoundingRule) {
            register(M, name) { _, a in
                let v = try Args(a, name).num(0)
                if case .int = v { return [v] }
                let d = toDouble(v)!.rounded(rule)
                if let i = exactInt(d) { return [.int(i)] }
                return [.num(d)]
            }
        }
        roundTo("floor", .down)
        roundTo("ceil", .up)
        register(M, "abs") { _, a in
            let v = try Args(a, "abs").num(0)
            if case .int(let i) = a[0] { return [.int(i < 0 ? 0 &- i : i)] }
            return [.num(abs(toDouble(v)!))]
        }
        register(M, "fmod") { _, a in
            let args = Args(a, "fmod")
            let x = try args.num(0), y = try args.num(1)
            if case .int(let i) = args[0], case .int(let j) = args[1] {
                if j == 0 { throw args.error(1, "zero") }
                if j == -1 { return [.int(0)] }
                return [.int(i % j)]
            }
            return [.num(toDouble(x)!.truncatingRemainder(dividingBy: toDouble(y)!))]
        }
        register(M, "modf") { _, a in
            let args = Args(a, "modf")
            let v = try args.num(0)
            if case .int = v { return [v, .num(0)] }
            let d = toDouble(v)!
            let ip = d < 0 ? d.rounded(.up) : d.rounded(.down)
            return [exactInt(ip).map { .int($0) } ?? .num(ip), .num(d == ip ? 0 : d - ip)]
        }
        register(M, "tointeger") { _, a in
            switch a.first ?? .nil {
            case .int(let i): return [.int(i)]
            case .num(let d): return [exactInt(d).map { .int($0) } ?? .nil]
            case .str(let s):
                if let n = str2number(s.b), let i = toInteger(n) { return [.int(i)] }
                return [.nil]
            default:
                _ = try Args(a, "tointeger").any(0)
                return [.nil]
            }
        }
        register(M, "type") { _, a in
            switch try Args(a, "type").any(0) {
            case .int: return [.string("integer")]
            case .num: return [.string("float")]
            default: return [.nil]
            }
        }
        register(M, "ult") { _, a in
            let args = Args(a, "ult")
            return [.bool(UInt64(bitPattern: try args.int(0)) < UInt64(bitPattern: try args.int(1)))]
        }
        func minmax(_ name: String, _ wantMax: Bool) {
            register(M, name) { vm, a in
                // Like lmathlib: any comparable values, compared with '<' (metamethods included).
                guard var best = a.first else { throw Args(a, name).typeError(0, "number") }
                for v in a.dropFirst() {
                    if wantMax ? try vm.lessThan(best, v) : try vm.lessThan(v, best) { best = v }
                }
                return [best]
            }
        }
        minmax("max", true)
        minmax("min", false)
        register(M, "random") { vm, a in
            let args = Args(a, "random")
            let rv = vm.rng.next()
            var low: Int64, up: Int64
            switch a.count {
            case 0: return [.num(Double(rv >> 11) * 0x1.0p-53)]
            case 1:
                low = 1; up = try args.int(0)
                if up == 0 { return [.int(Int64(bitPattern: rv))] }
            case 2:
                low = try args.int(0); up = try args.int(1)
            default: throw RuntimeErr("wrong number of arguments")
            }
            if low > up { throw args.error(0, "interval is empty") }
            let p = vm.rng.project(rv, UInt64(bitPattern: up) &- UInt64(bitPattern: low))
            return [.int(Int64(bitPattern: p &+ UInt64(bitPattern: low)))]
        }
        register(M, "randomseed") { vm, a in
            let args = Args(a, "randomseed")
            var n1: Int64, n2: Int64
            if a.isEmpty {
                n1 = Int64(bitPattern: UInt64(bitPattern: vm.host.time()) ^ UInt64(vm.gc.heap.count))
                n2 = Int64(vm.host.clock() * 1e6)
            } else {
                n1 = try args.int(0); n2 = try args.optInt(1, 0)
            }
            vm.rng = Xoshiro(seed: UInt64(bitPattern: n1), UInt64(bitPattern: n2))
            return [.int(n1), .int(n2)]
        }
    }
}
