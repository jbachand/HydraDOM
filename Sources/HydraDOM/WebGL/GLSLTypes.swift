// GLSLTypes.swift
//
// WebGL (2026-10-22): GLSL ES types, the typed AST the parser builds (`GLSLParser` parses and
// type-checks in one pass, like ANGLE) and the symbols it resolves to. The Metal emitter
// (`GLSLMetalEmitter`) walks this tree.

import Foundation

nonisolated enum GLSLScalar: Equatable, Hashable {
    case bool, int, uint, float
    var name: String { switch self { case .bool: "bool"; case .int: "int"; case .uint: "uint"; case .float: "float" } }
}

nonisolated enum GLSLSamplerKind: String, CaseIterable, Hashable {
    case sampler2D, samplerCube, sampler3D, sampler2DArray
    case sampler2DShadow, samplerCubeShadow, sampler2DArrayShadow
    case isampler2D, isamplerCube, isampler3D, isampler2DArray
    case usampler2D, usamplerCube, usampler3D, usampler2DArray
    case samplerExternalOES

    /// Component type of a sample.
    var resultScalar: GLSLScalar {
        switch self {
        case .isampler2D, .isamplerCube, .isampler3D, .isampler2DArray: .int
        case .usampler2D, .usamplerCube, .usampler3D, .usampler2DArray: .uint
        default: .float
        }
    }
    var isShadow: Bool { self == .sampler2DShadow || self == .samplerCubeShadow || self == .sampler2DArrayShadow }
    enum Dim { case d2, cube, d3, array2D }
    var dim: Dim {
        switch self {
        case .sampler2D, .sampler2DShadow, .isampler2D, .usampler2D, .samplerExternalOES: .d2
        case .samplerCube, .samplerCubeShadow, .isamplerCube, .usamplerCube: .cube
        case .sampler3D, .isampler3D, .usampler3D: .d3
        case .sampler2DArray, .sampler2DArrayShadow, .isampler2DArray, .usampler2DArray: .array2D
        }
    }
    /// Number of coordinates the texture is addressed with (without a shadow reference).
    var coordSize: Int {
        switch dim { case .d2: 2; case .cube, .d3, .array2D: 3 }
    }
    /// The GL enum `getActiveUniform` reports.
    var glEnum: Int {
        switch self {
        case .sampler2D: 0x8B5E
        case .samplerCube: 0x8B60
        case .sampler3D: 0x8B5F
        case .sampler2DArray: 0x8DC1
        case .sampler2DShadow: 0x8B62
        case .samplerCubeShadow: 0x8DC5
        case .sampler2DArrayShadow: 0x8DC4
        case .isampler2D: 0x8DCA
        case .isamplerCube: 0x8DCC
        case .isampler3D: 0x8DCB
        case .isampler2DArray: 0x8DCF
        case .usampler2D: 0x8DD2
        case .usamplerCube: 0x8DD4
        case .usampler3D: 0x8DD3
        case .usampler2DArray: 0x8DD7
        case .samplerExternalOES: 0x8D66
        }
    }
}

nonisolated final class GLSLStruct {
    let name: String
    var fields: [(name: String, type: GLSLType)]
    /// Unique per declaration (two scopes may declare the same name).
    let serial: Int
    init(name: String, fields: [(name: String, type: GLSLType)], serial: Int) {
        self.name = name; self.fields = fields; self.serial = serial
    }
}

nonisolated enum GLSLBase: Equatable {
    case void
    case scalar(GLSLScalar)
    case vector(GLSLScalar, Int)
    case matrix(Int, Int)            // columns, rows
    case sampler(GLSLSamplerKind)
    case structure(GLSLStruct)

    static func == (a: GLSLBase, b: GLSLBase) -> Bool {
        switch (a, b) {
        case (.void, .void): return true
        case (.scalar(let x), .scalar(let y)): return x == y
        case (.vector(let x, let n), .vector(let y, let m)): return x == y && n == m
        case (.matrix(let c, let r), .matrix(let c2, let r2)): return c == c2 && r == r2
        case (.sampler(let x), .sampler(let y)): return x == y
        case (.structure(let x), .structure(let y)): return x === y
        default: return false
        }
    }
}

