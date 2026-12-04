/// string.format, string.pack, string.unpack and string.packsize.
struct FormatSpec {
    var left = false, zero = false, plus = false, space = false, alt = false
    var width = 0
    var precision: Int?
}

/// Pads a formatted number: `sign` and `prefix` stay in front of zero padding.
func padNumber(_ spec: FormatSpec, sign: [UInt8], prefix: [UInt8], body: [UInt8], allowZero: Bool = true) -> [UInt8] {
    let len = sign.count + prefix.count + body.count
    if len >= spec.width { return sign + prefix + body }
    let pad = spec.width - len
    if spec.left { return sign + prefix + body + [UInt8](repeating: 32, count: pad) }
    if spec.zero && allowZero { return sign + prefix + [UInt8](repeating: 48, count: pad) + body }
    return [UInt8](repeating: 32, count: pad) + sign + prefix + body
}

func padString(_ spec: FormatSpec, _ s: [UInt8]) -> [UInt8] {
    if s.count >= spec.width { return s }
    let pad = [UInt8](repeating: 32, count: spec.width - s.count)
    return spec.left ? s + pad : pad + s
}

extension VM {
    func stringFormat(_ a: [Value]) throws -> [UInt8] {
        let args = Args(a, "format")
        let fmt = try args.str(0)
        var out: [UInt8] = []
        var argi = 0
        var i = 0
        while i < fmt.count {
            let c = fmt[i]
            i += 1
            if c != 37 { out.append(c); continue }
            if i < fmt.count && fmt[i] == 37 { out.append(37); i += 1; continue }
            // Mirrors lstrlib.c: the argument must exist, the item spans "-+#0 123456789." plus one
            // conversion character, and each conversion then checks its own flags, width and precision.
            argi += 1
            let ai = argi
            if args.none(ai) { throw args.error(ai, "no value") }
            let specStart = i
            while i < fmt.count && "-+#0 123456789.".utf8.contains(fmt[i]) { i += 1 }
            if i - specStart + 1 >= 22 { throw RuntimeErr("invalid format (too long)") }
            let conv: UInt8 = i < fmt.count ? fmt[i] : 0
            if i < fmt.count { i += 1 }
            let specText = "%" + String(decoding: fmt[specStart..<i], as: UTF8.self)
            func check(_ flags: String, precision: Bool) throws {
                var j = specStart
                while j < i - 1 && flags.utf8.contains(fmt[j]) { j += 1 }
                if fmt[j] != 48 {
                    var k = 0
                    while k < 2 && isDigit(fmt[j]) { j += 1; k += 1 }
                    if fmt[j] == 46 && precision {
                        j += 1; k = 0
                        while k < 2 && isDigit(fmt[j]) { j += 1; k += 1 }
                    }
                }
                if j != i - 1 { throw RuntimeErr("invalid conversion specification: '\(specText)'") }
            }
            var spec = FormatSpec()
            var j = specStart
            while j < i - 1, let f = "-+ #0".utf8.firstIndex(of: fmt[j]) {
                switch "-+ #0".utf8.distance(from: "-+ #0".utf8.startIndex, to: f) {
                case 0: spec.left = true
                case 1: spec.plus = true
                case 2: spec.space = true
                case 3: spec.alt = true
                default: spec.zero = true
                }
                j += 1
            }
            while j < i - 1 && isDigit(fmt[j]) { spec.width = spec.width * 10 + Int(fmt[j] - 48); j += 1 }
            if j < i - 1 && fmt[j] == 46 {
                j += 1
                var p = 0
                while j < i - 1 && isDigit(fmt[j]) { p = p * 10 + Int(fmt[j] - 48); j += 1 }
                spec.precision = p
            }
            switch conv {
            case 99:  // c
                try check("-", precision: false)
                let v = try args.int(ai)
                out += padString(spec, [UInt8(truncatingIfNeeded: v)])
            case 100, 105:  // d i
                let v = try args.int(ai)
                try check("-+0 ", precision: true)
                var digits = Array(String(v.magnitude).utf8)
                if let p = spec.precision {
                    if p == 0 && v == 0 { digits = [] }
                    if digits.count < p { digits = [UInt8](repeating: 48, count: p - digits.count) + digits }
                }
                let sign: [UInt8] = v < 0 ? [45] : spec.plus ? [43] : spec.space ? [32] : []
                out += padNumber(spec, sign: sign, prefix: [], body: digits, allowZero: spec.precision == nil)
            case 120, 88, 111:  // x X o
                let v = UInt64(bitPattern: try args.int(ai))
                try check("-#0", precision: true)
                var digits = Array(String(v, radix: conv == 111 ? 8 : 16, uppercase: conv == 88).utf8)
                if let p = spec.precision {
                    if p == 0 && v == 0 { digits = [] }
                    if digits.count < p { digits = [UInt8](repeating: 48, count: p - digits.count) + digits }
                }
                var prefix: [UInt8] = []
                if spec.alt {
                    if conv == 111 { if digits.first != 48 { digits.insert(48, at: 0) } }
                    else if v != 0 { prefix = conv == 88 ? [48, 88] : [48, 120] }
                }
                out += padNumber(spec, sign: [], prefix: prefix, body: digits, allowZero: spec.precision == nil)
            case 97, 65, 101, 69, 102, 70, 103, 71:  // a A e E f F g G
                try check("-+#0 ", precision: true)
                let d = try args.double(ai)
                var body: [UInt8]
                switch conv {
                case 97, 65: body = formatA(abs(d), precision: spec.precision, upper: conv == 65)
                case 101, 69: body = formatE(abs(d), precision: spec.precision ?? 6, upper: conv == 69, alt: spec.alt)
                case 102, 70:
                    body = formatF(abs(d), precision: spec.precision ?? 6, alt: spec.alt)
                    if conv == 70 { body = body.map { ($0 >= 97 && $0 <= 122) ? $0 - 32 : $0 } }
                default: body = formatG(abs(d), precision: spec.precision ?? 6, upper: conv == 71, alt: spec.alt)
                }
                if d.isNaN { body = Array((conv >= 65 && conv <= 90 ? "NAN" : "nan").utf8) }
                let neg = d.sign == .minus && !d.isNaN
                let sign: [UInt8] = neg ? [45] : spec.plus ? [43] : spec.space ? [32] : []
                out += padNumber(spec, sign: sign, prefix: [], body: body, allowZero: d.isFinite)
            case 115:  // s
                let s = try tostring(try args.any(ai))
                if i - specStart == 1 { out += s; continue }
                if s.contains(0) { throw args.error(ai, "string contains zeros") }
                try check("-", precision: true)
                if spec.precision == nil && s.count >= 100 { out += s; continue }
                let cut = spec.precision.map { Array(s.prefix($0)) } ?? s
                out += padString(spec, cut)
            case 113:  // q
                if i - specStart > 1 { throw RuntimeErr("specifier '%q' cannot have modifiers") }
                out += try quoted(try args.any(ai))
            default:
                throw RuntimeErr("invalid conversion '\(specText)' to 'format'")
            }
        }
        return out
    }

