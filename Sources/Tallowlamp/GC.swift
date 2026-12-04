/// A stop-the-world mark-and-sweep collector over the interpreter's own object heap.
///
/// Swift's reference counting frees acyclic garbage on its own but leaks cycles (a table that refers to
/// itself, a closure whose upvalue holds the closure). Every table, closure, native function and coroutine
/// is therefore registered here. A collection marks everything reachable from the roots (globals, the
/// registry tables, the string metatable, and the stacks of running and resuming coroutines), then
/// "sweeps" each unmarked object by dropping all of its outgoing references, which breaks every cycle and
/// lets reference counting release the memory. Collections happen only at safe points (allocation
/// instructions and `collectgarbage`), where every live value is in a stack slot below `top`.
struct Collector {
    var heap: [GCObject] = []
    var debt = 0
    var threshold = 4096
    var stress = false
    /// The mode named by collectgarbage("incremental"/"generational"); the algorithm is the same.
    var generational = false
    var running = true
    var collecting = false
    var cycles = 0
    var lastFreed = 0
    /// Objects whose metatable had `__gc` when it was set, in registration order.
    var finobj: [GCObject] = []

    @inline(__always) var due: Bool { running && !collecting && (stress || debt >= threshold) }

    @inline(__always) mutating func register(_ o: GCObject) {
        heap.append(o)
        debt += 1
    }
}

extension VM {
    public var gcStress: Bool {
        get { gc.stress }
        set { gc.stress = newValue }
    }
    public var gcCycles: Int { gc.cycles }
    /// What collectgarbage("incremental") reports as the previous mode (lua.c starts in generational mode).
    public var gcGenerationalMode: Bool {
        get { gc.generational }
        set { gc.generational = newValue }
    }
    public var heapObjectCount: Int { gc.heap.count }

