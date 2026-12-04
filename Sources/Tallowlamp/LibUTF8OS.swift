/// utf8 library and the sandboxed os/io subset (no files, no processes; output goes through the host).
func utf8Decode(_ s: [UInt8], _ i: Int, strict: Bool) -> (code: UInt32, len: Int)? {
    guard i < s.count else { return nil }
    let c = UInt32(s[i])
    if c < 0x80 { return (c, 1) }
    if c & 0x40 == 0 { return nil }
    var res: UInt32 = 0
    var count = 0
    var cc = c
    while cc & 0x40 != 0 {
        count += 1
        guard i + count < s.count else { return nil }
        let nc = UInt32(s[i + count])
        if nc & 0xC0 != 0x80 { return nil }
        res = (res << 6) | (nc & 0x3F)
        cc <<= 1
    }
    res |= (cc & 0x7F) << (UInt32(count) * 5)
    let limits: [UInt32] = [~0, 0x80, 0x800, 0x10000, 0x200000, 0x4000000]
    if count > 5 || res > 0x7FFF_FFFF || res < limits[count] { return nil }
    if strict && (res > 0x10FFFF || (res >= 0xD800 && res <= 0xDFFF)) { return nil }
    return (res, count + 1)
}

extension VM {
    func openUTF8() {
        let U = newTable()
        globals.set(.string("utf8"), .table(U))
        U.set(.string("charpattern"), .str(LuaString(bytes: Array("[\0-\u{7F}".utf8) + [0xC2, 45, 0xFD, 93, 91, 0x80, 45, 0xBF, 93, 42])))
        register(U, "char") { _, a in
            let args = Args(a, "char")
            var out: [UInt8] = []
            for i in 0..<a.count {
                let c = try args.int(i)
                if c < 0 || c > 0x7FFF_FFFF { throw args.error(i, "value out of range") }
                out += utf8Encode(UInt32(c))
            }
            return [.str(LuaString(bytes: out))]
        }
        register(U, "codepoint") { _, a in
            let args = Args(a, "codepoint")
            let s = try args.str(0)
            let i = posrelatI(try args.optInt(1, 1), s.count)
            let j = endPos(try args.optInt(2, i), s.count)
            let lax = args[3].truthy
            if i < 1 { throw args.error(1, "out of bounds") }
            if j > Int64(s.count) { throw args.error(2, "out of bounds") }
            var out: [Value] = []
            var p = Int(i) - 1
            while p < Int(j) {
                guard let (c, n) = utf8Decode(s, p, strict: !lax) else { throw RuntimeErr("invalid UTF-8 code") }
                out.append(.int(Int64(c)))
                p += n
            }
            return out
        }
        register(U, "len") { _, a in
            let args = Args(a, "len")
            let s = try args.str(0)
            var i = posrelatI(try args.optInt(1, 1), s.count)
            let j = endPos(try args.optInt(2, -1), s.count)
            let lax = args[3].truthy
            if i < 1 || i > Int64(s.count) + 1 { throw args.error(1, "initial position out of bounds") }
            if j > Int64(s.count) { throw args.error(2, "final position out of bounds") }
            var n: Int64 = 0
            while i <= j {
                guard let (_, len) = utf8Decode(s, Int(i) - 1, strict: !lax) else { return [.nil, .int(i)] }
                i += Int64(len)
                n += 1
            }
            return [.int(n)]
        }
        register(U, "offset") { _, a in
            let args = Args(a, "offset")
            let s = try args.str(0)
            let n = try args.int(1)
            let defI: Int64 = n >= 0 ? 1 : Int64(s.count) + 1
            var i = posrelatI(try args.optInt(2, defI), s.count) - 1
            if i < 0 || i > Int64(s.count) { throw args.error(2, "position out of bounds") }
            func isCont(_ k: Int64) -> Bool { k < Int64(s.count) && s[Int(k)] & 0xC0 == 0x80 }
            var nn = n
            if nn == 0 {
                while i > 0 && isCont(i) { i -= 1 }
                return [.int(i + 1)]
            }
            if isCont(i) { throw RuntimeErr("initial position is a continuation byte") }
            if nn < 0 {
                while nn < 0 && i > 0 {
                    repeat { i -= 1 } while i > 0 && isCont(i)
                    nn += 1
                }
            } else {
                nn -= 1
                while nn > 0 && i < Int64(s.count) {
                    repeat { i += 1 } while isCont(i)
                    nn -= 1
                }
            }
            return nn == 0 ? [.int(i + 1)] : [.nil]
        }
        register(U, "codes") { vm, a in
            let args = Args(a, "codes")
            let s = try args.str(0)
            let lax = args[1].truthy
            let it = vm.newNative("codes_iter") { _, b in
                guard case .str(let str) = b.first ?? .nil, let ii = toInteger(b.count > 1 ? b[1] : .int(0)) else { return [.nil] }
                let s = str.b
                var i = Int(ii)
                // Skip the continuation bytes of the previous character.
                if i > 0 { while i < s.count && s[i] & 0xC0 == 0x80 { i += 1 } }
                if i >= s.count { return [.nil] }
                guard let (c, n) = utf8Decode(s, i, strict: !lax), i + n >= s.count || s[i + n] & 0xC0 != 0x80 else {
                    throw RuntimeErr("invalid UTF-8 code")
                }
                return [.int(Int64(i + 1)), .int(Int64(c))]
            }
            return [.nfn(it), .str(LuaString(bytes: s)), .int(0)]
        }
    }

