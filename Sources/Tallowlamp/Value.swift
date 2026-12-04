/// A Lua string: an immutable sequence of bytes. Lua strings are not text; they may hold any byte, including zero.
public struct LuaString: Hashable, Sendable, Comparable {
    public var b: [UInt8]
    public init(_ s: String) { b = Array(s.utf8) }
    public init(bytes: [UInt8]) { b = bytes }
    public init<S: Sequence>(seq: S) where S.Element == UInt8 { b = Array(seq) }
    public var string: String { String(decoding: b, as: UTF8.self) }
    public static func < (l: LuaString, r: LuaString) -> Bool { l.b.lexicographicallyPrecedes(r.b) }
}

/// Every object the collector owns derives from this class. Strings are value types and are not traced.
public class GCObject {
    var marked = false
    /// Set by `setmetatable` when the metatable had a `__gc` field at that moment, as in Lua.
    var finalizable = false
    init() {}
}

/// A Lua value. Integers and floats are separate cases, as in Lua 5.4.
public enum Value {
    case `nil`
    case bool(Bool)
    case int(Int64)
    case num(Double)
    case str(LuaString)
    case table(LuaTable)
    case lfn(LuaClosure)
    case nfn(NativeFunction)
    case thread(Coroutine)

    public static func string(_ s: String) -> Value { .str(LuaString(s)) }

    @inline(__always) public var isNil: Bool { if case .nil = self { return true }; return false }
    @inline(__always) public var truthy: Bool {
        switch self {
        case .nil: return false
        case .bool(let b): return b
        default: return true
        }
    }

    public var typeName: String {
        switch self {
        case .nil: return "nil"
        case .bool: return "boolean"
        case .int, .num: return "number"
        case .str: return "string"
        case .table: return "table"
        case .lfn, .nfn: return "function"
        case .thread: return "thread"
        }
    }

    var gcObject: GCObject? {
        switch self {
        case .table(let t): return t
        case .lfn(let f): return f
        case .nfn(let f): return f
        case .thread(let c): return c
        default: return nil
        }
    }

    /// Converts float keys with an exact integer value to integers, as Lua does for table keys.
    @inline(__always) var normalizedKey: Value {
        if case .num(let d) = self, let i = exactInt(d) { return .int(i) }
        return self
    }
}

/// Raw equality, used for table keys (keys are normalised first, so an int never meets an equal float).
extension Value: Hashable {
    public static func == (l: Value, r: Value) -> Bool { rawEquals(l, r) }
    public func hash(into h: inout Hasher) {
        switch self {
        case .nil: h.combine(0)
        case .bool(let b): h.combine(b)
        case .int(let i): h.combine(i)
        case .num(let d): h.combine(d)
        case .str(let s): h.combine(s)
        case .table(let o): h.combine(ObjectIdentifier(o))
        case .lfn(let o): h.combine(ObjectIdentifier(o))
        case .nfn(let o): h.combine(ObjectIdentifier(o))
        case .thread(let o): h.combine(ObjectIdentifier(o))
        }
    }
}

/// Lua's raw equality (`rawequal`): numbers compare by mathematical value across subtypes.
func rawEquals(_ l: Value, _ r: Value) -> Bool {
    switch (l, r) {
    case (.nil, .nil): return true
    case (.bool(let a), .bool(let b)): return a == b
    case (.int(let a), .int(let b)): return a == b
    case (.num(let a), .num(let b)): return a == b
    case (.int(let a), .num(let b)): return intEqFloat(a, b)
    case (.num(let a), .int(let b)): return intEqFloat(b, a)
    case (.str(let a), .str(let b)): return a.b == b.b
    case (.table(let a), .table(let b)): return a === b
    case (.lfn(let a), .lfn(let b)): return a === b
    case (.nfn(let a), .nfn(let b)): return a === b
    case (.thread(let a), .thread(let b)): return a === b
    default: return false
    }
}

// MARK: - Exact integer/float relations

let twoTo63 = 9223372036854775808.0

/// The integer equal to `d`, if `d` is integral and inside the Int64 range.
@inline(__always) func exactInt(_ d: Double) -> Int64? {
    if d >= -twoTo63 && d < twoTo63 {
        let i = Int64(d)
        if Double(i) == d { return i }
    }
    return nil
}