    /// Runs one full collection, then any pending finalizers.
    public func collectGarbage() {
        if gc.collecting { return }
        gc.collecting = true
        trace?.gcPhase("mark", live: gc.heap.count, freed: 0)
        var gray: [GCObject] = []
        var weak: [LuaTable] = []
        var ephemerons: [LuaTable] = []

        func markValue(_ v: Value) {
            switch v {
            case .table(let o): markObj(o)
            case .lfn(let o): markObj(o)
            case .nfn(let o): markObj(o)
            case .thread(let o): markObj(o)
            default: break
            }
        }
        func markObj(_ o: GCObject) {
            if o.marked { return }
            o.marked = true
            gray.append(o)
        }
        func isLive(_ v: Value) -> Bool { v.gcObject?.marked ?? true }

        func traverse(_ o: GCObject) {
            if let t = o as? LuaTable {
                t.weakKeys = false; t.weakValues = false
                if let mt = t.meta {
                    markObj(mt)
                    if case .str(let m) = mt.getStr(MM.mode) {
                        t.weakKeys = m.b.contains(107)    // 'k'
                        t.weakValues = m.b.contains(118)  // 'v'
                    }
                }
                if t.weakKeys && !t.weakValues {
                    // Ephemeron: a value is reachable only through a reachable key.
                    for v in t.arr { markValue(v) }
                    for i in 0..<t.hkeys.count where isLive(t.hkeys[i]) { markValue(t.hvals[i]) }
                    ephemerons.append(t)
                } else if t.weakValues {
                    if !t.weakKeys { for kk in t.hkeys { markValue(kk) } }
                    weak.append(t)
                } else {
                    for v in t.arr { markValue(v) }
                    for kk in t.hkeys { markValue(kk) }
                    for v in t.hvals { markValue(v) }
                }
            } else if let c = o as? LuaClosure {
                for u in c.upvals { markValue(u.get) }
            } else if let n = o as? NativeFunction {
                for v in n.upvalues { markValue(v) }
            } else if let co = o as? Coroutine {
                markValue(co.fn)
                if let r = co.resumer { markObj(r) }
                if let d = co.deathError { markValue(d) }
                for f in co.frames {
                    if let c = f.cl { markObj(c) }
                    markValue(f.handler)
                }
                let top = min(co.top, co.size)
                for i in 0..<top { markValue(co.stack[i]) }
                for u in co.openUpvals where u.idx >= top { markValue(u.get) }
            }
        }
        func propagate() {
            while let o = gray.popLast() { traverse(o) }
        }
        func convergeEphemerons() {
            var changed = true
            while changed {
                changed = false
                for t in ephemerons {
                    for i in 0..<t.hkeys.count where isLive(t.hkeys[i]) && !isLive(t.hvals[i]) {
                        markValue(t.hvals[i]); changed = true
                    }
                }
                propagate()
            }
        }

        // Roots.
        markObj(globals); markObj(loaded); markObj(main)
        if let sm = stringMeta { markObj(sm) }
        var c: Coroutine? = current
        while let co = c { markObj(co); c = co.resumer }
        propagate()
        convergeEphemerons()

        // Weak values that point to dead objects are cleared before finalized objects are resurrected.
        for t in weak { clearWeak(t, keys: false) }
        // Unreachable objects with finalizers are resurrected for one more cycle.
        var tobefnz: [GCObject] = []
        var keep: [GCObject] = []
        for o in gc.finobj { if o.marked { keep.append(o) } else { tobefnz.append(o) } }
        gc.finobj = keep
        for o in tobefnz { o.finalizable = false; markObj(o) }
        propagate()
        convergeEphemerons()
        for t in ephemerons { clearWeak(t, keys: true) }
        for t in weak where t.weakKeys { clearWeak(t, keys: true) }
        // Weak tables first reached through a resurrected object still hold values that are about to be
        // swept (Lua's second clearbyvalues pass); clearing again is a no-op for the tables seen before.
        for t in weak { clearWeak(t, keys: false) }

        trace?.gcPhase("sweep", live: gc.heap.count, freed: 0)
        var live: [GCObject] = []
        live.reserveCapacity(gc.heap.count)
        var freed = 0
        for o in gc.heap {
            if o.marked { o.marked = false; live.append(o); continue }
            freed += 1
            if let t = o as? LuaTable { t.clearForSweep() }
            else if let cl = o as? LuaClosure { cl.upvals = [] }
            else if let n = o as? NativeFunction { n.upvalues = [] }
            else if let co = o as? Coroutine { co.clearForSweep() }
        }
        gc.heap = live
        gc.lastFreed = freed
        gc.cycles += 1
        gc.debt = 0
        gc.threshold = max(4096, live.count * 2)
        trace?.gcPhase("done", live: live.count, freed: freed)

        // Finalizers run last, newest first, as in Lua; errors in them are ignored (Lua only warns).
        for o in tobefnz.reversed() {
            let v: Value
            if let t = o as? LuaTable { v = .table(t) } else { continue }
            let h = metamethod(v, MM.gc)
            if case .lfn = h { _ = try? call(h, [v]) } else if case .nfn = h { _ = try? call(h, [v]) }
        }
        gc.collecting = false
    }

    /// Runs the finalizer of every object that still has one, newest first, as `lua_close` does.
    /// The collector is stopped first, so nothing is swept while the finalizers run.
    public func close() {
        if gc.collecting { return }
        gc.running = false
        let pending = gc.finobj
        gc.finobj = []
        for o in pending.reversed() {
            guard let t = o as? LuaTable else { continue }
            t.finalizable = false
            let v = Value.table(t)
            let h = metamethod(v, MM.gc)
            if case .lfn = h { _ = try? call(h, [v]) } else if case .nfn = h { _ = try? call(h, [v]) }
        }
    }

    private func clearWeak(_ t: LuaTable, keys: Bool) {
        func dead(_ v: Value) -> Bool { !(v.gcObject?.marked ?? true) }
        if keys {
            for i in 0..<t.hkeys.count where dead(t.hkeys[i]) && !t.hvals[i].isNil {
                t.hvals[i] = .nil; t.tombstones += 1
            }
        } else {
            for i in 0..<t.arr.count where dead(t.arr[i]) { t.arr[i] = .nil }
            for i in 0..<t.hkeys.count where dead(t.hvals[i]) && !t.hvals[i].isNil {
                t.hvals[i] = .nil; t.tombstones += 1
            }
        }
    }

    /// Rough heap size in bytes, for collectgarbage("count").
    func estimatedHeapBytes() -> Int {
        var n = 0
        for o in gc.heap {
            if let t = o as? LuaTable { n += 56 + 16 * t.arr.count + 48 * t.hkeys.count }
            else if let c = o as? LuaClosure { n += 48 + 16 * c.upvals.count }
            else if let co = o as? Coroutine { n += 200 + 16 * co.size }
            else { n += 64 }
        }
        return n
    }
}
