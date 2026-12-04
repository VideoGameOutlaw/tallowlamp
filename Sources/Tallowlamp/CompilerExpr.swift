extension Compiler {
    /// Evaluates `e` into register `r` (which is either a reserved temporary or a local's register).
    /// Temporaries used along the way are released before returning.
    func exp2reg(_ fs: FuncState, _ e: Expr, _ r: Int) throws {
        let save = max(fs.freeReg, r + 1)
        defer { fs.freeReg = save }
        if fs.freeReg < r + 1 { _ = fs.reserve(r + 1 - fs.freeReg) }
        switch e {
        case .nil_: fs.emit(Instr(.LOADNIL, r, 0))
        case .true_: fs.emit(Instr(.LOADTRUE, r))
        case .false_: fs.emit(Instr(.LOADFALSE, r))
        case .int(let i):
            if i >= -65535 && i <= 65535 { fs.emit(Instr(.LOADI, r, Int(i))) }
            else { fs.emit(Instr(.LOADK, r, fs.constant(.int(i)))) }
        case .num(let d):
            if let i = exactInt(d), i >= -65535, i <= 65535, !(d == 0 && d.sign == .minus) { fs.emit(Instr(.LOADF, r, Int(i))) }
            else { fs.emit(Instr(.LOADK, r, fs.constant(.num(d)))) }
        case .str(let s): fs.emit(Instr(.LOADK, r, fs.constant(.str(LuaString(bytes: s)))))
        case .vararg: fs.emit(Instr(.VARARG, r, 0, 2))
        case .local(let d):
            if d.owner === fs { if d.reg != r { fs.emit(Instr(.MOVE, r, d.reg)) } }
            else { fs.emit(Instr(.GETUPVAL, r, fs.upvalIndex(d))) }
        case .global(let n, let env):
            let kn = fs.constant(.string(n))
            if let ev = env, ev.owner === fs { fs.emit(Instr(.GETFIELD, r, ev.reg, kn)) }
            else { fs.emit(Instr(.GETTABUP, r, env.map { fs.upvalIndex($0) } ?? fs.envUpvalIndex(), kn)) }
        case .index(let o, let k, let line):
            let or = try exp2anyreg(fs, o)
            fs.line = line
            switch k {
            case .str(let s): fs.emit(Instr(.GETFIELD, r, or, fs.constant(.str(LuaString(bytes: s)))))
            case .int(let i) where i >= 0 && i <= 255: fs.emit(Instr(.GETI, r, or, Int(i)))
            default:
                let kr = try exp2anyreg(fs, k)
                fs.line = line
                fs.emit(Instr(.GETTABLE, r, or, kr))
            }
        case .call, .method:
            if r >= fs.nactive && r == fs.freeReg - 1 { fs.freeReg = r }
            let base = try callExpr(fs, e, want: 1)
            if base != r { fs.emit(Instr(.MOVE, r, base)) }
        case .function(let fb):
            try closure(fs, fb, into: r)
        case .paren(let inner):
            try exp2reg(fs, inner, r)
        case .table(let items, let line):
            try table(fs, items, line: line, into: r)
        case .un(let op, let x, let line):
            let xr = try exp2anyreg(fs, x)
            fs.line = line
            let o: Op = op == .neg ? .UNM : op == .not ? .NOT : op == .len ? .LEN : .BNOT
            fs.emit(Instr(o, r, xr))
        case .bin(let op, let a, let b, let line):
            try binary(fs, op, a, b, line: line, into: r)
        }
    }

    /// Returns a register holding `e`: a local's own register, or a fresh temporary.
    func exp2anyreg(_ fs: FuncState, _ e: Expr) throws -> Int {
        if case .local(let d) = e, d.owner === fs { return d.reg }
        if case .paren(let inner) = e { return try exp2anyreg(fs, inner) }
        let r = fs.reserve(1)
        try exp2reg(fs, e, r)
        return r
    }

    /// Evaluates a list of expressions into consecutive registers starting at `freeReg`.
    /// want == -1 leaves a trailing multi-value expression open (its count is set at run time).
    func exprList(_ fs: FuncState, _ es: [Expr], want: Int) throws -> (Int, Bool) {
        let base = fs.freeReg
        if es.isEmpty {
            if want > 0 { let r = fs.reserve(want); fs.emit(Instr(.LOADNIL, r, want - 1)) }
            return (0, false)
        }
        for (i, e) in es.enumerated() {
            let last = i == es.count - 1
            if last && e.isMulti {
                if want == -1 {
                    if case .vararg = e { let r = fs.reserve(1); fs.emit(Instr(.VARARG, r, 0, 0)) }
                    else { _ = try callExpr(fs, e, want: -1) }
                    return (i, true)
                }
                let need = want - i
                if need <= 0 {
                    let r = fs.reserve(1); try exp2reg(fs, e, r)
                } else if case .vararg = e {
                    let r = fs.reserve(need); fs.emit(Instr(.VARARG, r, 0, need + 1))
                } else {
                    _ = try callExpr(fs, e, want: need)
                    fs.freeReg = base + i + need
                    if fs.freeReg > fs.p.maxStack { fs.p.maxStack = fs.freeReg }
                }
                fs.freeReg = base + max(want, i + 1)
                if want >= 0 { fs.freeReg = base + want }
                return (want, false)
            }
            let r = fs.reserve(1)
            try exp2reg(fs, e, r)
        }
        if want > es.count {
            let r = fs.reserve(want - es.count)
            fs.emit(Instr(.LOADNIL, r, want - es.count - 1))
        }
        if want >= 0 { fs.freeReg = base + want; return (want, false) }
        return (es.count, false)
    }

    /// Compiles a call with the function at a fresh register `base`; results start at `base`.
    /// want: number of results, or -1 for all (an open call).
    @discardableResult
    func callExpr(_ fs: FuncState, _ e: Expr, want: Int, tail: Bool = false) throws -> Int {
        let base = fs.freeReg
        var nargs: Int, open: Bool
        let line: Int
        switch e {
        case .call(let f, let args, let ln):
            line = ln
            _ = fs.reserve(1)
            try exp2reg(fs, f, base)
            (nargs, open) = try exprList(fs, args, want: -1)
        case .method(let o, let name, let args, let ln):
            line = ln
            _ = fs.reserve(2)
            let or = try exp2anyreg(fs, o)
            fs.freeReg = base + 2
            fs.line = ln
            fs.emit(Instr(.SELF, base, or, fs.constant(.string(name)), k: true))
            (nargs, open) = try exprList(fs, args, want: -1)
            nargs += 1
        default:
            fatalError("callExpr on non-call")
        }
        fs.line = line
        fs.emit(Instr(tail ? .TAILCALL : .CALL, base, open ? 0 : nargs + 1, want + 1))
        fs.freeReg = base + max(want, 0)
        if fs.freeReg > fs.p.maxStack { fs.p.maxStack = fs.freeReg }
        return base
    }

    func table(_ fs: FuncState, _ items: [TableItem], line: Int, into r: Int) throws {
        // Build straight into the target when it is the topmost temporary (no stale copy left behind).
        let direct = r >= fs.nactive && r == fs.freeReg - 1
        let t = direct ? r : fs.reserve(1)
        let narr = items.filter { if case .positional = $0 { return true }; return false }.count
        let nh = items.count - narr
        fs.line = line
        fs.emit(Instr(.NEWTABLE, t, nh, narr))
        var pending = 0, stored = 0
        for (i, item) in items.enumerated() {
            switch item {
            case .positional(let e):
                if i == items.count - 1 && e.isMulti {
                    if case .vararg = e { let rr = fs.reserve(1); fs.emit(Instr(.VARARG, rr, 0, 0)) }
                    else { _ = try callExpr(fs, e, want: -1) }
                    fs.emit(Instr(.SETLIST, t, 0, stored))
                    pending = 0
                    fs.freeReg = t + 1
                    continue
                }
                let rr = fs.reserve(1)
                try exp2reg(fs, e, rr)
                pending += 1
                if pending == 50 {
                    fs.emit(Instr(.SETLIST, t, pending, stored))
                    stored += pending; pending = 0
                    fs.freeReg = t + 1
                }
            case .keyed(let k, let v):
                let save = fs.freeReg
                let (kop, mode) = try keyOperand(fs, k)
                let (vr, vk) = try rk(fs, v)
                emitSet(fs, t, kop, mode, vr, vk)
                fs.freeReg = save
            }
        }
        if pending > 0 { fs.emit(Instr(.SETLIST, t, pending, stored)) }
        fs.freeReg = t + 1
        if t != r { fs.emit(Instr(.MOVE, r, t)) }
    }

    static let arithOps: [BinOp: (Op, Op?)] = [
        .add: (.ADD, .ADDK), .sub: (.SUB, .SUBK), .mul: (.MUL, .MULK), .mod: (.MOD, .MODK), .pow: (.POW, .POWK),
        .div: (.DIV, .DIVK), .idiv: (.IDIV, .IDIVK), .band: (.BAND, .BANDK), .bor: (.BOR, .BORK),
        .bxor: (.BXOR, .BXORK), .shl: (.SHL, nil), .shr: (.SHR, nil),
    ]

    func numConst(_ e: Expr) -> Value? {
        switch e {
        case .int(let i): return .int(i)
        case .num(let d): return .num(d)
        default: return nil
        }
    }

    func binary(_ fs: FuncState, _ op: BinOp, _ a: Expr, _ b: Expr, line: Int, into r: Int) throws {
        switch op {
        case .and, .or:
            // A local target could be read by the right operand after being overwritten: use a temporary.
            if r < fs.nactive {
                let t = fs.reserve(1)
                try binary(fs, op, a, b, line: line, into: t)
                fs.emit(Instr(.MOVE, r, t))
                return
            }
            try exp2reg(fs, a, r)
            fs.emit(Instr(.TEST, r, 0, 0, k: op == .or))
            let j = fs.jump()
            try exp2reg(fs, b, r)
            fs.patchHere([j])
        case .eq, .ne, .lt, .le, .gt, .ge:
            let t = try condJump(fs, .bin(op, a, b, line: line), when: true)
            fs.emit(Instr(.LFALSESKIP, r))
            fs.patchHere(t)
            fs.emit(Instr(.LOADTRUE, r))
        case .concat:
            var parts: [Expr] = [a]
            var rest = b
            while case .bin(.concat, let x, let y, _) = rest { parts.append(x); rest = y }
            parts.append(rest)
            if r >= fs.nactive && r == fs.freeReg - 1 { fs.freeReg = r }
            let base = fs.freeReg
            for p in parts { let rr = fs.reserve(1); try exp2reg(fs, p, rr) }
            fs.line = line
            fs.emit(Instr(.CONCAT, base, parts.count))
            if base != r { fs.emit(Instr(.MOVE, r, base)) }
        default:
            let (rop, kop) = Compiler.arithOps[op]!
            if let c = numConst(b), let ko = kop {
                let ar = try exp2anyreg(fs, a)
                fs.line = line
                if case .int(let i) = c, op == .add, i >= -127 && i <= 128 {
                    fs.emit(Instr(.ADDI, r, ar, Int(i)))
                    return
                }
                fs.emit(Instr(ko, r, ar, fs.constant(c)))
                return
            }
            let ar = try exp2anyreg(fs, a)
            let br = try exp2anyreg(fs, b)
            fs.line = line
            fs.emit(Instr(rop, r, ar, br))
        }
    }

    /// Emits code that jumps when the truth of `e` equals `when`; returns the jumps to patch.
    func condJump(_ fs: FuncState, _ e: Expr, when: Bool) throws -> [Int] {
        let save = fs.freeReg
        defer { fs.freeReg = save }
        switch e {
        case .true_, .int, .num, .str:
            return when ? [fs.jump()] : []
        case .nil_, .false_:
            return when ? [] : [fs.jump()]
        case .un(.not, let x, _):
            return try condJump(fs, x, when: !when)
        case .paren(let x):
            return try condJump(fs, x, when: when)
        case .bin(.and, let a, let b, _):
            if !when { return try condJump(fs, a, when: false) + condJump(fs, b, when: false) }
            let f = try condJump(fs, a, when: false)
            let t = try condJump(fs, b, when: true)
            fs.patchHere(f)
            return t
        case .bin(.or, let a, let b, _):
            if when { return try condJump(fs, a, when: true) + condJump(fs, b, when: true) }
            let t = try condJump(fs, a, when: true)
            let f = try condJump(fs, b, when: false)
            fs.patchHere(t)
            return f
        case .bin(let op, let a, let b, let line) where [.eq, .ne, .lt, .le, .gt, .ge].contains(op):
            try compare(fs, op, a, b, line: line, k: op == .ne ? !when : when)
            return [fs.jump()]
        default:
            let r = try exp2anyreg(fs, e)
            fs.emit(Instr(.TEST, r, 0, 0, k: when))
            return [fs.jump()]
        }
    }

    func smallInt(_ e: Expr) -> Int? {
        if case .int(let i) = e, i >= -127, i <= 128 { return Int(i) }
        return nil
    }

    /// Emits a comparison that skips the next instruction unless (a op b) == k.
    func compare(_ fs: FuncState, _ op: BinOp, _ a: Expr, _ b: Expr, line: Int, k: Bool) throws {
        switch op {
        case .eq, .ne:
            let ar = try exp2anyreg(fs, a)
            fs.line = line
            if let i = smallInt(b) { fs.emit(Instr(.EQI, ar, i, 0, k: k)); return }
            switch b {
            case .str, .num, .int, .nil_, .true_, .false_:
                let (kc, _) = try rk(fs, b)
                fs.emit(Instr(.EQK, ar, kc, 0, k: k))
            default:
                let br = try exp2anyreg(fs, b)
                fs.line = line
                fs.emit(Instr(.EQ, ar, br, 0, k: k))
            }
        default:
            if let i = smallInt(b) {
                let ar = try exp2anyreg(fs, a)
                fs.line = line
                let o: Op = op == .lt ? .LTI : op == .le ? .LEI : op == .gt ? .GTI : .GEI
                fs.emit(Instr(o, ar, i, 0, k: k))
                return
            }
            if let i = smallInt(a) {
                let br = try exp2anyreg(fs, b)
                fs.line = line
                // i < b  <=>  b > i, and so on.
                let o: Op = op == .lt ? .GTI : op == .le ? .GEI : op == .gt ? .LTI : .LEI
                fs.emit(Instr(o, br, i, 0, k: k))
                return
            }
            let ar = try exp2anyreg(fs, a)
            let br = try exp2anyreg(fs, b)
            fs.line = line
            switch op {
            case .lt: fs.emit(Instr(.LT, ar, br, 0, k: k))
            case .le: fs.emit(Instr(.LE, ar, br, 0, k: k))
            case .gt: fs.emit(Instr(.LT, br, ar, 0, k: k))
            default: fs.emit(Instr(.LE, br, ar, 0, k: k))
            }
        }
    }
}
