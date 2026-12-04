#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Arithmetic, comparison and concatenation with exact Lua 5.4 semantics and metamethod fallbacks.
/// libm is used only for pow, fmod-free transcendental math and floor of quotients.
enum ArithOp: Int {
    case add, sub, mul, mod, pow, div, idiv, band, bor, bxor, shl, shr, unm, bnot

    var event: LuaString {
        switch self {
        case .add: return MM.add
        case .sub: return MM.sub
        case .mul: return MM.mul
        case .mod: return MM.mod
        case .pow: return MM.pow
        case .div: return MM.div
        case .idiv: return MM.idiv
        case .band: return MM.band
        case .bor: return MM.bor
        case .bxor: return MM.bxor
        case .shl: return MM.shl
        case .shr: return MM.shr
        case .unm: return MM.unm
        case .bnot: return MM.bnot
        }
    }
    var isBitwise: Bool { self == .band || self == .bor || self == .bxor || self == .shl || self == .shr || self == .bnot }
}

func luaPow(_ a: Double, _ b: Double) -> Double {
    if b == 2 { return a * a }
    return pow(a, b)
}

@inline(__always) func intMod(_ a: Int64, _ b: Int64) -> Int64 {
    if b == -1 { return 0 }
    let m = a % b
    return (m != 0 && (m ^ b) < 0) ? m + b : m
}
@inline(__always) func intIDiv(_ a: Int64, _ b: Int64) -> Int64 {
    if b == -1 { return 0 &- a }
    var q = a / b
    if (a % b != 0) && ((a ^ b) < 0) { q -= 1 }
    return q
}
@inline(__always) func floatMod(_ a: Double, _ b: Double) -> Double {
    var m = a.truncatingRemainder(dividingBy: b)
    if (m > 0) ? b < 0 : (m < 0 && b > 0) { m += b }
    return m
}
@inline(__always) func shiftLeft(_ x: Int64, _ y: Int64) -> Int64 {
    if y < 0 { return y <= -64 ? 0 : Int64(bitPattern: UInt64(bitPattern: x) >> UInt64(-y)) }
    return y >= 64 ? 0 : Int64(bitPattern: UInt64(bitPattern: x) << UInt64(y))
}

extension VM {
    /// Arithmetic on numbers (strings coerced), or nil when an operand is not numeric.
    @inline(__always)
    func rawArith(_ op: ArithOp, _ a: Value, _ b: Value) throws -> Value? {
        if op.isBitwise {
            guard let x = toIntegerStrict(a), let y = toIntegerStrict(b) else { return nil }
            switch op {
            case .band: return .int(x & y)
            case .bor: return .int(x | y)
            case .bxor: return .int(x ^ y)
            case .shl: return .int(shiftLeft(x, y))
            case .shr: return .int(shiftLeft(x, 0 &- y))
            default: return .int(~x)
            }
        }
        var na = a, nb = b
        if case .str = a { guard let v = toNumber(a) else { return nil }; na = v }
        if case .str = b { guard let v = toNumber(b) else { return nil }; nb = v }
        switch (na, nb) {
        case (.int(let x), .int(let y)):
            switch op {
            case .add: return .int(x &+ y)
            case .sub: return .int(x &- y)
            case .mul: return .int(x &* y)
            case .mod:
                if y == 0 { throw RuntimeErr("attempt to perform 'n%0'", vm: true) }
                return .int(intMod(x, y))
            case .idiv:
                if y == 0 { throw RuntimeErr("attempt to divide by zero", vm: true) }
                return .int(intIDiv(x, y))
            case .div: return .num(Double(x) / Double(y))
            case .pow: return .num(luaPow(Double(x), Double(y)))
            case .unm: return .int(0 &- x)
            default: return nil
            }
        default:
            guard let x = toDouble(na), let y = toDouble(nb) else { return nil }
            if case .int = na {} else if case .num = na {} else { return nil }
            if case .int = nb {} else if case .num = nb {} else { return nil }
            switch op {
            case .add: return .num(x + y)
            case .sub: return .num(x - y)
            case .mul: return .num(x * y)
            case .div: return .num(x / y)
            case .mod:
                return .num(floatMod(x, y))
            case .idiv: return .num((x / y).rounded(.down))
            case .pow: return .num(luaPow(x, y))
            case .unm: return .num(-x)
            default: return nil
            }
        }
    }

    /// Integer conversion for bitwise operands: integral floats and numeric strings are accepted.
    @inline(__always) func toIntegerStrict(_ v: Value) -> Int64? {
        switch v {
        case .int(let i): return i
        case .num(let d): return exactInt(d)
        default: return nil  // Lua 5.4.7 does not coerce strings in bitwise operations
        }
    }