    func openOSIO() {
        let O = newTable()
        globals.set(.string("os"), .table(O))
        register(O, "time") { vm, a in
            if case .table(let t) = a.first ?? .nil {
                func field(_ k: String, _ d: Int64?) throws -> Int64 {
                    let v = t.get(.string(k))
                    if v.isNil { if let dd = d { return dd }; throw RuntimeErr("field '\(k)' missing in date table") }
                    guard let i = toInteger(v) else { throw RuntimeErr("field '\(k)' is not an integer") }
                    return i
                }
                let y = try field("year", nil), m = try field("month", nil), d = try field("day", nil)
                let h = try field("hour", 12), mi = try field("min", 0), s = try field("sec", 0)
                return [.int(daysFromCivil(y, m, d) * 86400 + h * 3600 + mi * 60 + s)]
            }
            return [.int(vm.host.time())]
        }
        register(O, "clock") { vm, _ in [.num(vm.host.clock())] }
        register(O, "difftime") { _, a in
            let args = Args(a, "difftime")
            return [.num(try args.double(0) - (args.none(1) ? 0 : try args.double(1)))]
        }
        register(O, "getenv") { vm, a in
            let k = try Args(a, "getenv").str(0)
            return [vm.host.env(String(decoding: k, as: UTF8.self)).map { .string($0) } ?? .nil]
        }
        register(O, "date") { vm, a in
            let args = Args(a, "date")
            var fmt = try args.optStr(0, Array("%c".utf8))
            let t = args.none(1) ? vm.host.time() : try args.int(1)
            if fmt.first == 33 { fmt.removeFirst() }  // always UTC in this sandbox
            let days = floorDiv(t, 86400), secs = t - days * 86400
            let (y, m, d) = civilFromDays(days)
            let wday = Int((days % 7 + 11) % 7)  // 1970-01-01 was a Thursday; 0 = Sunday
            let yday = days - daysFromCivil(y, 1, 1) + 1
            let H = secs / 3600, M = (secs / 60) % 60, S = secs % 60
            // C's struct tm keeps the year in an int, as an offset from 1900.
            if y - 1900 > Int64(Int32.max) || y - 1900 < Int64(Int32.min) {
                throw RuntimeErr("date result cannot be represented in this installation")
            }
            if fmt.starts(with: Array("*t".utf8)) {
                let r = vm.newTable()
                for (k, v) in [("year", y), ("month", m), ("day", d), ("hour", H), ("min", M), ("sec", S),
                               ("wday", Int64(wday + 1)), ("yday", yday)] { r.set(.string(k), .int(v)) }
                r.set(.string("isdst"), .bool(false))
                return [.table(r)]
            }
            return [.str(LuaString(bytes: try strftimeUTC(fmt, y: y, m: m, d: d, H: H, M: M, S: S, wday: wday, yday: yday)))]
        }
        register(O, "exit") { _, a in
            var code: Int32 = 0
            if case .bool(let b) = a.first ?? .nil { code = b ? 0 : 1 } else if let c = toInteger(a.first ?? .nil) { code = Int32(truncatingIfNeeded: c) }
            throw ExitRequest(code: code, close: a.count > 1 && a[1].truthy)
        }

        let I = newTable()
        globals.set(.string("io"), .table(I))
        let stdout = newTable(), stderr = newTable(), fileMeta = newTable()
        fileMeta.set(.string("__index"), .table(fileMeta))
        fileMeta.set(.string("__name"), .string("FILE*"))
        stdout.meta = fileMeta; stderr.meta = fileMeta
        func writer(_ toErr: Bool) -> NativeFn {
            return { vm, a in
                let start = (a.first.map { if case .table = $0 { return 1 }; return 0 }) ?? 0
                var out: [UInt8] = []
                for i in start..<a.count {
                    switch a[i] {
                    case .str(let s): out += s.b
                    case .int: out += numberToString(a[i])
                    case .num(let d): out += formatG(d, precision: 14, upper: false, alt: false)
                    default: throw Args(a, "write").typeError(i, "string")
                    }
                }
                if toErr { vm.host.writeErr(out) } else { vm.host.write(out) }
                return [.table(toErr ? stderr : stdout)]
            }
        }
        register(I, "write", writer(false))
        register(fileMeta, "write") { vm, a in
            if case .table(let t) = a.first ?? .nil, t === stderr { return try writer(true)(vm, a) }
            return try writer(false)(vm, a)
        }
        register(fileMeta, "flush") { _, a in [a.first ?? .nil] }
        register(fileMeta, "close") { _, _ in [.bool(true)] }
        register(I, "read") { vm, a in
            var fmt = (a.first.flatMap { if case .str(let s) = $0 { return s.b }; return nil }) ?? Array("l".utf8)
            if fmt.first == 42 { fmt.removeFirst() }
            switch fmt.first {
            case 110:  // n
                guard let line = vm.host.readLine() else { return [.nil] }
                return [str2number(line) ?? .nil]
            case 97:  // a
                var all: [UInt8] = []
                while let l = vm.host.readLine() { all += l + [10] }
                return [.str(LuaString(bytes: all))]
            case 76:  // L
                guard let line = vm.host.readLine() else { return [.nil] }
                return [.str(LuaString(bytes: line + [10]))]
            default:
                guard let line = vm.host.readLine() else { return [.nil] }
                return [.str(LuaString(bytes: line))]
            }
        }
        register(I, "lines") { vm, _ in
            [.nfn(vm.newNative("lines_iter") { vm, _ in [vm.host.readLine().map { .str(LuaString(bytes: $0)) } ?? .nil] })]
        }
        register(I, "open") { _, a in
            let name = (try? Args(a, "open").str(0)).map { String(decoding: $0, as: UTF8.self) } ?? "?"
            return [.nil, .string("\(name): file access is disabled in this sandbox"), .int(1)]
        }
        I.set(.string("stdout"), .table(stdout))
        I.set(.string("stderr"), .table(stderr))
    }
}

