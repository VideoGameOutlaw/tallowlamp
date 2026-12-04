/// printf-style float formatting written from scratch, so output is identical on every platform.
/// A double is converted to its exact decimal expansion with a small bignum, then rounded half-to-even,
/// which is what glibc and Apple's libc do for "%.14g", "%e" and "%f".

/// Exact decimal digits of a finite, non-negative double: value = 0.d1 d2 d3 ... * 10^point.
/// Digits carry no leading or trailing zeros; zero gives an empty digit list.
func exactDecimal(_ x: Double) -> (digits: [UInt8], point: Int) {
    if x == 0 { return ([], 0) }
    let bits = x.bitPattern
    let rawExp = Int((bits >> 52) & 0x7ff)
    var mant = bits & ((1 << 52) - 1)
    var e: Int
    if rawExp == 0 { e = -1074 } else { mant |= 1 << 52; e = rawExp - 1075 }
    // Number held as base-1e9 limbs, least significant first.
    var limbs: [UInt64] = []
    var m = mant
    while m > 0 { limbs.append(m % 1_000_000_000); m /= 1_000_000_000 }
    func mul(_ f: UInt64) {
        var carry: UInt64 = 0
        for i in 0..<limbs.count {
            let v = limbs[i] * f + carry
            limbs[i] = v % 1_000_000_000
            carry = v / 1_000_000_000
        }
        while carry > 0 { limbs.append(carry % 1_000_000_000); carry /= 1_000_000_000 }
    }
    var scale = 0
    if e > 0 {
        var k = e
        while k >= 29 { mul(1 << 29); k -= 29 }
        if k > 0 { mul(1 << UInt64(k)) }
    } else if e < 0 {
        var k = -e
        scale = k
        while k >= 13 { mul(1_220_703_125); k -= 13 }  // 5^13
        var p: UInt64 = 1
        for _ in 0..<k { p *= 5 }
        if k > 0 { mul(p) }
    }
    var digits: [UInt8] = []
    for (i, limb) in limbs.enumerated().reversed() {
        var chunk = [UInt8](repeating: 0, count: 9)
        var v = limb
        for j in stride(from: 8, through: 0, by: -1) { chunk[j] = UInt8(v % 10); v /= 10 }
        if i == limbs.count - 1 {
            let firstNZ = chunk.firstIndex { $0 != 0 } ?? 8
            digits.append(contentsOf: chunk[firstNZ...])
        } else {
            digits.append(contentsOf: chunk)
        }
    }
    let point = digits.count - scale
    while let last = digits.last, last == 0 { digits.removeLast() }
    return (digits, point)
}

/// Rounds an exact digit string to `keep` digits, half to even. Returns the new digits (length `keep`, or
/// `keep + 1` if rounding carried out of the top) and whether a carry happened.
func roundDigits(_ d: [UInt8], keep: Int) -> (digits: [UInt8], carried: Bool) {
    if keep < 0 { return ([], false) }
    if d.count <= keep { return (d + [UInt8](repeating: 0, count: keep - d.count), false) }
    var out = Array(d[0..<keep])
    let next = d[keep]
    let restNonZero = d.count > keep + 1
    var up = false
    if next > 5 || (next == 5 && restNonZero) { up = true }
    else if next == 5 {
        let prev = keep > 0 ? out[keep - 1] : 0
        up = prev % 2 == 1
    }
    if up {
        var i = keep - 1
        while i >= 0 {
            if out[i] == 9 { out[i] = 0; i -= 1 } else { out[i] += 1; break }
        }
        if i < 0 { out.insert(1, at: 0); return (out, true) }
    }
    return (out, false)
}

private func ascii(_ ds: [UInt8]) -> [UInt8] { ds.map { $0 + 48 } }

private func special(_ x: Double, upper: Bool) -> [UInt8]? {
    // NaN prints without a sign whatever its sign bit, as Apple's libc does (glibc would print "-nan").
    if x.isNaN { return Array((upper ? "NAN" : "nan").utf8) }
    if x.isInfinite { return Array((x < 0 ? "-" : "").utf8) + Array((upper ? "INF" : "inf").utf8) }
    return nil
}

/// "%.<prec>e" for the magnitude of x (sign handled by the caller).
func formatEDigits(_ ax: Double, precision: Int, upper: Bool, alt: Bool) -> [UInt8] {
    let (d, point) = exactDecimal(ax)
    var exp10 = point - 1
    var digits: [UInt8]
    if d.isEmpty { digits = [UInt8](repeating: 0, count: precision + 1); exp10 = 0 }
    else {
        let r = roundDigits(d, keep: precision + 1)
        digits = r.digits
        if r.carried { digits.removeLast(); exp10 += 1 }
    }
    var out = ascii([digits[0]])
    if precision > 0 || alt { out.append(46) }
    out += ascii(Array(digits[1...]))
    out.append(upper ? 69 : 101)
    out.append(exp10 < 0 ? 45 : 43)
    let ae = abs(exp10)
    if ae < 10 { out.append(48) }
    out += Array(String(ae).utf8)
    return out
}

