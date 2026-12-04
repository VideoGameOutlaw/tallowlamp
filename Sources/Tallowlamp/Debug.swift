/// Debug information: variable names for error messages (a simplified `getobjname` from ldebug.c) and tracebacks.
extension VM {
    /// " (global 'x')", " (local 'x')", ... describing the operand that caused a type error at `pc`, or "".
    func varInfo(_ cl: LuaClosure, pc: Int, intRep: Bool = false) -> String {
        let p = cl.proto
        guard pc >= 0 && pc < p.code.count else { return "" }
        let ins = p.code[pc]
        let co = current
        let base = co.frames.last?.base ?? 0
        func isNumeric(_ r: Int) -> Bool { toNumber(co.stack[base + r]) != nil }
        switch ins.op {
        case .GETTABUP:
            return " (upvalue '\(p.upvals[Int(ins.b)].name)')"
        case .SETTABUP:
            return " (upvalue '\(p.upvals[Int(ins.a)].name)')"
        case .GETTABLE, .GETI, .GETFIELD, .SELF, .UNM, .BNOT, .LEN:
            return describe(p, reg: Int(ins.b), pc: pc)
        case .SETTABLE, .SETI, .SETFIELD, .CALL, .TAILCALL:
            return describe(p, reg: Int(ins.a), pc: pc)
        case .ADD, .SUB, .MUL, .MOD, .POW, .DIV, .IDIV, .BAND, .BOR, .BXOR, .SHL, .SHR:
            let isBit = [.BAND, .BOR, .BXOR, .SHL, .SHR].contains(ins.op)
            let first = co.stack[base + Int(ins.b)]
            let firstOK = intRep ? toIntegerStrict(first) != nil : isBit ? first.isNumberValue : isNumeric(Int(ins.b))
            return describe(p, reg: firstOK ? Int(ins.c) : Int(ins.b), pc: pc)
        case .ADDI, .ADDK, .SUBK, .MULK, .MODK, .POWK, .DIVK, .IDIVK, .BANDK, .BORK, .BXORK:
            if intRep && toIntegerStrict(co.stack[base + Int(ins.b)]) != nil { return "" }
            return describe(p, reg: Int(ins.b), pc: pc)
        case .CONCAT:
            for i in 0..<Int(ins.b) {
                let v = co.stack[base + Int(ins.a) + i]
                switch v {
                case .str, .int, .num: continue
                default: return describe(p, reg: Int(ins.a) + i, pc: pc)
                }
            }
            return ""
        default:
            return ""
        }
    }

    /// Rewrites "bad argument #n to 'lib.f' (...)" with the name the caller used, as luaL_argerror does.
    func renameArgError(_ msg: String, _ p: Proto, pc: Int) -> String {
        guard pc >= 0 && pc < p.code.count else { return msg }
        let b = Array(msg.utf8)
        guard let q1 = b.firstIndex(of: 39), let q2 = b[(q1 + 1)...].firstIndex(of: 39),
              let n = Int(String(decoding: b[14..<(q1 - 4)], as: UTF8.self)) else { return msg }
        let rest = String(decoding: b[(q2 + 1)...], as: UTF8.self)
        let ins = p.code[pc]
        var name: String, isMethod = false
        if ins.op == .TFORCALL { name = "for iterator" }
        else if ins.op == .CALL || ins.op == .TAILCALL {
            let d = Array(describe(p, reg: Int(ins.a), pc: pc).utf8)
            guard let s1 = d.firstIndex(of: 39), let s2 = d[(s1 + 1)...].firstIndex(of: 39) else { return msg }
            let kind = String(decoding: d[2..<(s1 - 1)], as: UTF8.self)
            if kind == "constant" { return msg }
            name = String(decoding: d[(s1 + 1)..<s2], as: UTF8.self)
            isMethod = kind == "method"
        } else { return msg }
        if isMethod {
            if n == 1 { return "calling '\(name)' on bad self" + rest }
            return "bad argument #\(n - 1) to '\(name)'" + rest
        }
        return "bad argument #\(n) to '\(name)'" + rest
    }

