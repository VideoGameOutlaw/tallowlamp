/// Tokens of Lua 5.4.
enum Tok: Equatable {
    case eof
    case name(String)
    case str([UInt8])
    case int(Int64)
    case num(Double)
    case kw(String)    // reserved words
    case op(String)    // punctuation and operators
}

struct Token {
    var tok: Tok
    var line: Int
}

struct SyntaxError: Error, @unchecked Sendable { let message: String }

let reservedWords: Set<String> = [
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in",
    "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while",
]

struct Lexer {
    let src: [UInt8]
    let chunk: String
    var p = 0
    var line = 1

    init(_ src: [UInt8], chunk: String) {
        self.src = src
        self.chunk = chunk
        // Skip a leading '#' line (shebang), as the standalone interpreter does.
        if src.first == 35 { while p < src.count && src[p] != 10 { p += 1 } }
    }

    @inline(__always) func peek(_ o: Int = 0) -> UInt8 { p + o < src.count ? src[p + o] : 0 }

    func error(_ msg: String, near: String?) -> SyntaxError {
        if let n = near { return SyntaxError(message: "\(chunk):\(line): \(msg) near \(n)") }
        return SyntaxError(message: "\(chunk):\(line): \(msg)")
    }

    mutating func next() throws -> Token {
        while true {
            guard p < src.count else { return Token(tok: .eof, line: line) }
            let c = src[p]
            switch c {
            case 10, 13:
                p += 1
                if p < src.count && (src[p] == 10 || src[p] == 13) && src[p] != c { p += 1 }
                line += 1
            case 32, 9, 11, 12: p += 1
            case 45 where peek(1) == 45:  // comment
                p += 2
                if peek() == 91, let lvl = longBracketLevel() {
                    _ = try readLong(level: lvl, what: "comment")
                } else {
                    while p < src.count && src[p] != 10 && src[p] != 13 { p += 1 }
                }
            default:
                return try token()
            }
        }
    }

    /// At '[': returns the level of a long bracket opener `[==[`, without consuming, or nil.
    func longBracketLevel() -> Int? {
        var q = p + 1, lvl = 0
        while q < src.count && src[q] == 61 { lvl += 1; q += 1 }
        return q < src.count && src[q] == 91 ? lvl : nil
    }

    mutating func readLong(level: Int, what: String) throws -> [UInt8] {
        let startLine = line
        p += level + 2
        // A newline right after the opening bracket is skipped.
        if peek() == 13 || peek() == 10 {
            let c = src[p]; p += 1
            if (peek() == 10 || peek() == 13) && peek() != c { p += 1 }
            line += 1
        }
        var out: [UInt8] = []
        while true {
            guard p < src.count else {
                throw error("unfinished long \(what) (starting at line \(startLine))", near: "<eof>")
            }
            let c = src[p]
            if c == 93 {
                var q = p + 1, l = 0
                while q < src.count && src[q] == 61 { l += 1; q += 1 }
                if l == level && q < src.count && src[q] == 93 { p = q + 1; return out }
                out.append(c); p += 1
            } else if c == 10 || c == 13 {
                p += 1
                if (peek() == 10 || peek() == 13) && peek() != c { p += 1 }
                line += 1
                out.append(10)
            } else { out.append(c); p += 1 }
        }
    }

    mutating func token() throws -> Token {
        let c = src[p]
        let ln = line
        if c == 95 || (c | 0x20 >= 97 && c | 0x20 <= 122) {
            let s = p
            while p < src.count, src[p] == 95 || isDigit(src[p]) || (src[p] | 0x20 >= 97 && src[p] | 0x20 <= 122) { p += 1 }
            let w = String(decoding: src[s..<p], as: UTF8.self)
            return Token(tok: reservedWords.contains(w) ? .kw(w) : .name(w), line: ln)
        }
        if isDigit(c) || (c == 46 && isDigit(peek(1))) { return Token(tok: try number(), line: ln) }
        if c == 34 || c == 39 { return Token(tok: .str(try shortString(c)), line: ln) }
        if c == 91, let lvl = longBracketLevel() { return Token(tok: .str(try readLong(level: lvl, what: "string")), line: ln) }
        let three = ["..."]
        let two = ["==", "~=", "<=", ">=", "//", "::", "<<", ">>", ".."]
        for o in three where matches(o) { p += 3; return Token(tok: .op(o), line: ln) }
        for o in two where matches(o) { p += 2; return Token(tok: .op(o), line: ln) }
        let singles: Set<UInt8> = Set("+-*/%^#&~|<>=(){}[];:,.".utf8)
        if singles.contains(c) { p += 1; return Token(tok: .op(String(UnicodeScalar(c))), line: ln) }
        throw error("unexpected symbol", near: "'\(String(decoding: [c], as: UTF8.self))'")
    }

