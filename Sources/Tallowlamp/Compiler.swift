/// Compiles the resolved AST into register-based bytecode, one `FuncState` per function, in the manner of
/// Lua's lcode.c: locals live in fixed registers, temporaries are allocated above them stack-wise, and
/// conditions compile to compare-and-skip instructions followed by jumps.
final class FuncState {
    let p = Proto()
    let parent: FuncState?
    var freeReg = 0
    var actives: [VarDecl] = []
    var activeLocIdx: [Int] = []
    var blocks: [BlockCtx] = []
    var kmap: [KKey: Int] = [:]
    var upvalMap: [ObjectIdentifier: Int] = [:]
    var envUpval: Int?
    var line = 0

    init(parent: FuncState?) { self.parent = parent }

    var nactive: Int { actives.count }

    // MARK: emission

    @discardableResult
    func emit(_ i: Instr) -> Int {
        p.code.append(i)
        p.lines.append(Int32(line))
        return p.code.count - 1
    }
    func jump() -> Int { emit(Instr(.JMP, 0, 0)) }
    func patch(_ pc: Int, to target: Int) { p.code[pc].b = Int32(target - (pc + 1)) }
    func patchHere(_ list: [Int]) { for j in list { patch(j, to: p.code.count) } }

    func reserve(_ n: Int) -> Int {
        let r = freeReg
        freeReg += n
        if freeReg > p.maxStack { p.maxStack = freeReg }
        return r
    }

    func constant(_ v: Value) -> Int {
        let key: KKey
        switch v {
        case .int(let i): key = .i(i)
        case .num(let d): key = .f(d.bitPattern)
        case .str(let s): key = .s(s.b)
        case .bool(let b): key = .b(b)
        default: key = .n
        }
        if let i = kmap[key] { return i }
        p.k.append(v)
        kmap[key] = p.k.count - 1
        return p.k.count - 1
    }

    // MARK: variables

    func activate(_ d: VarDecl) {
        d.reg = actives.count
        d.owner = self
        actives.append(d)
        activeLocIdx.append(p.locvars.count)
        p.locvars.append(LocVar(name: d.name, startPC: p.code.count, endPC: -1, reg: d.reg))
        if freeReg < actives.count { _ = reserve(actives.count - freeReg) }
    }

    func removeVars(to level: Int) {
        while actives.count > level {
            actives.removeLast()
            p.locvars[activeLocIdx.removeLast()].endPC = p.code.count
        }
        freeReg = level
    }

    func upvalIndex(_ d: VarDecl) -> Int {
        if let i = upvalMap[ObjectIdentifier(d)] { return i }
        let par = parent!
        let desc: UpvalDesc
        if d.owner === par { desc = UpvalDesc(name: d.name, inStack: true, index: d.reg) }
        else { desc = UpvalDesc(name: d.name, inStack: false, index: par.upvalIndex(d)) }
        p.upvals.append(desc)
        upvalMap[ObjectIdentifier(d)] = p.upvals.count - 1
        return p.upvals.count - 1
    }

    func envUpvalIndex() -> Int {
        if let e = envUpval { return e }
        let idx = parent!.envUpvalIndex()
        p.upvals.append(UpvalDesc(name: "_ENV", inStack: false, index: idx))
        envUpval = p.upvals.count - 1
        return envUpval!
    }

    /// True when some active local at or above `level` must be closed on exit.
    func needsClose(from level: Int) -> Bool {
        actives[min(level, actives.count)...].contains { $0.captured || $0.attrib == .close }
    }
}

enum KKey: Hashable { case i(Int64), f(UInt64), s([UInt8]), b(Bool), n }

final class BlockCtx {
    let entry: Int
    let isLoop: Bool
    let ast: Block?
    var labels: [String: (pc: Int, level: Int, line: Int)] = [:]
    var pending: [(name: String, pc: Int, line: Int, level: Int)] = []
    var breaks: [Int] = []
    init(entry: Int, isLoop: Bool, ast: Block?) { self.entry = entry; self.isLoop = isLoop; self.ast = ast }
}

public struct Compiler {
    let chunk: String

