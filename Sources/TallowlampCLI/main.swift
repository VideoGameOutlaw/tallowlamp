import Foundation
import Tallowlamp

/// Command line: run a script, start a REPL, list bytecode, or record a trace for the web page.
let usage = """
usage: tallowlamp [options] [script [args]]
  -e code       run 'code'
  -l            list bytecode of the script (luac -l style) instead of running it
  -i            enter the REPL after running the script
  --gc-stress   run a full garbage collection at every allocation safe point
  --trace FILE  record a JSON execution trace of the script into FILE
  -v            show version
  With no script, starts a REPL (reading from standard input).
"""

final class Output: @unchecked Sendable {
    var buf: [UInt8] = []
    /// Everything written, kept only while recording a trace.
    var recorded: [UInt8]?
    func write(_ b: [UInt8]) {
        buf += b
        recorded? += b
        if buf.count > 1 << 16 { flush() }
    }
    func flush() {
        if buf.isEmpty { return }
        writeAll(1, buf)
        buf.removeAll(keepingCapacity: true)
    }
}

/// Writes every byte to a file descriptor with POSIX write(2), retrying short writes and EINTR.
/// (Glibc declares stdout/stderr as mutable globals, which Swift 6 rejects as not concurrency-safe.)
func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
    bytes.withUnsafeBufferPointer { p in
        guard var base = p.baseAddress else { return }
        var left = p.count
        while left > 0 {
            let n = write(fd, base, left)
            if n > 0 { base += n; left -= n } else if n < 0 && errno == EINTR { continue } else { return }
        }
    }
}

func errWrite(_ s: String) {
    writeAll(2, Array(s.utf8))
}

func makeHost(_ out: Output) -> Tallowlamp.Host {
    let start = ProcessInfo.processInfo.systemUptime
    return Tallowlamp.Host(
        write: { out.write($0) },
        writeErr: { b in out.flush(); writeAll(2, b) },
        readLine: { out.flush(); return Swift.readLine(strippingNewline: true).map { Array($0.utf8) } },
        clock: { ProcessInfo.processInfo.systemUptime - start },
        time: { Int64(Date().timeIntervalSince1970) },
        env: { ProcessInfo.processInfo.environment[$0] })
}

func runMain() -> Int32 {
    var args = Array(CommandLine.arguments.dropFirst())
    var listOnly = false, stress = false, interactive = false
    var traceFile: String?
    var snippets: [String] = []
    while let a = args.first, a.hasPrefix("-"), a != "-" {
        args.removeFirst()
        switch a {
        case "-l": listOnly = true
        case "-i": interactive = true
        case "--gc-stress": stress = true
        case "--trace":
            guard !args.isEmpty else { errWrite(usage + "\n"); return 1 }
            traceFile = args.removeFirst()
        case "-e":
            guard !args.isEmpty else { errWrite(usage + "\n"); return 1 }
            snippets.append(args.removeFirst())
        case "-v", "--version": print("Tallowlamp 0.1 (Lua 5.4 in Swift)"); return 0
        case "-h", "--help": print(usage); return 0
        case "--": break
        default: errWrite("tallowlamp: unrecognized option '\(a)'\n" + usage + "\n"); return 1
        }
        if a == "--" { break }
    }
    let out = Output()
    defer { out.flush() }
    let vm = VM(host: makeHost(out))
    vm.gcStress = stress
    vm.gcGenerationalMode = true  // lua.c switches the collector to generational mode at startup

    func report(_ e: Error) -> Int32 {
        out.flush()
        if let x = e as? ExitRequest {
            if x.close { vm.close(); out.flush() }
            return x.code
        }
        if let t = e as? TracedError {
            let msg: String
            if case .str(let s) = t.error.value { msg = s.string }
            else { msg = "(error object is a \(t.error.value.typeName) value)" }
            errWrite("tallowlamp: \(msg)\n\(t.traceback)\n")
        } else if let le = e as? LuaError, case .str(let s) = le.value {
            errWrite("tallowlamp: \(s.string)\n")
        } else {
            errWrite("tallowlamp: \(e)\n")
        }
        return 1
    }

    for code in snippets {
        do { _ = try vm.run(try vm.load(Array(code.utf8), chunk: "=(command line)")) } catch { return report(error) }
    }

    if let script = args.first {
        let data: [UInt8]
        if script == "-" {
            var all: [UInt8] = []
            while let l = readLine(strippingNewline: false) { all += Array(l.utf8) }
            data = all
        } else {
            guard let d = FileManager.default.contents(atPath: script) else {
                errWrite("tallowlamp: cannot open \(script)\n"); return 1
            }
            data = [UInt8](d)
        }
        let chunk = script == "-" ? "=stdin" : "@" + script
        if listOnly {
            do { print(Disassembler.list(try vm.compile(data, chunk: chunk)), terminator: "") } catch { return report(error) }
            return 0
        }
        let argT = args.enumerated().map { ($0.offset, $0.element) }
        do {
            let fn = try vm.load(data, chunk: chunk)
            vm.setArgs(script: argT.map { $0.1 })
            var recorder: TraceRecorder?
            if traceFile != nil { recorder = TraceRecorder(source: data); vm.trace = recorder; out.recorded = [] }
            let result = Result { try vm.run(fn, args: args.dropFirst().map { Value.string($0) }) }
            vm.trace = nil
            if let r = recorder, let path = traceFile {
                out.flush()
                let json = r.json(output: out.recorded ?? [])
                FileManager.default.createFile(atPath: path, contents: Data(json.utf8))
            }
            if case .failure(let e) = result {
                if e is ExitRequest { return report(e) }
                // Like lua.c, close the state (running pending finalizers) after the error is reported.
                let code = report(e); vm.close(); return code
            }
            if let x = vm.exitRequested { return report(x) }
        } catch { return report(error) }
        if !interactive { vm.close(); return 0 }
    } else if !snippets.isEmpty && !interactive {
        vm.close()
        return 0
    }
    repl(vm, out)
    vm.close()
    return 0
}

func repl(_ vm: VM, _ out: Output) {
    print("Tallowlamp 0.1 (Lua 5.4 in Swift). Ctrl-D to exit.")
    while true {
        out.flush()
        errWrite("> ")
        guard var line = readLine() else { break }
        if line.hasPrefix("=") { line = "return " + line.dropFirst() }
        var fn = try? vm.load(Array(("return " + line).utf8), chunk: "=stdin")
        if fn == nil {
            do { fn = try vm.load(Array(line.utf8), chunk: "=stdin") } catch {
                if let le = error as? LuaError, case .str(let s) = le.value { errWrite(s.string + "\n") }
                continue
            }
        }
        do {
            let r = try vm.run(fn!)
            if !r.isEmpty {
                let parts = try r.map { String(decoding: try vm.tostring($0), as: UTF8.self) }
                out.write(Array((parts.joined(separator: "\t") + "\n").utf8))
            }
        } catch let t as TracedError {
            out.flush()
            if case .str(let s) = t.error.value { errWrite(s.string + "\n") } else { errWrite("error object is a \(t.error.value.typeName) value\n") }
        } catch let x as ExitRequest {
            out.flush(); exit(x.code)
        } catch {
            errWrite("\(error)\n")
        }
    }
}

// The interpreter recurses in Swift for metamethods and natives that call back into Lua: give it a big stack.
final class ExitBox: @unchecked Sendable { var code: Int32 = 0 }
let box = ExitBox()
let done = DispatchSemaphore(value: 0)
let thread = Thread {
    box.code = runMain()
    done.signal()
}
thread.stackSize = 512 << 20
thread.start()
done.wait()
exit(box.code)