nonisolated struct GLSLType: Equatable, CustomStringConvertible {
    var base: GLSLBase
    /// Array length (GLSL ES has one-dimensional arrays only); 0 = unsized (to be inferred).
    var arraySize: Int?

    init(_ base: GLSLBase, arraySize: Int? = nil) { self.base = base; self.arraySize = arraySize }

    static let void = GLSLType(.void)
    static let bool = GLSLType(.scalar(.bool))
    static let int = GLSLType(.scalar(.int))
    static let uint = GLSLType(.scalar(.uint))
    static let float = GLSLType(.scalar(.float))
    static func vec(_ n: Int, _ s: GLSLScalar = .float) -> GLSLType { n == 1 ? GLSLType(.scalar(s)) : GLSLType(.vector(s, n)) }
    static func mat(_ c: Int, _ r: Int) -> GLSLType { GLSLType(.matrix(c, r)) }

    var isArray: Bool { arraySize != nil }
    var element: GLSLType { GLSLType(base) }
    var isVoid: Bool { if case .void = base { return !isArray }; return false }

    var scalar: GLSLScalar? {
        guard !isArray else { return nil }
        switch base {
        case .scalar(let s): return s
        case .vector(let s, _): return s
        case .matrix: return .float
        default: return nil
        }
    }
    /// Scalar / vector component count; matrix: columns × rows; nil otherwise.
    var componentCount: Int? {
        guard !isArray else { return nil }
        switch base {
        case .scalar: return 1
        case .vector(_, let n): return n
        case .matrix(let c, let r): return c * r
        default: return nil
        }
    }
    var vectorSize: Int? {
        guard !isArray else { return nil }
        switch base { case .scalar: return 1; case .vector(_, let n): return n; default: return nil }
    }
    var isScalar: Bool { if !isArray, case .scalar = base { return true }; return false }
    var isVector: Bool { if !isArray, case .vector = base { return true }; return false }
    var isMatrix: Bool { if !isArray, case .matrix = base { return true }; return false }
    var isSampler: Bool { if case .sampler = base { return true }; return false }
    var isStruct: Bool { if case .structure = base { return true }; return false }
    var structDef: GLSLStruct? { if case .structure(let s) = base { return s }; return nil }
    var samplerKind: GLSLSamplerKind? { if case .sampler(let k) = base { return k }; return nil }
    var matrixDims: (cols: Int, rows: Int)? { if !isArray, case .matrix(let c, let r) = base { return (c, r) }; return nil }
    var isNumericScalarOrVector: Bool { if let s = scalar, s != .bool, !isMatrix { return true }; return false }
    /// Contains a sampler anywhere (struct fields included): opaque, cannot be assigned.
    var containsSampler: Bool {
        switch base {
        case .sampler: return true
        case .structure(let s): return s.fields.contains { $0.type.containsSampler }
        default: return false
        }
    }
    var containsArray: Bool {
        if isArray { return true }
        if case .structure(let s) = base { return s.fields.contains { $0.type.containsArray } }
        return false
    }

    var baseName: String {
        switch base {
        case .void: return "void"
        case .scalar(let s): return s.name
        case .vector(let s, let n):
            switch s { case .float: return "vec\(n)"; case .int: return "ivec\(n)"; case .uint: return "uvec\(n)"; case .bool: return "bvec\(n)" }
        case .matrix(let c, let r): return c == r ? "mat\(c)" : "mat\(c)x\(r)"
        case .sampler(let k): return k.rawValue
        case .structure(let s): return s.name
        }
    }
    var description: String { arraySize.map { baseName + "[\($0)]" } ?? baseName }

    /// GL enum of a basic (non-struct, non-array) type for getActiveUniform / getActiveAttrib.
    var glEnum: Int {
        switch base {
        case .scalar(.float): return 0x1406
        case .scalar(.int): return 0x1404
        case .scalar(.uint): return 0x1405
        case .scalar(.bool): return 0x8B56
        case .vector(.float, let n): return [0x8B50, 0x8B51, 0x8B52][n - 2]
        case .vector(.int, let n): return [0x8B53, 0x8B54, 0x8B55][n - 2]
        case .vector(.uint, let n): return [0x8DC6, 0x8DC7, 0x8DC8][n - 2]
        case .vector(.bool, let n): return [0x8B57, 0x8B58, 0x8B59][n - 2]
        case .matrix(let c, let r):
            switch (c, r) {
            case (2, 2): return 0x8B5A
            case (3, 3): return 0x8B5B
            case (4, 4): return 0x8B5C
            case (2, 3): return 0x8B65
            case (2, 4): return 0x8B66
            case (3, 2): return 0x8B67
            case (3, 4): return 0x8B68
            case (4, 2): return 0x8B69
            case (4, 3): return 0x8B6A
            default: return 0
            }
        case .sampler(let k): return k.glEnum
        default: return 0
        }
    }
}

// MARK: - Symbols

nonisolated enum GLSLStorage: Equatable {
    case local, global, const, uniform, attribute, varyingIn, varyingOut, fragOut, param, blockMember
}

nonisolated enum GLSLParamQualifier { case `in`, out, `inout` }

nonisolated final class GLSLVariable {
    let name: String
    var type: GLSLType
    var storage: GLSLStorage
    var paramQualifier: GLSLParamQualifier = .in
    var isConstParam = false
    var flat = false
    var centroid = false
    var invariant = false
    var location: Int?
    /// A compile-time constant value (`const` with a constant initializer).
    var constValue: GLSLConstant?
    var initializer: GLSLExpr?
    /// The interface block this member belongs to (uniform blocks, ES 3.00).
    weak var block: GLSLInterfaceBlock?
    /// A built-in (`gl_Position`, …).
    var isBuiltin = false
    let serial: Int
    var line: Int = 0
    init(name: String, type: GLSLType, storage: GLSLStorage, serial: Int) {
        self.name = name; self.type = type; self.storage = storage; self.serial = serial
    }
}