    public static func compile(source: [UInt8], chunk: String) throws -> Proto {
        var parser = try Parser(source: source, chunk: chunk)
        let body = try parser.chunk()
        let c = Compiler(chunk: chunk)
        let fs = FuncState(parent: nil)
        fs.p.upvals = [UpvalDesc(name: "_ENV", inStack: true, index: 0)]
        fs.envUpval = 0
        try c.function(fs, body)
        return fs.p
    }

    func error(_ fs: FuncState, _ msg: String, line: Int) -> SyntaxError {
        SyntaxError(message: "\(chunk):\(line): \(msg)")
    }

    func function(_ fs: FuncState, _ body: FuncBody) throws {
        fs.p.source = chunk
        fs.p.lineDefined = body.line
        fs.p.lastLineDefined = body.endLine
        fs.p.isVararg = body.isVararg
        fs.p.numParams = body.params.count
        fs.p.name = body.name
        fs.line = body.line
        for prm in body.params { fs.activate(prm) }
        try block(fs, body.block, isLoop: false, closes: false)
        fs.line = body.endLine
        fs.emit(Instr(.RETURN0, 0, 1))
        fs.removeVars(to: 0)
    }

    // MARK: blocks and statements

    func block(_ fs: FuncState, _ b: Block, isLoop: Bool, closes: Bool = true) throws {
        let ctx = BlockCtx(entry: fs.nactive, isLoop: isLoop, ast: b)
        fs.blocks.append(ctx)
        for (i, s) in b.stats.enumerated() {
            try statement(fs, s, index: i, in: b)
            fs.freeReg = fs.nactive
        }
        try leaveBlock(fs, ctx, closes: closes && b.needsClose)
    }

    func leaveBlock(_ fs: FuncState, _ ctx: BlockCtx, closes: Bool) throws {
        if closes && fs.nactive > ctx.entry { fs.emit(Instr(.CLOSE, ctx.entry)) }
        fs.removeVars(to: ctx.entry)
        fs.blocks.removeLast()
        if let parent = fs.blocks.last {
            for g in ctx.pending { parent.pending.append((g.name, g.pc, g.line, min(g.level, ctx.entry))) }
        } else if let g = ctx.pending.first {
            throw error(fs, "no visible label '\(g.name)' for <goto> at line \(g.line)", line: g.line)
        }
        if !ctx.breaks.isEmpty { fs.patchHere(ctx.breaks) }
    }