    func arith(_ op: ArithOp, _ a: Value, _ b: Value) throws -> Value {
        if let r = try rawArith(op, a, b) { return r }
        // Metamethod lookup order of luaT_trybinTM. Strings carry the string library's arithmetic
        // metamethods, which fail with their own message (lstrlib's trymt).
        for v in [a, b] {
            if case .str = v, !op.isBitwise {
                let other = metamethod(b, op.event)
                if case .str = b {} else if !other.isNil { return try call(other, [a, b]).first ?? .nil }
                throw RuntimeErr("attempt to \(op.event.string.dropFirst(2)) a '\(a.typeName)' with a '\(b.typeName)'")
            }
            let h = metamethod(v, op.event)
            if !h.isNil { return try call(h, [a, b]).first ?? .nil }
        }
        if op.isBitwise {
            if isNumber(a) && isNumber(b) {
                throw RuntimeErr("number has no integer representation", varInfo: true)
            }
            let culprit = isNumber(a) ? b : a
            throw RuntimeErr("attempt to perform bitwise operation on a \(typeNameMeta(culprit)) value", varInfo: true)
        }
        let culprit = toNumber(a) != nil ? b : a
        throw RuntimeErr("attempt to perform arithmetic on a \(typeNameMeta(culprit)) value", varInfo: true)
    }

    func isNumber(_ v: Value) -> Bool {
        switch v { case .int, .num: return true; default: return false }
    }

    // MARK: comparison

    func equals(_ a: Value, _ b: Value) throws -> Bool {
        switch (a, b) {
        case (.table(let x), .table(let y)):
            if x === y { return true }
            var h = metamethod(a, MM.eq)
            if h.isNil { h = metamethod(b, MM.eq) }
            if h.isNil { return false }
            return (try call(h, [a, b]).first ?? .nil).truthy
        default:
            return rawEquals(a, b)
        }
    }

    func lessThan(_ a: Value, _ b: Value) throws -> Bool {
        switch (a, b) {
        case (.int(let x), .int(let y)): return x < y
        case (.num(let x), .num(let y)): return x < y
        case (.int(let x), .num(let y)): return intLtFloat(x, y)
        case (.num(let x), .int(let y)): return floatLtInt(x, y)
        case (.str(let x), .str(let y)): return x < y
        default:
            var h = metamethod(a, MM.lt)
            if h.isNil { h = metamethod(b, MM.lt) }
            if h.isNil { throw compareError(a, b) }
            return (try call(h, [a, b]).first ?? .nil).truthy
        }
    }

    func lessEqual(_ a: Value, _ b: Value) throws -> Bool {
        switch (a, b) {
        case (.int(let x), .int(let y)): return x <= y
        case (.num(let x), .num(let y)): return x <= y
        case (.int(let x), .num(let y)): return intLeFloat(x, y)
        case (.num(let x), .int(let y)): return floatLeInt(x, y)
        case (.str(let x), .str(let y)): return !(y < x)
        default:
            var h = metamethod(a, MM.le)
            if h.isNil { h = metamethod(b, MM.le) }
            if !h.isNil { return (try call(h, [a, b]).first ?? .nil).truthy }
            // Lua 5.4 built with LUA_COMPAT_5_3 (the default makefile) tries 'not (b < a)'.
            var lt = metamethod(b, MM.lt)
            if lt.isNil { lt = metamethod(a, MM.lt) }
            if lt.isNil { throw compareError(a, b) }
            return !(try call(lt, [b, a]).first ?? .nil).truthy
        }
    }

    func compareError(_ a: Value, _ b: Value) -> RuntimeErr {
        let t1 = typeNameMeta(a), t2 = typeNameMeta(b)
        if t1 == t2 { return RuntimeErr("attempt to compare two \(t1) values", vm: true) }
        return RuntimeErr("attempt to compare \(t1) with \(t2)", vm: true)
    }

    // MARK: length and concatenation

    func length(_ v: Value) throws -> Value {
        if case .str(let s) = v { return .int(Int64(s.b.count)) }
        let h = metamethod(v, MM.len)
        if !h.isNil { return try call(h, [v]).first ?? .nil }
        if case .table(let t) = v { return .int(t.length()) }
        throw RuntimeErr("attempt to get length of a \(typeNameMeta(v)) value", varInfo: true)
    }

    @inline(__always) func concatPiece(_ v: Value) -> [UInt8]? {
        switch v {
        case .str(let s): return s.b
        case .int, .num: return numberToString(v)
        default: return nil
        }
    }

    /// Concatenates values right to left, as Lua does, so metamethods see the same partial results.
    func concat(_ vals: [Value]) throws -> Value {
        var acc = vals[vals.count - 1]
        var i = vals.count - 2
        while i >= 0 {
            let lhs = vals[i]
            if let a = concatPiece(lhs), let b = concatPiece(acc) {
                // Gather a run of plain strings to avoid quadratic copying.
                var parts: [[UInt8]] = [a, b]
                var j = i - 1
                while j >= 0, let p = concatPiece(vals[j]) { parts.insert(p, at: 0); j -= 1 }
                var out: [UInt8] = []
                out.reserveCapacity(parts.reduce(0) { $0 + $1.count })
                for p in parts { out += p }
                acc = .str(LuaString(bytes: out))
                i = j
                continue
            }
            var h = metamethod(lhs, MM.concat)
            if h.isNil { h = metamethod(acc, MM.concat) }
            if h.isNil {
                let culprit = concatPiece(lhs) != nil ? acc : lhs
                throw RuntimeErr("attempt to concatenate a \(typeNameMeta(culprit)) value", varInfo: true)
            }
            acc = try call(h, [lhs, acc]).first ?? .nil
            i -= 1
        }
        return acc
    }
}