    func matches(_ o: String) -> Bool {
        var q = p
        for b in o.utf8 { if q >= src.count || src[q] != b { return false }; q += 1 }
        return true
    }

    mutating func number() throws -> Tok {
        let s = p
        var expChars: (UInt8, UInt8) = (101, 69)
        if src[p] == 48 && (peek(1) == 120 || peek(1) == 88) { p += 2; expChars = (112, 80) }
        while p < src.count {
            let c = src[p]
            if c == expChars.0 || c == expChars.1 {
                p += 1
                if peek() == 43 || peek() == 45 { p += 1 }
            } else if hexVal(c) != nil || c == 46 { p += 1 }
            else { break }
        }
        // Like Lua, a numeral glued to letters is malformed ("3x").
        while p < src.count && (src[p] == 95 || (src[p] | 0x20 >= 97 && src[p] | 0x20 <= 122)) { p += 1 }
        let text = Array(src[s..<p])
        if let v = str2number(text) {
            if case .int(let i) = v { return .int(i) }
            if case .num(let d) = v { return .num(d) }
        }
        throw error("malformed number", near: "'\(String(decoding: text, as: UTF8.self))'")
    }

    mutating func shortString(_ q: UInt8) throws -> [UInt8] {
        p += 1
        var out: [UInt8] = []
        while true {
            guard p < src.count else { throw error("unfinished string", near: "<eof>") }
            let c = src[p]
            if c == q { p += 1; return out }
            if c == 10 || c == 13 {
                throw error("unfinished string", near: "'\(String(decoding: [q] + out, as: UTF8.self))'")
            }
            if c != 92 { out.append(c); p += 1; continue }
            let escStart = p
            // Like llex.c, an escape error shows the string read so far, the escape and the current character.
            func escError(_ msg: String) -> SyntaxError {
                var t = [q] + out + Array(src[escStart..<min(p, src.count)])
                if p < src.count { t.append(src[p]) }
                return error(msg, near: "'\(String(decoding: t, as: UTF8.self))'")
            }
            p += 1
            if p >= src.count { continue }  // reported as "unfinished string" by the loop
            let e = peek()
            switch e {
            case 110: out.append(10); p += 1
            case 116: out.append(9); p += 1
            case 114: out.append(13); p += 1
            case 97: out.append(7); p += 1
            case 98: out.append(8); p += 1
            case 102: out.append(12); p += 1
            case 118: out.append(11); p += 1
            case 92, 34, 39: out.append(e); p += 1
            case 10, 13:
                out.append(10); p += 1
                if (peek() == 10 || peek() == 13) && peek() != e { p += 1 }
                line += 1
            case 120:
                p += 1
                guard let h1 = hexVal(peek()) else { throw escError("hexadecimal digit expected") }
                p += 1
                guard let h2 = hexVal(peek()) else { throw escError("hexadecimal digit expected") }
                out.append(UInt8(h1 * 16 + h2)); p += 1
            case 122:
                p += 1
                while p < src.count && isSpace(src[p]) {
                    if src[p] == 10 || src[p] == 13 {
                        let c0 = src[p]; p += 1
                        if (peek() == 10 || peek() == 13) && peek() != c0 { p += 1 }
                        line += 1
                    } else { p += 1 }
                }
            case 117:
                p += 1
                guard peek() == 123 else { throw escError("missing '{'") }
                p += 1
                var cp: UInt32 = 0
                var n = 0
                while let h = hexVal(peek()) {
                    // Checked before shifting: the UInt32 used to wrap past 8 digits ("\u{110000000}").
                    if cp > 0x7FFF_FFFF >> 4 { throw escError("UTF-8 value too large") }
                    cp = cp * 16 + UInt32(h); n += 1; p += 1
                }
                if n == 0 { throw escError("hexadecimal digit expected") }
                guard peek() == 125 else { throw escError("missing '}'") }
                p += 1
                out += utf8Encode(cp)
            default:
                if isDigit(e) {
                    var v = 0, n = 0
                    while n < 3 && isDigit(peek()) { v = v * 10 + Int(src[p] - 48); p += 1; n += 1 }
                    if v > 255 { throw escError("decimal escape too large") }
                    out.append(UInt8(v))
                } else {
                    throw escError("invalid escape sequence")
                }
            }
        }
    }
}

/// Lua's extended UTF-8 encoder (up to 31 bits, like `utf8.char`).
func utf8Encode(_ x: UInt32) -> [UInt8] {
    if x < 0x80 { return [UInt8(x)] }
    var buf: [UInt8] = []
    var v = x
    var mfb: UInt32 = 0x3f
    repeat {
        buf.insert(UInt8(0x80 | (v & 0x3f)), at: 0)
        v >>= 6
        mfb >>= 1
    } while v > mfb
    buf.insert(UInt8((~mfb << 1) & 0xff | v), at: 0)
    return buf
}
