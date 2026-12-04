/// Opcodes, named and shaped after the Lua 5.4 virtual machine (lopcodes.h). Differences: arithmetic
/// opcodes call metamethods themselves instead of falling through to an MMBIN instruction, and there is no
/// VARARGPREP (vararg adjustment happens in the call sequence).
public enum Op: UInt8, CaseIterable, Sendable {
    case MOVE, LOADI, LOADF, LOADK, LOADFALSE, LFALSESKIP, LOADTRUE, LOADNIL
    case GETUPVAL, SETUPVAL, GETTABUP, GETTABLE, GETI, GETFIELD
    case SETTABUP, SETTABLE, SETI, SETFIELD, NEWTABLE, SELF
    case ADDI, ADDK, SUBK, MULK, MODK, POWK, DIVK, IDIVK, BANDK, BORK, BXORK
    case ADD, SUB, MUL, MOD, POW, DIV, IDIV, BAND, BOR, BXOR, SHL, SHR
    case UNM, BNOT, NOT, LEN, CONCAT, CLOSE, TBC, JMP
    case EQ, LT, LE, EQK, EQI, LTI, LEI, GTI, GEI, TEST, TESTSET
    case CALL, TAILCALL, RETURN, RETURN0, RETURN1
    case FORLOOP, FORPREP, TFORPREP, TFORCALL, TFORLOOP, SETLIST, CLOSURE, VARARG
}

/// One instruction. Fields are kept unpacked: `b` doubles as Bx/sBx/sJ for the formats that use it.
public struct Instr: Sendable {
    public var op: Op
    public var k: Bool
    public var a: Int32
    public var b: Int32
    public var c: Int32
    init(_ op: Op, _ a: Int, _ b: Int = 0, _ c: Int = 0, k: Bool = false) {
        self.op = op; self.a = Int32(a); self.b = Int32(b); self.c = Int32(c); self.k = k
    }
}

public struct UpvalDesc: Sendable {
    public var name: String
    public var inStack: Bool
    public var index: Int
}

public struct LocVar: Sendable {
    public var name: String
    public var startPC: Int
    public var endPC: Int
    public var reg: Int
}

/// A compiled function prototype.
public final class Proto: @unchecked Sendable {
    public var code: [Instr] = []
    public var lines: [Int32] = []
    public var k: [Value] = []
    public var protos: [Proto] = []
    public var upvals: [UpvalDesc] = []
    public var locvars: [LocVar] = []
    public var numParams = 0
    public var isVararg = false
    public var maxStack = 2
    public var source = "?"
    public var lineDefined = 0
    public var lastLineDefined = 0
    public var name = ""
}
