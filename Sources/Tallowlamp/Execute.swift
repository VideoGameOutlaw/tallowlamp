/// The interpreter loop. Lua-to-Lua calls do not recurse in Swift: they push a frame and continue the loop,
/// which is what lets a coroutine yield from any depth of Lua calls (and across pcall).
extension VM {
    func pushLuaFrame(_ co: Coroutine, _ cl: LuaClosure, funcIdx: Int, nargs: Int, nresults: Int) throws {
        let p = cl.proto
        if co.frames.count >= 200_000 { throw RuntimeErr("stack overflow") }
        let np = p.numParams
        var nargs = nargs
        try co.ensure(funcIdx + nargs + np + p.maxStack + 12)
        let s = co.stack
        if nargs < np {
            for i in nargs..<np { s[funcIdx + 1 + i] = .nil }
            nargs = np
        }
        var base = funcIdx + 1
        var nextra = 0
        if p.isVararg {
            // Lua 5.4 layout: the function and fixed parameters are copied above the varargs.
            nextra = nargs - np
            let nf = funcIdx + 1 + nargs
            s[nf] = s[funcIdx]
            for i in 0..<np { s[nf + 1 + i] = s[funcIdx + 1 + i]; s[funcIdx + 1 + i] = .nil }
            base = nf + 1
        }
        co.frames.append(Frame(cl: cl, funcIdx: funcIdx, base: base, nresults: nresults, nextra: nextra))
        co.top = base + p.maxStack
    }

    @inline(__always) func frameTop(_ co: Coroutine) -> Int {
        guard let f = co.frames.last, let cl = f.cl else { return co.top }
        return f.base + cl.proto.maxStack
    }

    /// Calls a native function whose arguments sit at a+1..a+n; results go to `a`.
    func callNative(_ co: Coroutine, _ nf: NativeFunction, at a: Int, nargs n: Int, wanted: Int, top: Int) throws {
        let args = Array(UnsafeBufferPointer(start: co.stack + a + 1, count: n))
        // Registers above the call are dead; the collector marks only up to here, as Lua does.
        co.top = a + 1 + n
        var res: [Value]
        do {
            switch nf.kind {
            case .normal:
                let saved = inNative
                inNative = true
                defer { inNative = saved }
                res = try nf.fn(self, args)
            case .pcall:
                guard n >= 1 else { throw RuntimeErr("bad argument #1 to 'pcall' (value expected)") }
                res = try pcall(args[0], Array(args.dropFirst()), handler: .nil)
            case .xpcall:
                guard n >= 2 else { throw RuntimeErr("bad argument #2 to 'xpcall' (value expected)") }
                res = try pcall(args[0], Array(args.dropFirst(2)), handler: args[1])
            }
        } catch let y as LuaYield {
            if nf.kind == .normal { co.pending = (a, wanted, false) }
            else { co.pending = (a + 1, wanted < 0 ? -1 : max(wanted - 1, 0), true) }
            throw y
        } catch var r as RuntimeErr {
            // A VM error inside a native function has no Lua position (luaG_runerror in a C frame).
            if r.vmError { throw LuaError(.string(r.msg)) }
            r.varInfo = false
            if r.msg.hasPrefix("bad argument #"), let f = co.frames.last, let cl = f.cl {
                r.msg = renameArgError(r.msg, cl.proto, pc: f.pc - 1)
            }
            throw r
        }
        try co.ensure(a + res.count + 2)
        placeResults(co, res, at: a, wanted: wanted)
        if wanted >= 0 { co.top = top }
    }

    /// Finishes a Lua frame: closes upvalues and to-be-closed variables, moves results into place.
    func finishReturn(_ co: Coroutine, from a: Int, count n: Int) throws {
        var f = co.frames[co.frames.count - 1]
        if let u = co.openUpvals.last, u.idx >= f.base { co.closeUpvals(f.base) }
        if let t = co.tbc.last, t >= f.base {
            let saved = Array(UnsafeBufferPointer(start: co.stack + a, count: n))
            co.top = f.base + f.cl!.proto.maxStack
            try closeTBCNormal(co, downTo: f.base)
            for (i, v) in saved.enumerated() { co.stack[a + i] = v }
            f = co.frames[co.frames.count - 1]
        }
        let s = co.stack
        let dest = f.funcIdx
        if f.nresults < 0 {
            for i in 0..<n { s[dest + i] = s[a + i] }
            co.top = dest + n
        } else {
            let w = f.nresults
            for i in 0..<w { s[dest + i] = i < n ? s[a + i] : .nil }
        }
        if f.prefixTrue { s[dest - 1] = .bool(true) }
        co.frames.removeLast()
        if f.nresults >= 0, let c = co.frames.last, let ccl = c.cl { co.top = c.base + ccl.proto.maxStack }
    }