func intEqFloat(_ i: Int64, _ f: Double) -> Bool {
    if let j = exactInt(f) { return i == j }
    return false
}

/// i < f, computed exactly (no rounding of `i` to a double).
func intLtFloat(_ i: Int64, _ f: Double) -> Bool {
    if f.isNaN { return false }
    if f >= twoTo63 { return true }
    if f < -twoTo63 { return false }
    return i < Int64(f.rounded(.up))
}
func intLeFloat(_ i: Int64, _ f: Double) -> Bool {
    if f.isNaN { return false }
    if f >= twoTo63 { return true }
    if f < -twoTo63 { return false }
    return i <= Int64(f.rounded(.down))
}
func floatLtInt(_ f: Double, _ i: Int64) -> Bool {
    if f.isNaN { return false }
    if f >= twoTo63 { return false }
    if f < -twoTo63 { return true }
    return Int64(f.rounded(.down)) < i
}
func floatLeInt(_ f: Double, _ i: Int64) -> Bool {
    if f.isNaN { return false }
    if f >= twoTo63 { return false }
    if f < -twoTo63 { return true }
    return Int64(f.rounded(.up)) <= i
}

// MARK: - Conversions

/// String to number using Lua's rules: integers first (hex wraps around, decimal overflow becomes a float), then floats.
public func str2number(_ s: [UInt8]) -> Value? {
    var i = 0, j = s.count
    while i < j && isSpace(s[i]) { i += 1 }
    while j > i && isSpace(s[j - 1]) { j -= 1 }
    if i == j { return nil }
    let body = Array(s[i..<j])
    if let v = str2int(body) { return .int(v) }
    if let d = str2float(body) { return .num(d) }
    return nil
}

@inline(__always) func isSpace(_ c: UInt8) -> Bool { c == 32 || (c >= 9 && c <= 13) }
@inline(__always) func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
@inline(__always) func hexVal(_ c: UInt8) -> Int? {
    switch c {
    case 48...57: return Int(c - 48)
    case 97...102: return Int(c - 87)
    case 65...70: return Int(c - 55)
    default: return nil
    }
}

func str2int(_ s: [UInt8]) -> Int64? {
    var p = 0
    var neg = false
    if p < s.count && (s[p] == 45 || s[p] == 43) { neg = s[p] == 45; p += 1 }
    if p >= s.count { return nil }
    var a: UInt64 = 0
    var empty = true
    if p + 1 < s.count && s[p] == 48 && (s[p + 1] == 120 || s[p + 1] == 88) {
        p += 2
        while p < s.count, let h = hexVal(s[p]) { a = a &* 16 &+ UInt64(h); empty = false; p += 1 }
    } else {
        let maxBy10 = UInt64(Int64.max / 10), maxLast = UInt64(Int64.max % 10)
        while p < s.count && isDigit(s[p]) {
            let d = UInt64(s[p] - 48)
            if a >= maxBy10 && (a > maxBy10 || d > maxLast + (neg ? 1 : 0)) { return nil }
            a = a * 10 + d; empty = false; p += 1
        }
    }
    if empty || p != s.count { return nil }
    return neg ? Int64(bitPattern: 0 &- a) : Int64(bitPattern: a)
}

func str2float(_ s: [UInt8]) -> Double? {
    // Lua rejects 'inf' and 'nan'; validate the grammar ourselves, then let the stdlib round correctly.
    var p = 0
    if p < s.count && (s[p] == 45 || s[p] == 43) { p += 1 }
    let hex = p + 1 < s.count && s[p] == 48 && (s[p + 1] == 120 || s[p + 1] == 88)
    if hex { p += 2 }
    var digits = 0
    func isD(_ c: UInt8) -> Bool { hex ? hexVal(c) != nil : isDigit(c) }
    while p < s.count && isD(s[p]) { p += 1; digits += 1 }
    if p < s.count && s[p] == 46 { p += 1; while p < s.count && isD(s[p]) { p += 1; digits += 1 } }
    if digits == 0 { return nil }
    if p < s.count && (hex ? (s[p] == 112 || s[p] == 80) : (s[p] == 101 || s[p] == 69)) {
        p += 1
        if p < s.count && (s[p] == 45 || s[p] == 43) { p += 1 }
        var ed = 0
        while p < s.count && isDigit(s[p]) { p += 1; ed += 1 }
        if ed == 0 { return nil }
    }
    if p != s.count { return nil }
    if hex { return parseHexFloat(s) }
    return Double(String(decoding: s, as: UTF8.self))
}

