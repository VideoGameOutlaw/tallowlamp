/// Recursive-descent parser for Lua 5.4 producing an AST with names already resolved to declarations.
struct Parser {
    var lx: Lexer
    var tok: Token
    var ahead: Token?
    /// Scopes: one array of blocks per function, innermost last.
    var scopes: [[[VarDecl]]] = []
    /// Nesting of statements and subexpressions, bounded like Lua's C stack (LUAI_MAXCCALLS = 200) so a
    /// deeply nested chunk is a load error instead of a native stack overflow.
    var level = 0

    mutating func enterLevel() throws {
        level += 1
        if level > 195 { throw SyntaxError(message: "C stack overflow") }
    }

    init(source: [UInt8], chunk: String) throws {
        lx = Lexer(source, chunk: chunk)
        tok = Token(tok: .eof, line: 1)
        tok = try lx.next()
    }

    // MARK: token helpers

    mutating func advance() throws {
        if let a = ahead { tok = a; ahead = nil } else { tok = try lx.next() }
    }
    mutating func peekNext() throws -> Token {
        if ahead == nil { ahead = try lx.next() }
        return ahead!
    }
    func isOp(_ o: String) -> Bool { if case .op(let x) = tok.tok, x == o { return true }; return false }
    func isKw(_ k: String) -> Bool { if case .kw(let x) = tok.tok, x == k { return true }; return false }

    func tokenText(_ t: Tok) -> String {
        switch t {
        case .eof: return "<eof>"
        case .name(let n): return "'\(n)'"
        case .str(let s): return "'\(String(decoding: s, as: UTF8.self))'"
        case .int(let i): return "'\(i)'"
        case .num(let d): return "'\(String(decoding: numberToString(.num(d)), as: UTF8.self))'"
        case .kw(let k): return "'\(k)'"
        case .op(let o): return "'\(o)'"
        }
    }
    func err(_ msg: String) -> SyntaxError {
        SyntaxError(message: "\(lx.chunk):\(tok.line): \(msg) near \(tokenText(tok.tok))")
    }
    mutating func expectOp(_ o: String) throws {
        guard isOp(o) else { throw err("'\(o)' expected") }
        try advance()
    }
    mutating func expectKw(_ k: String, opening: String? = nil, line: Int = 0) throws {
        guard isKw(k) else {
            if let o = opening, line != tok.line { throw err("'\(k)' expected (to close '\(o)' at line \(line))") }
            throw err("'\(k)' expected")
        }
        try advance()
    }
    mutating func name() throws -> String {
        guard case .name(let n) = tok.tok else { throw err("<name> expected") }
        try advance()
        return n
    }

    // MARK: scopes

    var depth: Int { scopes.count - 1 }
    mutating func declare(_ d: VarDecl) { scopes[scopes.count - 1][scopes[scopes.count - 1].count - 1].append(d) }

    mutating func resolve(_ n: String) -> VarDecl? {
        for f in stride(from: scopes.count - 1, through: 0, by: -1) {
            for b in scopes[f].reversed() {
                if let d = b.last(where: { $0.name == n }) {
                    if d.funcDepth < depth { d.captured = true }
                    return d
                }
            }
        }
        return nil
    }

    mutating func nameExpr(_ n: String) -> Expr {
        if let d = resolve(n) { return .local(d) }
        return .global(n, env: resolve("_ENV"))
    }

    // MARK: chunk and blocks

    mutating func chunk() throws -> FuncBody {
        let fb = FuncBody()
        fb.isVararg = true
        fb.name = "main chunk"
        scopes.append([[]])
        fb.block = try block(fresh: false)
        guard case .eof = tok.tok else { throw err("'<eof>' expected") }
        scopes.removeLast()
        return fb
    }

    func blockFollow(withUntil: Bool) -> Bool {
        switch tok.tok {
        case .eof: return true
        case .kw(let k): return k == "else" || k == "elseif" || k == "end" || (withUntil && k == "until")
        default: return false
        }
    }

