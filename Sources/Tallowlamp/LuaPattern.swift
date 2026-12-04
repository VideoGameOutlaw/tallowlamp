/// Lua pattern matching: a backtracking matcher following the semantics of lstrlib.c
/// (character classes, sets, quantifiers * + - ?, captures and position captures, %b, %f, back-references).
struct PatternMatcher {
    static let maxCaptures = 32
    static let capUnfinished = -1
    static let capPosition = -2

    let src: [UInt8]
    let pat: [UInt8]
    var level = 0
    var capStart = [Int](repeating: 0, count: 32)
    var capLen = [Int](repeating: 0, count: 32)
    var depth = 0

    init(src: [UInt8], pat: [UInt8]) { self.src = src; self.pat = pat }

    static func hasSpecials(_ p: [UInt8]) -> Bool {
        p.contains { "^$*+?.([%-".utf8.contains($0) }
    }

    func classEnd(_ p: Int) throws -> Int {
        var p = p
        let c = pat[p]; p += 1
        if c == 37 {  // '%'
            if p >= pat.count { throw RuntimeErr("malformed pattern (ends with '%')") }
            return p + 1
        }
        if c == 91 {  // '['
            if p < pat.count && pat[p] == 94 { p += 1 }
            repeat {
                if p >= pat.count { throw RuntimeErr("malformed pattern (missing ']')") }
                let cc = pat[p]; p += 1
                if cc == 37 && p < pat.count { p += 1 }
            } while p >= pat.count || pat[p] != 93
            return p + 1
        }
        return p
    }

    static func matchClass(_ c: UInt8, _ cl: UInt8) -> Bool {
        let res: Bool
        switch cl | 0x20 {
        case 97: res = isAlpha(c)
        case 99: res = c < 32 || c == 127
        case 100: res = isDigit(c)
        case 103: res = c > 32 && c < 127
        case 108: res = c >= 97 && c <= 122
        case 112: res = isPunct(c)
        case 115: res = isSpace(c)
        case 117: res = c >= 65 && c <= 90
        case 119: res = isAlpha(c) || isDigit(c)
        case 120: res = hexVal(c) != nil
        default: return cl == c
        }
        // An upper-case class letter means the complement.
        return (cl >= 65 && cl <= 90) ? !res : res
    }

    static func isAlpha(_ c: UInt8) -> Bool { (c | 0x20) >= 97 && (c | 0x20) <= 122 }
    static func isPunct(_ c: UInt8) -> Bool { c > 32 && c < 127 && !isAlpha(c) && !isDigit(c) }

    func matchBracket(_ c: UInt8, _ pStart: Int, _ ec: Int) -> Bool {
        var p = pStart + 1
        var sig = true
        if pat[p] == 94 { sig = false; p += 1 }
        while p < ec {
            if pat[p] == 37 {
                p += 1
                if PatternMatcher.matchClass(c, pat[p]) { return sig }
                p += 1
            } else if p + 2 < ec && pat[p + 1] == 45 {
                if pat[p] <= c && c <= pat[p + 2] { return sig }
                p += 3
            } else {
                if pat[p] == c { return sig }
                p += 1
            }
        }
        return !sig
    }

    func singleMatch(_ s: Int, _ p: Int, _ ep: Int) -> Bool {
        if s >= src.count { return false }
        let c = src[s]
        switch pat[p] {
        case 46: return true
        case 37: return PatternMatcher.matchClass(c, pat[p + 1])
        case 91: return matchBracket(c, p, ep - 1)
        default: return pat[p] == c
        }
    }