/// "%.<prec>f" for the magnitude of x.
func formatFDigits(_ ax: Double, precision: Int, alt: Bool) -> [UInt8] {
    let (d, point) = exactDecimal(ax)
    var intPart: [UInt8], frac: [UInt8]
    if d.isEmpty {
        intPart = [0]; frac = [UInt8](repeating: 0, count: precision)
    } else {
        // Digits of the number with `precision` digits after the point.
        let keep = point + precision
        var all: [UInt8]
        var pointPos = point
        if keep < 0 { all = []; pointPos = point }
        else {
            let r = roundDigits(d, keep: keep)
            all = r.digits
            if r.carried { pointPos += 1 }
        }
        if keep < 0 || all.isEmpty {
            // Rounds to zero unless exactly the case 0.5ulp-of-precision handled by roundDigits(keep: 0).
            if keep == 0 {
                let r = roundDigits(d, keep: 0)
                all = r.digits; if r.carried { pointPos += 1 }
            }
        }
        if pointPos <= 0 {
            intPart = [0]
            let lead = [UInt8](repeating: 0, count: -pointPos)
            frac = Array((lead + all).prefix(precision))
            if frac.count < precision { frac += [UInt8](repeating: 0, count: precision - frac.count) }
        } else {
            intPart = Array(all.prefix(pointPos))
            if intPart.count < pointPos { intPart += [UInt8](repeating: 0, count: pointPos - intPart.count) }
            frac = Array(all.dropFirst(pointPos))
            if frac.count < precision { frac += [UInt8](repeating: 0, count: precision - frac.count) }
        }
        if intPart.isEmpty { intPart = [0] }
    }
    var out = ascii(intPart)
    if precision > 0 || alt { out.append(46) }
    out += ascii(frac)
    return out
}

/// "%.<prec>g" for x, including sign and inf/nan.
public func formatG(_ x: Double, precision: Int, upper: Bool, alt: Bool) -> [UInt8] {
    if let s = special(x, upper: upper) { return s }
    let neg = x.sign == .minus
    let ax = abs(x)
    let p = precision == 0 ? 1 : precision
    // Exponent after rounding to p significant digits decides between the e and f styles.
    var X = 0
    if ax != 0 {
        let (d, point) = exactDecimal(ax)
        X = point - 1
        if roundDigits(d, keep: p).carried { X += 1 }
    }
    var body: [UInt8]
    if p > X && X >= -4 {
        body = formatFDigits(ax, precision: p - 1 - X, alt: alt)
        if !alt { body = stripZeros(body) }
    } else {
        body = formatEDigits(ax, precision: p - 1, upper: upper, alt: alt)
        if !alt {
            let ePos = body.firstIndex { $0 == 101 || $0 == 69 }!
            body = stripZeros(Array(body[..<ePos])) + Array(body[ePos...])
        }
    }
    return (neg ? [45] : []) + body
}

private func stripZeros(_ b: [UInt8]) -> [UInt8] {
    guard b.contains(46) else { return b }
    var out = b
    while out.last == 48 { out.removeLast() }
    if out.last == 46 { out.removeLast() }
    return out
}

public func formatE(_ x: Double, precision: Int, upper: Bool, alt: Bool) -> [UInt8] {
    if let s = special(x, upper: upper) { return s }
    return (x.sign == .minus ? [45] : []) + formatEDigits(abs(x), precision: precision, upper: upper, alt: alt)
}

public func formatF(_ x: Double, precision: Int, alt: Bool) -> [UInt8] {
    if let s = special(x, upper: false) { return s }
    return (x.sign == .minus ? [45] : []) + formatFDigits(abs(x), precision: precision, alt: alt)
}

/// "%a": exact hexadecimal float, in the style of glibc/Apple libc ("0x1.8p+1").
public func formatA(_ x: Double, precision: Int?, upper: Bool) -> [UInt8] {
    if let s = special(x, upper: upper) { return s }
    var out: [UInt8] = x.sign == .minus ? [45] : []
    out += Array("0x".utf8)
    let ax = abs(x)
    if ax == 0 {
        out += [48]
        if let p = precision, p > 0 { out.append(46); out += [UInt8](repeating: 48, count: p) }
        out += Array("p+0".utf8)
    } else {
        let bits = ax.bitPattern
        let rawExp = Int((bits >> 52) & 0x7ff)
        var mant = bits & ((1 << 52) - 1)
        var lead: UInt64 = 1
        var e = rawExp - 1023
        if rawExp == 0 {
            // Subnormal: normalise so the leading hex digit is 1 (Apple libc style, "0x1p-1074").
            var shift = 0
            while mant & (1 << 52) == 0 { mant <<= 1; shift += 1 }
            mant &= (1 << 52) - 1
            e = -1022 - shift
        }
        var hexDigits = 13
        if let p = precision, p < 13 {
            let drop = UInt64(4 * (13 - p))
            let full = lead << 52 | mant
            let half: UInt64 = 1 << (drop - 1)
            let rem = full & ((1 << drop) - 1)
            var q = full >> drop
            if rem > half || (rem == half && q & 1 == 1) { q += 1 }
            lead = q >> UInt64(4 * p)
            mant = (q & ((1 << UInt64(4 * p)) - 1)) << drop
            hexDigits = p
        }
        out += Array(String(lead, radix: 16).utf8)
        var frac = Array(String(mant, radix: 16).utf8)
        frac = [UInt8](repeating: 48, count: 13 - frac.count) + frac
        frac = Array(frac.prefix(hexDigits))
        if precision == nil { while frac.last == 48 { frac.removeLast() } }
        if !frac.isEmpty { out.append(46); out += frac }
        out += Array("p\(e < 0 ? "-" : "+")\(abs(e))".utf8)
    }
    return upper ? out.map { ($0 >= 97 && $0 <= 122) ? $0 - 32 : $0 } : out
}