    /// Parses statements into a new block. `fresh` opens a new scope (false for the function's top block,
    /// whose scope already holds the parameters).
    mutating func block(fresh: Bool = true, keepScope: Bool = false) throws -> Block {
        if fresh { scopes[scopes.count - 1].append([]) }
        let b = Block()
        while !blockFollow(withUntil: true) {
            if isKw("return") {
                let line = tok.line
                try advance()
                var es: [Expr] = []
                if !blockFollow(withUntil: true) && !isOp(";") { es = try exprList() }
                if isOp(";") { try advance() }
                b.stats.append(Stat(kind: .returnStat(es), line: line))
                guard blockFollow(withUntil: true) else { throw err("'<eof>' expected") }
                break
            }
            if let s = try statement() { b.stats.append(s) }
        }
        b.decls = scopes[scopes.count - 1].last!
        if fresh && !keepScope { scopes[scopes.count - 1].removeLast() }
        return b
    }

    mutating func statement() throws -> Stat? {
        try enterLevel()
        defer { level -= 1 }
        let line = tok.line
        switch tok.tok {
        case .op(";"): try advance(); return nil
        case .op("::"):
            try advance()
            let n = try name()
            try expectOp("::")
            return Stat(kind: .label(n), line: line)
        case .kw("break"): try advance(); return Stat(kind: .breakStat, line: line)
        case .kw("goto"):
            try advance()
            return Stat(kind: .gotoStat(try name()), line: line)
        case .kw("do"):
            try advance()
            let b = try block()
            try expectKw("end", opening: "do", line: line)
            return Stat(kind: .doBlock(b), line: line)
        case .kw("while"):
            try advance()
            let c = try expr()
            try expectKw("do")
            let b = try block()
            try expectKw("end", opening: "while", line: line)
            return Stat(kind: .whileLoop(c, b), line: line)
        case .kw("repeat"):
            try advance()
            let b = try block(keepScope: true)  // the condition sees the body's locals
            try expectKw("until", opening: "repeat", line: line)
            let c = try expr()
            scopes[scopes.count - 1].removeLast()
            return Stat(kind: .repeatLoop(b, c), line: line)
        case .kw("if"):
            var arms: [(Expr, Block)] = []
            var els: Block?
            try advance()
            let c = try expr()
            try expectKw("then")
            arms.append((c, try block()))
            while true {
                if isKw("elseif") {
                    try advance()
                    let c2 = try expr()
                    try expectKw("then")
                    arms.append((c2, try block()))
                } else if isKw("else") {
                    try advance()
                    els = try block()
                    try expectKw("end", opening: "if", line: line)
                    break
                } else {
                    try expectKw("end", opening: "if", line: line)
                    break
                }
            }
            return Stat(kind: .ifStat(arms, els), line: line)
        case .kw("for"):
            try advance()
            let n1 = try name()
            if isOp("=") {
                try advance()
                let a = try expr()
                try expectOp(",")
                let b = try expr()
                var c: Expr?
                if isOp(",") { try advance(); c = try expr() }
                try expectKw("do")
                scopes[scopes.count - 1].append([])
                let v = VarDecl(name: n1, attrib: .none, funcDepth: depth)
                declare(v)
                let body = try block()
                body.decls.insert(v, at: 0)
                scopes[scopes.count - 1].removeLast()
                try expectKw("end", opening: "for", line: line)
                return Stat(kind: .numFor(v, a, b, c, body), line: line)
            }
            var names = [n1]
            while isOp(",") { try advance(); names.append(try name()) }
            guard isKw("in") else { throw err("'=' or 'in' expected") }
            try advance()
            let es = try exprList()
            try expectKw("do")
            scopes[scopes.count - 1].append([])
            let vs = names.map { VarDecl(name: $0, attrib: .none, funcDepth: depth) }
            for v in vs { declare(v) }
            let body = try block()
            body.decls.insert(contentsOf: vs, at: 0)
            scopes[scopes.count - 1].removeLast()
            try expectKw("end", opening: "for", line: line)
            return Stat(kind: .genFor(vs, es, body), line: line)
        case .kw("function"):
            try advance()
            var n = try name()
            var target = nameExpr(n)
            var full = n
            var isMethod = false
            while isOp(".") || isOp(":") {
                let colon = isOp(":")
                try advance()
                n = try name()
                full += (colon ? ":" : ".") + n
                target = .index(target, .str(Array(n.utf8)), line: line)
                if colon { isMethod = true; break }
            }
            let f = try funcBody(isMethod: isMethod, line: line)
            f.name = full
            return Stat(kind: .function(target, f), line: line)
        case .kw("local"):
            try advance()
            if isKw("function") {
                try advance()
                let n = try name()
                let v = VarDecl(name: n, attrib: .none, funcDepth: depth)
                declare(v)  // visible inside its own body, for recursion
                let f = try funcBody(isMethod: false, line: line)
                f.name = n
                return Stat(kind: .localFunction(v, f), line: line)
            }
            var vs: [VarDecl] = []
            repeat {
                if !vs.isEmpty { try advance() }
                let n = try name()
                var at = Attrib.none
                if isOp("<") {
                    try advance()
                    let a = try name()
                    switch a {
                    case "const": at = .const
                    case "close": at = .close
                    default: throw SyntaxError(message: "\(lx.chunk):\(tok.line): unknown attribute '\(a)'")
                    }
                    try expectOp(">")
                }
                vs.append(VarDecl(name: n, attrib: at, funcDepth: depth))
            } while isOp(",")
            if vs.filter({ $0.attrib == .close }).count > 1 {
                throw err("multiple to-be-closed variables in local list")
            }
            var es: [Expr] = []
            if isOp("=") { try advance(); es = try exprList() }
            for v in vs { declare(v) }  // declared after the initialisers are parsed
            return Stat(kind: .local(vs, es), line: line)
        default:
            let e = try suffixedExpr()
            if isOp("=") || isOp(",") {
                var targets = [e]
                while isOp(",") { try advance(); targets.append(try suffixedExpr()) }
                try expectOp("=")
                let es = try exprList()
                for t in targets {
                    switch t {
                    case .local(let d):
                        if d.attrib != .none {
                            throw SyntaxError(message: "\(lx.chunk):\(line): attempt to assign to const variable '\(d.name)'")
                        }
                    case .global, .index: break
                    default: throw err("syntax error")
                    }
                }
                return Stat(kind: .assign(targets, es), line: line)
            }
            switch e {
            case .call, .method: return Stat(kind: .call(e), line: line)
            default: throw err("syntax error")
            }
        }
    }

