/// A Lua table with an array part (keys 1...n) and an insertion-ordered hash part.
///
/// The hash part keeps keys and values in parallel arrays plus an index dictionary, so traversal order is
/// deterministic. Assigning nil to a hash key leaves a tombstone (the key stays, the value is nil): `next`
/// can still find the key, which is what makes clearing or updating fields during traversal safe.
/// Tombstones are compacted only when a new key is inserted, which Lua forbids during traversal anyway.
public final class LuaTable: GCObject {
    var arr: [Value] = []
    var hkeys: [Value] = []
    var hvals: [Value] = []
    var hindex: [Value: Int] = [:]
    var tombstones = 0
    public var meta: LuaTable?
    /// Weak mode from `__mode`, cached by the collector each cycle.
    var weakKeys = false, weakValues = false

    init(narr: Int = 0, nhash: Int = 0) {
        super.init()
        if narr > 0 { arr = [Value](repeating: .nil, count: narr) }
        if nhash > 0 { hindex.reserveCapacity(nhash); hkeys.reserveCapacity(nhash); hvals.reserveCapacity(nhash) }
    }

    var hashCount: Int { hkeys.count - tombstones }

    @inline(__always) public func get(_ key: Value) -> Value {
        switch key {
        case .int(let i): return getInt(i)
        case .str: break
        case .num(let d): if let i = exactInt(d) { return getInt(i) }
        case .nil: return .nil
        default: break
        }
        if let ix = hindex[key] { return hvals[ix] }
        return .nil
    }

    @inline(__always) public func getInt(_ i: Int64) -> Value {
        if i >= 1 && i <= Int64(arr.count) { return arr[Int(i - 1)] }
        if hkeys.isEmpty { return .nil }
        if let ix = hindex[.int(i)] { return hvals[ix] }
        return .nil
    }

    @inline(__always) public func getStr(_ s: LuaString) -> Value {
        if hkeys.isEmpty { return .nil }
        if let ix = hindex[.str(s)] { return hvals[ix] }
        return .nil
    }

    /// Raw set. The caller has already rejected nil and NaN keys.
    public func set(_ key: Value, _ val: Value) {
        let k = key.normalizedKey
        if case .int(let i) = k { setInt(i, val); return }
        setHash(k, val)
    }

    public func setInt(_ i: Int64, _ val: Value) {
        let n = Int64(arr.count)
        if i >= 1 && i <= n { arr[Int(i - 1)] = val; return }
        if i == n + 1 && !hindexHasLive(.int(i)) {
            if val.isNil { return }
            arr.append(val)
            migrate()
            return
        }
        setHash(.int(i), val)
    }

    private func hindexHasLive(_ k: Value) -> Bool {
        if hkeys.isEmpty { return false }
        if let ix = hindex[k] { return !hvals[ix].isNil }
        return false
    }

    /// Moves keys n+1, n+2, ... from the hash part into the array part after an append.
    private func migrate() {
        if hkeys.isEmpty { return }
        while true {
            let k = Value.int(Int64(arr.count + 1))
            guard let ix = hindex[k], !hvals[ix].isNil else { return }
            arr.append(hvals[ix])
            hvals[ix] = .nil
            tombstones += 1
        }
    }

    func setHash(_ k: Value, _ val: Value) {
        if let ix = hindex[k] {
            let wasNil = hvals[ix].isNil
            hvals[ix] = val
            if wasNil && !val.isNil { tombstones -= 1 } else if !wasNil && val.isNil { tombstones += 1 }
            return
        }
        if val.isNil { return }
        if tombstones > 8 && tombstones * 2 > hkeys.count { compact() }
        hindex[k] = hkeys.count
        hkeys.append(k)
        hvals.append(val)
    }

    func compact() {
        var nk: [Value] = [], nv: [Value] = []
        nk.reserveCapacity(hkeys.count - tombstones); nv.reserveCapacity(hkeys.count - tombstones)
        hindex.removeAll(keepingCapacity: true)
        for i in 0..<hkeys.count where !hvals[i].isNil {
            hindex[hkeys[i]] = nk.count
            nk.append(hkeys[i]); nv.append(hvals[i])
        }
        hkeys = nk; hvals = nv; tombstones = 0
    }

    /// The border Lua 5.4 would report for sequences; for tables with holes, a valid border found by
    /// binary search in the array part (the same search `luaH_getn` uses).
    public func length() -> Int64 {
        let n = arr.count
        if n > 0 && arr[n - 1].isNil {
            var i = 0, j = n
            while j - i > 1 {
                let m = (i + j) / 2
                if arr[m - 1].isNil { j = m } else { i = m }
            }
            return Int64(i)
        }
        // Key n+1 always lives in the array part when present (see migrate), so n is a border.
        return Int64(n)
    }

    /// `next`: array part in index order, then hash part in insertion order. Nil result means the end.
    public func next(_ key: Value) -> (Value, Value)?? {
        var start = 0
        let k = key.normalizedKey
        switch k {
        case .nil: start = 0
        case .int(let i) where i >= 1 && i <= Int64(arr.count): start = Int(i)
        default:
            guard let ix = hindex[k] else { return .none }  // invalid key
            return .some(nextHash(from: ix + 1))
        }
        var i = start
        while i < arr.count {
            if !arr[i].isNil { return .some((.int(Int64(i + 1)), arr[i])) }
            i += 1
        }
        return .some(nextHash(from: 0))
    }

    private func nextHash(from: Int) -> (Value, Value)? {
        var j = from
        while j < hkeys.count {
            if !hvals[j].isNil { return (hkeys[j], hvals[j]) }
            j += 1
        }
        return nil
    }

    /// Drops every reference so ARC can free whatever this table kept alive (used by the sweeper).
    func clearForSweep() {
        arr = []; hkeys = []; hvals = []; hindex = [:]; tombstones = 0; meta = nil
    }
}
