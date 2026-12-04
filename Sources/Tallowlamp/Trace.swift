/// Records an execution trace (instructions, registers, call depth, GC phases) as JSON for the web stepper.
public final class TraceRecorder: TraceSink {
    struct Step {
        var proto: Int, pc: Int, line: Int, depth: Int, regs: [String], gc: String?, outLen: Int
    }
    let source: [UInt8]
    var protos: [ObjectIdentifier: Int] = [:]
    var protoList: [Proto] = []
    var steps: [Step] = []
    var pendingGC: [String] = []
    public var limit = 3000
    public var dropped = 0

    public init(source: [UInt8]) { self.source = source }

    func protoIndex(_ p: Proto) -> Int {
        if let i = protos[ObjectIdentifier(p)] { return i }
        protoList.append(p)
        protos[ObjectIdentifier(p)] = protoList.count - 1
        return protoList.count - 1
    }

    public func step(vm: VM, co: Coroutine, frame: Int, pc: Int) {
        if steps.count >= limit { dropped += 1; return }
        let f = co.frames[frame]
        guard let cl = f.cl else { return }
        let p = cl.proto
        var regs: [String] = []
        for r in 0..<min(p.maxStack, 12) {
            regs.append(TraceRecorder.short(co.stack[f.base + r]))
        }
        let g = pendingGC.isEmpty ? nil : pendingGC.joined(separator: "; ")
        pendingGC = []
        steps.append(Step(proto: protoIndex(p), pc: pc, line: Int(p.lines[pc]), depth: co.frames.count,
                          regs: regs, gc: g, outLen: vm.outputBytes))
    }

    public func gcPhase(_ phase: String, live: Int, freed: Int) {
        pendingGC.append(phase == "done" ? "gc done: \(live) live, \(freed) freed" : "gc \(phase): \(live) objects")
    }

    static func short(_ v: Value) -> String {
        switch v {
        case .str(let s):
            let t = s.string
            return "\"" + (t.count > 14 ? String(t.prefix(13)) + "…" : t) + "\""
        case .table: return "table"
        case .lfn: return "function"
        case .nfn(let n): return "builtin " + n.name
        case .thread: return "thread"
        default: return String(decoding: rawToString(v), as: UTF8.self)
        }
    }

    static func esc(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if u.value < 32 { out += "\\u00" + (u.value < 16 ? "0" : "") + String(u.value, radix: 16) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    public func json(output: [UInt8]) -> String {
        var s = "{\"source\":\(TraceRecorder.esc(String(decoding: source, as: UTF8.self))),"
        s += "\"output\":\(TraceRecorder.esc(String(decoding: output, as: UTF8.self))),\"dropped\":\(dropped),\"protos\":["
        for (i, p) in protoList.enumerated() {
            if i > 0 { s += "," }
            s += "{\"name\":\(TraceRecorder.esc(p.name)),\"line\":\(p.lineDefined),\"code\":["
            for pc in 0..<p.code.count {
                if pc > 0 { s += "," }
                let (ops, comment) = Disassembler.operands(p, pc)
                s += "[\(TraceRecorder.esc("\(p.code[pc].op)")),\(TraceRecorder.esc(ops)),\(TraceRecorder.esc(comment)),\(p.lines[pc])]"
            }
            s += "],\"locals\":["
            s += p.locvars.filter { !$0.name.hasPrefix("(") }.map { "[\(TraceRecorder.esc($0.name)),\($0.reg),\($0.startPC),\($0.endPC)]" }.joined(separator: ",")
            s += "]}"
        }
        s += "],\"steps\":["
        for (i, st) in steps.enumerated() {
            if i > 0 { s += ",\n" }
            s += "[\(st.proto),\(st.pc),\(st.line),\(st.depth),[\(st.regs.map(TraceRecorder.esc).joined(separator: ","))],\(st.gc.map(TraceRecorder.esc) ?? "null"),\(st.outLen)]"
        }
        return s + "]}\n"
    }
}

extension VM {
    /// Sets the global `arg` table: arg[0] is the script, then its arguments.
    public func setArgs(script: [String]) {
        let t = newTable()
        for (i, a) in script.enumerated() { t.set(.int(Int64(i)), .string(a)) }
        globals.set(.string("arg"), .table(t))
    }
}