    func execute(_ co: Coroutine, stopDepth: Int) throws {
        let savedNative = inNative
        inNative = false
        defer { inNative = savedNative }
        reentry: while true {
            let fi = co.frames.count - 1
            let cl = co.frames[fi].cl!
            let p = cl.proto
            let code = p.code
            let k = p.k
            let base = co.frames[fi].base
            let ftop = base + p.maxStack
            var pc = co.frames[fi].pc
            var s = co.stack
            do {
                loop: while true {
                    let ins = code[pc]
                    pc += 1
                    if let t = trace { co.frames[fi].pc = pc - 1; t.step(vm: self, co: co, frame: fi, pc: pc - 1); s = co.stack }
                    let a = base + Int(ins.a)
                    switch ins.op {
                    case .MOVE: s[a] = s[base + Int(ins.b)]
                    case .LOADI: s[a] = .int(Int64(ins.b))
                    case .LOADF: s[a] = .num(Double(ins.b))
                    case .LOADK: s[a] = k[Int(ins.b)]
                    case .LOADFALSE: s[a] = .bool(false)
                    case .LFALSESKIP: s[a] = .bool(false); pc += 1
                    case .LOADTRUE: s[a] = .bool(true)
                    case .LOADNIL: for i in 0...Int(ins.b) { s[a + i] = .nil }
                    case .GETUPVAL: s[a] = cl.upvals[Int(ins.b)].get
                    case .SETUPVAL: cl.upvals[Int(ins.b)].set(s[a])
                    case .GETTABUP:
                        let t = cl.upvals[Int(ins.b)].get
                        let key = k[Int(ins.c)]
                        if case .table(let tb) = t, case .str(let ks) = key {
                            let v = tb.getStr(ks)
                            if !v.isNil || tb.meta == nil { s[a] = v; continue loop }
                        }
                        let v = try index(t, key); s = co.stack; s[a] = v
                    case .GETTABLE, .GETI, .GETFIELD:
                        let t = s[base + Int(ins.b)]
                        let key: Value = ins.op == .GETTABLE ? s[base + Int(ins.c)] : ins.op == .GETI ? .int(Int64(ins.c)) : k[Int(ins.c)]
                        if case .table(let tb) = t {
                            let v = tb.get(key)
                            if !v.isNil || tb.meta == nil { s[a] = v; continue loop }
                        }
                        let v = try index(t, key); s = co.stack; s[a] = v
                    case .SETTABUP:
                        let t = cl.upvals[Int(ins.a)].get
                        let v = ins.k ? k[Int(ins.c)] : s[base + Int(ins.c)]
                        let key = k[Int(ins.b)]
                        if case .table(let tb) = t, tb.meta == nil { tb.set(key, v); continue loop }
                        try setIndex(t, key, v); s = co.stack
                    case .SETTABLE, .SETI, .SETFIELD:
                        let t = s[a]
                        let key: Value = ins.op == .SETTABLE ? s[base + Int(ins.b)] : ins.op == .SETI ? .int(Int64(ins.b)) : k[Int(ins.b)]
                        let v = ins.k ? k[Int(ins.c)] : s[base + Int(ins.c)]
                        if case .table(let tb) = t, tb.meta == nil { try rawSet(tb, key, v); continue loop }
                        try setIndex(t, key, v); s = co.stack
                    case .NEWTABLE:
                        s[a] = .table(newTable(narr: Int(ins.c), nhash: Int(ins.b)))
                        if gc.due { co.top = ftop; collectGarbage(); s = co.stack }
                    case .SELF:
                        let obj = s[base + Int(ins.b)]
                        let key = k[Int(ins.c)]
                        s[a + 1] = obj
                        if case .table(let tb) = obj, case .str(let ks) = key {
                            let v = tb.getStr(ks)
                            if !v.isNil || tb.meta == nil { s[a] = v; continue loop }
                        }
                        let v = try index(obj, key); s = co.stack; s[a] = v
                    case .ADDI:
                        let x = s[base + Int(ins.b)]
                        if case .int(let i) = x { s[a] = .int(i &+ Int64(ins.c)) }
                        else if case .num(let d) = x { s[a] = .num(d + Double(ins.c)) }
                        else { let r = try arith(.add, x, .int(Int64(ins.c))); s = co.stack; s[a] = r }
                    case .ADD, .SUB, .MUL, .ADDK, .SUBK, .MULK:
                        let x = s[base + Int(ins.b)]
                        let y = ins.op.rawValue >= Op.ADD.rawValue ? s[base + Int(ins.c)] : k[Int(ins.c)]
                        let op: ArithOp = (ins.op == .ADD || ins.op == .ADDK) ? .add : (ins.op == .SUB || ins.op == .SUBK) ? .sub : .mul
                        if case .int(let i) = x, case .int(let j) = y {
                            s[a] = .int(op == .add ? i &+ j : op == .sub ? i &- j : i &* j)
                        } else if case .num(let d) = x, case .num(let e) = y {
                            s[a] = .num(op == .add ? d + e : op == .sub ? d - e : d * e)
                        } else {
                            let r = try arith(op, x, y); s = co.stack; s[a] = r
                        }
                    case .MODK, .POWK, .DIVK, .IDIVK, .BANDK, .BORK, .BXORK:
                        let r = try arith(kArith(ins.op), s[base + Int(ins.b)], k[Int(ins.c)]); s = co.stack; s[a] = r
                    case .MOD, .POW, .DIV, .IDIV, .BAND, .BOR, .BXOR, .SHL, .SHR:
                        let x = s[base + Int(ins.b)], y = s[base + Int(ins.c)]
                        if ins.op == .DIV, case .num(let d) = x, case .num(let e) = y { s[a] = .num(d / e); continue loop }
                        let r = try arith(rArith(ins.op), x, y); s = co.stack; s[a] = r
                    case .UNM:
                        let x = s[base + Int(ins.b)]
                        if case .int(let i) = x { s[a] = .int(0 &- i) }
                        else if case .num(let d) = x { s[a] = .num(-d) }
                        else { let r = try arith(.unm, x, x); s = co.stack; s[a] = r }
                    case .BNOT:
                        let x = s[base + Int(ins.b)]
                        let r = try arith(.bnot, x, x); s = co.stack; s[a] = r
                    case .NOT: s[a] = .bool(!s[base + Int(ins.b)].truthy)
                    case .LEN:
                        let x = s[base + Int(ins.b)]
                        if case .table(let t) = x, t.meta == nil { s[a] = .int(t.length()); continue loop }
                        let r = try length(x); s = co.stack; s[a] = r
                    case .CONCAT:
                        let n = Int(ins.b)
                        if n == 2, case .str(let x) = s[a], case .str(let y) = s[a + 1] {
                            s[a] = .str(LuaString(bytes: x.b + y.b))
                        } else {
                            let vals = Array(UnsafeBufferPointer(start: s + a, count: n))
                            co.top = ftop
                            let r = try concat(vals); s = co.stack; s[a] = r
                        }
                        if gc.due { co.top = ftop; collectGarbage(); s = co.stack }
                    case .CLOSE:
                        co.closeUpvals(a)
                        if let t = co.tbc.last, t >= a {
                            co.frames[fi].pc = pc
                            co.top = ftop
                            try closeTBCNormal(co, downTo: a); s = co.stack
                        }
                    case .TBC:
                        let v = s[a]
                        if v.truthy {
                            if metamethod(v, MM.close).isNil {
                                let name = p.locvars.last { $0.reg == Int(ins.a) && $0.startPC <= pc }?.name ?? "?"
                                throw RuntimeErr("variable '\(name)' got a non-closable value")
                            }
                            co.tbc.append(a)
                        }
                    case .JMP: pc += Int(ins.b)
                    case .EQ, .LT, .LE, .EQK, .EQI, .LTI, .LEI, .GTI, .GEI:
                        let x = s[a]
                        let cond: Bool
                        switch ins.op {
                        case .EQ:
                            let y = s[base + Int(ins.b)]
                            if case .int(let i) = x, case .int(let j) = y { cond = i == j }
                            else { co.frames[fi].pc = pc; co.top = ftop; cond = try equals(x, y); s = co.stack }
                        case .EQK: cond = rawEquals(x, k[Int(ins.b)])
                        case .EQI:
                            switch x {
                            case .int(let i): cond = i == Int64(ins.b)
                            case .num(let d): cond = d == Double(ins.b)
                            default: cond = false
                            }
                        case .LT, .LE:
                            let y = s[base + Int(ins.b)]
                            if case .int(let i) = x, case .int(let j) = y { cond = ins.op == .LT ? i < j : i <= j }
                            else {
                                co.frames[fi].pc = pc; co.top = ftop
                                cond = ins.op == .LT ? try lessThan(x, y) : try lessEqual(x, y); s = co.stack
                            }
                        default:
                            let imm = Int64(ins.b)
                            if case .int(let i) = x {
                                switch ins.op {
                                case .LTI: cond = i < imm
                                case .LEI: cond = i <= imm
                                case .GTI: cond = i > imm
                                default: cond = i >= imm
                                }
                            } else {
                                co.frames[fi].pc = pc; co.top = ftop
                                switch ins.op {
                                case .LTI: cond = try lessThan(x, .int(imm))
                                case .LEI: cond = try lessEqual(x, .int(imm))
                                case .GTI: cond = try lessThan(.int(imm), x)
                                default: cond = try lessEqual(.int(imm), x)
                                }
                                s = co.stack
                            }
                        }
                        if cond != ins.k { pc += 1 } else { pc += Int(code[pc].b) + 1 }
                    case .TEST:
                        if s[a].truthy != ins.k { pc += 1 } else { pc += Int(code[pc].b) + 1 }
                    case .TESTSET:
                        let v = s[base + Int(ins.b)]
                        if v.truthy != ins.k { pc += 1 } else { s[a] = v; pc += Int(code[pc].b) + 1 }
                    case .CALL:
                        var n = ins.b == 0 ? co.top - a - 1 : Int(ins.b) - 1
                        let wanted = Int(ins.c) - 1
                        co.frames[fi].pc = pc
                        var fv = s[a]
                        while true {
                            if case .lfn(let c2) = fv {
                                try pushLuaFrame(co, c2, funcIdx: a, nargs: n, nresults: wanted)
                                continue reentry
                            }
                            if case .nfn(let nf) = fv {
                                if nf.kind != .normal, n >= nf.minArgs, case .lfn(let target) = s[a + 1] {
                                    // pcall/xpcall of a Lua function: a protected frame inside this loop, so
                                    // the body may yield.
                                    var handler = Value.nil
                                    var nargs = n - 1
                                    if nf.kind == .xpcall {
                                        handler = s[a + 2]
                                        for i in 0..<(n - 2) { s[a + 2 + i] = s[a + 3 + i] }
                                        nargs = n - 2
                                    }
                                    try pushLuaFrame(co, target, funcIdx: a + 1, nargs: nargs, nresults: wanted < 0 ? -1 : max(wanted - 1, 0))
                                    co.frames[co.frames.count - 1].protected = true
                                    co.frames[co.frames.count - 1].prefixTrue = true
                                    co.frames[co.frames.count - 1].fromC = true
                                    co.frames[co.frames.count - 1].handler = handler
                                    continue reentry
                                }
                                try callNative(co, nf, at: a, nargs: n, wanted: wanted, top: ftop)
                                s = co.stack
                                break
                            }
                            let h = metamethod(fv, MM.call)
                            if h.isNil { throw RuntimeErr("attempt to call a \(typeNameMeta(fv)) value", varInfo: true) }
                            try co.ensure(a + n + 3); s = co.stack
                            var i = n
                            while i >= 0 { s[a + 1 + i] = s[a + i]; i -= 1 }
                            s[a] = h; n += 1; fv = h
                        }
                    case .TAILCALL:
                        let n = ins.b == 0 ? co.top - a - 1 : Int(ins.b) - 1
                        co.frames[fi].pc = pc
                        if case .lfn(let c2) = s[a] {
                            let f = co.frames[fi]
                            if let u = co.openUpvals.last, u.idx >= f.base { co.closeUpvals(f.base) }
                            let dest = f.funcIdx
                            for i in 0...n { s[dest + i] = s[a + i] }
                            co.frames.removeLast()
                            try pushLuaFrame(co, c2, funcIdx: dest, nargs: n, nresults: f.nresults)
                            let ni = co.frames.count - 1
                            co.frames[ni].protected = f.protected
                            co.frames[ni].prefixTrue = f.prefixTrue
                            co.frames[ni].handler = f.handler
                            co.frames[ni].fromC = f.fromC
                            co.frames[ni].tail = true
                            continue reentry
                        }
                        // Natives and __call: an ordinary call with all results; the RETURN that follows returns them.
                        let fv = s[a]
                        if case .nfn(let nf) = fv {
                            try callNative(co, nf, at: a, nargs: n, wanted: -1, top: ftop)
                        } else {
                            let args = Array(UnsafeBufferPointer(start: s + a + 1, count: n))
                            co.top = ftop
                            let r = try call(fv, args)
                            try co.ensure(a + r.count + 2)
                            placeResults(co, r, at: a, wanted: -1)
                        }
                        s = co.stack
                    case .RETURN, .RETURN0, .RETURN1:
                        let n = ins.op == .RETURN0 ? 0 : ins.op == .RETURN1 ? 1 : (ins.b == 0 ? co.top - a : Int(ins.b) - 1)
                        co.frames[fi].pc = pc
                        try finishReturn(co, from: a, count: n)
                        if co.frames.count <= stopDepth { return }
                        continue reentry
                    case .FORPREP:
                        if try forPrep(s, a) { pc += Int(ins.b) }
                    case .FORLOOP:
                        if case .int(let step) = s[a + 2] {
                            if case .int(let count) = s[a + 1], count != 0 {
                                s[a + 1] = .int(Int64(bitPattern: UInt64(bitPattern: count) &- 1))
                                guard case .int(let idx) = s[a] else { break }
                                let ni = idx &+ step
                                s[a] = .int(ni); s[a + 3] = .int(ni)
                                pc += Int(ins.b)
                            }
                        } else if case .num(let step) = s[a + 2], case .num(let idx) = s[a], case .num(let lim) = s[a + 1] {
                            let ni = idx + step
                            if step > 0 ? ni <= lim : lim <= ni {
                                s[a] = .num(ni); s[a + 3] = .num(ni)
                                pc += Int(ins.b)
                            }
                        }
                    case .TFORPREP:
                        let v = s[a + 3]
                        if v.truthy {
                            if metamethod(v, MM.close).isNil { throw RuntimeErr("variable '(for state)' got a non-closable value") }
                            co.tbc.append(a + 3)
                        }
                        pc += Int(ins.b)
                    case .TFORCALL:
                        s[a + 4] = s[a]; s[a + 5] = s[a + 1]; s[a + 6] = s[a + 2]
                        co.frames[fi].pc = pc
                        let fv = s[a + 4]
                        let wanted = Int(ins.c)
                        if case .lfn(let c2) = fv {
                            try pushLuaFrame(co, c2, funcIdx: a + 4, nargs: 2, nresults: wanted)
                            continue reentry
                        } else if case .nfn(let nf) = fv {
                            try callNative(co, nf, at: a + 4, nargs: 2, wanted: wanted, top: ftop)
                        } else {
                            co.top = ftop
                            let r = try call(fv, [s[a + 5], s[a + 6]])
                            s = co.stack
                            placeResults(co, r, at: a + 4, wanted: wanted)
                        }
                        s = co.stack
                    case .TFORLOOP:
                        let v = s[a + 4]
                        if !v.isNil { s[a + 2] = v; pc += Int(ins.b) }
                    case .SETLIST:
                        let n = ins.b == 0 ? co.top - a - 1 : Int(ins.b)
                        guard case .table(let t) = s[a] else { break }
                        let off = Int64(ins.c)
                        for i in 1...max(n, 1) where i <= n { t.setInt(off + Int64(i), s[a + i]) }
                        co.top = ftop
                    case .CLOSURE:
                        let np = p.protos[Int(ins.b)]
                        var ups: [Upval] = []
                        ups.reserveCapacity(np.upvals.count)
                        for d in np.upvals { ups.append(d.inStack ? co.findUpval(base + d.index) : cl.upvals[d.index]) }
                        s[a] = .lfn(newClosure(np, ups))
                        if gc.due { co.top = ftop; collectGarbage(); s = co.stack }
                    case .VARARG:
                        let nextra = co.frames[fi].nextra
                        let wanted = Int(ins.c) - 1
                        let src = base - 1 - nextra
                        if wanted < 0 {
                            try co.ensure(a + nextra + 2); s = co.stack
                            for i in 0..<nextra { s[a + i] = s[src + i] }
                            co.top = a + nextra
                        } else {
                            for i in 0..<wanted { s[a + i] = i < nextra ? s[src + i] : .nil }
                        }
                    }
                }
            } catch {
                if error is LuaYield || error is ExitRequest { co.frames[fi].pc = pc; throw error }
                co.frames[fi].pc = pc
                var e: LuaError
                if var r = error as? RuntimeErr {
                    if r.varInfo {
                        if r.msg == "number has no integer representation" {
                            r.msg = "number" + varInfo(cl, pc: pc - 1, intRep: true) + " has no integer representation"
                        } else { r.msg += varInfo(cl, pc: pc - 1) }
                    }
                    e = LuaError(.string(where_(co, level: 1) + r.msg))
                } else {
                    e = toLuaError(error, co: co)
                }
                if !e.handled, let hi = co.frames.lastIndex(where: { $0.protected }), !co.frames[hi].handler.isNil {
                    co.top = max(co.top, frameTop(co))
                    e = callHandler(co.frames[hi].handler, e)
                }
                if let pf = co.frames.lastIndex(where: { $0.protected }), pf >= stopDepth, co.frames[pf].cl != nil {
                    let f = co.frames[pf]
                    co.closeUpvals(f.funcIdx)
                    co.top = max(co.top, frameTop(co))
                    let ev = closeTBC(co, downTo: f.funcIdx, err: e.value)
                    co.frames.removeSubrange(pf...)
                    let dest = f.funcIdx - 1
                    let st = co.stack
                    st[dest] = .bool(false)
                    st[dest + 1] = ev
                    if f.nresults < 0 { co.top = dest + 2 }
                    else {
                        if f.nresults + 1 > 2 { for i in 2..<(f.nresults + 1) { st[dest + i] = .nil } }
                        co.top = frameTop(co)
                    }
                    continue reentry
                }
                if co.frames.count > stopDepth { co.frames.removeSubrange(stopDepth...) }
                throw e
            }
        }
    }