    func localName(_ p: Proto, reg: Int, pc: Int) -> String? {
        var found: String?
        for lv in p.locvars where lv.reg == reg && lv.startPC <= pc && (lv.endPC < 0 || pc < lv.endPC) {
            found = lv.name
        }
        if let f = found, f.hasPrefix("(") { return nil }
        return found
    }

    func describe(_ p: Proto, reg: Int, pc: Int) -> String {
        if let n = localName(p, reg: reg, pc: pc) { return " (local '\(n)')" }
        // Find the last instruction before pc that wrote `reg` (ignoring control flow, like a straight-line scan).
        var setter: Int?
        var i = 0
        while i < pc {
            let ins = p.code[i]
            if writesA(ins.op) && Int(ins.a) == reg { setter = i }
            else if ins.op == .LOADNIL && reg >= Int(ins.a) && reg <= Int(ins.a + ins.b) { setter = i }
            else if (ins.op == .CALL || ins.op == .TAILCALL) && reg >= Int(ins.a) { setter = i }
            i += 1
        }
        guard let s = setter else { return "" }
        let ins = p.code[s]
        func kstr(_ i: Int) -> String? { if case .str(let x) = p.k[i] { return x.string }; return nil }
        switch ins.op {
        case .MOVE:
            if Int(ins.b) < Int(ins.a) { return describe(p, reg: Int(ins.b), pc: s) }
        case .GETTABUP:
            if let key = kstr(Int(ins.c)) {
                return p.upvals[Int(ins.b)].name == "_ENV" ? " (global '\(key)')" : " (field '\(key)')"
            }
        case .GETFIELD:
            if let key = kstr(Int(ins.c)) {
                let t = localName(p, reg: Int(ins.b), pc: s)
                return t == "_ENV" ? " (global '\(key)')" : " (field '\(key)')"
            }
        case .GETUPVAL:
            return " (upvalue '\(p.upvals[Int(ins.b)].name)')"
        case .LOADK:
            if let v = kstr(Int(ins.b)) { return " (constant '\(v)')" }
        case .SELF:
            if let key = kstr(Int(ins.c)) { return " (method '\(key)')" }
        default: break
        }
        return ""
    }

    func writesA(_ op: Op) -> Bool {
        switch op {
        case .SETTABUP, .SETTABLE, .SETI, .SETFIELD, .SETUPVAL, .JMP, .EQ, .LT, .LE, .EQK, .EQI, .LTI, .LEI,
             .GTI, .GEI, .TEST, .RETURN, .RETURN0, .RETURN1, .SETLIST, .TBC, .CLOSE, .FORLOOP, .FORPREP,
             .TFORPREP, .TFORCALL, .TFORLOOP, .CALL, .TAILCALL, .LOADNIL:
            return false
        default:
            return true
        }
    }

    /// A Lua-style traceback of the Lua frames of `co`, innermost first.
    public func traceback(co: Coroutine, msg: String?, level: Int) -> String {
        var lines: [String] = []
        if let m = msg { lines.append(m) }
        lines.append("stack traceback:")
        var skip = level
        for f in co.frames.reversed() {
            guard let cl = f.cl else { lines.append("\t[C]: in ?"); continue }
            if skip > 0 { skip -= 1; continue }
            let p = cl.proto
            let pc = max(f.pc - 1, 0)
            let line = pc < p.lines.count ? Int(p.lines[pc]) : 0
            let what = p.lineDefined == 0 ? "in main chunk" : "in function <\(p.source):\(p.lineDefined)>"
            lines.append("\t\(p.source):\(line): \(what)")
            if f.tail { lines.append("\t(...tail calls...)") }
        }
        lines.append("\t[C]: in ?")
        return lines.joined(separator: "\n")
    }
}

extension Value {
    var isNumberValue: Bool { switch self { case .int, .num: return true; default: return false } }
}