    mutating func match(_ s: Int, _ p: Int) throws -> Int? {
        depth += 1
        defer { depth -= 1 }
        if depth > 200 { throw RuntimeErr("pattern too complex") }
        var s = s, p = p
        while true {
            if p >= pat.count { return s }
            switch pat[p] {
            case 40:  // '('
                if p + 1 < pat.count && pat[p + 1] == 41 { return try startCapture(s, p + 2, PatternMatcher.capPosition) }
                return try startCapture(s, p + 1, PatternMatcher.capUnfinished)
            case 41:  // ')'
                return try endCapture(s, p + 1)
            case 36 where p + 1 == pat.count:  // '$' at the end
                return s == src.count ? s : nil
            case 37 where p + 1 < pat.count && pat[p + 1] == 98:  // %b
                guard let e = try matchBalance(s, p + 2) else { return nil }
                s = e; p += 4; continue
            case 37 where p + 1 < pat.count && pat[p + 1] == 102:  // %f
                p += 2
                guard p < pat.count && pat[p] == 91 else { throw RuntimeErr("missing '[' after '%f' in pattern") }
                let ep = try classEnd(p)
                let prev: UInt8 = s == 0 ? 0 : src[s - 1]
                let cur: UInt8 = s < src.count ? src[s] : 0
                if !matchBracket(prev, p, ep - 1) && matchBracket(cur, p, ep - 1) { p = ep; continue }
                return nil
            case 37 where p + 1 < pat.count && isDigit(pat[p + 1]):  // back-reference %1-%9
                guard let e = try matchCapture(s, Int(pat[p + 1])) else { return nil }
                s = e; p += 2; continue
            default:
                let ep = try classEnd(p)
                let epc: UInt8 = ep < pat.count ? pat[ep] : 0
                if !singleMatch(s, p, ep) {
                    if epc == 42 || epc == 63 || epc == 45 { p = ep + 1; continue }  // accept empty
                    return nil
                }
                switch epc {
                case 63:  // '?'
                    if let r = try match(s + 1, ep + 1) { return r }
                    p = ep + 1; continue
                case 43: return try maxExpand(s + 1, p, ep)  // '+'
                case 42: return try maxExpand(s, p, ep)      // '*'
                case 45: return try minExpand(s, p, ep)      // '-'
                default: s += 1; p = ep; continue
                }
            }
        }
    }

    mutating func maxExpand(_ s: Int, _ p: Int, _ ep: Int) throws -> Int? {
        var i = 0
        while singleMatch(s + i, p, ep) { i += 1 }
        while i >= 0 {
            if let r = try match(s + i, ep + 1) { return r }
            i -= 1
        }
        return nil
    }

    mutating func minExpand(_ s: Int, _ p: Int, _ ep: Int) throws -> Int? {
        var s = s
        while true {
            if let r = try match(s, ep + 1) { return r }
            if singleMatch(s, p, ep) { s += 1 } else { return nil }
        }
    }

    mutating func startCapture(_ s: Int, _ p: Int, _ what: Int) throws -> Int? {
        if level >= PatternMatcher.maxCaptures { throw RuntimeErr("too many captures") }
        capStart[level] = s
        capLen[level] = what
        level += 1
        if let r = try match(s, p) { return r }
        level -= 1
        return nil
    }

    mutating func endCapture(_ s: Int, _ p: Int) throws -> Int? {
        var l = -1
        for i in stride(from: level - 1, through: 0, by: -1) where capLen[i] == PatternMatcher.capUnfinished { l = i; break }
        if l < 0 { throw RuntimeErr("invalid pattern capture") }
        capLen[l] = s - capStart[l]
        if let r = try match(s, p) { return r }
        capLen[l] = PatternMatcher.capUnfinished
        return nil
    }

    func matchBalance(_ s: Int, _ p: Int) throws -> Int? {
        if p + 1 >= pat.count { throw RuntimeErr("malformed pattern (missing arguments to '%b')") }
        if s >= src.count || src[s] != pat[p] { return nil }
        let b = pat[p], e = pat[p + 1]
        var cont = 1
        var i = s + 1
        while i < src.count {
            let c = src[i]
            if c == e { cont -= 1; if cont == 0 { return i + 1 } }
            else if c == b { cont += 1 }
            i += 1
        }
        return nil
    }

    func matchCapture(_ s: Int, _ l: Int) throws -> Int? {
        let idx = l - 49
        if idx < 0 || idx >= level || capLen[idx] == PatternMatcher.capUnfinished {
            throw RuntimeErr("invalid capture index %\(idx + 1)")
        }
        let len = capLen[idx]
        if src.count - s >= len && src[capStart[idx]..<(capStart[idx] + len)] == src[s..<(s + len)] { return s + len }
        return nil
    }

    /// The i-th capture (or the whole match when there are no captures).
    func capture(_ i: Int, _ s: Int, _ e: Int) throws -> Value {
        if i >= level {
            if i == 0 { return .str(LuaString(bytes: Array(src[s..<e]))) }
            throw RuntimeErr("invalid capture index %\(i + 1)")
        }
        let l = capLen[i]
        if l == PatternMatcher.capUnfinished { throw RuntimeErr("unfinished capture") }
        if l == PatternMatcher.capPosition { return .int(Int64(capStart[i] + 1)) }
        return .str(LuaString(bytes: Array(src[capStart[i]..<(capStart[i] + l)])))
    }

    func captures(_ s: Int, _ e: Int, wholeIfNone: Bool) throws -> [Value] {
        let n = (level == 0 && wholeIfNone) ? 1 : level
        return try (0..<n).map { try capture($0, s, e) }
    }
}
