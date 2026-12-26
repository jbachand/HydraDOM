// GLSLLexer.swift
//
// WebGL (2026-10-22): the GLSL ES 1.00 / 3.00 front end, part 1 — tokens. The same lexer
// feeds the preprocessor (`GLSLPreprocessor`), which hands the parser a flat token list with
// line numbers (no re-lexing of the expanded text).
//
// Comments are removed here (a comment is whitespace, GLSL ES §3.4); backslash-newline is a
// line continuation in ES 3.00 and is accepted for 1.00 too (ANGLE does).

import Foundation

nonisolated enum GLSLTokenKind: Equatable {
    case identifier
    case intLiteral      // text = decimal / hex / octal, may end in u/U (ES 3.00)
    case floatLiteral
    case punct           // operators and punctuation, text holds the spelling
    case hash            // `#` at the start of a line (directive)
    case newline         // only produced in preprocessor mode
    case eof
}

nonisolated struct GLSLToken: CustomStringConvertible {
    var kind: GLSLTokenKind
    var text: String
    var line: Int
    /// A space or comment preceded the token (function-like macro detection: `#define f (x)`).
    var spaceBefore: Bool = false
    /// Macro names this token came out of (no re-expansion inside their own expansion).
    var hide: Set<String> = []

    var description: String { text }
    func isPunct(_ s: String) -> Bool { kind == .punct && text == s }
    func isIdent(_ s: String) -> Bool { kind == .identifier && text == s }
}

