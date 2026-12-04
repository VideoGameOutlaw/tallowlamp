/// A local variable declaration. Names are resolved by the parser, so every use points at its declaration.
final class VarDecl {
    let name: String
    let attrib: Attrib
    let funcDepth: Int
    /// Set by the parser when a nested function refers to this local.
    var captured = false
    // Filled in by the compiler.
    var reg = -1
    weak var owner: FuncState?
    init(name: String, attrib: Attrib, funcDepth: Int) { self.name = name; self.attrib = attrib; self.funcDepth = funcDepth }
}

enum Attrib { case none, const, close }

enum BinOp: String {
    case add = "+", sub = "-", mul = "*", div = "/", mod = "%", pow = "^", idiv = "//"
    case band = "&", bor = "|", bxor = "~", shl = "<<", shr = ">>", concat = ".."
    case eq = "==", ne = "~=", lt = "<", le = "<=", gt = ">", ge = ">=", and, or
}

enum UnOp { case neg, not, len, bnot }

indirect enum Expr {
    case nil_, true_, false_, vararg
    case int(Int64)
    case num(Double)
    case str([UInt8])
    case local(VarDecl)
    /// A free name: `_ENV.name`. `env` is the `_ENV` in scope, or nil for the chunk's implicit one.
    case global(String, env: VarDecl?)
    case index(Expr, Expr, line: Int)
    case call(Expr, [Expr], line: Int)
    case method(Expr, String, [Expr], line: Int)
    case function(FuncBody)
    case bin(BinOp, Expr, Expr, line: Int)
    case un(UnOp, Expr, line: Int)
    case table([TableItem], line: Int)
    case paren(Expr)

    var isMulti: Bool {
        switch self {
        case .call, .method, .vararg: return true
        default: return false
        }
    }
}

enum TableItem {
    case positional(Expr)
    case keyed(Expr, Expr)
}

final class FuncBody {
    var params: [VarDecl] = []
    var isVararg = false
    var block = Block()
    var line = 0
    var endLine = 0
    var name = ""
}

final class Block {
    var stats: [Stat] = []
    /// Locals declared directly in this block.
    var decls: [VarDecl] = []
    /// True when leaving the block must close upvalues or to-be-closed variables.
    var needsClose: Bool { decls.contains { $0.captured || $0.attrib == .close } }
}

struct Stat {
    var kind: StatKind
    var line: Int
}

indirect enum StatKind {
    case local([VarDecl], [Expr])
    case assign([Expr], [Expr])
    case call(Expr)
    case doBlock(Block)
    case whileLoop(Expr, Block)
    case repeatLoop(Block, Expr)
    case ifStat([(Expr, Block)], Block?)
    case numFor(VarDecl, Expr, Expr, Expr?, Block)
    case genFor([VarDecl], [Expr], Block)
    case function(Expr, FuncBody)
    case localFunction(VarDecl, FuncBody)
    case returnStat([Expr])
    case breakStat
    case gotoStat(String)
    case label(String)
}