    mutating func funcBody(isMethod: Bool, line: Int) throws -> FuncBody {
        let f = FuncBody()
        f.line = line
        scopes.append([[]])
        if isMethod { let s = VarDecl(name: "self", attrib: .none, funcDepth: depth); f.params.append(s); declare(s) }
        try expectOp("(")
        if !isOp(")") {
            repeat {
                if isOp(",") { try advance() }
                if isOp("...") { try advance(); f.isVararg = true; break }
                let p = VarDecl(name: try name(), attrib: .none, funcDepth: depth)
                f.params.append(p)
                declare(p)
            } while isOp(",")
        }
        try expectOp(")")
        varargStack.append(f.isVararg)
        f.block = try block(fresh: false)
        varargStack.removeLast()
        f.endLine = tok.line
        try expectKw("end", opening: "function", line: line)
        scopes.removeLast()
        return f
    }

    // MARK: expressions

    mutating func exprList() throws -> [Expr] {
        var es = [try expr()]
        while isOp(",") { try advance(); es.append(try expr()) }
        return es
    }

    mutating func primaryExpr() throws -> Expr {
        switch tok.tok {
        case .name(let n):
            try advance()
            return nameExpr(n)
        case .op("("):
            let line = tok.line
            try advance()
            let e = try expr()
            if !isOp(")") {
                if line != tok.line { throw err("')' expected (to close '(' at line \(line))") }
                throw err("')' expected")
            }
            try advance()
            return .paren(e)
        default:
            throw err("unexpected symbol")
        }
    }

    mutating func suffixedExpr() throws -> Expr {
        var e = try primaryExpr()
        while true {
            let line = tok.line
            switch tok.tok {
            case .op("."):
                try advance()
                e = .index(e, .str(Array(try name().utf8)), line: line)
            case .op("["):
                try advance()
                let k = try expr()
                try expectOp("]")
                e = .index(e, k, line: line)
            case .op(":"):
                try advance()
                let n = try name()
                e = .method(e, n, try callArgs(), line: line)
            case .op("("), .op("{"), .str:
                e = .call(e, try callArgs(), line: line)
            default:
                return e
            }
        }
    }