    func quoted(_ v: Value) throws -> [UInt8] {
        switch v {
        case .str(let s):
            var out: [UInt8] = [34]
            for (i, c) in s.b.enumerated() {
                switch c {
                case 34, 92: out += [92, c]
                case 10: out += [92, 10]
                case 0:
                    let nextDigit = i + 1 < s.b.count && isDigit(s.b[i + 1])
                    out += Array((nextDigit ? "\\000" : "\\0").utf8)
                default:
                    if c < 32 || c == 127 {
                        let nextDigit = i + 1 < s.b.count && isDigit(s.b[i + 1])
                        out += Array((nextDigit ? "\\" + String(repeating: "0", count: 3 - String(c).count) + String(c) : "\\\(c)").utf8)
                    } else { out.append(c) }
                }
            }
            out.append(34)
            return out
        case .int(let n):
            if n == Int64.min { return Array("0x8000000000000000".utf8) }
            return Array(String(n).utf8)
        case .num(let d):
            if d == .infinity { return Array("1e9999".utf8) }
            if d == -.infinity { return Array("-1e9999".utf8) }
            if d.isNaN { return Array("(0/0)".utf8) }
            return formatA(d, precision: nil, upper: false)
        case .nil, .bool: return rawToString(v)
        default: throw RuntimeErr("bad argument to 'format' (value has no literal form)")
        }
    }