    func statement(_ fs: FuncState, _ s: Stat, index: Int, in blk: Block) throws {
        fs.line = s.line
        switch s.kind {
        case .local(let vs, let es):
            let base = fs.freeReg
            _ = try exprList(fs, es, want: vs.count)
            fs.freeReg = base + vs.count
            for v in vs {
                fs.activate(v)
                if v.attrib == .close { fs.emit(Instr(.TBC, v.reg)) }
            }
        case .localFunction(let v, let fb):
            fs.activate(v)
            try closure(fs, fb, into: v.reg)
        case .function(let target, let fb):
            let r = fs.reserve(1)
            try closure(fs, fb, into: r)
            try store(fs, target, from: r)
        case .assign(let targets, let es):
            try assign(fs, targets, es)
        case .call(let e):
            _ = try callExpr(fs, e, want: 0)
        case .doBlock(let b):
            try block(fs, b, isLoop: false)
        case .whileLoop(let cond, let body):
            let start = fs.p.code.count
            let exits = try condJump(fs, cond, when: false)
            fs.freeReg = fs.nactive
            let ctx = BlockCtx(entry: fs.nactive, isLoop: true, ast: nil)
            fs.blocks.append(ctx)
            try block(fs, body, isLoop: false)
            fs.patch(fs.jump(), to: start)
            fs.patchHere(exits)
            try leaveBlock(fs, ctx, closes: false)
        case .repeatLoop(let body, let cond):
            let loop = BlockCtx(entry: fs.nactive, isLoop: true, ast: nil)
            fs.blocks.append(loop)
            let start = fs.p.code.count
            let inner = BlockCtx(entry: fs.nactive, isLoop: false, ast: body)
            fs.blocks.append(inner)
            for (i, st) in body.stats.enumerated() { try statement(fs, st, index: i, in: body); fs.freeReg = fs.nactive }
            fs.line = s.line
            if body.needsClose {
                let exits = try condJump(fs, cond, when: true)
                fs.emit(Instr(.CLOSE, inner.entry))
                fs.patch(fs.jump(), to: start)
                fs.patchHere(exits)
                try leaveBlock(fs, inner, closes: true)
            } else {
                let back = try condJump(fs, cond, when: false)
                for j in back { fs.patch(j, to: start) }
                try leaveBlock(fs, inner, closes: false)
            }
            try leaveBlock(fs, loop, closes: false)
        case .ifStat(let arms, let els):
            var ends: [Int] = []
            for (i, (c, b)) in arms.enumerated() {
                fs.line = s.line
                let f = try condJump(fs, c, when: false)
                fs.freeReg = fs.nactive
                try block(fs, b, isLoop: false)
                if i < arms.count - 1 || els != nil { ends.append(fs.jump()) }
                fs.patchHere(f)
            }
            if let e = els { try block(fs, e, isLoop: false) }
            fs.patchHere(ends)
        case .numFor(let v, let a, let b, let c, let body):
            let loop = BlockCtx(entry: fs.nactive, isLoop: true, ast: nil)
            fs.blocks.append(loop)
            let base = fs.reserve(3)
            try exp2reg(fs, a, base)
            try exp2reg(fs, b, base + 1)
            if let c = c { try exp2reg(fs, c, base + 2) } else { fs.emit(Instr(.LOADI, base + 2, 1)) }
            for _ in 0..<3 { fs.activate(VarDecl(name: "(for state)", attrib: .none, funcDepth: 0)) }
            fs.line = s.line
            let prep = fs.emit(Instr(.FORPREP, base, 0))
            let bodyCtx = BlockCtx(entry: fs.nactive, isLoop: false, ast: body)
            fs.blocks.append(bodyCtx)
            fs.activate(v)
            for (i, st) in body.stats.enumerated() { try statement(fs, st, index: i, in: body); fs.freeReg = fs.nactive }
            try leaveBlock(fs, bodyCtx, closes: body.needsClose)
            fs.line = s.line
            let lp = fs.emit(Instr(.FORLOOP, base, 0))
            fs.patch(lp, to: prep + 1)
            fs.patch(prep, to: lp + 1)
            try leaveBlock(fs, loop, closes: false)
        case .genFor(let vs, let es, let body):
            let loop = BlockCtx(entry: fs.nactive, isLoop: true, ast: nil)
            fs.blocks.append(loop)
            let base = fs.freeReg
            _ = try exprList(fs, es, want: 4)
            fs.freeReg = base + 4
            for i in 0..<4 { fs.activate(VarDecl(name: "(for state)", attrib: i == 3 ? .close : .none, funcDepth: 0)) }
            fs.line = s.line
            let prep = fs.emit(Instr(.TFORPREP, base, 0))
            let bodyCtx = BlockCtx(entry: fs.nactive, isLoop: false, ast: body)
            fs.blocks.append(bodyCtx)
            for v in vs { fs.activate(v) }
            for (i, st) in body.stats.enumerated() { try statement(fs, st, index: i, in: body); fs.freeReg = fs.nactive }
            try leaveBlock(fs, bodyCtx, closes: body.needsClose)
            fs.line = s.line
            let call = fs.emit(Instr(.TFORCALL, base, 0, vs.count))
            fs.patch(prep, to: call)
            let lp = fs.emit(Instr(.TFORLOOP, base, 0))
            fs.patch(lp, to: prep + 1)
            fs.patchHere(loop.breaks)
            loop.breaks = []
            fs.emit(Instr(.CLOSE, base))
            try leaveBlock(fs, loop, closes: false)
        case .returnStat(let es):
            try returnStat(fs, es)
        case .breakStat:
            guard let li = fs.blocks.lastIndex(where: { $0.isLoop }) else {
                throw error(fs, "break outside loop at line \(s.line)", line: s.line)
            }
            let loop = fs.blocks[li]
            if fs.needsClose(from: loop.entry) { fs.emit(Instr(.CLOSE, loop.entry)) }
            loop.breaks.append(fs.jump())
        case .gotoStat(let name):
            try gotoStat(fs, name, line: s.line)
        case .label(let name):
            for b in fs.blocks {
                if let l = b.labels[name] {
                    throw error(fs, "label '\(name)' already defined on line \(l.line)", line: s.line)
                }
            }
            let ctx = fs.blocks.last!
            // A label followed only by other labels is at the end of its block: it does not see the block's locals.
            let atEnd = blk.stats[(index + 1)...].allSatisfy { if case .label = $0.kind { return true }; return false }
            let level = atEnd ? ctx.entry : fs.nactive
            ctx.labels[name] = (fs.p.code.count, level, s.line)
            var keep: [(name: String, pc: Int, line: Int, level: Int)] = []
            for g in ctx.pending {
                if g.name != name { keep.append(g); continue }
                if g.level < level {
                    let v = fs.actives[g.level]
                    throw error(fs, "<goto \(name)> at line \(g.line) jumps into the scope of local '\(v.name)'", line: g.line)
                }
                fs.patch(g.pc, to: fs.p.code.count)
            }
            ctx.pending = keep
        }
    }