nonisolated final class GLSLInterfaceBlock {
    let blockName: String
    let instanceName: String?
    var instanceArraySize: Int?
    var members: [GLSLVariable] = []
    var rowMajor = false
    var binding: Int?
    init(blockName: String, instanceName: String?) { self.blockName = blockName; self.instanceName = instanceName }
}

nonisolated final class GLSLFunction {
    let name: String
    let returnType: GLSLType
    var params: [GLSLVariable]
    var body: [GLSLStmt]?
    var line = 0
    /// Globals and functions this body refers to (static use).
    var usedGlobals: [GLSLVariable] = []
    var usedBlocks: [GLSLInterfaceBlock] = []
    var calls: [GLSLFunction] = []
    init(name: String, returnType: GLSLType, params: [GLSLVariable]) {
        self.name = name; self.returnType = returnType; self.params = params
    }
    var signature: String { name + "(" + params.map { $0.type.description }.joined(separator: ",") + ")" }
}

/// A constant scalar / vector / matrix value (components in column-major order).
nonisolated struct GLSLConstant {
    var type: GLSLType
    var values: [Double]
    /// Struct / array constants: one per element or field.
    var elements: [GLSLConstant]? = nil

    var intValue: Int? { values.count == 1 ? Int(exactly: values[0].rounded(.towardZero)) : nil }
}

// MARK: - Expressions

nonisolated final class GLSLExpr {
    indirect enum Kind {
        case intLit(Int64)
        case uintLit(UInt32)
        case floatLit(Double)
        case boolLit(Bool)
        case variable(GLSLVariable)
        /// `inst.member` of an interface block reached through its instance (or bare member).
        case blockMember(GLSLInterfaceBlock, GLSLExpr?, GLSLVariable)
        case binary(String, GLSLExpr, GLSLExpr)
        case unary(String, GLSLExpr)            // "-", "+", "!", "~", "++", "--" (prefix)
        case postfix(String, GLSLExpr)          // "++", "--"
        case assign(String, GLSLExpr, GLSLExpr) // "=", "+=", …
        case ternary(GLSLExpr, GLSLExpr, GLSLExpr)
        case call(GLSLFunction, [GLSLExpr])
        case builtinCall(String, [GLSLExpr])
        case construct(GLSLType, [GLSLExpr])
        case index(GLSLExpr, GLSLExpr)
        case field(GLSLExpr, Int)               // struct field index
        case swizzle(GLSLExpr, [Int])
        case comma(GLSLExpr, GLSLExpr)
        case arrayLength(GLSLExpr)
    }
    var kind: Kind
    var type: GLSLType
    var line: Int
    var constant: GLSLConstant?
    init(_ kind: Kind, type: GLSLType, line: Int) { self.kind = kind; self.type = type; self.line = line }

    /// An l-value (assignable) expression, and the variable it writes.
    var lvalueRoot: GLSLVariable? {
        switch kind {
        case .variable(let v): return v
        case .index(let b, _), .field(let b, _): return b.lvalueRoot
        case .swizzle(let b, let comps): return Set(comps).count == comps.count ? b.lvalueRoot : nil
        default: return nil
        }
    }
}

// MARK: - Statements

nonisolated indirect enum GLSLStmt {
    case declaration([GLSLVariable])
    case expression(GLSLExpr)
    case block([GLSLStmt])
    case ifElse(GLSLExpr, GLSLStmt, GLSLStmt?)
    case forLoop(GLSLStmt?, GLSLExpr?, GLSLExpr?, GLSLStmt)
    case whileLoop(GLSLExpr, GLSLStmt)
    case doWhile(GLSLStmt, GLSLExpr)
    case returnStmt(GLSLExpr?)
    case breakStmt
    case continueStmt
    case discard
    case switchStmt(GLSLExpr, [GLSLStmt])
    case caseLabel(GLSLExpr?)                  // nil = default
    case empty
}

// MARK: - Translation unit

nonisolated enum GLSLShaderStage { case vertex, fragment }

nonisolated final class GLSLShaderAST {
    let stage: GLSLShaderStage
    let version: Int
    var structs: [GLSLStruct] = []
    var globals: [GLSLVariable] = []           // in declaration order (uniforms, ins, outs, globals, consts)
    var blocks: [GLSLInterfaceBlock] = []
    var functions: [GLSLFunction] = []         // definitions in order
    var main: GLSLFunction?
    var extensions: [String: String] = [:]
    /// Built-in variables referenced (gl_Position, gl_FragCoord, …) by name.
    var usedBuiltins: Set<String> = []
    /// Fragment: gl_FragData was used (ES 1.00) and its size.
    var invariantAll = false
    init(stage: GLSLShaderStage, version: Int) { self.stage = stage; self.version = version }
}