    // MARK: pack / unpack

    func openPack(_ S: LuaTable) {
        register(S, "pack") { _, a in
            let args = Args(a, "pack")
            var p = PackParser(fmt: try args.str(0))
            var out: [UInt8] = []
            var ai = 1
            while let item = try p.next(pos: out.count) {
                out += [UInt8](repeating: 0, count: item.pad)
                switch item.kind {
                case .int(let size, let signed):
                    let v = try args.int(ai); ai += 1
                    if size < 8 {
                        let lim = Int64(1) << (size * 8 - 1)
                        if signed ? (v < -lim || v >= lim) : (UInt64(bitPattern: v) >= UInt64(1) << UInt64(size * 8) && v >= 0) {
                            throw args.error(ai - 1, "integer overflow")
                        }
                    }
                    out += p.bytes(UInt64(bitPattern: v), size)
                case .float(let size):
                    let d = try args.double(ai); ai += 1
                    out += size == 4 ? p.bytes(UInt64(Float(d).bitPattern), 4) : p.bytes(d.bitPattern, 8)
                case .string(let lsize):
                    let s = try args.str(ai); ai += 1
                    if lsize < 8 && s.count >= 1 << (lsize * 8) { throw args.error(ai - 1, "string length does not fit in given size") }
                    out += p.bytes(UInt64(s.count), lsize) + s
                case .zstring:
                    let s = try args.str(ai); ai += 1
                    if s.contains(0) { throw args.error(ai - 1, "string contains zeros") }
                    out += s + [0]
                case .fixed(let n):
                    let s = try args.str(ai); ai += 1
                    if s.count > n { throw args.error(ai - 1, "string longer than given size") }
                    out += s + [UInt8](repeating: 0, count: n - s.count)
                case .padding: out.append(0)
                case .none: break
                }
            }
            return [.str(LuaString(bytes: out))]
        }
        register(S, "packsize") { _, a in
            let args = Args(a, "packsize")
            var p = PackParser(fmt: try args.str(0))
            var total = 0
            while let item = try p.next(pos: total) {
                total += item.pad
                switch item.kind {
                case .int(let s, _): total += s
                case .float(let s): total += s
                case .fixed(let n): total += n
                case .padding: total += 1
                case .none: break
                case .string, .zstring: throw args.error(0, "variable-length format")
                }
            }
            return [.int(Int64(total))]
        }
        register(S, "unpack") { _, a in
            let args = Args(a, "unpack")
            var p = PackParser(fmt: try args.str(0))
            let data = try args.str(1)
            var pos = Int(posrelatI(try args.optInt(2, 1), data.count)) - 1
            if pos > data.count || pos < 0 { throw args.error(2, "initial position out of string") }
            var res: [Value] = []
            func need(_ n: Int) throws { if pos + n > data.count || n < 0 { throw args.error(1, "data string too short") } }
            while let item = try p.next(pos: pos) {
                try need(item.pad)
                pos += item.pad
                switch item.kind {
                case .int(let size, let signed):
                    try need(size)
                    var v = p.read(data, pos, size)
                    if signed && size < 8 && v & (UInt64(1) << UInt64(size * 8 - 1)) != 0 { v |= ~((UInt64(1) << UInt64(size * 8)) - 1) }
                    res.append(.int(Int64(bitPattern: v)))
                    pos += size
                case .float(let size):
                    try need(size)
                    let v = p.read(data, pos, size)
                    res.append(.num(size == 4 ? Double(Float(bitPattern: UInt32(v))) : Double(bitPattern: v)))
                    pos += size
                case .string(let lsize):
                    try need(lsize)
                    let n = Int(p.read(data, pos, lsize)); pos += lsize
                    try need(n)
                    res.append(.str(LuaString(bytes: Array(data[pos..<(pos + n)])))); pos += n
                case .zstring:
                    guard let z = data[pos...].firstIndex(of: 0) else { throw args.error(1, "unfinished string for format 'z'") }
                    res.append(.str(LuaString(bytes: Array(data[pos..<z])))); pos = z + 1
                case .fixed(let n):
                    try need(n)
                    res.append(.str(LuaString(bytes: Array(data[pos..<(pos + n)])))); pos += n
                case .padding: try need(1); pos += 1
                case .none: break
                }
            }
            return res + [.int(Int64(pos + 1))]
        }
    }
}