    func gotoStat(_ fs: FuncState, _ name: String, line: Int) throws {
        // Backward jump to a visible label.
        for b in fs.blocks.reversed() {
            if let l = b.labels[name] {
                if fs.needsClose(from: l.level) { fs.emit(Instr(.CLOSE, l.level)) }
                fs.patch(fs.jump(), to: l.pc)
                return
            }
        }
        // Forward jump: find the innermost enclosing block that declares the label.
        guard let ti = fs.blocks.lastIndex(where: { b in
            b.ast?.stats.contains { if case .label(let n) = $0.kind { return n == name }; return false } ?? false
        }) else {
            throw error(fs, "no visible label '\(name)' for <goto> at line \(line)", line: line)
        }
        if ti + 1 < fs.blocks.count {
            let lvl = fs.blocks[ti + 1].entry
            if fs.needsClose(from: lvl) { fs.emit(Instr(.CLOSE, lvl)) }
        }
        fs.blocks.last!.pending.append((name, fs.jump(), line, fs.nactive))
    }

    func returnStat(_ fs: FuncState, _ es: [Expr]) throws {
        let hasTBC = fs.actives.contains { $0.attrib == .close }
        if es.count == 1, !hasTBC {
            switch es[0] {
            case .call, .method:
                let base = try callExpr(fs, es[0], want: -1, tail: true)
                fs.emit(Instr(.RETURN, base, 0))
                return
            default: break
            }
        }
        if es.isEmpty { fs.emit(Instr(.RETURN0, 0, 1)); return }
        if es.count == 1 && !es[0].isMulti {
            let r = try exp2anyreg(fs, es[0])
            fs.emit(Instr(.RETURN1, r, 2))
            return
        }
        let base = fs.freeReg
        let (n, open) = try exprList(fs, es, want: -1)
        fs.emit(Instr(.RETURN, base, open ? 0 : n + 1))
    }

    func assign(_ fs: FuncState, _ targets: [Expr], _ es: [Expr]) throws {
        if targets.count == 1 && es.count == 1 {
            try storeExpr(fs, targets[0], es[0])
            return
        }
        // Evaluate the table and key of every indexed target first, into fresh registers.
        var prepared: [(Expr, Int, Int)] = []  // target, obj reg, key reg
        for t in targets {
            if case .index(let o, let k, _) = t {
                let or = fs.reserve(1); try exp2reg(fs, o, or)
                let kr = fs.reserve(1); try exp2reg(fs, k, kr)
                prepared.append((t, or, kr))
            } else { prepared.append((t, -1, -1)) }
        }
        let base = fs.freeReg
        _ = try exprList(fs, es, want: targets.count)
        fs.freeReg = base + targets.count
        for (i, (t, or, kr)) in prepared.enumerated().reversed() {
            if or >= 0 { fs.emit(Instr(.SETTABLE, or, kr, base + i)) }
            else { try store(fs, t, from: base + i) }
        }
    }

