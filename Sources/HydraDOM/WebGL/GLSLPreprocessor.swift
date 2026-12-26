// GLSLPreprocessor.swift
//
// WebGL (2026-10-22): the GLSL ES preprocessor (GLSL ES 1.00 §3.4, 3.00 §3.4): `#version`,
// object- and function-like macros (with `##` pasting), `#if/#ifdef/#ifndef/#elif/#else/#endif`
// with `defined`, `#undef`, `#error`, `#pragma` (ignored), `#extension`, `#line`. Predefined
// macros: GL_ES, __VERSION__, __LINE__, __FILE__, GL_FRAGMENT_PRECISION_HIGH and one macro per
// supported extension. The output is the parser's token list (no newlines, no directives).

import Foundation

nonisolated struct GLSLPreprocessed {
    var tokens: [GLSLToken] = []
    /// 100 or 300.
    var version = 100
    /// `#extension name : behavior` (lowercased behaviour), in source order.
    var extensions: [String: String] = [:]
    var errors: [String] = []
}

nonisolated struct GLSLPreprocessor {

    struct Macro {
        var params: [String]?          // nil = object-like
        var body: [GLSLToken]
        var predefined = false
    }

    private var macros: [String: Macro] = [:]
    private var out = GLSLPreprocessed()
    /// Extensions the context supports (their `GL_<name>` macros are predefined).
    private let supportedExtensions: Set<String>
    private let isFragment: Bool

    init(supportedExtensions: Set<String>, isFragment: Bool) {
        self.supportedExtensions = supportedExtensions
        self.isFragment = isFragment
    }

    static func run(_ source: String, supportedExtensions: Set<String>, isFragment: Bool) -> GLSLPreprocessed {
        var pp = GLSLPreprocessor(supportedExtensions: supportedExtensions, isFragment: isFragment)
        return pp.process(source)
    }

    private mutating func error(_ line: Int, _ msg: String) {
        out.errors.append("ERROR: 0:\(line): \(msg)")
    }

    mutating func process(_ source: String) -> GLSLPreprocessed {
        let (tokens, lexError) = GLSLLexer.tokenize(source)
        if let lexError { out.errors.append("ERROR: 0:" + lexError) }

        // Split into lines.
        var lines: [[GLSLToken]] = []
        var cur: [GLSLToken] = []
        for t in tokens {
            if t.kind == .newline || t.kind == .eof {
                lines.append(cur)
                cur = []
                if t.kind == .eof { break }
            } else {
                cur.append(t)
            }
        }

        // #version must be the first directive, before any other token (§3.3).
        var sawToken = false
        for l in lines {
            guard let first = l.first else { continue }
            if first.kind == .hash, l.count >= 3, l[1].isIdent("version") {
                if !sawToken, l[2].kind == .intLiteral, l[2].text == "300", l.count >= 4, l[3].isIdent("es") {
                    out.version = 300
                } else if !sawToken, l[2].kind == .intLiteral, l[2].text == "100" {
                    out.version = 100
                } else if sawToken {
                    error(first.line, "'#version' : #version directive must occur before anything else, except for comments and white space")
                } else {
                    error(first.line, "'#version' : version number not supported")
                }
            }
            sawToken = true
            break
        }

        define("GL_ES", "1")
        define("__VERSION__", String(out.version))
        define("GL_FRAGMENT_PRECISION_HIGH", "1")
        for e in supportedExtensions { define("GL_" + e, "1") }

        // Conditional stack: (taking, anyTaken, sawElse).
        var stack: [(taking: Bool, anyTaken: Bool, sawElse: Bool)] = []
        func active() -> Bool { stack.allSatisfy { $0.taking } }

        var pending: [GLSLToken] = []   // text lines collected for expansion (macro args may span lines)
        var sawFirstLine = false
        var lineIndex = 0
        while lineIndex < lines.count {
            let l = lines[lineIndex]
            lineIndex += 1
            guard let first = l.first else { continue }
            if first.kind != .hash {
                if active() { pending.append(contentsOf: l) }
                sawFirstLine = true
                continue
            }
            // A directive: expand what came before it first (macros defined below must not apply).
            if !pending.isEmpty { expand(pending, into: &out.tokens); pending.removeAll() }
            let line = first.line
            guard l.count > 1 else { sawFirstLine = true; continue }   // null directive
            let name = l[1].text
            let rest = Array(l.dropFirst(2))
            switch name {
            case "if", "ifdef", "ifndef":
                if !active() { stack.append((false, true, false)); break }
                var v = false
                if name == "if" { v = evalCondition(rest, line: line) }
                else {
                    guard let id = rest.first, id.kind == .identifier else { error(line, "'#\(name)' : missing macro name"); stack.append((false, true, false)); break }
                    v = macros[id.text] != nil
                    if name == "ifndef" { v = !v }
                }
                stack.append((v, v, false))
            case "elif":
                guard !stack.isEmpty else { error(line, "'#elif' : #elif without #if"); break }
                var top = stack.removeLast()
                if top.sawElse { error(line, "'#elif' : #elif after #else") }
                if top.anyTaken || !active() { top.taking = false }
                else { let v = evalCondition(rest, line: line); top.taking = v; top.anyTaken = v }
                stack.append(top)
            case "else":
                guard !stack.isEmpty else { error(line, "'#else' : #else without #if"); break }
                var top = stack.removeLast()
                if top.sawElse { error(line, "'#else' : #else after #else") }
                top.sawElse = true
                top.taking = !top.anyTaken
                top.anyTaken = true
                stack.append(top)
            case "endif":
                if stack.isEmpty { error(line, "'#endif' : #endif without #if") } else { stack.removeLast() }
            default:
                guard active() else { break }
                switch name {
                case "define": defineDirective(rest, line: line)
                case "undef":
                    if let id = rest.first, id.kind == .identifier {
                        if macros[id.text]?.predefined == true || id.text.hasPrefix("GL_") {
                            error(line, "'\(id.text)' : can't undefine predefined macro")
                        } else {
                            macros[id.text] = nil
                        }
                    }
                case "error":
                    error(line, "'#error' : " + rest.map { $0.text }.joined(separator: " "))
                case "pragma":
                    break
                case "extension":
                    // #extension name : behavior
                    if rest.count >= 3, rest[0].kind == .identifier, rest[1].isPunct(":"), rest[2].kind == .identifier {
                        let ext = rest[0].text, behavior = rest[2].text
                        if ext != "all", !supportedExtensions.contains(ext), behavior == "require" {
                            error(line, "'\(ext)' : extension is not supported")
                        }
                        out.extensions[ext] = behavior
                        if sawFirstLine, out.version == 300 {
                            // ES 3.00 allows #extension anywhere before use; nothing to check.
                        }
                    } else {
                        error(line, "'#extension' : invalid extension directive")
                    }
                case "version":
                    if sawFirstLine { error(line, "'#version' : #version directive must occur before anything else, except for comments and white space") }
                case "line":
                    break
                default:
                    error(line, "'#\(name)' : invalid directive name")
                }
            }
            sawFirstLine = true
        }
        if !pending.isEmpty { expand(pending, into: &out.tokens) }
        if !stack.isEmpty { error(lines.count, "'#endif' : missing #endif") }
        out.tokens.append(GLSLToken(kind: .eof, text: "", line: lines.count))
        return out
    }

    private mutating func define(_ name: String, _ value: String) {
        let (toks, _) = GLSLLexer.tokenize(value)
        macros[name] = Macro(params: nil, body: toks.filter { $0.kind != .eof && $0.kind != .newline }, predefined: true)
    }

    private mutating func defineDirective(_ rest: [GLSLToken], line: Int) {
        guard let id = rest.first, id.kind == .identifier else { error(line, "'#define' : invalid macro name"); return }
        let name = id.text
        if name.hasPrefix("GL_") || name.contains("__") && name.hasPrefix("__") {
            if macros[name]?.predefined == true || name.hasPrefix("GL_") {
                error(line, "'\(name)' : macro names beginning with \"GL_\" can't be defined")
                return
            }
        }
        var body = Array(rest.dropFirst())
        var params: [String]?
        if let open = body.first, open.isPunct("("), !open.spaceBefore {
            var ps: [String] = []
            var j = 1
            var ok = false
            while j < body.count {
                let t = body[j]
                if t.isPunct(")") { ok = true; j += 1; break }
                if t.kind == .identifier { ps.append(t.text) }
                else if !t.isPunct(",") { break }
                j += 1
            }
            guard ok else { error(line, "'#define' : invalid macro parameter list"); return }
            params = ps
            body = Array(body[j...])
        }
        if let old = macros[name], old.predefined {
            error(line, "'\(name)' : predefined macros can not be redefined")
            return
        }
        macros[name] = Macro(params: params, body: body)
    }

    // MARK: Expansion

    /// Expands `input` (macro replacement, C-style with hide sets) into `output`.
    private func expand(_ input: [GLSLToken], into output: inout [GLSLToken]) {
        var stack = Array(input.reversed())   // pop from the end
        var guardCount = 0
        while let t = stack.popLast() {
            guardCount += 1
            if guardCount > 2_000_000 { output.append(t); continue }   // runaway expansion
            guard t.kind == .identifier, !t.hide.contains(t.text) else { output.append(t); continue }
            if t.text == "__LINE__" { output.append(GLSLToken(kind: .intLiteral, text: String(t.line), line: t.line)); continue }
            if t.text == "__FILE__" { output.append(GLSLToken(kind: .intLiteral, text: "0", line: t.line)); continue }
            guard let m = macros[t.text] else { output.append(t); continue }
            var hide = t.hide
            hide.insert(t.text)
            if let params = m.params {
                // Function-like: needs '(' next.
                guard let next = stack.last, next.isPunct("(") else { output.append(t); continue }
                stack.removeLast()
                var args: [[GLSLToken]] = [[]]
                var depth = 0
                var closed = false
                while let a = stack.popLast() {
                    if a.isPunct("(") { depth += 1 }
                    else if a.isPunct(")") {
                        if depth == 0 { closed = true; break }
                        depth -= 1
                    } else if a.isPunct(","), depth == 0 {
                        args.append([])
                        continue
                    }
                    args[args.count - 1].append(a)
                }
                if !closed { output.append(t); continue }
                if params.isEmpty && args.count == 1 && args[0].isEmpty { args = [] }
                guard args.count == params.count else {
                    // Mismatched arguments: leave it alone (the parser reports what follows).
                    output.append(t)
                    continue
                }
                // Arguments are fully macro-expanded before substitution (unless next to ##).
                var expandedArgs: [[GLSLToken]] = []
                for a in args { var e: [GLSLToken] = []; expand(a, into: &e); expandedArgs.append(e) }
                var body: [GLSLToken] = []
                var k = 0
                while k < m.body.count {
                    let b = m.body[k]
                    let pasteNext = k + 1 < m.body.count && m.body[k + 1].isPunct("##")
                    let pastePrev = k > 0 && m.body[k - 1].isPunct("##")
                    if b.kind == .identifier, let pi = params.firstIndex(of: b.text) {
                        body.append(contentsOf: (pasteNext || pastePrev) ? args[pi] : expandedArgs[pi])
                    } else {
                        body.append(b)
                    }
                    k += 1
                }
                body = paste(body)
                for var r in body.reversed() {
                    r.line = t.line
                    r.hide.formUnion(hide)
                    stack.append(r)
                }
            } else {
                var body = paste(m.body)
                for i in body.indices { body[i].line = t.line; body[i].hide.formUnion(hide) }
                stack.append(contentsOf: body.reversed())
            }
        }
    }

    /// `a ## b` → one token.
    private func paste(_ toks: [GLSLToken]) -> [GLSLToken] {
        guard toks.contains(where: { $0.isPunct("##") }) else { return toks }
        var out: [GLSLToken] = []
        var k = 0
        while k < toks.count {
            if toks[k].isPunct("##"), var left = out.popLast(), k + 1 < toks.count {
                let joined = left.text + toks[k + 1].text
                let (lexed, _) = GLSLLexer.tokenize(joined)
                let real = lexed.filter { $0.kind != .eof && $0.kind != .newline }
                if real.count == 1 { left = real[0]; left.line = toks[k + 1].line } else { left.text = joined }
                out.append(left)
                k += 2
                continue
            }
            out.append(toks[k])
            k += 1
        }
        return out
    }

    // MARK: #if expressions

    private mutating func evalCondition(_ toks: [GLSLToken], line: Int) -> Bool {
        // `defined X` / `defined(X)` first, then macro expansion.
        var pre: [GLSLToken] = []
        var k = 0
        while k < toks.count {
            let t = toks[k]
            if t.isIdent("defined") {
                var name: String?
                if k + 1 < toks.count, toks[k + 1].kind == .identifier { name = toks[k + 1].text; k += 2 }
                else if k + 3 < toks.count, toks[k + 1].isPunct("("), toks[k + 2].kind == .identifier, toks[k + 3].isPunct(")") {
                    name = toks[k + 2].text; k += 4
                } else { error(line, "'defined' : invalid use"); return false }
                pre.append(GLSLToken(kind: .intLiteral, text: macros[name!] != nil ? "1" : "0", line: line))
                continue
            }
            pre.append(t)
            k += 1
        }
        var expanded: [GLSLToken] = []
        expand(pre, into: &expanded)
        var p = CondParser(toks: expanded)
        let v = p.parseOr()
        if let e = p.error ?? (p.pos < expanded.count ? "unexpected token '\(expanded[p.pos].text)'" : nil) {
            error(line, "'#if' : " + e)
            return false
        }
        return v != 0
    }

    private struct CondParser {
        let toks: [GLSLToken]
        var pos = 0
        var error: String?
        init(toks: [GLSLToken]) { self.toks = toks }

        mutating func peekText() -> String? { pos < toks.count && toks[pos].kind == .punct ? toks[pos].text : nil }

        mutating func parseOr() -> Int64 {
            var l = parseAnd()
            while peekText() == "||" { pos += 1; let r = parseAnd(); l = (l != 0 || r != 0) ? 1 : 0 }
            return l
        }
        mutating func parseAnd() -> Int64 {
            var l = parseBin(0)
            while peekText() == "&&" { pos += 1; let r = parseBin(0); l = (l != 0 && r != 0) ? 1 : 0 }
            return l
        }
        static let levels: [[String]] = [["|"], ["^"], ["&"], ["==", "!="], ["<", ">", "<=", ">="], ["<<", ">>"], ["+", "-"], ["*", "/", "%"]]
        mutating func parseBin(_ level: Int) -> Int64 {
            if level >= Self.levels.count { return parseUnary() }
            var l = parseBin(level + 1)
            while let op = peekText(), Self.levels[level].contains(op) {
                pos += 1
                let r = parseBin(level + 1)
                switch op {
                case "|": l = l | r
                case "^": l = l ^ r
                case "&": l = l & r
                case "==": l = l == r ? 1 : 0
                case "!=": l = l != r ? 1 : 0
                case "<": l = l < r ? 1 : 0
                case ">": l = l > r ? 1 : 0
                case "<=": l = l <= r ? 1 : 0
                case ">=": l = l >= r ? 1 : 0
                case "<<": l = l << (r & 63)
                case ">>": l = l >> (r & 63)
                case "+": l = l &+ r
                case "-": l = l &- r
                case "*": l = l &* r
                case "/": if r == 0 { error = error ?? "division by zero"; l = 0 } else { l = l / r }
                case "%": if r == 0 { error = error ?? "division by zero"; l = 0 } else { l = l % r }
                default: break
                }
            }
            return l
        }
        mutating func parseUnary() -> Int64 {
            guard pos < toks.count else { error = error ?? "unexpected end of expression"; return 0 }
            let t = toks[pos]
            if t.kind == .punct {
                switch t.text {
                case "+": pos += 1; return parseUnary()
                case "-": pos += 1; return -parseUnary()
                case "~": pos += 1; return ~parseUnary()
                case "!": pos += 1; return parseUnary() == 0 ? 1 : 0
                case "(":
                    pos += 1
                    let v = parseOr()
                    if peekText() == ")" { pos += 1 } else { error = error ?? "missing ')'" }
                    return v
                default: break
                }
            }
            if t.kind == .intLiteral {
                pos += 1
                return Int64(GLSLLexer.intValue(t.text)?.value ?? 0)
            }
            if t.kind == .identifier {
                // An undefined identifier left after expansion (ANGLE: an error).
                error = error ?? "'\(t.text)' : unexpected token after conditional expression"
                pos += 1
                return 0
            }
            error = error ?? "unexpected token '\(t.text)'"
            pos += 1
            return 0
        }
    }
}
