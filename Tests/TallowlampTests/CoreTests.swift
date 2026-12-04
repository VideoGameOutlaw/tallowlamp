import Testing
@testable import Tallowlamp

@Suite struct NumberTests {
    @Test func percentFourteenG() {
        let cases: [(Double, String)] = [
            (0.1, "0.1"), (1.0 / 3.0, "0.33333333333333"), (1e15, "1e+15"), (123456789012345.0, "1.2345678901234e+14"),
            (2.5, "2.5"), (100, "100"), (1e-5, "1e-05"), (5e-324, "4.9406564584125e-324"), (-0.0, "-0"),
            (9007199254740993, "9.007199254741e+15"), (0.000123456, "0.000123456"), (1e100, "1e+100"),
        ]
        for (x, s) in cases { #expect(String(decoding: formatG(x, precision: 14, upper: false, alt: false), as: UTF8.self) == s) }
    }
    @Test func tostringAddsPointZero() {
        #expect(String(decoding: numberToString(.num(3)), as: UTF8.self) == "3.0")
        #expect(String(decoding: numberToString(.num(-0.0)), as: UTF8.self) == "-0.0")
        #expect(String(decoding: numberToString(.num(.infinity)), as: UTF8.self) == "inf")
        #expect(String(decoding: numberToString(.int(.min)), as: UTF8.self) == "-9223372036854775808")
    }
    @Test func roundingIsHalfEvenOnExactValue() {
        #expect(String(decoding: formatF(0.5, precision: 0, alt: false), as: UTF8.self) == "0")
        #expect(String(decoding: formatF(2.5, precision: 0, alt: false), as: UTF8.self) == "2")
        #expect(String(decoding: formatF(2.675, precision: 2, alt: false), as: UTF8.self) == "2.67")  // 2.67499999...
        #expect(String(decoding: formatE(12345.678, precision: 2, upper: false, alt: false), as: UTF8.self) == "1.23e+04")
        #expect(String(decoding: formatA(1.5, precision: nil, upper: false), as: UTF8.self) == "0x1.8p+0")
    }
    @Test func stringToNumber() {
        #expect(str2number(Array("0x10".utf8)).map { rawEquals($0, .int(16)) } == true)
        #expect(str2number(Array("0xffffffffffffffff".utf8)).map { rawEquals($0, .int(-1)) } == true)
        if case .num(let d)? = str2number(Array("9223372036854775808".utf8)) { #expect(d == 9223372036854775808.0) } else { Issue.record("expected float") }
        #expect(str2number(Array(" 12 ".utf8)).map { rawEquals($0, .int(12)) } == true)
        #expect(str2number(Array("1e".utf8)) == nil)
        #expect(str2number(Array("inf".utf8)) == nil)
        if case .num(let d)? = str2number(Array("0x1.8p1".utf8)) { #expect(d == 3.0) } else { Issue.record("expected float") }
    }
    @Test func exactIntFloatComparisons() {
        #expect(intLtFloat(Int64.max, 9223372036854775808.0))
        #expect(!intEqFloat(Int64.max, 9223372036854775808.0))
        #expect(intLeFloat(9007199254740993, 9007199254740994.0))
        #expect(!intLtFloat(9007199254740993, 9007199254740992.0))
        #expect(floatLtInt(-9223372036854775808.0 - 4096, .min))
    }
}

@Suite struct TableTests {
    @Test func borderOfSequences() {
        let t = LuaTable()
        for i in 1...100 { t.setInt(Int64(i), .int(Int64(i))) }
        #expect(t.length() == 100)
        t.setInt(100, .nil)
        #expect(t.length() == 99)
        t.setInt(101, .int(1))
        // With a hole any border is valid Lua: 99 (t[99] set, t[100] nil) or 101.
        let n = t.length()
        #expect(n == 99 || n == 101)
        #expect(!t.getInt(n).isNil && t.getInt(n + 1).isNil)
    }
    @Test func hashKeysMigrateIntoArray() {
        let t = LuaTable()
        t.setInt(3, .int(3)); t.setInt(2, .int(2)); t.setInt(1, .int(1))
        #expect(t.length() == 3)
        #expect(t.arr.count == 3)
    }
    @Test func nextToleratesClearingDuringTraversal() {
        let t = LuaTable()
        for i in 0..<50 { t.set(.string("k\(i)"), .int(Int64(i))) }
        var k = Value.nil
        var seen = 0
        while case .some(.some(let (key, _))) = t.next(k) {
            seen += 1
            t.set(key, .nil)
            k = key
        }
        #expect(seen == 50)
        #expect(t.hashCount == 0)
    }
    @Test func floatKeysNormalise() {
        let t = LuaTable()
        t.set(.num(2.0), .string("two"))
        #expect(rawEquals(t.get(.int(2)), .string("two")))
    }
}

@Suite struct InterpreterTests {
    @Test func basics() {
        let r = run("local t = {} for i = 1, 5 do t[i] = i * i end print(#t, t[5], 7 // 2, 7 / 2, 2^10, 'a' .. 1)")
        #expect(r.error == nil)
        #expect(r.out == "5\t25\t3\t3.5\t1024.0\ta1\n")
    }
    @Test func errorsCarryPositionAndVariableName() {
        let r = run("local x\nprint(x.y)")
        #expect(r.error == "test:2: attempt to index a nil value (local 'x')")
        let g = run("undefinedFunction()")
        #expect(g.error == "test:1: attempt to call a nil value (global 'undefinedFunction')")
    }
    @Test func coroutineYieldAcrossPcall() {
        let r = run("""
        local co = coroutine.create(function() local ok, v = pcall(function() return coroutine.yield(1) + 1 end) return ok, v end)
        print(coroutine.resume(co)) print(coroutine.resume(co, 41))
        """)
        #expect(r.out == "true\t1\ntrue\ttrue\t42\n")
    }
    @Test func randomMatchesReferenceSequence() {
        // First values after math.randomseed(42), as printed by Lua 5.4.7.
        let r = run("math.randomseed(42) local t = {} for i = 1, 5 do t[i] = math.random(1, 100) end print(table.concat(t, ' '))")
        let expected = readRepoFile("conformance/stdlib.expected") ?? ""
        #expect(!r.out.isEmpty && expected.contains(r.out))
    }
    @Test func exitInsideCoroutineEndsTheProgram() {
        // os.exit in a coroutine used to come back to the resumer as an ordinary "exit" error.
        for code in ["print(coroutine.resume(coroutine.create(function() os.exit(7) end)))",
                     "print(pcall(coroutine.wrap(function() os.exit(7) end)))"] {
            let r = run(code + " print('after')")
            #expect(r.out == "")
            #expect(r.error?.contains("ExitRequest(code: 7") == true)
        }
    }
    @Test func deeplyNestedSourceIsALoadError() {
        // A million nested parentheses or table constructors used to overflow the native stack in the parser.
        let r = run("""
        print(load('return ' .. string.rep('(', 1000000) .. '1' .. string.rep(')', 1000000)))
        print(load('return ' .. string.rep('{', 1000000) .. string.rep('}', 1000000)))
        print(load('return ' .. string.rep('(', 150) .. '1' .. string.rep(')', 150))())
        """)
        #expect(r.out == "nil\tC stack overflow\nnil\tC stack overflow\n1\n")
    }
    @Test func deepRecursionReportsStackOverflow() {
        let r = run("local function f() return 1 + f() end print(pcall(f))")
        #expect(r.out.hasPrefix("false\ttest:1: stack overflow"))
    }
}

@Suite struct CollectorTests {
    @Test func cyclesAreReclaimed() {
        let box = Box()
        onBigStack {
            let vm = VM(host: Host(write: { _ in }))
            let before = vm.heapObjectCount
            _ = try? vm.run(try vm.load(Array("for i = 1, 2000 do local a = {} local b = {a = a} a.b = b end".utf8), chunk: "=t"))
            vm.collectGarbage()
            box.out = "\(vm.heapObjectCount - before)"
        }
        #expect(Int(box.out)! < 50)
    }
    @Test func stressModeKeepsLiveData() {
        let code = "local keep = {} for i = 1, 300 do keep[i] = {v = i, f = function() return i end} end local s = 0 for i = 1, 300 do s = s + keep[i].v + keep[i].f() end print(s)"
        #expect(run(code, stress: true).out == "90300\n")
    }
    @Test func closeRunsPendingFinalizersNewestFirst() {
        // lua_close semantics: objects still alive (or never collected) are finalized when the state closes.
        let box = Box()
        onBigStack {
            var bytes: [UInt8] = []
            let vm = VM(host: Host(write: { bytes += $0 }))
            let code = "setmetatable({}, {__gc = function() print('first') end}) KEEP = setmetatable({}, {__gc = function() print('second') end}) print('end')"
            _ = try? vm.run(try vm.load(Array(code.utf8), chunk: "=t"))
            vm.close()
            vm.close()
            box.out = String(decoding: bytes, as: UTF8.self)
        }
        #expect(box.out == "end\nsecond\nfirst\n")
    }
    @Test func finalizersRunOnce() {
        let r = run("local n = 0 do setmetatable({}, {__gc = function() n = n + 1 end}) end collectgarbage() collectgarbage() print(n)")
        #expect(r.out == "1\n")
    }
}

@Suite struct DisassemblerTests {
    @Test func listsInstructionsLikeLuac() throws {
        let p = try Compiler.compile(source: Array("local x = 1 print(x + 2)".utf8), chunk: "t.lua")
        let text = Disassembler.list(p)
        #expect(text.contains("main <t.lua:0,0>"))
        #expect(text.contains("GETTABUP"))
        #expect(text.contains("ADDI"))
        #expect(text.contains("_ENV \"print\""))
    }
}