    /// Single assignment `target = e`, compiled straight into the target where safe.
    func storeExpr(_ fs: FuncState, _ target: Expr, _ e: Expr) throws {
        switch target {
        case .local(let d) where d.owner === fs:
            switch e {
            case .bin(.and, _, _, _), .bin(.or, _, _, _), .table, .call, .method:
                let r = try exp2anyreg(fs, e)
                if r != d.reg { fs.emit(Instr(.MOVE, d.reg, r)) }
            default: try exp2reg(fs, e, d.reg)
            }
        case .index(let o, let k, _):
            let or = try exp2anyreg(fs, o)
            let (kop, kmode) = try keyOperand(fs, k)
            let (vr, vk) = try rk(fs, e)
            emitSet(fs, or, kop, kmode, vr, vk)
        case .global(let n, let env):
            let (vr, vk) = try rk(fs, e)
            storeGlobal(fs, n, env: env, vr, vk)
        default:
            let r = try exp2anyreg(fs, e)
            try store(fs, target, from: r)
        }
    }

    func store(_ fs: FuncState, _ target: Expr, from r: Int) throws {
        switch target {
        case .local(let d):
            if d.owner === fs { if d.reg != r { fs.emit(Instr(.MOVE, d.reg, r)) } }
            else { fs.emit(Instr(.SETUPVAL, r, fs.upvalIndex(d))) }
        case .global(let n, let env): storeGlobal(fs, n, env: env, r, false)
        case .index(let o, let k, _):
            let or = try exp2anyreg(fs, o)
            let (kop, kmode) = try keyOperand(fs, k)
            emitSet(fs, or, kop, kmode, r, false)
        default: break
        }
    }

    func storeGlobal(_ fs: FuncState, _ n: String, env: VarDecl?, _ vr: Int, _ vk: Bool) {
        let kn = fs.constant(.string(n))
        if let e = env, e.owner === fs { fs.emit(Instr(.SETFIELD, e.reg, kn, vr, k: vk)) }
        else { fs.emit(Instr(.SETTABUP, env.map { fs.upvalIndex($0) } ?? fs.envUpvalIndex(), kn, vr, k: vk)) }
    }

    enum KeyMode { case field, int, reg }

    func keyOperand(_ fs: FuncState, _ k: Expr) throws -> (Int, KeyMode) {
        switch k {
        case .str(let s): return (fs.constant(.str(LuaString(bytes: s))), .field)
        case .int(let i) where i >= 0 && i <= 255: return (Int(i), .int)
        default: return (try exp2anyreg(fs, k), .reg)
        }
    }

    func emitSet(_ fs: FuncState, _ or: Int, _ kop: Int, _ mode: KeyMode, _ vr: Int, _ vk: Bool) {
        switch mode {
        case .field: fs.emit(Instr(.SETFIELD, or, kop, vr, k: vk))
        case .int: fs.emit(Instr(.SETI, or, kop, vr, k: vk))
        case .reg: fs.emit(Instr(.SETTABLE, or, kop, vr, k: vk))
        }
    }

    /// A value operand that may be a constant (k flag) or a register.
    func rk(_ fs: FuncState, _ e: Expr) throws -> (Int, Bool) {
        switch e {
        case .int(let i): return (fs.constant(.int(i)), true)
        case .num(let d): return (fs.constant(.num(d)), true)
        case .str(let s): return (fs.constant(.str(LuaString(bytes: s))), true)
        case .nil_: return (fs.constant(.nil), true)
        case .true_: return (fs.constant(.bool(true)), true)
        case .false_: return (fs.constant(.bool(false)), true)
        default: return (try exp2anyreg(fs, e), false)
        }
    }

    func closure(_ fs: FuncState, _ fb: FuncBody, into r: Int) throws {
        let child = FuncState(parent: fs)
        try function(child, fb)
        fs.p.protos.append(child.p)
        fs.emit(Instr(.CLOSURE, r, fs.p.protos.count - 1))
    }
}
