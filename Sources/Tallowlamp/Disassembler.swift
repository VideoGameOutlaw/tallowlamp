/// A `luac -l` style listing of compiled prototypes.
public enum Disassembler {
    public static func list(_ p: Proto, recursive: Bool = true) -> String {
        var out = ""
        dump(p, into: &out, recursive: recursive)
        return out
    }

    static func constText(_ v: Value) -> String {
        switch v {
        case .str(let s): return "\"" + s.string.replacingAll("\"", "\\\"").replacingAll("\n", "\\n") + "\""
        case .nil: return "nil"
        case .bool(let b): return b ? "true" : "false"
        default: return String(decoding: numberToString(v), as: UTF8.self)
        }
    }

    public static func operands(_ p: Proto, _ pc: Int) -> (String, String) {
        let i = p.code[pc]
        let a = Int(i.a), b = Int(i.b), c = Int(i.c), k = i.k ? 1 : 0
        func kc(_ n: Int) -> String { n < p.k.count ? constText(p.k[n]) : "?" }
        func up(_ n: Int) -> String { n < p.upvals.count ? p.upvals[n].name : "?" }
        switch i.op {
        case .MOVE: return ("\(a) \(b)", "")
        case .LOADI, .LOADF: return ("\(a) \(b)", "")
        case .LOADK: return ("\(a) \(b)", kc(b))
        case .LOADFALSE, .LFALSESKIP, .LOADTRUE: return ("\(a)", "")
        case .LOADNIL: return ("\(a) \(b)", "\(b + 1) out")
        case .GETUPVAL, .SETUPVAL: return ("\(a) \(b)", up(b))
        case .GETTABUP: return ("\(a) \(b) \(c)", "\(up(b)) \(kc(c))")
        case .GETTABLE: return ("\(a) \(b) \(c)", "")
        case .GETI: return ("\(a) \(b) \(c)", "")
        case .GETFIELD: return ("\(a) \(b) \(c)", kc(c))
        case .SETTABUP: return ("\(a) \(b) \(c)\(i.k ? "k" : "")", "\(up(a)) \(kc(b))" + (i.k ? " \(kc(c))" : ""))
        case .SETTABLE, .SETI: return ("\(a) \(b) \(c)\(i.k ? "k" : "")", i.k ? kc(c) : "")
        case .SETFIELD: return ("\(a) \(b) \(c)\(i.k ? "k" : "")", kc(b) + (i.k ? " \(kc(c))" : ""))
        case .NEWTABLE: return ("\(a) \(b) \(c)", "")
        case .SELF: return ("\(a) \(b) \(c)k", kc(c))
        case .ADDI: return ("\(a) \(b) \(c)", "")
        case .ADDK, .SUBK, .MULK, .MODK, .POWK, .DIVK, .IDIVK, .BANDK, .BORK, .BXORK: return ("\(a) \(b) \(c)", kc(c))
        case .ADD, .SUB, .MUL, .MOD, .POW, .DIV, .IDIV, .BAND, .BOR, .BXOR, .SHL, .SHR: return ("\(a) \(b) \(c)", "")
        case .UNM, .BNOT, .NOT, .LEN: return ("\(a) \(b)", "")
        case .CONCAT: return ("\(a) \(b)", "")
        case .CLOSE, .TBC: return ("\(a)", "")
        case .JMP: return ("\(b)", "to \(pc + b + 2)")
        case .EQ, .LT, .LE: return ("\(a) \(b) \(k)", "")
        case .EQK: return ("\(a) \(b) \(k)", kc(b))
        case .EQI, .LTI, .LEI, .GTI, .GEI: return ("\(a) \(b) \(k)", "")
        case .TEST: return ("\(a) \(k)", "")
        case .TESTSET: return ("\(a) \(b) \(k)", "")
        case .CALL: return ("\(a) \(b) \(c)", "\(b == 0 ? "all" : "\(b - 1)") in \(c == 0 ? "all" : "\(c - 1)") out")
        case .TAILCALL: return ("\(a) \(b)", "\(b == 0 ? "all" : "\(b - 1)") in")
        case .RETURN: return ("\(a) \(b)", "\(b == 0 ? "all" : "\(b - 1)") out")
        case .RETURN0: return ("", "")
        case .RETURN1: return ("\(a)", "")
        case .FORLOOP, .TFORLOOP: return ("\(a) \(-b)", "to \(pc + b + 2)")
        case .FORPREP, .TFORPREP: return ("\(a) \(b)", "exit to \(pc + b + 2)")
        case .TFORCALL: return ("\(a) \(c)", "")
        case .SETLIST: return ("\(a) \(b) \(c)", "")
        case .CLOSURE: return ("\(a) \(b)", "")
        case .VARARG: return ("\(a) \(c)", "")
        }
    }

    static func dump(_ p: Proto, into out: inout String, recursive: Bool) {
        let kind = p.lineDefined == 0 ? "main" : "function"
        out += "\n\(kind) <\(p.source):\(p.lineDefined),\(p.lastLineDefined)> (\(p.code.count) instructions)\n"
        out += "\(p.numParams)\(p.isVararg ? "+" : "") params, \(p.maxStack) slots, \(p.upvals.count) upvalue\(p.upvals.count == 1 ? "" : "s"), "
        out += "\(p.locvars.count) local\(p.locvars.count == 1 ? "" : "s"), \(p.k.count) constant\(p.k.count == 1 ? "" : "s"), "
        out += "\(p.protos.count) function\(p.protos.count == 1 ? "" : "s")\n"
        for pc in 0..<p.code.count {
            let (ops, comment) = operands(p, pc)
            let name = "\(p.code[pc].op)"
            let padded = name + String(repeating: " ", count: max(0, 9 - name.count))
            out += "\t\(pc + 1)\t[\(p.lines[pc])]\t\(padded)\t\(ops)"
            if !comment.isEmpty { out += "\t; \(comment)" }
            out += "\n"
        }
        if recursive { for c in p.protos { dump(c, into: &out, recursive: true) } }
    }
}

extension String {
    func replacingAll(_ a: String, _ b: String) -> String {
        guard !a.isEmpty else { return self }
        var out = ""
        var rest = Substring(self)
        while let r = rest.range(of: a) {
            out += rest[..<r.lowerBound]
            out += b
            rest = rest[r.upperBound...]
        }
        return out + rest
    }
}

extension Substring {
    func range(of s: String) -> Range<Substring.Index>? {
        let n = s.count
        var i = startIndex
        while i < endIndex {
            if self[i...].hasPrefix(s) { return i..<index(i, offsetBy: n) }
            i = index(after: i)
        }
        return nil
    }
}
