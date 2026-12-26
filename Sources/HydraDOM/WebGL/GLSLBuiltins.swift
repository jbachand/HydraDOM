// GLSLBuiltins.swift
//
// WebGL (2026-10-22): the GLSL ES 1.00 / 3.00 built-in function signatures (GLSL ES 1.00 §8,
// 3.00 §8) and built-in variables / constants. Overloads are exact matches (GLSL ES has no
// implicit conversions), looked up by name + argument types.

import Foundation

nonisolated struct GLSLBuiltinSignature {
    let name: String
    let returnType: GLSLType
    let params: [GLSLType]
    /// Indices of `out` parameters (modf, …).
    var outParams: Set<Int> = []
    /// 100 = ES 1.00 only, 300 = ES 3.00 only, 0 = both.
    let version: Int
    /// nil = any stage.
    let stage: GLSLShaderStage?
    /// An ES 1.00 extension that enables it (ES 3.00 never needs one for these).
    let extensionName: String?
}

nonisolated enum GLSLBuiltins {

    /// name → overloads.
    static let table: [String: [GLSLBuiltinSignature]] = build()

    static func lookup(_ name: String, args: [GLSLType], version: Int, stage: GLSLShaderStage,
                       extensions: [String: String]) -> GLSLBuiltinSignature? {
        guard let list = table[name] else { return nil }
        for s in list where s.params.count == args.count {
            if s.version != 0 && s.version != version { continue }
            if let st = s.stage, st != stage { continue }
            if version == 100, let ext = s.extensionName {
                guard let b = extensions[ext], b == "enable" || b == "require" || b == "warn" else { continue }
            }
            if zip(s.params, args).allSatisfy({ $0 == $1 }) { return s }
        }
        return nil
    }

    static func exists(_ name: String) -> Bool { table[name] != nil }

    // MARK: Table

    private static func build() -> [String: [GLSLBuiltinSignature]] {
        var t: [String: [GLSLBuiltinSignature]] = [:]
        func add(_ ret: GLSLType, _ name: String, _ ps: [GLSLType], v: Int = 0, stage: GLSLShaderStage? = nil,
                 ext: String? = nil, out: Set<Int> = []) {
            t[name, default: []].append(GLSLBuiltinSignature(name: name, returnType: ret, params: ps, outParams: out,
                                                             version: v, stage: stage, extensionName: ext))
        }
        let F = GLSLType.float, I = GLSLType.int, U = GLSLType.uint, B = GLSLType.bool
        func gen(_ s: GLSLScalar, _ n: Int) -> GLSLType { GLSLType.vec(n, s) }

        for n in 1...4 {
            let g = gen(.float, n), gi = gen(.int, n), gu = gen(.uint, n), gb = gen(.bool, n)
            for f in ["radians", "degrees", "sin", "cos", "tan", "asin", "acos", "atan", "exp", "log", "exp2", "log2",
                      "sqrt", "inversesqrt", "abs", "sign", "floor", "ceil", "fract", "normalize"] {
                add(g, f, [g])
            }
            for f in ["sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "trunc", "round", "roundEven"] { add(g, f, [g], v: 300) }
            add(g, "atan", [g, g])
            add(g, "pow", [g, g])
            add(g, "mod", [g, F]); if n > 1 { add(g, "mod", [g, g]) }
            for f in ["min", "max"] {
                add(g, f, [g, g]); if n > 1 { add(g, f, [g, F]) }
                add(gi, f, [gi, gi], v: 300); if n > 1 { add(gi, f, [gi, I], v: 300) }
                add(gu, f, [gu, gu], v: 300); if n > 1 { add(gu, f, [gu, U], v: 300) }
            }
            add(g, "clamp", [g, g, g]); if n > 1 { add(g, "clamp", [g, F, F]) }
            add(gi, "clamp", [gi, gi, gi], v: 300); if n > 1 { add(gi, "clamp", [gi, I, I], v: 300) }
            add(gu, "clamp", [gu, gu, gu], v: 300); if n > 1 { add(gu, "clamp", [gu, U, U], v: 300) }
            add(g, "mix", [g, g, g]); if n > 1 { add(g, "mix", [g, g, F]) }
            add(g, "mix", [g, g, gb], v: 300)
            add(g, "step", [g, g]); if n > 1 { add(g, "step", [F, g]) }
            add(g, "smoothstep", [g, g, g]); if n > 1 { add(g, "smoothstep", [F, F, g]) }
            add(gi, "abs", [gi], v: 300)
            add(gi, "sign", [gi], v: 300)
            add(g, "modf", [g, g], v: 300, out: [1])
            add(gb, "isnan", [g], v: 300)
            add(gb, "isinf", [g], v: 300)
            add(gi, "floatBitsToInt", [g], v: 300)
            add(gu, "floatBitsToUint", [g], v: 300)
            add(g, "intBitsToFloat", [gi], v: 300)
            add(g, "uintBitsToFloat", [gu], v: 300)
            add(F, "length", [g])
            add(F, "distance", [g, g])
            add(F, "dot", [g, g])
            add(g, "faceforward", [g, g, g])
            add(g, "reflect", [g, g])
            add(g, "refract", [g, g, F])
            for f in ["dFdx", "dFdy", "fwidth"] {
                add(g, f, [g], v: 100, stage: .fragment, ext: "OES_standard_derivatives")
                add(g, f, [g], v: 300, stage: .fragment)
            }
            if n > 1 {
                let bv = gen(.bool, n)
                for f in ["lessThan", "lessThanEqual", "greaterThan", "greaterThanEqual"] {
                    add(bv, f, [g, g]); add(bv, f, [gi, gi]); add(bv, f, [gu, gu], v: 300)
                }
                for f in ["equal", "notEqual"] {
                    add(bv, f, [g, g]); add(bv, f, [gi, gi]); add(bv, f, [gu, gu], v: 300); add(bv, f, [gb, gb])
                }
                add(B, "any", [gb]); add(B, "all", [gb]); add(gb, "not", [gb])
            }
        }
        add(GLSLType.vec(3), "cross", [GLSLType.vec(3), GLSLType.vec(3)])
        add(U, "packSnorm2x16", [GLSLType.vec(2)], v: 300)
        add(GLSLType.vec(2), "unpackSnorm2x16", [U], v: 300)
        add(U, "packUnorm2x16", [GLSLType.vec(2)], v: 300)
        add(GLSLType.vec(2), "unpackUnorm2x16", [U], v: 300)
        add(U, "packHalf2x16", [GLSLType.vec(2)], v: 300)
        add(GLSLType.vec(2), "unpackHalf2x16", [U], v: 300)

        // Matrices.
        for c in 2...4 {
            for r in 2...4 {
                let m = GLSLType.mat(c, r)
                let v = c == r ? 0 : 300
                add(m, "matrixCompMult", [m, m], v: v)
                add(m, "outerProduct", [GLSLType.vec(r), GLSLType.vec(c)], v: 300)
                add(GLSLType.mat(r, c), "transpose", [m], v: 300)
            }
            let sq = GLSLType.mat(c, c)
            add(F, "determinant", [sq], v: 300)
            add(sq, "inverse", [sq], v: 300)
        }

        // Textures, ES 1.00.
        let v2 = GLSLType.vec(2), v3 = GLSLType.vec(3), v4 = GLSLType.vec(4)
        let s2D = GLSLType(.sampler(.sampler2D)), sCube = GLSLType(.sampler(.samplerCube))
        add(v4, "texture2D", [s2D, v2], v: 100)
        add(v4, "texture2D", [s2D, v2, F], v: 100, stage: .fragment)
        add(v4, "texture2D", [GLSLType(.sampler(.samplerExternalOES)), v2], v: 100)
        add(v4, "texture2DProj", [s2D, v3], v: 100)
        add(v4, "texture2DProj", [s2D, v4], v: 100)
        add(v4, "texture2DProj", [s2D, v3, F], v: 100, stage: .fragment)
        add(v4, "texture2DProj", [s2D, v4, F], v: 100, stage: .fragment)
        add(v4, "textureCube", [sCube, v3], v: 100)
        add(v4, "textureCube", [sCube, v3, F], v: 100, stage: .fragment)
        add(v4, "texture2DLod", [s2D, v2, F], v: 100, stage: .vertex)
        add(v4, "texture2DProjLod", [s2D, v3, F], v: 100, stage: .vertex)
        add(v4, "texture2DProjLod", [s2D, v4, F], v: 100, stage: .vertex)
        add(v4, "textureCubeLod", [sCube, v3, F], v: 100, stage: .vertex)
        let lodExt = "EXT_shader_texture_lod"
        add(v4, "texture2DLodEXT", [s2D, v2, F], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "texture2DProjLodEXT", [s2D, v3, F], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "texture2DProjLodEXT", [s2D, v4, F], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "textureCubeLodEXT", [sCube, v3, F], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "texture2DGradEXT", [s2D, v2, v2, v2], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "texture2DProjGradEXT", [s2D, v3, v2, v2], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "texture2DProjGradEXT", [s2D, v4, v2, v2], v: 100, stage: .fragment, ext: lodExt)
        add(v4, "textureCubeGradEXT", [sCube, v3, v3, v3], v: 100, stage: .fragment, ext: lodExt)

        // Textures, ES 3.00 (gsampler: float / int / uint).
        let iv2 = GLSLType.vec(2, .int), iv3 = GLSLType.vec(3, .int)
        let families: [(GLSLScalar, GLSLSamplerKind, GLSLSamplerKind, GLSLSamplerKind, GLSLSamplerKind)] = [
            (.float, .sampler2D, .sampler3D, .samplerCube, .sampler2DArray),
            (.int, .isampler2D, .isampler3D, .isamplerCube, .isampler2DArray),
            (.uint, .usampler2D, .usampler3D, .usamplerCube, .usampler2DArray),
        ]
        for (s, k2, k3, kc, ka) in families {
            let r4 = GLSLType.vec(4, s)
            let t2 = GLSLType(.sampler(k2)), t3 = GLSLType(.sampler(k3)), tc = GLSLType(.sampler(kc)), ta = GLSLType(.sampler(ka))
            add(iv2, "textureSize", [t2, I], v: 300)
            add(iv3, "textureSize", [t3, I], v: 300)
            add(iv2, "textureSize", [tc, I], v: 300)
            add(iv3, "textureSize", [ta, I], v: 300)
            add(r4, "texture", [t2, v2], v: 300); add(r4, "texture", [t2, v2, F], v: 300, stage: .fragment)
            add(r4, "texture", [t3, v3], v: 300); add(r4, "texture", [t3, v3, F], v: 300, stage: .fragment)
            add(r4, "texture", [tc, v3], v: 300); add(r4, "texture", [tc, v3, F], v: 300, stage: .fragment)
            add(r4, "texture", [ta, v3], v: 300); add(r4, "texture", [ta, v3, F], v: 300, stage: .fragment)
            add(r4, "textureProj", [t2, v3], v: 300); add(r4, "textureProj", [t2, v3, F], v: 300, stage: .fragment)
            add(r4, "textureProj", [t2, v4], v: 300); add(r4, "textureProj", [t2, v4, F], v: 300, stage: .fragment)
            add(r4, "textureProj", [t3, v4], v: 300); add(r4, "textureProj", [t3, v4, F], v: 300, stage: .fragment)
            add(r4, "textureLod", [t2, v2, F], v: 300)
            add(r4, "textureLod", [t3, v3, F], v: 300)
            add(r4, "textureLod", [tc, v3, F], v: 300)
            add(r4, "textureLod", [ta, v3, F], v: 300)
            add(r4, "textureOffset", [t2, v2, iv2], v: 300); add(r4, "textureOffset", [t2, v2, iv2, F], v: 300, stage: .fragment)
            add(r4, "textureOffset", [t3, v3, iv3], v: 300); add(r4, "textureOffset", [t3, v3, iv3, F], v: 300, stage: .fragment)
            add(r4, "textureOffset", [ta, v3, iv2], v: 300); add(r4, "textureOffset", [ta, v3, iv2, F], v: 300, stage: .fragment)
            add(r4, "texelFetch", [t2, iv2, I], v: 300)
            add(r4, "texelFetch", [t3, iv3, I], v: 300)
            add(r4, "texelFetch", [ta, iv3, I], v: 300)
            add(r4, "texelFetchOffset", [t2, iv2, I, iv2], v: 300)
            add(r4, "texelFetchOffset", [t3, iv3, I, iv3], v: 300)
            add(r4, "texelFetchOffset", [ta, iv3, I, iv2], v: 300)
            add(r4, "textureProjOffset", [t2, v3, iv2], v: 300); add(r4, "textureProjOffset", [t2, v4, iv2], v: 300)
            add(r4, "textureProjOffset", [t3, v4, iv3], v: 300)
            add(r4, "textureLodOffset", [t2, v2, F, iv2], v: 300)
            add(r4, "textureLodOffset", [t3, v3, F, iv3], v: 300)
            add(r4, "textureLodOffset", [ta, v3, F, iv2], v: 300)
            add(r4, "textureProjLod", [t2, v3, F], v: 300); add(r4, "textureProjLod", [t2, v4, F], v: 300)
            add(r4, "textureProjLod", [t3, v4, F], v: 300)
            add(r4, "textureProjLodOffset", [t2, v3, F, iv2], v: 300); add(r4, "textureProjLodOffset", [t2, v4, F, iv2], v: 300)
            add(r4, "textureProjLodOffset", [t3, v4, F, iv3], v: 300)
            add(r4, "textureGrad", [t2, v2, v2, v2], v: 300)
            add(r4, "textureGrad", [t3, v3, v3, v3], v: 300)
            add(r4, "textureGrad", [tc, v3, v3, v3], v: 300)
            add(r4, "textureGrad", [ta, v3, v2, v2], v: 300)
            add(r4, "textureGradOffset", [t2, v2, v2, v2, iv2], v: 300)
            add(r4, "textureGradOffset", [t3, v3, v3, v3, iv3], v: 300)
            add(r4, "textureGradOffset", [ta, v3, v2, v2, iv2], v: 300)
            add(r4, "textureProjGrad", [t2, v3, v2, v2], v: 300); add(r4, "textureProjGrad", [t2, v4, v2, v2], v: 300)
            add(r4, "textureProjGrad", [t3, v4, v3, v3], v: 300)
            add(r4, "textureProjGradOffset", [t2, v3, v2, v2, iv2], v: 300); add(r4, "textureProjGradOffset", [t2, v4, v2, v2, iv2], v: 300)
            add(r4, "textureProjGradOffset", [t3, v4, v3, v3, iv3], v: 300)
        }
        let s2S = GLSLType(.sampler(.sampler2DShadow)), sCS = GLSLType(.sampler(.samplerCubeShadow)), sAS = GLSLType(.sampler(.sampler2DArrayShadow))
        add(iv2, "textureSize", [s2S, I], v: 300)
        add(iv2, "textureSize", [sCS, I], v: 300)
        add(iv3, "textureSize", [sAS, I], v: 300)
        add(F, "texture", [s2S, v3], v: 300); add(F, "texture", [s2S, v3, F], v: 300, stage: .fragment)
        add(F, "texture", [sCS, v4], v: 300); add(F, "texture", [sCS, v4, F], v: 300, stage: .fragment)
        add(F, "texture", [sAS, v4], v: 300)
        add(F, "textureProj", [s2S, v4], v: 300); add(F, "textureProj", [s2S, v4, F], v: 300, stage: .fragment)
        add(F, "textureLod", [s2S, v3, F], v: 300)
        add(F, "textureOffset", [s2S, v3, iv2], v: 300); add(F, "textureOffset", [s2S, v3, iv2, F], v: 300, stage: .fragment)
        add(F, "textureProjOffset", [s2S, v4, iv2], v: 300)
        add(F, "textureLodOffset", [s2S, v3, F, iv2], v: 300)
        add(F, "textureProjLod", [s2S, v4, F], v: 300)
        add(F, "textureProjLodOffset", [s2S, v4, F, iv2], v: 300)
        add(F, "textureGrad", [s2S, v3, v2, v2], v: 300)
        add(F, "textureGrad", [sCS, v4, v3, v3], v: 300)
        add(F, "textureGrad", [sAS, v4, v2, v2], v: 300)
        add(F, "textureGradOffset", [s2S, v3, v2, v2, iv2], v: 300)
        add(F, "textureGradOffset", [sAS, v4, v2, v2, iv2], v: 300)
        add(F, "textureProjGrad", [s2S, v4, v2, v2], v: 300)
        add(F, "textureProjGradOffset", [s2S, v4, v2, v2, iv2], v: 300)
        return t
    }

    // MARK: Built-in constants (GLSL ES 1.00 §7.4, 3.00 §7.3) — the limits the context reports.

    static func constants(version: Int, maxDrawBuffers: Int, limits: WebGLShaderLimits) -> [(String, Int)] {
        var c: [(String, Int)] = [
            ("gl_MaxVertexAttribs", limits.maxVertexAttribs),
            ("gl_MaxVertexUniformVectors", limits.maxVertexUniformVectors),
            ("gl_MaxVertexTextureImageUnits", limits.maxVertexTextureImageUnits),
            ("gl_MaxCombinedTextureImageUnits", limits.maxCombinedTextureImageUnits),
            ("gl_MaxTextureImageUnits", limits.maxTextureImageUnits),
            ("gl_MaxFragmentUniformVectors", limits.maxFragmentUniformVectors),
            ("gl_MaxDrawBuffers", maxDrawBuffers),
        ]
        if version == 100 {
            c.append(("gl_MaxVaryingVectors", limits.maxVaryingVectors))
        } else {
            c.append(("gl_MaxVertexOutputVectors", limits.maxVaryingVectors))
            c.append(("gl_MaxFragmentInputVectors", limits.maxVaryingVectors))
            c.append(("gl_MinProgramTexelOffset", -8))
            c.append(("gl_MaxProgramTexelOffset", 7))
        }
        return c
    }
}

/// Limits the shader sees as built-in constants (and the context reports through getParameter).
nonisolated struct WebGLShaderLimits {
    var maxVertexAttribs = 16
    var maxVertexUniformVectors = 1024
    var maxFragmentUniformVectors = 1024
    var maxVaryingVectors = 31
    var maxVertexTextureImageUnits = 16
    var maxTextureImageUnits = 16
    var maxCombinedTextureImageUnits = 32
    var maxDrawBuffers = 8
}
