/// Runtime objects: closures, upvalues, native functions, coroutines and error types.

public final class Upval {
    var value: Value = .nil
    var idx: Int
    /// Non-nil while the upvalue is open: it then aliases `co.stack[idx]`.
    var co: Coroutine?
    init(co: Coroutine, idx: Int) { self.co = co; self.idx = idx }
    init(closed v: Value) { value = v; idx = -1 }
    @inline(__always) var get: Value { if let c = co { return c.stack[idx] }; return value }
    @inline(__always) func set(_ v: Value) { if let c = co { c.stack[idx] = v } else { value = v } }
}

public final class LuaClosure: GCObject {
    let proto: Proto
    var upvals: [Upval]
    init(proto: Proto, upvals: [Upval]) { self.proto = proto; self.upvals = upvals }
}

public typealias NativeFn = (VM, [Value]) throws -> [Value]

public final class NativeFunction: GCObject {
    enum Kind { case normal, pcall, xpcall }
    let name: String
    let fn: NativeFn
    let kind: Kind
    /// Values the function keeps alive, traced by the collector (Lua's C-closure upvalues).
    var upvalues: [Value]
    init(name: String, kind: Kind = .normal, upvalues: [Value] = [], fn: @escaping NativeFn) {
        self.name = name; self.fn = fn; self.kind = kind; self.upvalues = upvalues
    }
}

public enum CoStatus: String { case running, suspended, normal, dead }

/// One activation record. Native functions get no frame, except a marker for natively called `pcall`.
struct Frame {
    var cl: LuaClosure?
    var funcIdx: Int
    var base: Int
    var pc = 0
    var nresults: Int
    var nextra = 0
    var protected = false
    var prefixTrue = false
    var handler: Value = .nil
    var tail = false
    /// Called from a native function (pcall, table.sort, tostring...): for `error` levels, the native
    /// caller counts as one level, like a C function in Lua.
    var fromC = false
}

public final class Coroutine: GCObject {
    var stack: UnsafeMutablePointer<Value>
    var size: Int
    var top = 0
    var frames: [Frame] = []
    var openUpvals: [Upval] = []
    var tbc: [Int] = []
    var status: CoStatus = .suspended
    var nny = 0
    var pending: (dest: Int, wanted: Int, prefixTrue: Bool)?
    var fn: Value
    var started = false
    var resumer: Coroutine?
    /// Error object of a coroutine that died with an error (used by coroutine.close).
    var deathError: Value?

    init(fn: Value, size: Int = 64) {
        self.fn = fn
        self.size = size
        stack = .allocate(capacity: size)
        stack.initialize(repeating: .nil, count: size)
    }
    deinit {
        stack.deinitialize(count: size)
        stack.deallocate()
    }

    static let maxSize = 1_000_000

    /// Makes sure slots [0, n) exist. Invalidates any cached `stack` pointer.
    @inline(__always) func ensure(_ n: Int) throws {
        if n > size { try grow(n) }
    }
    func grow(_ n: Int) throws {
        if n > Coroutine.maxSize { throw RuntimeErr("stack overflow") }
        var ns = size * 2
        while ns < n { ns *= 2 }
        ns = min(max(ns, n), Coroutine.maxSize + 64)
        let nb = UnsafeMutablePointer<Value>.allocate(capacity: ns)
        nb.moveInitialize(from: stack, count: size)
        (nb + size).initialize(repeating: .nil, count: ns - size)
        stack.deallocate()
        stack = nb
        size = ns
    }

    func findUpval(_ idx: Int) -> Upval {
        var i = openUpvals.count - 1
        while i >= 0 {
            let u = openUpvals[i]
            if u.idx == idx { return u }
            if u.idx < idx { break }
            i -= 1
        }
        let u = Upval(co: self, idx: idx)
        openUpvals.insert(u, at: i + 1)
        return u
    }

    func closeUpvals(_ level: Int) {
        while let u = openUpvals.last, u.idx >= level {
            u.value = stack[u.idx]
            u.co = nil
            openUpvals.removeLast()
        }
    }

    func clearForSweep() {
        for i in 0..<size { stack[i] = .nil }
        frames = []; openUpvals = []; tbc = []; fn = .nil; resumer = nil; deathError = nil
    }
}

/// An error carrying a Lua value (already positioned, if it is a string with position).
public struct LuaError: Error, @unchecked Sendable {
    public var value: Value
    var handled = false
    public init(_ v: Value) { value = v }
}

/// An error message that still needs the position ("chunk:line:") of the Lua code that caused it.
public struct RuntimeErr: Error, @unchecked Sendable {
    public var msg: String
    /// Type errors from VM operations can name the variable involved ("(global 'x')").
    var varInfo = false
    /// Raised by the VM itself (luaG_runerror), not by a library (luaL_error): when it happens inside a
    /// native function there is no Lua position to report, as in Lua.
    var vmError = false
    init(_ m: String, varInfo: Bool = false, vm: Bool = false) { msg = m; self.varInfo = varInfo; vmError = vm || varInfo }
}

/// Thrown by `coroutine.yield` to unwind the Swift stack back to `resume`.
struct LuaYield: Error, @unchecked Sendable { var values: [Value] }

/// Event names used for metamethods.
enum MM {
    static let index = LuaString("__index"), newindex = LuaString("__newindex"), call = LuaString("__call")
    static let add = LuaString("__add"), sub = LuaString("__sub"), mul = LuaString("__mul"), div = LuaString("__div")
    static let mod = LuaString("__mod"), pow = LuaString("__pow"), unm = LuaString("__unm"), idiv = LuaString("__idiv")
    static let band = LuaString("__band"), bor = LuaString("__bor"), bxor = LuaString("__bxor")
    static let shl = LuaString("__shl"), shr = LuaString("__shr"), bnot = LuaString("__bnot")
    static let concat = LuaString("__concat"), len = LuaString("__len"), eq = LuaString("__eq")
    static let lt = LuaString("__lt"), le = LuaString("__le"), close = LuaString("__close"), gc = LuaString("__gc")
    static let mode = LuaString("__mode"), name = LuaString("__name"), tostring = LuaString("__tostring")
    static let metatable = LuaString("__metatable"), pairs = LuaString("__pairs")
}