    func forPrep(_ s: UnsafeMutablePointer<Value>, _ a: Int) throws -> Bool {
        let initV = s[a], limV = s[a + 1], stepV = s[a + 2]
        if case .int(let ini) = initV, case .int(let step) = stepV {
            if step == 0 { throw RuntimeErr("'for' step is zero") }
            s[a + 3] = .int(ini)
            var limit: Int64
            switch limV {
            case .int(let l): limit = l
            default:
                guard let fl = toDouble(limV), toNumber(limV) != nil else { throw forError(limV, "limit") }
                if fl.isNaN { return true }
                if let l = exactInt(step < 0 ? fl.rounded(.up) : fl.rounded(.down)) { limit = l }
                else if fl > 0 { if step < 0 { return true }; limit = Int64.max }
                else { if step > 0 { return true }; limit = Int64.min }
            }
            if step > 0 ? ini > limit : ini < limit { return true }
            var count: UInt64
            if step > 0 {
                count = UInt64(bitPattern: limit) &- UInt64(bitPattern: ini)
                if step != 1 { count /= UInt64(step) }
            } else {
                count = UInt64(bitPattern: ini) &- UInt64(bitPattern: limit)
                count /= UInt64(bitPattern: 0 &- (step &+ 1)) &+ 1
            }
            s[a + 1] = .int(Int64(bitPattern: count))
            return false
        }
        guard let lim = toForNum(limV) else { throw forError(limV, "limit") }
        guard let step = toForNum(stepV) else { throw forError(stepV, "step") }
        guard let ini = toForNum(initV) else { throw forError(initV, "initial value") }
        if step == 0 { throw RuntimeErr("'for' step is zero") }
        if step > 0 ? lim < ini : ini < lim { return true }
        s[a] = .num(ini); s[a + 1] = .num(lim); s[a + 2] = .num(step); s[a + 3] = .num(ini)
        return false
    }

    func forError(_ v: Value, _ what: String) -> RuntimeErr {
        RuntimeErr("bad 'for' \(what) (number expected, got \(v.typeName))")
    }

    func toForNum(_ v: Value) -> Double? {
        switch v {
        case .int(let i): return Double(i)
        case .num(let d): return d
        case .str: return toDouble(v)
        default: return nil
        }
    }

    func kArith(_ op: Op) -> ArithOp {
        switch op {
        case .MODK: return .mod
        case .POWK: return .pow
        case .DIVK: return .div
        case .IDIVK: return .idiv
        case .BANDK: return .band
        case .BORK: return .bor
        default: return .bxor
        }
    }
    func rArith(_ op: Op) -> ArithOp {
        switch op {
        case .MOD: return .mod
        case .POW: return .pow
        case .DIV: return .div
        case .IDIV: return .idiv
        case .BAND: return .band
        case .BOR: return .bor
        case .BXOR: return .bxor
        case .SHL: return .shl
        default: return .shr
        }
    }
}

extension NativeFunction {
    var minArgs: Int { kind == .xpcall ? 2 : 1 }
}