/// Hex float parsing done by hand so it does not depend on the platform's strtod.
func parseHexFloat(_ s: [UInt8]) -> Double? {
    var p = 0, neg = false
    if s[p] == 45 || s[p] == 43 { neg = s[p] == 45; p += 1 }
    p += 2
    var mant: UInt64 = 0, exp = 0, sticky = false, any = false, afterDot = false
    while p < s.count {
        let c = s[p]
        if c == 46 { afterDot = true; p += 1; continue }
        guard let h = hexVal(c) else { break }
        any = true
        if mant >> 56 == 0 { mant = mant << 4 | UInt64(h); if afterDot { exp -= 4 } }
        else { if h != 0 { sticky = true }; if !afterDot { exp += 4 } }
        p += 1
    }
    if !any { return nil }
    if p < s.count && (s[p] == 112 || s[p] == 80) {
        p += 1
        var eneg = false
        if s[p] == 45 || s[p] == 43 { eneg = s[p] == 45; p += 1 }
        var e = 0
        while p < s.count && isDigit(s[p]) { if e < 100000 { e = e * 10 + Int(s[p] - 48) }; p += 1 }
        exp += eneg ? -e : e
    }
    if sticky { mant |= 1 }
    var d = Double(mant)  // exact or correctly rounded from 64 bits (sticky keeps ties honest)
    d = scaleByPowerOfTwo(d, exp)
    return neg ? -d : d
}

func scaleByPowerOfTwo(_ x: Double, _ e: Int) -> Double {
    Double(sign: .plus, exponent: e, significand: x)
}

/// Lua's `luaV_tonumber_`: numbers pass through, strings are converted.
@inline(__always) func toNumber(_ v: Value) -> Value? {
    switch v {
    case .int, .num: return v
    case .str(let s): return str2number(s.b)
    default: return nil
    }
}

/// Lua's `luaV_tointeger` in exact mode (floats must be integral; strings are converted).
func toInteger(_ v: Value) -> Int64? {
    switch v {
    case .int(let i): return i
    case .num(let d): return exactInt(d)
    case .str(let s):
        if let n = str2number(s.b) { return toInteger(n) }
        return nil
    default: return nil
    }
}

func toDouble(_ v: Value) -> Double? {
    switch v {
    case .int(let i): return Double(i)
    case .num(let d): return d
    case .str(let s):
        if let n = str2number(s.b) { return toDouble(n) }
        return nil
    default: return nil
    }
}

/// `tostring` for numbers: integers in decimal, floats with "%.14g" plus ".0" when the result looks like an integer.
public func numberToString(_ v: Value) -> [UInt8] {
    switch v {
    case .int(let i): return Array(String(i).utf8)
    case .num(let d):
        var out = formatG(d, precision: 14, upper: false, alt: false)
        if out.allSatisfy({ $0 == 45 || isDigit($0) }) { out += [46, 48] }
        return out
    default: return []
    }
}

/// Lua's `tostring` without metamethods.
func rawToString(_ v: Value) -> [UInt8] {
    switch v {
    case .nil: return Array("nil".utf8)
    case .bool(let b): return Array((b ? "true" : "false").utf8)
    case .int, .num: return numberToString(v)
    case .str(let s): return s.b
    case .table(let t): return Array("table: \(addressString(t))".utf8)
    case .lfn(let f): return Array("function: \(addressString(f))".utf8)
    case .nfn(let f): return Array("function: builtin: \(addressString(f))".utf8)
    case .thread(let c): return Array("thread: \(addressString(c))".utf8)
    }
}

func addressString(_ o: AnyObject) -> String {
    let n = UInt(bitPattern: ObjectIdentifier(o).hashValue)
    let h = String(n, radix: 16)
    return "0x" + String(repeating: "0", count: max(0, 14 - h.count)) + h
}