/// strftime in the C locale for a UTC time (years padded to four digits, as Apple's libc does): every C99 conversion plus the E and O modifiers, which
/// lstrlib accepts and which mean the plain conversion in the C locale.
func strftimeUTC(_ fmt: [UInt8], y: Int64, m: Int64, d: Int64, H: Int64, M: Int64, S: Int64, wday: Int, yday: Int64) throws -> [UInt8] {
    let dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September",
                      "October", "November", "December"]
    func pad(_ v: Int64, _ w: Int, _ c: Character = "0") -> String {
        let t = String(v.magnitude)
        return (v < 0 ? "-" : "") + String(repeating: c, count: max(0, w - t.count)) + t
    }
    // ISO 8601 week-based year and week (weeks start on Monday; week 1 holds the year's first Thursday).
    func isoWeeks(_ year: Int64) -> Int64 {
        func p(_ x: Int64) -> Int64 { let r = (x + floorDiv(x, 4) - floorDiv(x, 100) + floorDiv(x, 400)) % 7; return r < 0 ? r + 7 : r }
        return p(year) == 4 || p(year - 1) == 3 ? 53 : 52
    }
    let isoWday = Int64(wday == 0 ? 7 : wday)
    var isoYear = y
    var isoWeek = (yday - isoWday + 10) / 7
    if isoWeek < 1 { isoYear -= 1; isoWeek = isoWeeks(isoYear) } else if isoWeek > isoWeeks(y) { isoYear += 1; isoWeek = 1 }
    let h12 = H % 12 == 0 ? 12 : H % 12
    func conv(_ f: UInt8) -> String? {
        switch f {
        case 97: return String(dayNames[wday].prefix(3))                           // a
        case 65: return dayNames[wday]                                              // A
        case 98, 104: return String(monthNames[Int(m - 1)].prefix(3))               // b h
        case 66: return monthNames[Int(m - 1)]                                      // B
        case 99: return "\(conv(97)!) \(conv(98)!) \(pad(d, 2, " ")) \(conv(84)!) \(pad(y, 4))"   // c
        case 67: return pad(floorDiv(y, 100), 2)                                    // C
        case 100: return pad(d, 2)                                                  // d
        case 68, 120: return "\(pad(m, 2))/\(pad(d, 2))/\(pad(((y % 100) + 100) % 100, 2))"  // D x
        case 101: return pad(d, 2, " ")                                             // e
        case 70: return "\(pad(y, 4))-\(pad(m, 2))-\(pad(d, 2))"                              // F
        case 103: return pad(((isoYear % 100) + 100) % 100, 2)                      // g
        case 71: return pad(isoYear, 4)                                                // G
        case 72: return pad(H, 2)                                                   // H
        case 73: return pad(h12, 2)                                                 // I
        case 106: return pad(yday, 3)                                               // j
        case 109: return pad(m, 2)                                                  // m
        case 77: return pad(M, 2)                                                   // M
        case 110: return "\n"                                                       // n
        case 112: return H < 12 ? "AM" : "PM"                                       // p
        case 114: return "\(pad(h12, 2)):\(pad(M, 2)):\(pad(S, 2)) \(H < 12 ? "AM" : "PM")"  // r
        case 82: return "\(pad(H, 2)):\(pad(M, 2))"                                  // R
        case 83: return pad(S, 2)                                                   // S
        case 116: return "\t"                                                       // t
        case 84, 88: return "\(pad(H, 2)):\(pad(M, 2)):\(pad(S, 2))"                  // T X
        case 117: return "\(isoWday)"                                               // u
        case 85: return pad((yday - 1 + 7 - Int64(wday)) / 7, 2)                    // U
        case 86: return pad(isoWeek, 2)                                             // V
        case 119: return "\(wday)"                                                  // w
        case 87: return pad((yday - 1 + 7 - (isoWday - 1)) / 7, 2)                  // W
        case 121: return pad(((y % 100) + 100) % 100, 2)                            // y
        case 89: return pad(y, 4)                                                      // Y
        case 122: return "+0000"                                                    // z
        case 90: return "UTC"                                                       // Z
        case 37: return "%"
        default: return nil
        }
    }
    var out: [UInt8] = []
    var i = 0
    while i < fmt.count {
        let c = fmt[i]; i += 1
        if c != 37 { out.append(c); continue }
        func bad() -> RuntimeErr {
            RuntimeErr("bad argument #1 to 'date' (invalid conversion specifier '%\(String(decoding: fmt[i...], as: UTF8.self))')")
        }
        guard i < fmt.count else { throw bad() }
        var f = fmt[i]
        if f == 69 || f == 79 {  // E and O modifiers
            let allowed = f == 69 ? "cCxXyY" : "deHImMSuUVwWy"
            guard i + 1 < fmt.count, allowed.utf8.contains(fmt[i + 1]) else { throw bad() }
            f = fmt[i + 1]
            i += 1
        }
        guard let s = conv(f) else { throw bad() }
        out += Array(s.utf8)
        i += 1
    }
    return out
}

/// os.exit unwinds to the host, which decides what to do.
/// `close` is os.exit's second argument: when true the host closes the state (runs finalizers) first.
public struct ExitRequest: Error, Sendable {
    public let code: Int32
    public let close: Bool
    public init(code: Int32, close: Bool = false) { self.code = code; self.close = close }
}

func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { intIDiv(a, b) }

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
func daysFromCivil(_ y0: Int64, _ m: Int64, _ d: Int64) -> Int64 {
    let y = m <= 2 ? y0 - 1 : y0
    let era = floorDiv(y, 400)
    let yoe = y - era * 400
    let mp = (m + 9) % 12
    let doy = (153 * mp + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

func civilFromDays(_ z0: Int64) -> (Int64, Int64, Int64) {
    let z = z0 + 719468
    let era = floorDiv(z, 146097)
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    return (m <= 2 ? y + 1 : y, m, d)
}