nonisolated struct GLSLLexer {
    private let bytes: [UInt8]
    private var i = 0
    private(set) var line = 1
    private var atLineStart = true

    init(_ source: String) { bytes = Array(source.utf8) }

    /// Every token of the source, with newline tokens (the preprocessor needs line structure).
    static func tokenize(_ source: String) -> (tokens: [GLSLToken], error: String?) {
        var lx = GLSLLexer(source)
        var out: [GLSLToken] = []
        out.reserveCapacity(source.utf8.count / 3)
        while true {
            switch lx.next() {
            case .success(let t):
                out.append(t)
                if t.kind == .eof { return (out, nil) }
            case .failure(let e):
                return (out, e.message)
            }
        }
    }

    struct LexError: Error { let message: String }

    private func peek(_ o: Int = 0) -> UInt8 { i + o < bytes.count ? bytes[i + o] : 0 }

    /// Skips spaces, comments and line continuations; stops at a newline.
    private mutating func skipSpace() -> Bool {
        var skipped = false
        while i < bytes.count {
            let c = bytes[i]
            if c == 32 || c == 9 || c == 11 || c == 12 || c == 13 { i += 1; skipped = true; continue }
            if c == 92 /* \ */ && (peek(1) == 10 || (peek(1) == 13 && peek(2) == 10)) {
                i += peek(1) == 13 ? 3 : 2
                line += 1
                skipped = true
                continue
            }
            if c == 47 /* / */ && peek(1) == 47 {
                while i < bytes.count && bytes[i] != 10 { i += 1 }
                skipped = true
                continue
            }
            if c == 47 && peek(1) == 42 /* * */ {
                i += 2
                while i < bytes.count && !(bytes[i] == 42 && peek(1) == 47) {
                    if bytes[i] == 10 { line += 1 }
                    i += 1
                }
                i = min(i + 2, bytes.count)
                skipped = true
                continue
            }
            break
        }
        return skipped
    }

    private static let threeCharPuncts: Set<String> = ["<<=", ">>="]
    private static let twoCharPuncts: Set<String> = ["++", "--", "<=", ">=", "==", "!=", "&&", "||", "^^", "<<", ">>",
                                                     "+=", "-=", "*=", "/=", "%=", "&=", "^=", "|=", "##"]

    mutating func next() -> Result<GLSLToken, LexError> {
        let space = skipSpace()
        guard i < bytes.count else { return .success(GLSLToken(kind: .eof, text: "", line: line)) }
        let c = bytes[i]
        let startLine = line
        if c == 10 {
            i += 1
            line += 1
            atLineStart = true
            return .success(GLSLToken(kind: .newline, text: "\n", line: startLine))
        }
        let lineStart = atLineStart
        atLineStart = false
        if c == 35 /* # */ {
            i += 1
            if peek() == 35 { i += 1; return .success(GLSLToken(kind: .punct, text: "##", line: startLine, spaceBefore: space)) }
            return .success(GLSLToken(kind: lineStart ? .hash : .punct, text: "#", line: startLine, spaceBefore: space))
        }
        if Self.isIdentStart(c) {
            let s = i
            while i < bytes.count && Self.isIdentChar(bytes[i]) { i += 1 }
            return .success(GLSLToken(kind: .identifier, text: String(decoding: bytes[s..<i], as: UTF8.self), line: startLine, spaceBefore: space))
        }
        if Self.isDigit(c) || (c == 46 && Self.isDigit(peek(1))) {
            return number(space: space)
        }
        // punctuation
        if i + 2 < bytes.count {
            let t3 = String(decoding: bytes[i..<i + 3], as: UTF8.self)
            if Self.threeCharPuncts.contains(t3) { i += 3; return .success(GLSLToken(kind: .punct, text: t3, line: startLine, spaceBefore: space)) }
        }
        if i + 1 < bytes.count {
            let t2 = String(decoding: bytes[i..<i + 2], as: UTF8.self)
            if Self.twoCharPuncts.contains(t2) { i += 2; return .success(GLSLToken(kind: .punct, text: t2, line: startLine, spaceBefore: space)) }
        }
        let singles: [UInt8] = Array("+-*/%<>=!~&|^?:;,.()[]{}".utf8)
        if singles.contains(c) {
            i += 1
            return .success(GLSLToken(kind: .punct, text: String(UnicodeScalar(c)), line: startLine, spaceBefore: space))
        }
        return .failure(LexError(message: "\(startLine): '\(String(UnicodeScalar(c)))' : invalid character"))
    }

    private mutating func number(space: Bool) -> Result<GLSLToken, LexError> {
        let s = i
        let startLine = line
        var isFloat = false
        if bytes[i] == 48 && (peek(1) == 120 || peek(1) == 88) {   // 0x
            i += 2
            while i < bytes.count && Self.isHex(bytes[i]) { i += 1 }
        } else {
            while i < bytes.count && Self.isDigit(bytes[i]) { i += 1 }
            if i < bytes.count && bytes[i] == 46 { isFloat = true; i += 1; while i < bytes.count && Self.isDigit(bytes[i]) { i += 1 } }
            if i < bytes.count && (bytes[i] == 101 || bytes[i] == 69) {
                let save = i
                i += 1
                if i < bytes.count && (bytes[i] == 43 || bytes[i] == 45) { i += 1 }
                if i < bytes.count && Self.isDigit(bytes[i]) {
                    isFloat = true
                    while i < bytes.count && Self.isDigit(bytes[i]) { i += 1 }
                } else {
                    i = save
                }
            }
        }
        if i < bytes.count {
            if isFloat && (bytes[i] == 102 || bytes[i] == 70) { i += 1 }          // 1.0f (ES 3.00)
            else if !isFloat && (bytes[i] == 117 || bytes[i] == 85) { i += 1 }    // 1u
        }
        if i < bytes.count && Self.isIdentChar(bytes[i]) {
            while i < bytes.count && Self.isIdentChar(bytes[i]) { i += 1 }
            return .failure(LexError(message: "\(startLine): '\(String(decoding: bytes[s..<i], as: UTF8.self))' : invalid number"))
        }
        return .success(GLSLToken(kind: isFloat ? .floatLiteral : .intLiteral, text: String(decoding: bytes[s..<i], as: UTF8.self),
                                  line: startLine, spaceBefore: space))
    }

    static func isIdentStart(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
    static func isIdentChar(_ c: UInt8) -> Bool { isIdentStart(c) || isDigit(c) }
    static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    static func isHex(_ c: UInt8) -> Bool { isDigit(c) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102) }

    /// Value of an int literal token (decimal, 0x hex, 0 octal; `u` suffix dropped). Nil when it
    /// does not fit 32 bits (GLSL ES 3.00 §4.1.3: an error).
    static func intValue(_ text: String) -> (value: UInt32, unsigned: Bool)? {
        var t = Substring(text)
        var unsigned = false
        if t.hasSuffix("u") || t.hasSuffix("U") { unsigned = true; t = t.dropLast() }
        var v: UInt64
        if t.hasPrefix("0x") || t.hasPrefix("0X") {
            guard let x = UInt64(t.dropFirst(2), radix: 16) else { return nil }
            v = x
        } else if t.count > 1 && t.hasPrefix("0") {
            guard let x = UInt64(t.dropFirst(), radix: 8) else { return nil }
            v = x
        } else {
            guard let x = UInt64(t) else { return nil }
            v = x
        }
        guard v <= 0xFFFF_FFFF else { return nil }
        return (UInt32(v), unsigned)
    }

    static func floatValue(_ text: String) -> Double {
        var t = text
        if t.hasSuffix("f") || t.hasSuffix("F") { t.removeLast() }
        return Double(t) ?? 0
    }
}
