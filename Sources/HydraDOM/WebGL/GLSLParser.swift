// GLSLParser.swift
//
// WebGL (2026-10-22): GLSL ES 1.00 / 3.00 parser + type checker, one pass (declare-before-use,
// as the language requires; ANGLE's design). It builds the typed tree in `GLSLTypes.swift`,
// resolves every identifier to its variable / function / built-in, folds constant expressions
// (array sizes, `const` values, case labels) and records static use (globals and functions each
// function body touches) for the program's active uniform / attribute lists.
//
// What it does not do (yet): the ES 1.00 Appendix A restrictions on loops and indexing (we accept
// more than WebGL requires), `invariant` checking across stages.

import Foundation

nonisolated struct GLSLCompileError: Error {
    let line: Int
    let message: String
    var log: String { "ERROR: 0:\(line): \(message)" }
}

nonisolated final class GLSLParser {

    // MARK: Inputs

    private var toks: [GLSLToken]
    private var pos = 0
    let ast: GLSLShaderAST
    private let stage: GLSLShaderStage
    private let version: Int
    private var extensions: [String: String]
    private let limits: WebGLShaderLimits

    // MARK: Scopes

    private enum Symbol {
        case variable(GLSLVariable)
        case functions([GLSLFunction])
        case type(GLSLStruct)
        case blockInstance(GLSLInterfaceBlock)
    }
    private var scopes: [[String: Symbol]] = [[:]]
    private var serial = 0
    private var currentFunction: GLSLFunction?
    private var loopDepth = 0
    private var switchDepth = 0
    private var defaultBlockRowMajor = false

    init(tokens: [GLSLToken], stage: GLSLShaderStage, version: Int, extensions: [String: String], limits: WebGLShaderLimits) {
        self.toks = tokens
        self.stage = stage
        self.version = version
        self.extensions = extensions
        self.limits = limits
        ast = GLSLShaderAST(stage: stage, version: version)
        ast.extensions = extensions
        declareBuiltins()
    }

    /// Preprocesses, parses and checks one shader.
    static func compile(_ source: String, stage: GLSLShaderStage, supportedExtensions: Set<String>,
                        limits: WebGLShaderLimits, webgl2: Bool) -> (ast: GLSLShaderAST?, log: String) {
        let pp = GLSLPreprocessor.run(source, supportedExtensions: supportedExtensions, isFragment: stage == .fragment)
        if !pp.errors.isEmpty { return (nil, pp.errors.joined(separator: "\n") + "\n") }
        if pp.version == 300 && !webgl2 {
            return (nil, "ERROR: 0:1: '300' : client/version number not supported\n")
        }
        let p = GLSLParser(tokens: pp.tokens, stage: stage, version: pp.version, extensions: pp.extensions, limits: limits)
        do {
            try p.parseTranslationUnit()
            guard p.ast.main != nil else {
                return (nil, "ERROR: 0:\(pp.tokens.last?.line ?? 0): '' : Missing main()\n")
            }
            return (p.ast, "")
        } catch let e as GLSLCompileError {
            return (nil, e.log + "\n")
        } catch {
            return (nil, "ERROR: 0:0: internal error\n")
        }
    }

    private func nextSerial() -> Int { serial += 1; return serial }

    private func declareBuiltins() {
        func v(_ name: String, _ t: GLSLType, _ s: GLSLStorage) {
            let x = GLSLVariable(name: name, type: t, storage: s, serial: nextSerial())
            x.isBuiltin = true
            scopes[0][name] = .variable(x)
        }
        let es3 = version == 300
        if stage == .vertex {
            v("gl_Position", .vec(4), .varyingOut)
            v("gl_PointSize", .float, .varyingOut)
            if es3 { v("gl_VertexID", .int, .varyingIn); v("gl_InstanceID", .int, .varyingIn) }
        } else {
            v("gl_FragCoord", .vec(4), .varyingIn)
            v("gl_FrontFacing", .bool, .varyingIn)
            v("gl_PointCoord", .vec(2), .varyingIn)
            if es3 {
                v("gl_FragDepth", .float, .fragOut)
            } else {
                v("gl_FragColor", .vec(4), .fragOut)
                let drawBuffers = extEnabled("EXT_draw_buffers") ? limits.maxDrawBuffers : 1
                v("gl_FragData", GLSLType(.vector(.float, 4), arraySize: drawBuffers), .fragOut)
                if extEnabled("EXT_frag_depth") { v("gl_FragDepthEXT", .float, .fragOut) }
            }
        }
        let maxDB = (version == 300 || extEnabled("EXT_draw_buffers")) ? limits.maxDrawBuffers : 1
        for (name, value) in GLSLBuiltins.constants(version: version, maxDrawBuffers: maxDB, limits: limits) {
            let x = GLSLVariable(name: name, type: .int, storage: .const, serial: nextSerial())
            x.isBuiltin = true
            x.constValue = GLSLConstant(type: .int, values: [Double(value)])
            scopes[0][name] = .variable(x)
        }
        // gl_DepthRange (uniform struct).
        let dr = GLSLStruct(name: "gl_DepthRangeParameters", fields: [("near", .float), ("far", .float), ("diff", .float)], serial: nextSerial())
        let x = GLSLVariable(name: "gl_DepthRange", type: GLSLType(.structure(dr)), storage: .uniform, serial: nextSerial())
        x.isBuiltin = true
        scopes[0]["gl_DepthRange"] = .variable(x)
    }

    private func extEnabled(_ name: String) -> Bool {
        guard let b = extensions[name] ?? extensions["all"] else { return false }
        return b == "enable" || b == "require" || b == "warn"
    }

    // MARK: Token access

    private var cur: GLSLToken { toks[pos] }
    private func peek(_ k: Int = 1) -> GLSLToken { pos + k < toks.count ? toks[pos + k] : toks[toks.count - 1] }
    private func advance() -> GLSLToken { let t = toks[pos]; if pos < toks.count - 1 { pos += 1 }; return t }
    private func accept(_ p: String) -> Bool { if cur.isPunct(p) { pos += 1; return true }; return false }
    private func acceptIdent(_ s: String) -> Bool { if cur.isIdent(s) { pos += 1; return true }; return false }
    private func expect(_ p: String) throws {
        guard accept(p) else { throw err("'\(cur.text.isEmpty ? "end of file" : cur.text)' : syntax error, expected '\(p)'") }
    }
    private func err(_ msg: String, line: Int? = nil) -> GLSLCompileError { GLSLCompileError(line: line ?? cur.line, message: msg) }
    private func expectIdentifier() throws -> GLSLToken {
        guard cur.kind == .identifier, !Self.keywords.contains(cur.text) else {
            throw err("'\(cur.text)' : syntax error, expected an identifier")
        }
        return advance()
    }

    static let keywords: Set<String> = [
        "attribute", "const", "uniform", "varying", "break", "continue", "do", "for", "while", "if", "else", "in", "out",
        "inout", "float", "int", "void", "bool", "true", "false", "lowp", "mediump", "highp", "precision", "invariant",
        "discard", "return", "mat2", "mat3", "mat4", "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "bvec2", "bvec3",
        "bvec4", "sampler2D", "samplerCube", "struct", "layout", "centroid", "flat", "smooth", "uint", "uvec2", "uvec3",
        "uvec4", "switch", "case", "default", "mat2x2", "mat2x3", "mat2x4", "mat3x2", "mat3x3", "mat3x4", "mat4x2",
        "mat4x3", "mat4x4", "sampler3D", "sampler2DShadow", "samplerCubeShadow", "sampler2DArray", "sampler2DArrayShadow",
        "isampler2D", "isampler3D", "isamplerCube", "isampler2DArray", "usampler2D", "usampler3D", "usamplerCube",
        "usampler2DArray",
    ]

    // MARK: Scopes

    private func pushScope() { scopes.append([:]) }
    private func popScope() { scopes.removeLast() }
    private func lookup(_ name: String) -> Symbol? {
        for s in scopes.reversed() { if let x = s[name] { return x } }
        return nil
    }
    private func declare(_ name: String, _ sym: Symbol, line: Int) throws {
        if name.hasPrefix("gl_") { throw err("'\(name)' : identifiers starting with \"gl_\" are reserved", line: line) }
        if name.contains("__") { throw err("'\(name)' : identifiers containing two consecutive underscores (__) are reserved as possible future keywords", line: line) }
        if let existing = scopes[scopes.count - 1][name] {
            if case .functions = existing, case .functions = sym {} else {
                throw err("'\(name)' : redefinition", line: line)
            }
        }
        // ES 1.00 §4.2.7 / 3.00 §4.2.4: a variable may not shadow a function in the global scope.
        scopes[scopes.count - 1][name] = sym
    }

    // MARK: Types

    private static let basicTypes: [String: GLSLType] = {
        var m: [String: GLSLType] = ["void": .void, "float": .float, "int": .int, "uint": .uint, "bool": .bool]
        for n in 2...4 {
            m["vec\(n)"] = .vec(n); m["ivec\(n)"] = .vec(n, .int); m["uvec\(n)"] = .vec(n, .uint); m["bvec\(n)"] = .vec(n, .bool)
            m["mat\(n)"] = .mat(n, n)
            for r in 2...4 { m["mat\(n)x\(r)"] = .mat(n, r) }
        }
        for k in GLSLSamplerKind.allCases { m[k.rawValue] = GLSLType(.sampler(k)) }
        return m
    }()
    private static let es3OnlyTypes: Set<String> = ["uint", "uvec2", "uvec3", "uvec4", "mat2x2", "mat2x3", "mat2x4", "mat3x2",
        "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4", "sampler3D", "sampler2DShadow", "samplerCubeShadow",
        "sampler2DArray", "sampler2DArrayShadow", "isampler2D", "isampler3D", "isamplerCube", "isampler2DArray",
        "usampler2D", "usampler3D", "usamplerCube", "usampler2DArray"]

    /// `name` names a type here (built-in or a struct in scope).
    private func isTypeName(_ t: GLSLToken) -> Bool {
        guard t.kind == .identifier else { return false }
        if t.text == "struct" { return true }
        if let b = Self.basicTypes[t.text] {
            if version == 100 && Self.es3OnlyTypes.contains(t.text) { return false }
            if case .sampler(.samplerExternalOES) = b.base { return extEnabled("OES_EGL_image_external") }
            return true
        }
        if case .type? = lookup(t.text) { return true }
        return false
    }

    private static let qualifierWords: Set<String> = ["const", "uniform", "attribute", "varying", "in", "out", "inout",
        "centroid", "flat", "smooth", "invariant", "highp", "mediump", "lowp", "layout", "precise"]

    /// A type specifier (no array suffix): built-in, struct name, or a struct definition.
    private func parseTypeSpecifier() throws -> GLSLType {
        while ["highp", "mediump", "lowp"].contains(cur.text) && cur.kind == .identifier { _ = advance() }
        let t = cur
        if t.isIdent("struct") { return GLSLType(.structure(try parseStructDefinition())) }
        guard t.kind == .identifier else { throw err("'\(t.text)' : syntax error, expected a type") }
        if let b = Self.basicTypes[t.text], !(version == 100 && Self.es3OnlyTypes.contains(t.text)) {
            _ = advance()
            return b
        }
        if case .type(let s)? = lookup(t.text) { _ = advance(); return GLSLType(.structure(s)) }
        throw err("'\(t.text)' : no matching overloaded function found or unknown type")
    }

    private func parseStructDefinition() throws -> GLSLStruct {
        let line = cur.line
        _ = advance()   // struct
        var name = ""
        if cur.kind == .identifier && !cur.isPunct("{") { name = try expectIdentifier().text }
        try expect("{")
        var fields: [(name: String, type: GLSLType)] = []
        while !accept("}") {
            let ft = try parseTypeSpecifier()
            if case .structure(let inner) = ft.base, inner.name.isEmpty || inner.fields.isEmpty {
                _ = inner   // nested anonymous struct definitions are allowed in ES 1.00 grammar; kept as is
            }
            var arrayOnType = try parseOptionalArraySize()
            repeat {
                let fname = try expectIdentifier()
                var ftype = ft
                if let a = arrayOnType { ftype.arraySize = a }
                if let a = try parseOptionalArraySize() { ftype.arraySize = a }
                if ftype.arraySize == 0 { throw err("'\(fname.text)' : array size must be specified in a struct") }
                if ftype.isVoid { throw err("'\(fname.text)' : illegal use of type 'void'") }
                if fields.contains(where: { $0.name == fname.text }) { throw err("'\(fname.text)' : duplicate field name in structure") }
                fields.append((fname.text, ftype))
            } while accept(",")
            arrayOnType = nil
            try expect(";")
        }
        if fields.isEmpty { throw err("'\(name)' : structure has no fields", line: line) }
        let s = GLSLStruct(name: name.isEmpty ? "rn_anon\(nextSerial())" : name, fields: fields, serial: nextSerial())
        if !name.isEmpty { try declare(name, .type(s), line: line) }
        ast.structs.append(s)
        return s
    }

    /// `[N]` / `[]` after a type or name: the size, 0 for `[]`, nil when absent.
    private func parseOptionalArraySize() throws -> Int? {
        guard cur.isPunct("[") else { return nil }
        _ = advance()
        if accept("]") { return 0 }
        let e = try parseConditional()
        try expect("]")
        guard let c = e.constant, let n = c.intValue, e.type.isScalar, e.type.scalar == .int || e.type.scalar == .uint else {
            throw err("'' : array size must be a constant integer expression")
        }
        guard n > 0 else { throw err("'' : array size must be greater than zero") }
        return n
    }

    // MARK: Translation unit

    func parseTranslationUnit() throws {
        while cur.kind != .eof {
            try parseExternalDeclaration()
        }
    }

    private struct Qualifiers {
        var storage: String?          // const uniform attribute varying in out
        var flat = false, smooth = false, centroid = false, invariant = false
        var location: Int?
        var layoutStd140 = false, rowMajor = false, columnMajor = false
        var binding: Int?
        var any: Bool { storage != nil || flat || smooth || centroid || invariant || location != nil || layoutStd140 || rowMajor || columnMajor }
    }

    private func parseQualifiers() throws -> Qualifiers {
        var q = Qualifiers()
        while cur.kind == .identifier, Self.qualifierWords.contains(cur.text) {
            let w = advance().text
            switch w {
            case "const", "uniform", "attribute", "varying", "in", "out":
                if w == "attribute" || w == "varying" { if version == 300 { throw err("'\(w)' : Illegal use of reserved word") } }
                if (w == "in" || w == "out") && version == 100 { throw err("'\(w)' : storage qualifier supported in GLSL ES 3.00 only") }
                if let s = q.storage {
                    if s == "centroid" { q.storage = w } else { throw err("'\(w)' : cannot use more than one storage qualifier") }
                } else {
                    q.storage = w
                }
            case "inout": throw err("'inout' : invalid qualifier for a global")
            case "centroid": q.centroid = true
            case "flat": q.flat = true
            case "smooth": q.smooth = true
            case "invariant": q.invariant = true
            case "highp", "mediump", "lowp", "precise": break
            case "layout":
                try expect("(")
                repeat {
                    let id = try expectIdentifier().text
                    var value: Int?
                    if accept("=") {
                        let t = advance()
                        guard t.kind == .intLiteral, let v = GLSLLexer.intValue(t.text) else { throw err("'\(id)' : invalid layout qualifier value") }
                        value = Int(v.value)
                    }
                    switch id {
                    case "location": q.location = value
                    case "std140", "shared", "packed": q.layoutStd140 = true
                    case "row_major": q.rowMajor = true
                    case "column_major": q.columnMajor = true
                    case "binding": q.binding = value
                    default: break
                    }
                } while accept(",")
                try expect(")")
            default: break
            }
        }
        return q
    }

    private func parseExternalDeclaration() throws {
        if accept(";") { return }
        let line = cur.line
        // precision statement
        if cur.isIdent("precision") {
            _ = advance()
            _ = advance()   // highp / mediump / lowp
            _ = try parseTypeSpecifier()
            try expect(";")
            return
        }
        // `invariant gl_Position;` / `invariant varName, other;`
        if cur.isIdent("invariant"), peek().kind == .identifier, !isTypeName(peek()), !Self.qualifierWords.contains(peek().text) {
            _ = advance()
            repeat {
                let id = try expectIdentifier()
                guard case .variable(let v)? = lookup(id.text) else { throw err("'\(id.text)' : undeclared identifier") }
                v.invariant = true
            } while accept(",")
            try expect(";")
            return
        }
        let q = try parseQualifiers()
        // `layout(std140) uniform;` default block layout.
        if q.storage == "uniform" && cur.isPunct(";") { _ = advance(); if q.rowMajor { defaultBlockRowMajor = true }; return }
        // Interface block: `uniform Name { … } inst;`
        if q.storage == "uniform", version == 300, cur.kind == .identifier, peek().isPunct("{"), !isTypeName(cur) {
            try parseInterfaceBlock(q)
            return
        }
        if q.storage == "in" || q.storage == "out", version == 300, cur.kind == .identifier, peek().isPunct("{"), !isTypeName(cur) {
            throw err("'\(cur.text)' : interface blocks are only allowed for uniforms in GLSL ES 3.00")
        }
        let type = try parseTypeSpecifier()
        // A struct definition alone: `struct S { … };`
        if accept(";") {
            if q.storage != nil && !type.isStruct { /* `uniform float;` */ }
            return
        }
        let arrayOnType = try parseOptionalArraySize()
        let nameTok = try expectIdentifier()
        if cur.isPunct("(") {
            // Function prototype or definition.
            guard q.storage == nil || q.storage == "const" else { throw err("'\(nameTok.text)' : no qualifiers allowed for function return", line: line) }
            var rt = type
            if let a = arrayOnType { rt.arraySize = a }
            try parseFunction(returnType: rt, name: nameTok.text, line: nameTok.line)
            return
        }
        try parseDeclaratorList(type: type, arrayOnType: arrayOnType, firstName: nameTok, q: q, global: true, into: nil)
        try expect(";")
    }

    private func storage(for q: Qualifiers, global: Bool, line: Int) throws -> GLSLStorage {
        guard let s = q.storage else { return global ? .global : .local }
        switch s {
        case "const": return .const
        case "uniform":
            guard global else { throw err("'uniform' : only allowed at global scope", line: line) }
            return .uniform
        case "attribute":
            guard stage == .vertex, global else { throw err("'attribute' : supported in vertex shaders only", line: line) }
            return .varyingIn
        case "varying":
            guard global else { throw err("'varying' : only allowed at global scope", line: line) }
            return stage == .vertex ? .varyingOut : .varyingIn
        case "in":
            guard global else { throw err("'in' : only allowed at global scope", line: line) }
            return .varyingIn
        case "out":
            guard global else { throw err("'out' : only allowed at global scope", line: line) }
            return stage == .vertex ? .varyingOut : .fragOut
        default:
            return global ? .global : .local
        }
    }

    /// `type a = 1, b[2], …` (the first name already read). Appends locals to `into` when given.
    private func parseDeclaratorList(type base: GLSLType, arrayOnType: Int?, firstName: GLSLToken, q: Qualifiers, global: Bool,
                                     into locals: UnsafeMutablePointer<[GLSLVariable]>?) throws {
        var nameTok = firstName
        let storage = try storage(for: q, global: global, line: firstName.line)
        while true {
            var t = base
            if let a = arrayOnType { t.arraySize = a }
            if let a = try parseOptionalArraySize() {
                if arrayOnType != nil { throw err("'\(nameTok.text)' : arrays of arrays are not supported") }
                t.arraySize = a
            }
            if t.isVoid || (t.base == .void) { throw err("'\(nameTok.text)' : illegal use of type 'void'", line: nameTok.line) }
            let v = GLSLVariable(name: nameTok.text, type: t, storage: storage, serial: nextSerial())
            v.line = nameTok.line
            v.flat = q.flat
            v.centroid = q.centroid
            v.invariant = q.invariant
            v.location = q.location
            if t.isSampler || t.containsSampler, storage != .uniform, !(storage == .global && false) {
                if storage != .param { throw err("'\(nameTok.text)' : samplers must be uniform", line: nameTok.line) }
            }
            if storage == .varyingIn || storage == .varyingOut {
                if t.scalar == .bool || t.isStruct && version == 100 {
                    throw err("'\(nameTok.text)' : cannot be bool or struct", line: nameTok.line)
                }
                if stage == .vertex && storage == .varyingIn && t.isArray { throw err("'\(nameTok.text)' : cannot declare arrays of vertex inputs", line: nameTok.line) }
                if (t.scalar == .int || t.scalar == .uint) && version == 300
                    && ((stage == .vertex && storage == .varyingOut) || (stage == .fragment && storage == .varyingIn)) && !q.flat {
                    throw err("'\(nameTok.text)' : must use 'flat' interpolation here", line: nameTok.line)
                }
            }
            if accept("=") {
                guard storage == .local || storage == .global || storage == .const else {
                    throw err("'\(nameTok.text)' : cannot initialize this type of qualifier", line: nameTok.line)
                }
                let initExpr = try parseAssignment()
                if v.type.arraySize == 0, let n = initExpr.type.arraySize, initExpr.type.base == v.type.base { v.type.arraySize = n }
                guard initExpr.type == v.type else {
                    throw err("'=' : cannot convert from '\(initExpr.type)' to '\(v.type)'", line: nameTok.line)
                }
                v.initializer = initExpr
                if storage == .const {
                    guard let c = initExpr.constant else {
                        if version == 100 { throw err("'\(nameTok.text)' : assigning non-constant to 'const \(v.type)'", line: nameTok.line) }
                        // ES 3.00 allows built-in function calls on constants; we keep it as a non-folded const.
                        try declare(v.name, .variable(v), line: nameTok.line)
                        if global { ast.globals.append(v) } else { locals?.pointee.append(v) }
                        if !accept(",") { break }
                        nameTok = try expectIdentifier()
                        continue
                    }
                    v.constValue = c
                }
            } else if storage == .const {
                throw err("'\(nameTok.text)' : variables with qualifier 'const' must be initialized", line: nameTok.line)
            }
            if v.type.arraySize == 0 { throw err("'\(nameTok.text)' : implicitly sized arrays need an initializer", line: nameTok.line) }
            if storage == .fragOut && version == 300 {
                if t.scalar == .bool || t.isMatrix || t.isStruct { throw err("'\(nameTok.text)' : invalid fragment output type", line: nameTok.line) }
            }
            try declare(v.name, .variable(v), line: nameTok.line)
            if global { ast.globals.append(v) } else { locals?.pointee.append(v) }
            if !accept(",") { break }
            nameTok = try expectIdentifier()
        }
    }

    private func parseInterfaceBlock(_ q: Qualifiers) throws {
        let nameTok = try expectIdentifier()
        let block = GLSLInterfaceBlock(blockName: nameTok.text, instanceName: nil)
        block.rowMajor = q.rowMajor || defaultBlockRowMajor
        block.binding = q.binding
        try expect("{")
        while !accept("}") {
            let mq = try parseQualifiers()
            let ft = try parseTypeSpecifier()
            let arr = try parseOptionalArraySize()
            repeat {
                let m = try expectIdentifier()
                var t = ft
                if let a = arr { t.arraySize = a }
                if let a = try parseOptionalArraySize() { t.arraySize = a }
                if t.containsSampler { throw err("'\(m.text)' : samplers cannot be in uniform blocks") }
                let v = GLSLVariable(name: m.text, type: t, storage: .blockMember, serial: nextSerial())
                v.block = block
                if mq.rowMajor { v.flat = false }
                block.members.append(v)
            } while accept(",")
            try expect(";")
        }
        var instance: String?
        if cur.kind == .identifier {
            instance = try expectIdentifier().text
            if let a = try parseOptionalArraySize() { block.instanceArraySize = a }
        }
        try expect(";")
        let b2 = GLSLInterfaceBlock(blockName: block.blockName, instanceName: instance)
        b2.members = block.members
        b2.rowMajor = block.rowMajor
        b2.binding = block.binding
        b2.instanceArraySize = block.instanceArraySize
        for m in b2.members { m.block = b2 }
        ast.blocks.append(b2)
        if let instance {
            try declare(instance, .blockInstance(b2), line: nameTok.line)
        } else {
            for m in b2.members { try declare(m.name, .variable(m), line: nameTok.line) }
        }
    }

    // MARK: Functions

    private func parseFunction(returnType: GLSLType, name: String, line: Int) throws {
        if returnType.containsSampler { throw err("'\(name)' : functions can't return opaque types", line: line) }
        try expect("(")
        var params: [GLSLVariable] = []
        if cur.isIdent("void") && peek().isPunct(")") { _ = advance() }
        if !cur.isPunct(")") {
            repeat {
                var isConst = false
                var pq: GLSLParamQualifier = .in
                while cur.kind == .identifier, ["const", "in", "out", "inout", "highp", "mediump", "lowp"].contains(cur.text) {
                    switch advance().text {
                    case "const": isConst = true
                    case "out": pq = .out
                    case "inout": pq = .inout
                    default: break
                    }
                }
                var t = try parseTypeSpecifier()
                if let a = try parseOptionalArraySize() { t.arraySize = a }
                var pname = ""
                if cur.kind == .identifier && !Self.keywords.contains(cur.text) {
                    pname = advance().text
                    if let a = try parseOptionalArraySize() { t.arraySize = a }
                }
                if t.isVoid { throw err("'\(pname)' : illegal use of type 'void'") }
                if t.containsSampler && pq != .in { throw err("'\(pname)' : samplers cannot be output parameters") }
                let p = GLSLVariable(name: pname, type: t, storage: .param, serial: nextSerial())
                p.paramQualifier = pq
                p.isConstParam = isConst
                params.append(p)
            } while accept(",")
        }
        try expect(")")
        // Find an existing declaration with this signature.
        var fn: GLSLFunction?
        var overloads: [GLSLFunction] = []
        if let sym = scopes[0][name] {
            switch sym {
            case .functions(let fs): overloads = fs
            default: throw err("'\(name)' : redefinition", line: line)
            }
        }
        if GLSLBuiltins.exists(name), version == 300 {
            throw err("'\(name)' : Name of a built-in function cannot be redeclared as function", line: line)
        }
        for f in overloads where f.params.map({ $0.type }) == params.map({ $0.type }) {
            guard f.returnType == returnType else { throw err("'\(name)' : overloaded functions must have the same return type", line: line) }
            fn = f
        }
        if fn == nil {
            let f = GLSLFunction(name: name, returnType: returnType, params: params)
            f.line = line
            overloads.append(f)
            if name.hasPrefix("gl_") { throw err("'\(name)' : identifiers starting with \"gl_\" are reserved", line: line) }
            scopes[0][name] = .functions(overloads)
            fn = f
        }
        guard let f = fn else { return }
        if accept(";") { return }   // prototype
        if f.body != nil { throw err("'\(name)' : function already has a body", line: line) }
        if name == "main" {
            guard params.isEmpty, returnType.isVoid else { throw err("'main' : function cannot take any parameter(s) / must return void", line: line) }
        }
        f.params = params   // the definition's parameter names win
        currentFunction = f
        pushScope()
        for p in params where !p.name.isEmpty { try declare(p.name, .variable(p), line: line) }
        try expect("{")
        var body: [GLSLStmt] = []
        while !accept("}") {
            if cur.kind == .eof { throw err("'' : syntax error, unexpected end of file") }
            body.append(try parseStatement())
        }
        popScope()
        currentFunction = nil
        f.body = body
        ast.functions.append(f)
        if name == "main" { ast.main = f }
    }

    // MARK: Statements

    private func startsDeclaration() -> Bool {
        let t = cur
        guard t.kind == .identifier else { return false }
        if ["const", "highp", "mediump", "lowp", "struct", "invariant", "precise"].contains(t.text) { return true }
        if t.isIdent("precision") { return true }
        guard isTypeName(t) else { return false }
        let n = peek()
        if n.kind == .identifier { return true }
        if n.isPunct("[") {
            // `float[3] a` vs `float[3](…)`
            var k = 2
            var depth = 1
            while depth > 0 && peek(k).kind != .eof {
                if peek(k).isPunct("[") { depth += 1 }
                if peek(k).isPunct("]") { depth -= 1 }
                k += 1
            }
            return peek(k).kind == .identifier
        }
        return false
    }

    private func parseStatement() throws -> GLSLStmt {
        let t = cur
        if t.isPunct("{") {
            _ = advance()
            pushScope()
            var list: [GLSLStmt] = []
            while !accept("}") {
                if cur.kind == .eof { throw err("'' : syntax error, unexpected end of file") }
                list.append(try parseStatement())
            }
            popScope()
            return .block(list)
        }
        if t.isPunct(";") { _ = advance(); return .empty }
        if t.kind == .identifier {
            switch t.text {
            case "if":
                _ = advance()
                try expect("(")
                let c = try parseExpression()
                guard c.type == .bool else { throw err("'if' : boolean expression expected", line: t.line) }
                try expect(")")
                let thenS = try parseScopedStatement()
                var elseS: GLSLStmt?
                if acceptIdent("else") { elseS = try parseScopedStatement() }
                return .ifElse(c, thenS, elseS)
            case "for":
                _ = advance()
                try expect("(")
                pushScope()
                var initS: GLSLStmt?
                if !accept(";") {
                    if startsDeclaration() { initS = try parseDeclarationStatement() }
                    else { initS = .expression(try parseExpression()); try expect(";") }
                }
                var cond: GLSLExpr?
                if !cur.isPunct(";") {
                    cond = try parseExpression()
                    guard cond!.type == .bool else { throw err("'for' : boolean expression expected", line: t.line) }
                }
                try expect(";")
                var inc: GLSLExpr?
                if !cur.isPunct(")") { inc = try parseExpression() }
                try expect(")")
                loopDepth += 1
                let body = try parseStatementNoNewScope()
                loopDepth -= 1
                popScope()
                return .forLoop(initS, cond, inc, body)
            case "while":
                _ = advance()
                try expect("(")
                let c = try parseExpression()
                guard c.type == .bool else { throw err("'while' : boolean expression expected", line: t.line) }
                try expect(")")
                loopDepth += 1
                let body = try parseScopedStatement()
                loopDepth -= 1
                return .whileLoop(c, body)
            case "do":
                _ = advance()
                loopDepth += 1
                let body = try parseScopedStatement()
                loopDepth -= 1
                guard acceptIdent("while") else { throw err("'' : syntax error, expected 'while'") }
                try expect("(")
                let c = try parseExpression()
                guard c.type == .bool else { throw err("'do' : boolean expression expected", line: t.line) }
                try expect(")")
                try expect(";")
                return .doWhile(body, c)
            case "return":
                _ = advance()
                guard let f = currentFunction else { throw err("'return' : outside a function") }
                if accept(";") {
                    if !f.returnType.isVoid { throw err("'return' : non-void function must return a value", line: t.line) }
                    return .returnStmt(nil)
                }
                let e = try parseExpression()
                try expect(";")
                guard e.type == f.returnType else { throw err("'return' : function return is not matching type", line: t.line) }
                return .returnStmt(e)
            case "break":
                _ = advance(); try expect(";")
                if loopDepth == 0 && switchDepth == 0 { throw err("'break' : break statement only allowed in loops and switch statements", line: t.line) }
                return .breakStmt
            case "continue":
                _ = advance(); try expect(";")
                if loopDepth == 0 { throw err("'continue' : continue statement only allowed in loops", line: t.line) }
                return .continueStmt
            case "discard":
                _ = advance(); try expect(";")
                if stage != .fragment { throw err("'discard' : not supported in vertex shaders", line: t.line) }
                return .discard
            case "switch":
                guard version == 300 else { break }
                _ = advance()
                try expect("(")
                let e = try parseExpression()
                guard e.type == .int || e.type == .uint else { throw err("'switch' : init-expression in a switch statement must be a scalar integer", line: t.line) }
                try expect(")")
                try expect("{")
                switchDepth += 1
                pushScope()
                var list: [GLSLStmt] = []
                while !accept("}") {
                    if acceptIdent("case") {
                        let c = try parseConditional()
                        guard c.constant != nil, c.type == e.type else { throw err("'case' : case label must be a constant integer expression of the switch type") }
                        try expect(":")
                        list.append(.caseLabel(c))
                    } else if acceptIdent("default") {
                        try expect(":")
                        list.append(.caseLabel(nil))
                    } else {
                        if cur.kind == .eof { throw err("'' : syntax error, unexpected end of file") }
                        list.append(try parseStatement())
                    }
                }
                popScope()
                switchDepth -= 1
                return .switchStmt(e, list)
            default: break
            }
            if t.isIdent("precision") {
                _ = advance(); _ = advance(); _ = try parseTypeSpecifier(); try expect(";")
                return .empty
            }
            if startsDeclaration() { return try parseDeclarationStatement() }
        }
        let e = try parseExpression()
        try expect(";")
        return .expression(e)
    }

    /// A substatement that opens its own scope (if/else/while bodies).
    private func parseScopedStatement() throws -> GLSLStmt {
        if cur.isPunct("{") { return try parseStatement() }
        pushScope()
        defer { popScope() }
        return try parseStatement()
    }

    /// A for body shares the loop's scope (GLSL ES §6.3: the init-statement's names are visible).
    private func parseStatementNoNewScope() throws -> GLSLStmt {
        if cur.isPunct("{") {
            _ = advance()
            var list: [GLSLStmt] = []
            pushScope()
            while !accept("}") {
                if cur.kind == .eof { throw err("'' : syntax error, unexpected end of file") }
                list.append(try parseStatement())
            }
            popScope()
            return .block(list)
        }
        return try parseStatement()
    }

    private func parseDeclarationStatement() throws -> GLSLStmt {
        var q = Qualifiers()
        while cur.kind == .identifier, ["const", "highp", "mediump", "lowp", "invariant", "precise"].contains(cur.text) {
            if advance().text == "const" { q.storage = "const" }
        }
        let type = try parseTypeSpecifier()
        if accept(";") { return .empty }   // struct definition
        let arrayOnType = try parseOptionalArraySize()
        let nameTok = try expectIdentifier()
        var locals: [GLSLVariable] = []
        try withUnsafeMutablePointer(to: &locals) { p in
            try parseDeclaratorList(type: type, arrayOnType: arrayOnType, firstName: nameTok, q: q, global: false, into: p)
        }
        try expect(";")
        return .declaration(locals)
    }

    // MARK: Expressions

    private func parseExpression() throws -> GLSLExpr {
        var e = try parseAssignment()
        while cur.isPunct(",") {
            let line = advance().line
            let r = try parseAssignment()
            e = GLSLExpr(.comma(e, r), type: r.type, line: line)
        }
        return e
    }

    private static let assignOps: Set<String> = ["=", "+=", "-=", "*=", "/=", "%=", "<<=", ">>=", "&=", "^=", "|="]

    private func parseAssignment() throws -> GLSLExpr {
        let lhs = try parseConditional()
        guard cur.kind == .punct, Self.assignOps.contains(cur.text) else { return lhs }
        let opTok = advance()
        let rhs = try parseAssignment()
        try checkLValue(lhs, op: opTok.text, line: opTok.line)
        if opTok.text == "=" {
            guard lhs.type == rhs.type else {
                throw err("'assign' : cannot convert from '\(rhs.type)' to '\(lhs.type)'", line: opTok.line)
            }
            if lhs.type.containsSampler { throw err("'assign' : l-value of opaque type", line: opTok.line) }
            if version == 100 && lhs.type.containsArray { throw err("'=' : arrays cannot be assigned in GLSL ES 1.00", line: opTok.line) }
        } else {
            let op = String(opTok.text.dropLast())
            let rt = try binaryResultType(op, lhs.type, rhs.type, line: opTok.line)
            guard rt == lhs.type else { throw err("'\(opTok.text)' : cannot convert from '\(rhs.type)' to '\(lhs.type)'", line: opTok.line) }
        }
        return GLSLExpr(.assign(opTok.text, lhs, rhs), type: lhs.type, line: opTok.line)
    }

    private func checkLValue(_ e: GLSLExpr, op: String, line: Int) throws {
        guard let root = e.lvalueRoot else { throw err("'\(op)' : l-value required", line: line) }
        switch root.storage {
        case .const, .uniform, .varyingIn, .blockMember:
            throw err("'\(op)' : l-value required (can't modify a \(root.storage == .uniform ? "uniform" : root.storage == .const ? "const" : "input") '\(root.name)')", line: line)
        case .param where root.isConstParam:
            throw err("'\(op)' : l-value required (can't modify a const parameter '\(root.name)')", line: line)
        default: break
        }
        noteUse(root)
    }

    private func parseConditional() throws -> GLSLExpr {
        let c = try parseBinary(0)
        guard cur.isPunct("?") else { return c }
        let line = advance().line
        guard c.type == .bool else { throw err("'?:' : boolean expression expected", line: line) }
        let a = try parseExpression()
        try expect(":")
        let b = try parseAssignment()
        guard a.type == b.type else { throw err("':' : wrong operand types - no operation ':' exists that takes a left-hand operand of type '\(a.type)' and a right operand of type '\(b.type)'", line: line) }
        let e = GLSLExpr(.ternary(c, a, b), type: a.type, line: line)
        if let cv = c.constant, let av = a.constant, let bv = b.constant { e.constant = cv.values[0] != 0 ? av : bv }
        return e
    }

    private static let binaryLevels: [[String]] = [["||"], ["^^"], ["&&"], ["|"], ["^"], ["&"], ["==", "!="],
                                                   ["<", ">", "<=", ">="], ["<<", ">>"], ["+", "-"], ["*", "/", "%"]]

    private func parseBinary(_ level: Int) throws -> GLSLExpr {
        if level >= Self.binaryLevels.count { return try parseUnary() }
        var l = try parseBinary(level + 1)
        while cur.kind == .punct, Self.binaryLevels[level].contains(cur.text) {
            let opTok = advance()
            let r = try parseBinary(level + 1)
            let t = try binaryResultType(opTok.text, l.type, r.type, line: opTok.line)
            let e = GLSLExpr(.binary(opTok.text, l, r), type: t, line: opTok.line)
            e.constant = foldBinary(opTok.text, l, r, t)
            l = e
        }
        return l
    }

    private func binaryResultType(_ op: String, _ a: GLSLType, _ b: GLSLType, line: Int) throws -> GLSLType {
        func fail() -> GLSLCompileError {
            err("'\(op)' : wrong operand types - no operation '\(op)' exists that takes a left-hand operand of type '\(a)' and a right operand of type '\(b)' (or there is no acceptable conversion)", line: line)
        }
        switch op {
        case "||", "&&", "^^":
            guard a == .bool, b == .bool else { throw fail() }
            return .bool
        case "==", "!=":
            guard a == b, !a.containsSampler else { throw fail() }
            if version == 100 && a.containsArray { throw fail() }
            return .bool
        case "<", ">", "<=", ">=":
            guard a == b, a.isScalar, a.scalar != .bool else { throw fail() }
            return .bool
        case "<<", ">>":
            guard version == 300, let sa = a.scalar, let sb = b.scalar, sa != .bool, sa != .float, sb != .bool, sb != .float,
                  !a.isMatrix, !b.isMatrix else { throw fail() }
            guard b.isScalar || b.vectorSize == a.vectorSize else { throw fail() }
            return a
        case "&", "|", "^", "%":
            guard version == 300, let sa = a.scalar, sa == .int || sa == .uint, a.scalar == b.scalar, !a.isMatrix, !b.isMatrix else { throw fail() }
            if a == b { return a }
            if a.isScalar { return b }
            if b.isScalar { return a }
            throw fail()
        case "+", "-", "*", "/":
            guard let sa = a.scalar, let sb = b.scalar, sa == sb, sa != .bool else { throw fail() }
            if a == b {
                if op == "*", let (c, r) = a.matrixDims {
                    guard c == r else { throw fail() }   // matCxR * matCxR needs C == R
                    return a
                }
                return a
            }
            if a.isScalar { return b }
            if b.isScalar { return a }
            if op == "*" {
                if let (c, r) = a.matrixDims, let n = b.vectorSize, b.isVector, n == c { return .vec(r) }
                if let (c, r) = b.matrixDims, let n = a.vectorSize, a.isVector, n == r { return .vec(c) }
                if let (c1, r1) = a.matrixDims, let (c2, r2) = b.matrixDims, c1 == r2 { return .mat(c2, r1) }
            }
            throw fail()
        default:
            throw fail()
        }
    }

    private func parseUnary() throws -> GLSLExpr {
        let t = cur
        if t.kind == .punct, ["+", "-", "!", "~", "++", "--"].contains(t.text) {
            _ = advance()
            let e = try parseUnary()
            switch t.text {
            case "+", "-":
                guard let s = e.type.scalar, s != .bool else { throw err("'\(t.text)' : wrong operand type - no operation '\(t.text)' exists that takes an operand of type \(e.type)", line: t.line) }
            case "!":
                guard e.type == .bool else { throw err("'!' : wrong operand type - no operation '!' exists that takes an operand of type \(e.type)", line: t.line) }
            case "~":
                guard version == 300, let s = e.type.scalar, s == .int || s == .uint, !e.type.isMatrix else { throw err("'~' : wrong operand type", line: t.line) }
            default:
                guard let s = e.type.scalar, s != .bool else { throw err("'\(t.text)' : wrong operand type", line: t.line) }
                try checkLValue(e, op: t.text, line: t.line)
            }
            let r = GLSLExpr(.unary(t.text, e), type: e.type, line: t.line)
            if let c = e.constant {
                switch t.text {
                case "+": r.constant = c
                case "-": r.constant = GLSLConstant(type: c.type, values: c.values.map { -$0 })
                case "!": r.constant = GLSLConstant(type: .bool, values: [c.values[0] != 0 ? 0 : 1])
                case "~":
                    r.constant = GLSLConstant(type: c.type, values: c.values.map {
                        e.type.scalar == .uint ? Double(~UInt32(truncatingIfNeeded: Int64($0))) : Double(~Int32(truncatingIfNeeded: Int64($0)))
                    })
                default: break
                }
            }
            return r
        }
        return try parsePostfix()
    }

    private func parsePostfix() throws -> GLSLExpr {
        var e = try parsePrimary()
        while true {
            if cur.isPunct("[") {
                let line = advance().line
                let idx = try parseExpression()
                try expect("]")
                guard idx.type == .int || idx.type == .uint else { throw err("'[' : integer expression required", line: line) }
                let et: GLSLType
                if e.type.isArray { et = e.type.element }
                else if let n = e.type.vectorSize, e.type.isVector { et = .vec(1, e.type.scalar!); _ = n }
                else if let (_, r) = e.type.matrixDims { et = .vec(r) }
                else { throw err("'[' : left of '[' is not of type array, matrix, or vector", line: line) }
                if let c = idx.constant, let i = c.intValue {
                    let size = e.type.arraySize ?? e.type.vectorSize ?? e.type.matrixDims?.cols ?? 0
                    if i < 0 || (size > 0 && i >= size) { throw err("'[' : index out of range '\(i)'", line: line) }
                }
                if case .sampler = e.type.base, e.type.isArray, idx.constant == nil, version == 100 {
                    throw err("'[' : an index expression for a sampler array must be a constant integral expression", line: line)
                }
                let r = GLSLExpr(.index(e, idx), type: et, line: line)
                if let ec = e.constant, let i = idx.constant?.intValue {
                    if let els = ec.elements, i < els.count { r.constant = els[i] }
                    else if e.type.isVector, i < ec.values.count { r.constant = GLSLConstant(type: et, values: [ec.values[i]]) }
                    else if let (_, rows) = e.type.matrixDims, (i + 1) * rows <= ec.values.count {
                        r.constant = GLSLConstant(type: et, values: Array(ec.values[(i * rows)..<((i + 1) * rows)]))
                    }
                }
                e = r
                continue
            }
            if cur.isPunct(".") {
                let line = advance().line
                let name = try expectIdentifier().text
                if name == "length" && cur.isPunct("(") && e.type.isArray {
                    _ = advance(); try expect(")")
                    let r = GLSLExpr(.arrayLength(e), type: .int, line: line)
                    r.constant = GLSLConstant(type: .int, values: [Double(e.type.arraySize ?? 0)])
                    e = r
                    continue
                }
                if let s = e.type.structDef, !e.type.isArray {
                    guard let i = s.fields.firstIndex(where: { $0.name == name }) else { throw err("'\(name)' : no such field in structure", line: line) }
                    let r = GLSLExpr(.field(e, i), type: s.fields[i].type, line: line)
                    if let c = e.constant, let els = c.elements, i < els.count { r.constant = els[i] }
                    e = r
                    continue
                }
                guard let n = e.type.vectorSize, let sc = e.type.scalar, !e.type.isMatrix else {
                    throw err("'.' : field selection requires structure or vector on left hand side", line: line)
                }
                let comps = try swizzle(name, size: n, line: line)
                let r = GLSLExpr(.swizzle(e, comps), type: .vec(comps.count, sc), line: line)
                if let c = e.constant { r.constant = GLSLConstant(type: r.type, values: comps.map { c.values[min($0, c.values.count - 1)] }) }
                e = r
                continue
            }
            if cur.isPunct("++") || cur.isPunct("--") {
                let t = advance()
                guard let s = e.type.scalar, s != .bool else { throw err("'\(t.text)' : wrong operand type", line: t.line) }
                try checkLValue(e, op: t.text, line: t.line)
                e = GLSLExpr(.postfix(t.text, e), type: e.type, line: t.line)
                continue
            }
            return e
        }
    }

    private func swizzle(_ s: String, size: Int, line: Int) throws -> [Int] {
        let sets = ["xyzw", "rgba", "stpq"]
        var comps: [Int] = []
        var setIndex: Int?
        for ch in s {
            var found = false
            for (k, set) in sets.enumerated() {
                if let i = set.firstIndex(of: ch) {
                    let idx = set.distance(from: set.startIndex, to: i)
                    if let si = setIndex, si != k { throw err("'\(s)' : illegal vector field selection", line: line) }
                    setIndex = k
                    guard idx < size else { throw err("'\(s)' : vector field selection out of range", line: line) }
                    comps.append(idx)
                    found = true
                    break
                }
            }
            if !found { throw err("'\(s)' : illegal vector field selection", line: line) }
        }
        guard !comps.isEmpty, comps.count <= 4 else { throw err("'\(s)' : illegal vector field selection", line: line) }
        return comps
    }

    private func noteUse(_ v: GLSLVariable) {
        guard let f = currentFunction else { return }
        switch v.storage {
        case .local, .param: return
        case .blockMember:
            if let b = v.block, !f.usedBlocks.contains(where: { $0 === b }) { f.usedBlocks.append(b) }
        default:
            if v.isBuiltin { ast.usedBuiltins.insert(v.name) }
            if !f.usedGlobals.contains(where: { $0 === v }) { f.usedGlobals.append(v) }
        }
    }

    private func parsePrimary() throws -> GLSLExpr {
        let t = cur
        switch t.kind {
        case .intLiteral:
            _ = advance()
            guard let (v, unsigned) = GLSLLexer.intValue(t.text) else { throw err("'\(t.text)' : Integer overflow", line: t.line) }
            if unsigned {
                guard version == 300 else { throw err("'\(t.text)' : unsigned integers are supported in GLSL ES 3.00 only", line: t.line) }
                let e = GLSLExpr(.uintLit(v), type: .uint, line: t.line)
                e.constant = GLSLConstant(type: .uint, values: [Double(v)])
                return e
            }
            let iv = Int64(Int32(bitPattern: v))
            let e = GLSLExpr(.intLit(iv), type: .int, line: t.line)
            e.constant = GLSLConstant(type: .int, values: [Double(iv)])
            return e
        case .floatLiteral:
            _ = advance()
            let d = GLSLLexer.floatValue(t.text)
            let e = GLSLExpr(.floatLit(d), type: .float, line: t.line)
            e.constant = GLSLConstant(type: .float, values: [Double(Float(d))])
            return e
        case .punct:
            if t.isPunct("(") {
                _ = advance()
                let e = try parseExpression()
                try expect(")")
                return e
            }
            throw err("'\(t.text)' : syntax error")
        case .identifier:
            if t.text == "true" || t.text == "false" {
                _ = advance()
                let e = GLSLExpr(.boolLit(t.text == "true"), type: .bool, line: t.line)
                e.constant = GLSLConstant(type: .bool, values: [t.text == "true" ? 1 : 0])
                return e
            }
            // Constructor: a type name followed by '(' or '[' (array constructor).
            if isTypeName(t) && !t.isIdent("struct") {
                var type = try parseTypeSpecifier()
                if let a = try parseOptionalArraySize() {
                    guard version == 300 else { throw err("'[' : array constructors are supported in GLSL ES 3.00 only", line: t.line) }
                    type.arraySize = a
                }
                guard cur.isPunct("(") else { throw err("'\(t.text)' : syntax error, expected '('", line: t.line) }
                let args = try parseCallArgs()
                return try constructor(type, args, line: t.line)
            }
            _ = advance()
            if cur.isPunct("(") {
                let args = try parseCallArgs()
                return try call(t.text, args, line: t.line)
            }
            guard let sym = lookup(t.text) else { throw err("'\(t.text)' : undeclared identifier", line: t.line) }
            switch sym {
            case .variable(let v):
                if v.isBuiltin && v.storage == .fragOut && version == 100 {
                    if v.name == "gl_FragColor" || v.name == "gl_FragData" {
                        let other = v.name == "gl_FragColor" ? "gl_FragData" : "gl_FragColor"
                        if ast.usedBuiltins.contains(other) { throw err("'\(v.name)' : cannot use both gl_FragData and gl_FragColor", line: t.line) }
                    }
                }
                noteUse(v)
                let e = GLSLExpr(.variable(v), type: v.type, line: t.line)
                e.constant = v.constValue
                return e
            case .blockInstance(let b):
                // `inst.member` (or inst[i].member)
                var instIndex: GLSLExpr?
                if b.instanceArraySize != nil {
                    try expect("[")
                    instIndex = try parseExpression()
                    try expect("]")
                }
                try expect(".")
                let m = try expectIdentifier()
                guard let mv = b.members.first(where: { $0.name == m.text }) else { throw err("'\(m.text)' : no such field in interface block", line: m.line) }
                noteUse(mv)
                return GLSLExpr(.blockMember(b, instIndex, mv), type: mv.type, line: t.line)
            case .functions:
                throw err("'\(t.text)' : function name used as a variable", line: t.line)
            case .type:
                throw err("'\(t.text)' : syntax error", line: t.line)
            }
        default:
            throw err("'' : syntax error, unexpected end of file", line: t.line)
        }
    }

    private func parseCallArgs() throws -> [GLSLExpr] {
        try expect("(")
        var args: [GLSLExpr] = []
        if cur.isIdent("void") && peek().isPunct(")") { _ = advance() }
        if !accept(")") {
            repeat { args.append(try parseAssignment()) } while accept(",")
            try expect(")")
        }
        return args
    }

    // MARK: Calls

    private func call(_ name: String, _ args: [GLSLExpr], line: Int) throws -> GLSLExpr {
        let types = args.map { $0.type }
        if case .functions(let fs)? = lookup(name) {
            if let f = fs.first(where: { $0.params.map { $0.type } == types }) {
                for (p, a) in zip(f.params, args) where p.paramQualifier != .in {
                    try checkLValue(a, op: p.paramQualifier == .out ? "out" : "inout", line: line)
                }
                if let cf = currentFunction {
                    if f === cf { throw err("'\(name)' : Function recursion detected", line: line) }
                    if !cf.calls.contains(where: { $0 === f }) { cf.calls.append(f) }
                }
                return GLSLExpr(.call(f, args), type: f.returnType, line: line)
            }
            if !GLSLBuiltins.exists(name) {
                throw err("'\(name)' : no matching overloaded function found", line: line)
            }
        } else if let sym = lookup(name), case .variable = sym, !GLSLBuiltins.exists(name) {
            throw err("'\(name)' : not a function", line: line)
        }
        guard let sig = GLSLBuiltins.lookup(name, args: types, version: version, stage: stage, extensions: extensions) else {
            if GLSLBuiltins.exists(name) { throw err("'\(name)' : no matching overloaded function found", line: line) }
            throw err("'\(name)' : no matching overloaded function found", line: line)
        }
        for i in sig.outParams where i < args.count { try checkLValue(args[i], op: "out", line: line) }
        let e = GLSLExpr(.builtinCall(name, args), type: sig.returnType, line: line)
        e.constant = foldBuiltin(name, args, sig.returnType)
        return e
    }

    // MARK: Constructors

    private func constructor(_ type: GLSLType, _ args: [GLSLExpr], line: Int) throws -> GLSLExpr {
        guard !args.isEmpty else { throw err("'\(type)' : constructor does not have any arguments", line: line) }
        var type = type
        if type.isArray {
            if type.arraySize == 0 { type.arraySize = args.count }
            guard args.count == type.arraySize else { throw err("'\(type)' : wrong number of arguments for array constructor", line: line) }
            for a in args where a.type != type.element { throw err("'\(type)' : cannot convert parameter from '\(a.type)' to '\(type.element)'", line: line) }
            let e = GLSLExpr(.construct(type, args), type: type, line: line)
            if args.allSatisfy({ $0.constant != nil }) { e.constant = GLSLConstant(type: type, values: [], elements: args.map { $0.constant! }) }
            return e
        }
        if let s = type.structDef {
            guard args.count == s.fields.count else { throw err("'\(s.name)' : Number of constructor parameters does not match the number of structure fields", line: line) }
            for (a, f) in zip(args, s.fields) where a.type != f.type {
                throw err("'\(s.name)' : cannot convert parameter from '\(a.type)' to '\(f.type)'", line: line)
            }
            let e = GLSLExpr(.construct(type, args), type: type, line: line)
            if args.allSatisfy({ $0.constant != nil }) { e.constant = GLSLConstant(type: type, values: [], elements: args.map { $0.constant! }) }
            return e
        }
        guard let target = type.componentCount, let ts = type.scalar else { throw err("'\(type)' : cannot construct this type", line: line) }
        for a in args {
            if a.type.isArray || a.type.isStruct || a.type.isSampler || a.type.isVoid {
                throw err("'\(type)' : cannot convert parameter from '\(a.type)'", line: line)
            }
        }
        if type.isMatrix && args.count > 1 && args.contains(where: { $0.type.isMatrix }) {
            throw err("'\(type)' : cannot construct matrix from matrix and other arguments", line: line)
        }
        let total = args.reduce(0) { $0 + ($1.type.componentCount ?? 0) }
        if args.count == 1 {
            // scalar → broadcast / diagonal; vector/matrix → conversion / truncation / matrix resize
            let n = args[0].type.componentCount ?? 0
            if !type.isMatrix && !args[0].type.isScalar && n < target {
                throw err("'\(type)' : not enough data provided for construction", line: line)
            }
            if type.isMatrix && args[0].type.isVector && n < target {
                throw err("'\(type)' : not enough data provided for construction", line: line)
            }
        } else {
            guard total >= target else { throw err("'\(type)' : not enough data provided for construction", line: line) }
            // Every argument must be consumed (at least partially).
            let beforeLast = total - (args.last!.type.componentCount ?? 0)
            if beforeLast >= target { throw err("'\(type)' : too many arguments", line: line) }
            if type.isMatrix && total != target { throw err("'\(type)' : too many arguments", line: line) }
        }
        let e = GLSLExpr(.construct(type, args), type: type, line: line)
        // Fold.
        if args.allSatisfy({ $0.constant != nil }) {
            var comps: [Double] = []
            if args.count == 1, args[0].type.isScalar {
                let v = convert(args[0].constant!.values[0], to: ts)
                if let (c, r) = type.matrixDims {
                    for ci in 0..<c { for ri in 0..<r { comps.append(ci == ri ? v : 0) } }
                } else {
                    comps = Array(repeating: v, count: target)
                }
            } else if args.count == 1, let (c, r) = type.matrixDims, let (c2, r2) = args[0].type.matrixDims {
                let src = args[0].constant!.values
                for ci in 0..<c { for ri in 0..<r { comps.append(ci < c2 && ri < r2 ? src[ci * r2 + ri] : (ci == ri ? 1 : 0)) } }
            } else {
                for a in args { comps.append(contentsOf: a.constant!.values.map { convert($0, to: ts) }) }
                comps = Array(comps.prefix(target))
            }
            if comps.count == target { e.constant = GLSLConstant(type: type, values: comps) }
        }
        return e
    }

    private func convert(_ v: Double, to s: GLSLScalar) -> Double {
        switch s {
        case .bool: return v != 0 ? 1 : 0
        case .int: return v.isFinite ? Double(Int32(truncatingIfNeeded: Int64(v.rounded(.towardZero)))) : 0
        case .uint: return v.isFinite ? Double(UInt32(truncatingIfNeeded: Int64(v.rounded(.towardZero)))) : 0
        case .float: return Double(Float(v))
        }
    }

    // MARK: Constant folding

    private func foldBinary(_ op: String, _ l: GLSLExpr, _ r: GLSLExpr, _ t: GLSLType) -> GLSLConstant? {
        guard let a = l.constant, let b = r.constant, a.elements == nil, b.elements == nil else { return nil }
        let isInt = l.type.scalar == .int || l.type.scalar == .uint
        let unsigned = l.type.scalar == .uint
        func wrap(_ x: Double) -> Double {
            if !isInt { return Double(Float(x)) }
            return unsigned ? Double(UInt32(truncatingIfNeeded: Int64(x))) : Double(Int32(truncatingIfNeeded: Int64(x)))
        }
        switch op {
        case "&&": return GLSLConstant(type: .bool, values: [(a.values[0] != 0 && b.values[0] != 0) ? 1 : 0])
        case "||": return GLSLConstant(type: .bool, values: [(a.values[0] != 0 || b.values[0] != 0) ? 1 : 0])
        case "^^": return GLSLConstant(type: .bool, values: [((a.values[0] != 0) != (b.values[0] != 0)) ? 1 : 0])
        case "==": return GLSLConstant(type: .bool, values: [a.values == b.values ? 1 : 0])
        case "!=": return GLSLConstant(type: .bool, values: [a.values != b.values ? 1 : 0])
        case "<": return GLSLConstant(type: .bool, values: [a.values[0] < b.values[0] ? 1 : 0])
        case ">": return GLSLConstant(type: .bool, values: [a.values[0] > b.values[0] ? 1 : 0])
        case "<=": return GLSLConstant(type: .bool, values: [a.values[0] <= b.values[0] ? 1 : 0])
        case ">=": return GLSLConstant(type: .bool, values: [a.values[0] >= b.values[0] ? 1 : 0])
        default: break
        }
        if l.type.isMatrix || r.type.isMatrix {
            guard op != "*" || l.type.isScalar || r.type.isScalar else { return nil }   // linear algebra: not folded
        }
        let n = max(a.values.count, b.values.count)
        var out: [Double] = []
        for i in 0..<n {
            let x = a.values.count == 1 ? a.values[0] : a.values[i]
            let y = b.values.count == 1 ? b.values[0] : b.values[i]
            switch op {
            case "+": out.append(wrap(x + y))
            case "-": out.append(wrap(x - y))
            case "*": out.append(wrap(x * y))
            case "/":
                if isInt { if y == 0 { return nil }; out.append(wrap((x / y).rounded(.towardZero))) } else { out.append(wrap(x / y)) }
            case "%": if y == 0 { return nil }; out.append(wrap(x.truncatingRemainder(dividingBy: y)))
            case "<<": out.append(wrap(Double(Int64(x) << (Int64(y) & 31))))
            case ">>": out.append(wrap(Double(Int64(x) >> (Int64(y) & 31))))
            case "&": out.append(wrap(Double(Int64(x) & Int64(y))))
            case "|": out.append(wrap(Double(Int64(x) | Int64(y))))
            case "^": out.append(wrap(Double(Int64(x) ^ Int64(y))))
            default: return nil
            }
        }
        return GLSLConstant(type: t, values: out)
    }

    private func foldBuiltin(_ name: String, _ args: [GLSLExpr], _ rt: GLSLType) -> GLSLConstant? {
        guard args.allSatisfy({ $0.constant != nil && $0.constant!.elements == nil }) else { return nil }
        let vs = args.map { $0.constant!.values }
        func map1(_ f: (Double) -> Double) -> GLSLConstant { GLSLConstant(type: rt, values: vs[0].map { Double(Float(f($0))) }) }
        func at(_ v: [Double], _ i: Int) -> Double { v.count == 1 ? v[0] : v[i] }
        switch name {
        case "radians": return map1 { $0 * .pi / 180 }
        case "degrees": return map1 { $0 * 180 / .pi }
        case "sin": return map1(Foundation.sin)
        case "cos": return map1(Foundation.cos)
        case "tan": return map1(Foundation.tan)
        case "sqrt": return map1(Foundation.sqrt)
        case "abs": return GLSLConstant(type: rt, values: vs[0].map { Swift.abs($0) })
        case "floor": return map1(Foundation.floor)
        case "ceil": return map1(Foundation.ceil)
        case "exp2": return map1(Foundation.exp2)
        case "log2": return map1(Foundation.log2)
        case "exp": return map1(Foundation.exp)
        case "log": return map1(Foundation.log)
        case "min", "max", "pow":
            let n = max(vs[0].count, vs[1].count)
            return GLSLConstant(type: rt, values: (0..<n).map { i in
                let x = at(vs[0], i), y = at(vs[1], i)
                return name == "min" ? Swift.min(x, y) : name == "max" ? Swift.max(x, y) : Double(Float(Foundation.pow(x, y)))
            })
        case "clamp":
            let n = vs[0].count
            return GLSLConstant(type: rt, values: (0..<n).map { i in Swift.min(Swift.max(vs[0][i], at(vs[1], i)), at(vs[2], i)) })
        default: return nil
        }
    }
}
