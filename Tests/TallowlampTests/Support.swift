import Foundation
@testable import Tallowlamp

/// Runs work on a thread with a large stack (the interpreter recurses for metamethods and natives).
func onBigStack(_ work: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    let t = Thread { work(); done.signal() }
    t.stackSize = 256 << 20
    t.start()
    done.wait()
}

final class Box: @unchecked Sendable { var out = ""; var error: String? }

/// Runs a Lua chunk and returns what it printed (or the error message).
func run(_ code: String, stress: Bool = false) -> (out: String, error: String?) {
    let box = Box()
    onBigStack {
        var bytes: [UInt8] = []
        let vm = VM(host: Host(write: { bytes += $0 }))
        vm.gcStress = stress
        do {
            _ = try vm.run(try vm.load(Array(code.utf8), chunk: "=test"))
        } catch let e as TracedError {
            if case .str(let s) = e.error.value { box.error = s.string } else { box.error = "non-string error" }
        } catch let e as LuaError {
            if case .str(let s) = e.value { box.error = s.string } else { box.error = "non-string error" }
        } catch { box.error = "\(error)" }
        box.out = String(decoding: bytes, as: UTF8.self)
    }
    return (box.out, box.error)
}

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func readRepoFile(_ rel: String) -> String? {
    try? String(contentsOf: repoRoot.appendingPathComponent(rel), encoding: .utf8)
}

func conformanceNames() -> [String] {
    let dir = repoRoot.appendingPathComponent("conformance")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return files.filter { $0.hasSuffix(".lua") }.map { String($0.dropLast(4)) }.sorted()
}

/// Runs a conformance file the way the reference saw it (chunk "@name.lua", arg[0] = "name.lua").
func runConformance(_ name: String, stress: Bool) -> (out: String, error: String?) {
    let src = readRepoFile("conformance/\(name).lua") ?? ""
    let box = Box()
    onBigStack {
        var bytes: [UInt8] = []
        let vm = VM(host: Host(write: { bytes += $0 }))
        vm.gcStress = stress
        vm.setArgs(script: [name + ".lua"])
        vm.gcGenerationalMode = true  // as the reference's lua.c does at startup
        do { _ = try vm.run(try vm.load(Array(src.utf8), chunk: "@" + name + ".lua")) } catch { box.error = "\(error)" }
        box.out = String(decoding: bytes, as: UTF8.self)
    }
    return (box.out, box.error)
}