    mutating func callArgs() throws -> [Expr] {
        switch tok.tok {
        case .str(let s): try advance(); return [.str(s)]
        case .op("{"): return [try tableCons()]
        case .op("("):
            let line = tok.line
            try advance()
            if isOp(")") { try advance(); return [] }
            let es = try exprList()
            if !isOp(")") {
                if line != tok.line { throw err("')' expected (to close '(' at line \(line))") }
                throw err("')' expected")
            }
            try advance()
            return es
        default: throw err("function arguments expected")
        }
    }

    mutating func tableCons() throws -> Expr {
        let line = tok.line
        try expectOp("{")
        var items: [TableItem] = []
        while !isOp("}") {
            if isOp("[") {
                try advance()
                let k = try expr()
                try expectOp("]")
                try expectOp("=")
                items.append(.keyed(k, try expr()))
            } else if case .name(let n) = tok.tok, case .op("=") = try peekNext().tok {
                try advance(); try advance()
                items.append(.keyed(.str(Array(n.utf8)), try expr()))
            } else {
                items.append(.positional(try expr()))
            }
            if isOp(",") || isOp(";") { try advance() } else { break }
        }
        if !isOp("}") {
            if line != tok.line { throw err("'}' expected (to close '{' at line \(line))") }
            throw err("'}' expected")
        }
        try advance()
        return .table(items, line: line)
    }

    mutating func simpleExpr() throws -> Expr {
        switch tok.tok {
        case .num(let d): try advance(); return .num(d)
        case .int(let i): try advance(); return .int(i)
        case .str(let s): try advance(); return .str(s)
        case .kw("nil"): try advance(); return .nil_
        case .kw("true"): try advance(); return .true_
        case .kw("false"): try advance(); return .false_
        case .op("..."):
            guard scopesAllowVararg else { throw err("cannot use '...' outside a vararg function") }
            try advance(); return .vararg
        case .op("{"): return try tableCons()
        case .kw("function"):
            let line = tok.line
            try advance()
            let f = try funcBody(isMethod: false, line: line)
            f.name = "anonymous"
            return .function(f)
        default: return try suffixedExpr()
        }
    }

    /// Whether each enclosing function accepts '...'.
    var varargStack: [Bool] = [true]
    var scopesAllowVararg: Bool { varargStack.last ?? true }

    static let binPrec: [String: (Int, Int, BinOp)] = [
        "or": (1, 1, .or), "and": (2, 2, .and),
        "<": (3, 3, .lt), ">": (3, 3, .gt), "<=": (3, 3, .le), ">=": (3, 3, .ge), "~=": (3, 3, .ne), "==": (3, 3, .eq),
        "|": (4, 4, .bor), "~": (5, 5, .bxor), "&": (6, 6, .band), "<<": (7, 7, .shl), ">>": (7, 7, .shr),
        "..": (9, 8, .concat), "+": (10, 10, .add), "-": (10, 10, .sub),
        "*": (11, 11, .mul), "/": (11, 11, .div), "//": (11, 11, .idiv), "%": (11, 11, .mod),
        "^": (14, 13, .pow),
    ]

    func currentBinOp() -> (Int, Int, BinOp)? {
        switch tok.tok {
        case .op(let o): return Parser.binPrec[o]
        case .kw(let k) where k == "and" || k == "or": return Parser.binPrec[k]
        default: return nil
        }
    }

    mutating func expr(limit: Int = 0) throws -> Expr {
        try enterLevel()
        defer { level -= 1 }
        var e: Expr
        let line = tok.line
        if isKw("not") || isOp("-") || isOp("#") || isOp("~") {
            let op: UnOp = isKw("not") ? .not : isOp("-") ? .neg : isOp("#") ? .len : .bnot
            try advance()
            let operand = try expr(limit: 12)
            e = .un(op, operand, line: line)
            // Fold negative numeric literals so they become constants.
            if op == .neg {
                if case .int(let i) = operand { e = .int(0 &- i) }
                else if case .num(let d) = operand { e = .num(-d) }
            }
        } else {
            e = try simpleExpr()
        }
        while let (l, r, op) = currentBinOp(), l > limit {
            let opLine = tok.line
            try advance()
            let rhs = try expr(limit: r)
            e = .bin(op, e, rhs, line: opLine)
        }
        return e
    }
}