/// Parser for pack format strings (no 'X' alignment option).
struct PackParser {
    enum Kind { case int(Int, Bool), float(Int), string(Int), zstring, fixed(Int), padding, none }
    let fmt: [UInt8]
    var i = 0
    var little = true
    var maxAlign = 1

    init(fmt: [UInt8]) { self.fmt = fmt }

    mutating func num(_ d: Int) -> Int {
        guard i < fmt.count, isDigit(fmt[i]) else { return d }
        var n = 0
        while i < fmt.count && isDigit(fmt[i]) { n = n * 10 + Int(fmt[i] - 48); i += 1 }
        return n
    }

    mutating func next(pos: Int) throws -> (kind: Kind, pad: Int)? {
        while i < fmt.count {
            let c = fmt[i]; i += 1
            var kind: Kind
            var size = 0
            switch c {
            case 32: continue
            case 60: little = true; continue
            case 62: little = false; continue
            case 61: little = true; continue
            case 33: maxAlign = num(8); continue
            case 98: kind = .int(1, true); size = 1
            case 66: kind = .int(1, false); size = 1
            case 104: kind = .int(2, true); size = 2
            case 72: kind = .int(2, false); size = 2
            case 105, 73:
                size = num(4)
                if size < 1 || size > 16 { throw RuntimeErr("integral size (\(size)) out of limits [1,16]") }
                size = min(size, 8)
                kind = .int(size, c == 105)
            case 108, 106: kind = .int(8, true); size = 8
            case 76, 74, 84: kind = .int(8, false); size = 8
            case 102: kind = .float(4); size = 4
            case 100, 110: kind = .float(8); size = 8
            case 115: size = num(8); kind = .string(size)
            case 122: kind = .zstring
            case 99:
                let n = num(-1)
                if n < 0 { throw RuntimeErr("missing size for format option 'c'") }
                kind = .fixed(n)
            case 120: kind = .padding
            default: throw RuntimeErr("invalid format option '\(String(decoding: [c], as: UTF8.self))'")
            }
            var pad = 0
            if maxAlign > 1, size > 1 {
                let align = min(size, maxAlign)
                if align & (align - 1) != 0 { throw RuntimeErr("format asks for alignment not power of 2") }
                pad = (align - (pos & (align - 1))) & (align - 1)
            }
            return (kind, pad)
        }
        return nil
    }

    func bytes(_ v: UInt64, _ n: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: n)
        for k in 0..<n { out[little ? k : n - 1 - k] = k < 8 ? UInt8(truncatingIfNeeded: v >> UInt64(8 * k)) : 0 }
        return out
    }
    func read(_ d: [UInt8], _ pos: Int, _ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<min(n, 8) { v |= UInt64(d[pos + (little ? k : n - 1 - k)]) << UInt64(8 * k) }
        return v
    }
}
