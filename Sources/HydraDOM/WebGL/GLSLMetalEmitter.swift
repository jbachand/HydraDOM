// GLSLMetalEmitter.swift
//
// WebGL (2026-10-22): links a vertex + fragment shader (`GLSLShaderAST`) into one Metal Shading
// Language source and the program's reflection (active uniforms / attributes, sampler slots,
// fragment outputs).
//
// Shape of the output (one library, each stage in its own namespace so both can declare the same
// names):
//
//     namespace vs {
//       struct S_light { float3 m_color; … };            // the stage's structs
//       struct rn_Uniforms { float4x4 v_mvp; … };         // every uniform of the PROGRAM, same layout in both stages
//       struct rn_In { float4 a0 [[attribute(0)]]; … };
//       struct rn_Out { float4 pos [[position]]; float psize [[point_size]]; float3 o0 [[user(locn0)]]; … };
//       struct rn_Shader {                                // GLSL globals = members, GLSL functions = member functions
//         constant rn_Uniforms* rn_u;  texture2d<float> rn_t0; sampler rn_s0;
//         float3 v_position; float3 v_vNormal; float4 rn_Position; …
//         void f_main() { … }  float f_helper(float v_x) { … }
//       };
//     }
//     vertex vs::rn_Out rn_vertex(vs::rn_In in [[stage_in]], constant vs::rn_Uniforms& u [[buffer(0)]], …) { … }
//
// GL's conventions are kept by the vertex epilogue: y is negated (so a Metal texture's row 0 is
// GL's y = 0 row everywhere: render targets, uploads, readPixels, gl_FragCoord and dFdy all agree
// with GL without any other flip) and z goes from [-w, w] to [0, w]. The context flips the
// winding for culling and the canvas image when it presents. gl_PointCoord's t is 1 - y.
//
// Names: GLSL variables are `v_<name>`, functions `f_<name>`, struct types `S_<name>`, fields
// `m_<name>` — a prefix per kind makes every GLSL identifier legal and collision-free in MSL.

import Foundation

nonisolated struct GLSLLinkedProgram {
    var source = ""
    var leaves: [WebGLUniformLeaf] = []
    var uniformBufferSize = 0
    /// Sampler slots: one entry per sampler uniform element.
    var samplers: [Sampler] = []
    struct Sampler {
        var kind: GLSLSamplerKind
        var vertexSlot: Int?
        var fragmentSlot: Int?
        var name: String
    }
    var attributes: [Attribute] = []
    struct Attribute {
        var name: String
        var type: GLSLType
        var location: Int          // first location (a matrix takes one per column)
        var active: Bool
    }
    /// Fragment outputs: color index → component type (float/int/uint) and size.
    var outputs: [(location: Int, scalar: GLSLScalar, size: Int)] = []
    var writesDepth = false
    /// A flat varying: GL's provoking vertex is the last of a primitive, Metal's the first (the
    /// context rotates each primitive's indices).
    var usesFlat = false
    var vertexTextureCount = 0
    var fragmentTextureCount = 0
    var blocks: [GLSLUniformBlockInfo] = []
    /// Transform feedback is not supported.
    var log = ""
    var ok = false
}

nonisolated struct GLSLUniformBlockInfo {
    var name: String
    var size: Int
    var vertexSlot: Int?
    var fragmentSlot: Int?
    var members: [(name: String, type: GLSLType, arraySize: Int, offset: Int, arrayStride: Int, matrixStride: Int, rowMajor: Bool)]
}

nonisolated final class GLSLMetalLinker {

    let vs: GLSLShaderAST
    let fs: GLSLShaderAST
    let attribBindings: [String: Int]
    let maxAttribs: Int
    private var out = GLSLLinkedProgram()

    init(vs: GLSLShaderAST, fs: GLSLShaderAST, attribBindings: [String: Int], maxAttribs: Int) {
        self.vs = vs; self.fs = fs; self.attribBindings = attribBindings; self.maxAttribs = maxAttribs
    }

    static func link(vs: GLSLShaderAST, fs: GLSLShaderAST, attribBindings: [String: Int], maxAttribs: Int = 16) -> GLSLLinkedProgram {
        let l = GLSLMetalLinker(vs: vs, fs: fs, attribBindings: attribBindings, maxAttribs: maxAttribs)
        return l.run()
    }

    private func fail(_ msg: String) -> GLSLLinkedProgram {
        var p = GLSLLinkedProgram()
        p.log = msg + "\n"
        p.ok = false
        return p
    }

    // MARK: Static use

    /// Globals used by functions reachable from main.
    static func staticUse(_ ast: GLSLShaderAST) -> (globals: [GLSLVariable], blocks: [GLSLInterfaceBlock], functions: [GLSLFunction]) {
        guard let main = ast.main else { return ([], [], []) }
        var seenF: [ObjectIdentifier: Bool] = [:]
        var order: [GLSLFunction] = []
        var stack = [main]
        while let f = stack.popLast() {
            if seenF[ObjectIdentifier(f)] != nil { continue }
            seenF[ObjectIdentifier(f)] = true
            order.append(f)
            // Calls go to the definition with the same signature (prototypes share the object).
            stack.append(contentsOf: f.calls)
        }
        var globals: [GLSLVariable] = []
        var seenG: Set<ObjectIdentifier> = []
        var blocks: [GLSLInterfaceBlock] = []
        for f in order {
            for g in f.usedGlobals where seenG.insert(ObjectIdentifier(g)).inserted { globals.append(g) }
            for b in f.usedBlocks where !blocks.contains(where: { $0 === b }) { blocks.append(b) }
        }
        // Global initializers may use other globals (consts).
        return (globals, blocks, order)
    }

    // MARK: Link

    private struct ProgramUniform {
        var name: String
        var type: GLSLType
        var inVS: GLSLVariable?
        var inFS: GLSLVariable?
        var active: Bool
    }

    func run() -> GLSLLinkedProgram {
        guard vs.version == fs.version else {
            return fail("ERROR: Version of vertex shader and fragment shader are not equal (or the shaders are of different versions).")
        }
        let vUse = Self.staticUse(vs)
        let fUse = Self.staticUse(fs)
        let vUsed = Set(vUse.globals.map { ObjectIdentifier($0) })
        let fUsed = Set(fUse.globals.map { ObjectIdentifier($0) })

        // Varyings: every fragment input the fragment shader uses must be a vertex output of the same type.
        let vsOuts = vs.globals.filter { $0.storage == .varyingOut && !$0.isBuiltin }
        let fsIns = fs.globals.filter { $0.storage == .varyingIn && !$0.isBuiltin }
        var varyings: [(name: String, type: GLSLType, vsVar: GLSLVariable?, fsVar: GLSLVariable)] = []
        for v in fsIns {
            let src = vsOuts.first { $0.name == v.name }
            if src == nil && fUsed.contains(ObjectIdentifier(v)) {
                return fail("ERROR: Input '\(v.name)' in fragment shader is not declared in vertex shader.")
                    .withLog(vs.version == 100 ? "ERROR: Varying '\(v.name)' is statically used in fragment shader but not declared in vertex shader." : nil)
            }
            if let src, src.type != v.type {
                return fail("ERROR: Types of varying '\(v.name)' differ between vertex and fragment shaders.")
            }
            if v.type.isMatrix || v.type.isStruct || (v.type.isArray && (v.type.element.isMatrix || v.type.element.isStruct)) {
                return fail("ERROR: Varying '\(v.name)' of type \(v.type) is not supported.")
            }
            varyings.append((v.name, v.type, src, v))
        }
        if vs.version == 300 {
            for v in fsIns {
                if let src = vsOuts.first(where: { $0.name == v.name }), src.flat != v.flat {
                    return fail("ERROR: Interpolation qualifiers for '\(v.name)' differ between vertex and fragment shaders.")
                }
            }
        }

        // Uniforms (default block): merged by name; types must match.
        var uniforms: [ProgramUniform] = []
        for u in vs.globals where u.storage == .uniform && !u.isBuiltin {
            uniforms.append(ProgramUniform(name: u.name, type: u.type, inVS: u, inFS: nil, active: vUsed.contains(ObjectIdentifier(u))))
        }
        for u in fs.globals where u.storage == .uniform && !u.isBuiltin {
            if let i = uniforms.firstIndex(where: { $0.name == u.name }) {
                if !Self.sameType(uniforms[i].type, u.type) {
                    return fail("ERROR: Types of uniform '\(u.name)' differ between VERTEX and FRAGMENT shaders.")
                }
                uniforms[i].inFS = u
                uniforms[i].active = uniforms[i].active || fUsed.contains(ObjectIdentifier(u))
            } else {
                uniforms.append(ProgramUniform(name: u.name, type: u.type, inVS: nil, inFS: u, active: fUsed.contains(ObjectIdentifier(u))))
            }
        }
        for u in uniforms where u.type.isStruct || (u.type.isArray && u.type.element.isStruct) {
            if Self.structHasSamplerField(u.type) { return fail("ERROR: Structs with sampler members in uniforms are not supported.") }
        }

        // Layout of the default block (non-sampler uniforms only), in program order.
        var offsets: [String: Int] = [:]
        var off = 0
        var align = 16
        for u in uniforms where !u.type.isSampler && !(u.type.isArray && u.type.element.isSampler) {
            let (s, a) = MSLLayout.sizeAlign(u.type)
            off = MSLLayout.roundUp(off, a)
            offsets[u.name] = off
            off += s
            align = max(align, a)
        }
        out.uniformBufferSize = MSLLayout.roundUp(max(off, 16), 16)

        // Leaves (active only) + sampler slots, in the order Safari (ANGLE) lists them: the vertex shader's
        // uniforms by first use in source order, then the fragment shader's, samplers after everything else.
        var useRank: [String: Int] = [:]
        for ast in [vs, fs] {
            let reachable = Set((ast === vs ? vUse : fUse).functions.map { ObjectIdentifier($0) })
            for f in ast.functions where reachable.contains(ObjectIdentifier(f)) {
                for g in f.usedGlobals where g.storage == .uniform && !g.isBuiltin && useRank[g.name] == nil { useRank[g.name] = useRank.count }
            }
        }
        let ordered = uniforms.enumerated().sorted { x, y in
            let sx = x.element.type.isSampler || (x.element.type.isArray && x.element.type.element.isSampler)
            let sy = y.element.type.isSampler || (y.element.type.isArray && y.element.type.element.isSampler)
            if sx != sy { return !sx }
            let rx = useRank[x.element.name] ?? (1 << 20) + x.offset, ry = useRank[y.element.name] ?? (1 << 20) + y.offset
            return rx < ry
        }.map { $0.element }
        var vSlot = 0, fSlot = 0
        var samplerSlotsVS: [String: Int] = [:]   // "name" or "name[i]" → texture slot
        var samplerSlotsFS: [String: Int] = [:]
        for u in ordered {
            guard u.active else { continue }
            enumerateLeaves(name: u.name, type: u.type, offset: offsets[u.name] ?? -1) { leaf in
                var leaf = leaf
                if leaf.isSampler {
                    leaf.samplerIndex = out.samplers.count
                    for i in 0..<leaf.arraySize {
                        let key = leaf.arraySize > 1 || leaf.name.hasSuffix("]") ? leaf.baseName + "[\(i)]" : leaf.baseName
                        var s = GLSLLinkedProgram.Sampler(kind: leaf.type.samplerKind!, vertexSlot: nil, fragmentSlot: nil, name: key)
                        if u.inVS != nil && vUsed.contains(ObjectIdentifier(u.inVS!)) { s.vertexSlot = vSlot; samplerSlotsVS[key] = vSlot; vSlot += 1 }
                        if u.inFS != nil && fUsed.contains(ObjectIdentifier(u.inFS!)) { s.fragmentSlot = fSlot; samplerSlotsFS[key] = fSlot; fSlot += 1 }
                        out.samplers.append(s)
                    }
                }
                out.leaves.append(leaf)
            }
        }
        out.vertexTextureCount = vSlot
        out.fragmentTextureCount = fSlot

        // Attributes.
        let attrs = vs.globals.filter { $0.storage == .varyingIn && !$0.isBuiltin }
        var used = Set<Int>()
        var assigned: [(GLSLVariable, Int)] = []
        func slots(_ t: GLSLType) -> Int { t.matrixDims?.cols ?? 1 }
        // explicit: layout(location) wins over bindAttribLocation (ES 3.00 §4.3.8.1)
        var pendingAttrs: [GLSLVariable] = []
        for a in attrs {
            if let loc = a.location ?? attribBindings[a.name] {
                let n = slots(a.type)
                if loc + n > maxAttribs { return fail("ERROR: Attribute '\(a.name)' location out of range.") }
                for k in loc..<(loc + n) {
                    if used.contains(k) && vUsed.contains(ObjectIdentifier(a)) {
                        return fail("ERROR: Attribute '\(a.name)' aliases another attribute's location.")
                    }
                    used.insert(k)
                }
                assigned.append((a, loc))
            } else {
                pendingAttrs.append(a)
            }
        }
        for a in pendingAttrs {
            let n = slots(a.type)
            var loc = 0
            while loc + n <= maxAttribs && (loc..<(loc + n)).contains(where: { used.contains($0) }) { loc += 1 }
            if loc + n > maxAttribs {
                if vUsed.contains(ObjectIdentifier(a)) { return fail("ERROR: Too many attributes (MAX_VERTEX_ATTRIBS).") }
                continue
            }
            if vUsed.contains(ObjectIdentifier(a)) { for k in loc..<(loc + n) { used.insert(k) } }
            assigned.append((a, loc))
        }
        for (a, loc) in assigned {
            out.attributes.append(.init(name: a.name, type: a.type, location: loc, active: vUsed.contains(ObjectIdentifier(a))))
        }

        // Fragment outputs.
        var outputs: [(GLSLVariable?, Int, GLSLScalar, Int)] = []   // var, location, scalar, size (array elements expanded)
        if fs.version == 100 {
            if fs.usedBuiltins.contains("gl_FragData") {
                let n = fs.globals.first { $0.name == "gl_FragData" }?.type.arraySize ?? 1
                for i in 0..<n { outputs.append((nil, i, .float, 4)) }
            } else {
                outputs.append((nil, 0, .float, 4))
            }
        } else {
            let fouts = fs.globals.filter { $0.storage == .fragOut && !$0.isBuiltin }
            if fouts.count > 1 && fouts.contains(where: { $0.location == nil }) {
                return fail("ERROR: Must explicitly specify all locations when using multiple fragment outputs.")
            }
            for o in fouts {
                let base = o.location ?? 0
                let n = o.type.arraySize ?? 1
                for i in 0..<n {
                    if outputs.contains(where: { $0.1 == base + i }) { return fail("ERROR: Fragment output location \(base + i) is used more than once.") }
                    outputs.append((o, base + i, o.type.element.scalar ?? .float, o.type.element.vectorSize ?? 4))
                }
            }
        }
        out.outputs = outputs.map { ($0.1, $0.2, $0.3) }
        out.writesDepth = fs.usedBuiltins.contains("gl_FragDepth") || fs.usedBuiltins.contains("gl_FragDepthEXT")

        // Uniform blocks (ES 3.00): std140, one Metal buffer each.
        var blockInfos: [GLSLUniformBlockInfo] = []
        var allBlocks: [(GLSLInterfaceBlock?, GLSLInterfaceBlock?)] = []
        for b in vs.blocks { allBlocks.append((b, nil)) }
        for b in fs.blocks {
            if let i = allBlocks.firstIndex(where: { $0.0?.blockName == b.blockName }) { allBlocks[i].1 = b } else { allBlocks.append((nil, b)) }
        }
        var vBlockSlot = 0, fBlockSlot = 0
        for (vb, fb) in allBlocks {
            let b = (vb ?? fb)!
            let vActive = vb.map { blk in vUse.blocks.contains { $0 === blk } } ?? false
            let fActive = fb.map { blk in fUse.blocks.contains { $0 === blk } } ?? false
            guard vActive || fActive else { continue }
            var info = Std140.layout(b)
            if vActive { info.vertexSlot = vBlockSlot; vBlockSlot += 1 }
            if fActive { info.fragmentSlot = fBlockSlot; fBlockSlot += 1 }
            blockInfos.append(info)
        }
        if vBlockSlot > WebGLMetalSlots.maxBlocks || fBlockSlot > WebGLMetalSlots.maxBlocks {
            return fail("ERROR: Too many uniform blocks.")
        }
        out.blocks = blockInfos

        // Varying locations: by sorted name.
        let sortedVaryings = varyings.sorted { $0.name < $1.name }
        out.usesFlat = sortedVaryings.contains { $0.fsVar.flat || $0.type.scalar == .int || $0.type.scalar == .uint }

        var src = Self.prelude
        let common = EmitContext(uniforms: uniforms.map { ($0.name, $0.type) }, offsets: offsets,
                                 varyings: sortedVaryings.map { ($0.name, $0.type, $0.fsVar.flat, $0.fsVar.centroid) },
                                 attributes: out.attributes, outputs: outputs.map { ($0.0, $0.1, $0.2, $0.3) },
                                 samplerSlotsVS: samplerSlotsVS, samplerSlotsFS: samplerSlotsFS, blocks: blockInfos,
                                 vsStructs: vs.structs, fsStructs: fs.structs)
        let vEmit = StageEmitter(ast: vs, use: vUse, ctx: common)
        let fEmit = StageEmitter(ast: fs, use: fUse, ctx: common)
        src += vEmit.emit()
        src += fEmit.emit()
        out.source = src
        out.ok = true
        return out
    }

    static func sameType(_ a: GLSLType, _ b: GLSLType) -> Bool {
        if a.arraySize != b.arraySize { return false }
        switch (a.base, b.base) {
        case (.structure(let x), .structure(let y)):
            guard x.name == y.name, x.fields.count == y.fields.count else { return false }
            return zip(x.fields, y.fields).allSatisfy { $0.name == $1.name && sameType($0.type, $1.type) }
        default:
            return a.base == b.base
        }
    }

    private static func structHasSamplerField(_ t: GLSLType) -> Bool {
        guard let s = t.structDef else { return false }
        return s.fields.contains { $0.type.isSampler || structHasSamplerField($0.type) || ($0.type.isArray && $0.type.element.isSampler) }
    }

    /// GL's uniform leaves: arrays of basic types are one leaf ("a[0]", size N); structs and arrays of
    /// structs are expanded member by member.
    private func enumerateLeaves(name: String, type: GLSLType, offset: Int, _ f: (WebGLUniformLeaf) -> Void) {
        if let n = type.arraySize {
            let el = type.element
            let (s, a) = MSLLayout.sizeAlign(el)
            let stride = MSLLayout.roundUp(s, a)
            if el.isStruct {
                for i in 0..<n { enumerateLeaves(name: "\(name)[\(i)]", type: el, offset: offset < 0 ? -1 : offset + i * stride, f) }
                return
            }
            f(WebGLUniformLeaf(name: name + "[0]", baseName: name, type: el, arraySize: n, offset: el.isSampler ? -1 : offset, stride: stride))
            return
        }
        if let st = type.structDef {
            let offs = MSLLayout.fieldOffsets(st)
            for (i, fd) in st.fields.enumerated() {
                enumerateLeaves(name: "\(name).\(fd.name)", type: fd.type, offset: offset < 0 || offs[i] < 0 ? -1 : offset + offs[i], f)
            }
            return
        }
        let (s, a) = MSLLayout.sizeAlign(type)
        f(WebGLUniformLeaf(name: name, baseName: name, type: type, arraySize: 1, offset: type.isSampler ? -1 : offset,
                           stride: MSLLayout.roundUp(s, a)))
    }

    // MARK: Prelude (helpers shared by both stages)

    static let prelude = """
    #include <metal_stdlib>
    using namespace metal;
    #pragma clang diagnostic ignored "-Wunused-variable"
    #pragma clang diagnostic ignored "-Wunused-function"
    #pragma clang diagnostic ignored "-Wunused-value"
    #pragma clang diagnostic ignored "-Wparentheses-equality"
    #pragma clang diagnostic ignored "-Wsometimes-uninitialized"
    #pragma clang diagnostic ignored "-Wuninitialized"
    #pragma clang diagnostic ignored "-Wmissing-braces"
    #pragma clang diagnostic ignored "-Wreturn-type"
    #pragma clang diagnostic ignored "-Wconditional-uninitialized"
    template <typename T, typename U> inline T rn_mod(T x, U y) { return x - y * floor(x / y); }
    inline float rn_radians(float x) { return x * 0.017453292519943295f; }
    template <int N> inline vec<float, N> rn_radians(vec<float, N> x) { return x * 0.017453292519943295f; }
    inline float rn_degrees(float x) { return x * 57.29577951308232f; }
    template <int N> inline vec<float, N> rn_degrees(vec<float, N> x) { return x * 57.29577951308232f; }
    inline float rn_dot(float a, float b) { return a * b; }
    template <typename T> inline float rn_dot(T a, T b) { return dot(a, b); }
    inline float rn_length(float a) { return abs(a); }
    template <typename T> inline float rn_length(T a) { return length(a); }
    inline float rn_distance(float a, float b) { return abs(a - b); }
    template <typename T> inline float rn_distance(T a, T b) { return distance(a, b); }
    inline float rn_normalize(float a) { return a == 0.0f ? 0.0f : sign(a); }
    template <typename T> inline T rn_normalize(T a) { return normalize(a); }
    inline float rn_faceforward(float n, float i, float r) { return r * i < 0.0f ? n : -n; }
    template <typename T> inline T rn_faceforward(T n, T i, T r) { return dot(r, i) < 0.0f ? n : -n; }
    inline float rn_reflect(float i, float n) { return i - 2.0f * n * i * n; }
    template <typename T> inline T rn_reflect(T i, T n) { return i - 2.0f * dot(n, i) * n; }
    inline float rn_refract(float i, float n, float eta) {
      float d = n * i; float k = 1.0f - eta * eta * (1.0f - d * d);
      return k < 0.0f ? 0.0f : eta * i - (eta * d + sqrt(k)) * n;
    }
    template <typename T> inline T rn_refract(T i, T n, float eta) {
      float d = dot(n, i); float k = 1.0f - eta * eta * (1.0f - d * d);
      return k < 0.0f ? T(0.0f) : eta * i - (eta * d + sqrt(k)) * n;
    }
    template <typename T> inline T rn_inversesqrt(T x) { return rsqrt(x); }
    template <int C, int R> inline matrix<float, C, R> rn_compmul(matrix<float, C, R> a, matrix<float, C, R> b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a[i] * b[i]; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_mat_add_s(matrix<float, C, R> a, float b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a[i] + b; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_mat_sub_s(matrix<float, C, R> a, float b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a[i] - b; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_s_sub_mat(float a, matrix<float, C, R> b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a - b[i]; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_mat_div_s(matrix<float, C, R> a, float b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a[i] / b; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_s_div_mat(float a, matrix<float, C, R> b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a / b[i]; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_mat_div(matrix<float, C, R> a, matrix<float, C, R> b) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = a[i] / b[i]; return r;
    }
    template <int C, int R> inline matrix<float, C, R> rn_mat_neg(matrix<float, C, R> a) {
      matrix<float, C, R> r; for (int i = 0; i < C; i++) r[i] = -a[i]; return r;
    }
    template <int C, int R> inline bool rn_mat_eq(matrix<float, C, R> a, matrix<float, C, R> b) {
      for (int i = 0; i < C; i++) if (any(a[i] != b[i])) return false; return true;
    }
    template <int C, int R> inline matrix<float, C, R> rn_outer(vec<float, R> c, vec<float, C> r) {
      matrix<float, C, R> m; for (int i = 0; i < C; i++) m[i] = c * r[i]; return m;
    }
    inline float2x2 rn_inverse(float2x2 m) {
      float d = m[0][0] * m[1][1] - m[1][0] * m[0][1];
      return float2x2(float2(m[1][1], -m[0][1]), float2(-m[1][0], m[0][0])) * (1.0f / d);
    }
    inline float3x3 rn_inverse(float3x3 m) {
      float a00 = m[0][0], a01 = m[0][1], a02 = m[0][2], a10 = m[1][0], a11 = m[1][1], a12 = m[1][2], a20 = m[2][0], a21 = m[2][1], a22 = m[2][2];
      float b01 = a22 * a11 - a12 * a21, b11 = -a22 * a10 + a12 * a20, b21 = a21 * a10 - a11 * a20;
      float det = a00 * b01 + a01 * b11 + a02 * b21;
      return float3x3(float3(b01, (-a22 * a01 + a02 * a21), (a12 * a01 - a02 * a11)),
                      float3(b11, (a22 * a00 - a02 * a20), (-a12 * a00 + a02 * a10)),
                      float3(b21, (-a21 * a00 + a01 * a20), (a11 * a00 - a01 * a10))) * (1.0f / det);
    }
    inline float4x4 rn_inverse(float4x4 m) {
      float a00 = m[0][0], a01 = m[0][1], a02 = m[0][2], a03 = m[0][3], a10 = m[1][0], a11 = m[1][1], a12 = m[1][2], a13 = m[1][3];
      float a20 = m[2][0], a21 = m[2][1], a22 = m[2][2], a23 = m[2][3], a30 = m[3][0], a31 = m[3][1], a32 = m[3][2], a33 = m[3][3];
      float b00 = a00 * a11 - a01 * a10, b01 = a00 * a12 - a02 * a10, b02 = a00 * a13 - a03 * a10, b03 = a01 * a12 - a02 * a11;
      float b04 = a01 * a13 - a03 * a11, b05 = a02 * a13 - a03 * a12, b06 = a20 * a31 - a21 * a30, b07 = a20 * a32 - a22 * a30;
      float b08 = a20 * a33 - a23 * a30, b09 = a21 * a32 - a22 * a31, b10 = a21 * a33 - a23 * a31, b11 = a22 * a33 - a23 * a32;
      float det = b00 * b11 - b01 * b10 + b02 * b09 + b03 * b08 - b04 * b07 + b05 * b06;
      return float4x4(float4(a11 * b11 - a12 * b10 + a13 * b09, a02 * b10 - a01 * b11 - a03 * b09, a31 * b05 - a32 * b04 + a33 * b03, a22 * b04 - a21 * b05 - a23 * b03),
                      float4(a12 * b08 - a10 * b11 - a13 * b07, a00 * b11 - a02 * b08 + a03 * b07, a32 * b02 - a30 * b05 - a33 * b01, a20 * b05 - a22 * b02 + a23 * b01),
                      float4(a10 * b10 - a11 * b08 + a13 * b06, a01 * b08 - a00 * b10 - a03 * b06, a30 * b04 - a31 * b02 + a33 * b00, a21 * b02 - a20 * b04 - a23 * b00),
                      float4(a11 * b07 - a10 * b09 - a12 * b06, a00 * b09 - a01 * b07 + a02 * b06, a31 * b01 - a30 * b03 - a32 * b00, a20 * b03 - a21 * b01 + a22 * b00)) * (1.0f / det);
    }
    inline uint rn_packHalf2x16(float2 v) { return as_type<uint>(half2(v)); }
    inline float2 rn_unpackHalf2x16(uint v) { return float2(as_type<half2>(v)); }
    template <typename T> inline T rn_roundEven(T x) { return rint(x); }
    // texelFetch out of range returns 0 (WebGL robust buffer access).
    template <typename T> inline vec<T, 4> rn_fetch(texture2d<T> t, int2 p, int lod) {
      if (lod < 0 || uint(lod) >= t.get_num_mip_levels()) return vec<T, 4>(0);
      uint w = t.get_width(lod), h = t.get_height(lod);
      if (p.x < 0 || p.y < 0 || uint(p.x) >= w || uint(p.y) >= h) return vec<T, 4>(0);
      return t.read(uint2(p), uint(lod));
    }
    template <typename T> inline vec<T, 4> rn_fetch(texture3d<T> t, int3 p, int lod) {
      if (lod < 0 || uint(lod) >= t.get_num_mip_levels()) return vec<T, 4>(0);
      if (any(p < 0) || uint(p.x) >= t.get_width(lod) || uint(p.y) >= t.get_height(lod) || uint(p.z) >= t.get_depth(lod)) return vec<T, 4>(0);
      return t.read(uint3(p), uint(lod));
    }
    template <typename T> inline vec<T, 4> rn_fetch(texture2d_array<T> t, int3 p, int lod) {
      if (lod < 0 || uint(lod) >= t.get_num_mip_levels()) return vec<T, 4>(0);
      if (any(p < 0) || uint(p.x) >= t.get_width(lod) || uint(p.y) >= t.get_height(lod) || uint(p.z) >= t.get_array_size()) return vec<T, 4>(0);
      return t.read(uint2(p.xy), uint(p.z), uint(lod));
    }
    template <typename T> inline vec<T, 4> rn_s4(vec<T, 4> v) { return v; }
    inline float4 rn_s4(float v) { return float4(v, 0.0f, 0.0f, 1.0f); }

    """
}

private extension GLSLLinkedProgram {
    func withLog(_ extra: String?) -> GLSLLinkedProgram {
        guard let extra else { return self }
        var p = self
        p.log = extra + "\n"
        return p
    }
}

/// Metal argument slots the context and the emitter agree on.
nonisolated enum WebGLMetalSlots {
    static let uniforms = 0
    /// Uniform blocks: buffers 1...7.
    static let firstBlock = 1
    static let maxBlocks = 7
    /// Vertex attribute buffers: one per attribute location, 8 + location.
    static let firstAttribute = 8
    /// Constant (disabled-array) attribute values: one buffer, 16 bytes per location.
    static let constantAttributes = 24
}

// MARK: - Per-stage emission

nonisolated struct EmitContext {
    var uniforms: [(name: String, type: GLSLType)]
    var offsets: [String: Int]
    var varyings: [(name: String, type: GLSLType, flat: Bool, centroid: Bool)]
    var attributes: [GLSLLinkedProgram.Attribute]
    var outputs: [(GLSLVariable?, Int, GLSLScalar, Int)]
    var samplerSlotsVS: [String: Int]
    var samplerSlotsFS: [String: Int]
    var blocks: [GLSLUniformBlockInfo]
    var vsStructs: [GLSLStruct]
    var fsStructs: [GLSLStruct]
}

nonisolated final class StageEmitter {
    let ast: GLSLShaderAST
    let use: (globals: [GLSLVariable], blocks: [GLSLInterfaceBlock], functions: [GLSLFunction])
    let ctx: EmitContext
    let ns: String
    private var helpers: [String: String] = [:]   // key → definition
    private var helperOrder: [String] = []
    private var structNames: [ObjectIdentifier: String] = [:]
    private var emittedStructKeys: Set<String> = []
    private var structDefs = ""
    private var structEqualities = ""
    private var tempCounter = 0

    init(ast: GLSLShaderAST, use: (globals: [GLSLVariable], blocks: [GLSLInterfaceBlock], functions: [GLSLFunction]), ctx: EmitContext) {
        self.ast = ast; self.use = use; self.ctx = ctx
        ns = ast.stage == .vertex ? "vs" : "fs"
    }

    var isVertex: Bool { ast.stage == .vertex }

    // MARK: Names

    func varName(_ v: GLSLVariable) -> String {
        if v.isBuiltin {
            switch v.name {
            case "gl_Position": return "rn_Position"
            case "gl_PointSize": return "rn_PointSize"
            case "gl_FragCoord": return "rn_FragCoord"
            case "gl_FrontFacing": return "rn_FrontFacing"
            case "gl_PointCoord": return "rn_PointCoord"
            case "gl_FragColor": return "rn_FragColor"
            case "gl_FragData": return "rn_FragData"
            case "gl_FragDepth", "gl_FragDepthEXT": return "rn_FragDepth"
            case "gl_VertexID": return "rn_VertexID"
            case "gl_InstanceID": return "rn_InstanceID"
            case "gl_DepthRange": return "rn_DepthRange"
            default: return v.name
            }
        }
        return "v_" + v.name
    }

    func structName(_ s: GLSLStruct) -> String {
        if let n = structNames[ObjectIdentifier(s)] { return n }
        // Global structs keep their GLSL name (they must match across stages for uniforms).
        let isGlobal = ctx.uniforms.contains { u in Self.usesStruct(u.type, named: s.name) } || ast.structs.first { $0.name == s.name } === s
        let n = isGlobal ? "S_" + s.name : "S_\(s.name)_\(s.serial)"
        structNames[ObjectIdentifier(s)] = n
        return n
    }

    static func usesStruct(_ t: GLSLType, named n: String) -> Bool {
        guard let s = t.structDef else { return false }
        if s.name == n { return true }
        return s.fields.contains { usesStruct($0.type, named: n) }
    }

    func typeName(_ t: GLSLType) -> String {
        if let n = t.arraySize { return "array<\(typeName(t.element)), \(n)>" }
        switch t.base {
        case .void: return "void"
        case .scalar(let s): return s.name
        case .vector(let s, let n): return "\(s.name)\(n)"
        case .matrix(let c, let r): return "float\(c)x\(r)"
        case .sampler(let k): return Self.textureType(k)
        case .structure(let s): return structName(s)
        }
    }

    static func textureType(_ k: GLSLSamplerKind) -> String {
        let comp = k.resultScalar == .int ? "int" : k.resultScalar == .uint ? "uint" : "float"
        if k.isShadow {
            switch k.dim {
            case .cube: return "depthcube<float>"
            case .array2D: return "depth2d_array<float>"
            default: return "depth2d<float>"
            }
        }
        switch k.dim {
        case .d2: return "texture2d<\(comp)>"
        case .cube: return "texturecube<\(comp)>"
        case .d3: return "texture3d<\(comp)>"
        case .array2D: return "texture2d_array<\(comp)>"
        }
    }

    // MARK: Structs

    /// Emits `s` (and the structs its fields use) once.
    private func emitStruct(_ s: GLSLStruct) {
        let name = structName(s)
        guard emittedStructKeys.insert(name).inserted else { return }
        for f in s.fields { if let inner = f.type.structDef { emitStruct(inner) } else if f.type.isArray, let inner = f.type.element.structDef { emitStruct(inner) } }
        var d = "struct \(name) {\n"
        for f in s.fields { d += "  \(typeName(f.type)) m_\(f.name);\n" }
        d += "};\n"
        structDefs += d
        // Equality helper (used by == on structs): declared here, defined after the helpers it may call.
        structDefs += "inline bool rn_eq(\(name) a, \(name) b);\n"
        var eq = "inline bool rn_eq(\(name) a, \(name) b) { return true"
        for f in s.fields { eq += " && " + equalityExpr("a.m_\(f.name)", "b.m_\(f.name)", f.type) }
        eq += "; }\n"
        structEqualities += eq
    }

    private func equalityExpr(_ a: String, _ b: String, _ t: GLSLType) -> String {
        if let n = t.arraySize {
            let key = "eq_arr_\(typeName(t))"
            let fn = "rn_eqa\(helperIndex(key))"
            addHelper(key, "inline bool \(fn)(\(typeName(t)) a, \(typeName(t)) b) { for (int i = 0; i < \(n); i++) if (!(\(equalityExpr("a[i]", "b[i]", t.element)))) return false; return true; }")
            return "\(fn)(\(a), \(b))"
        }
        if t.isStruct { return "rn_eq(\(a), \(b))" }
        if t.isMatrix { return "rn_mat_eq(\(a), \(b))" }
        if t.isVector { return "all(\(a) == \(b))" }
        return "(\(a) == \(b))"
    }

    private var helperIndexes: [String: Int] = [:]
    private func helperIndex(_ key: String) -> Int {
        if let i = helperIndexes[key] { return i }
        let i = helperIndexes.count
        helperIndexes[key] = i
        return i
    }
    func std140HelperIndex(_ key: String) -> Int { helperIndex(key) }
    func hasHelper(_ key: String) -> Bool { helpers[key] != nil }
    func registerHelper(_ key: String, _ def: String) { addHelper(key, def) }
    private func addHelper(_ key: String, _ def: String) {
        guard helpers[key] == nil else { return }
        helpers[key] = def
        helperOrder.append(key)
    }

    // MARK: Emit

    func emit() -> String {
        // Structs: the stage's own + those of every program uniform (same names both stages).
        for s in ast.structs { emitStruct(s) }
        for u in ctx.uniforms {
            if let s = u.type.structDef ?? (u.type.isArray ? u.type.element.structDef : nil) {
                if let own = ast.structs.first(where: { $0.name == s.name }) { emitStruct(own) } else { emitStruct(s) }
            }
        }
        for b in ctx.blocks { _ = b }

        var body = ""
        // Uniform buffer.
        var ub = "struct rn_Uniforms {\n"
        var pad = 0
        var at = 0
        for u in ctx.uniforms where !u.type.isSampler && !(u.type.isArray && u.type.element.isSampler) {
            let off = ctx.offsets[u.name] ?? 0
            let (s, _) = MSLLayout.sizeAlign(u.type)
            if off > at { ub += "  char rn_pad\(pad)[\(off - at)];\n"; pad += 1 }
            // Struct-typed uniforms use this stage's struct name for that GLSL struct.
            ub += "  \(uniformTypeName(u.type)) v_\(u.name);\n"
            at = off + s
        }
        if at == 0 { ub += "  float4 rn_unused;\n" }
        ub += "};\n"
        body += ub

        // Uniform blocks (std140 storage structs).
        for b in ctx.blocks { body += Std140.emitStorage(b, emitter: self) }

        // Stage interface structs.
        if isVertex {
            var vin = "struct rn_In {\n"
            for a in ctx.attributes where a.active {
                let n = a.type.matrixDims?.cols ?? 1
                let comp = a.type.scalar ?? .float
                let vt = comp == .float ? "float4" : comp == .int ? "int4" : "uint4"
                for k in 0..<n { vin += "  \(vt) a\(a.location + k) [[attribute(\(a.location + k))]];\n" }
            }
            vin += "};\n"
            body += vin
            var vout = "struct rn_Out {\n  float4 rn_pos [[position, invariant]];\n  float rn_psize [[point_size]];\n"
            for (i, v) in ctx.varyings.enumerated() { vout += varyingDecl(v.type, name: "o\(i)", loc: i, flat: v.flat, centroid: v.centroid, fragment: false) }
            vout += "};\n"
            body += vout
        } else {
            var fin = "struct rn_In {\n"
            for (i, v) in ctx.varyings.enumerated() { fin += varyingDecl(v.type, name: "o\(i)", loc: i, flat: v.flat, centroid: v.centroid, fragment: true) }
            fin += "};\n"
            body += fin
            var fout = "struct rn_Out {\n"
            for o in ctx.outputs {
                let st = o.2 == .float ? "float" : o.2 == .int ? "int" : "uint"
                fout += "  \(st)4 c\(o.1) [[color(\(o.1))]];\n"
            }
            if ast.usedBuiltins.contains("gl_FragDepth") || ast.usedBuiltins.contains("gl_FragDepthEXT") {
                fout += "  float rn_depth [[depth(any)]];\n"
            }
            fout += "};\n"
            body += fout
        }

        // The shader struct: globals + functions.
        var sh = "struct rn_Shader {\n  constant rn_Uniforms* rn_u;\n"
        for b in ctx.blocks where (isVertex ? b.vertexSlot : b.fragmentSlot) != nil {
            sh += "  constant \(Std140.storageName(b)) * rn_blk_\(b.name);\n"
        }
        // Samplers.
        for u in ctx.uniforms {
            let el = u.type.isArray ? u.type.element : u.type
            guard let k = el.samplerKind else { continue }
            let slots = isVertex ? ctx.samplerSlotsVS : ctx.samplerSlotsFS
            if let n = u.type.arraySize {
                guard slots[u.name + "[0]"] != nil else { continue }
                sh += "  array<\(Self.textureType(k)), \(n)> v_\(u.name); array<sampler, \(n)> rn_smp_\(u.name);\n"
            } else {
                guard slots[u.name] != nil else { continue }
                sh += "  \(Self.textureType(k)) v_\(u.name); sampler rn_smp_\(u.name);\n"
            }
        }
        // Built-ins.
        if isVertex {
            sh += "  float4 rn_Position; float rn_PointSize; int rn_VertexID; int rn_InstanceID;\n"
        } else {
            sh += "  float4 rn_FragCoord; bool rn_FrontFacing; float2 rn_PointCoord; float rn_FragDepth;\n"
            if ast.version == 100 {
                let n = ast.globals.first { $0.name == "gl_FragData" }?.type.arraySize ?? 1
                sh += "  float4 rn_FragColor; array<float4, \(n)> rn_FragData;\n"
            }
        }
        sh += "  struct { float m_near; float m_far; float m_diff; } rn_DepthRange;\n"
        // GLSL globals (ins, outs, plain globals, consts).
        for g in ast.globals where g.storage != .uniform && !g.isBuiltin {
            sh += "  \(typeName(g.type)) \(varName(g));\n"
        }
        // Global initializers.
        sh += "  void rn_init() {\n"
        for g in ast.globals where g.storage != .uniform && !g.isBuiltin {
            if let i = g.initializer {
                sh += "    \(varName(g)) = \(expr(i));\n"
            } else if g.storage == .global || g.storage == .varyingOut || g.storage == .fragOut {
                sh += "    \(varName(g)) = {};\n"   // ANGLE zero-initializes globals and outputs for WebGL
            }
        }
        sh += "  }\n"
        // Functions (only the reachable ones).
        for f in use.functions {
            sh += function(f)
        }
        sh += "};\n"
        body += sh

        // Entry point.
        body += isVertex ? vertexEntry() : fragmentEntry()

        var result = "namespace \(ns) {\n" + structDefs
        for k in helperOrder { result += helpers[k]! + "\n" }
        result += structEqualities
        // The entry point refers to rn_Shader, so close the namespace before it.
        let entryMarker = isVertex ? "vertex " : "fragment "
        if let r = body.range(of: "\n" + entryMarker, options: .backwards) {
            result += body[..<r.lowerBound] + "\n}\n" + body[r.lowerBound...]
        } else {
            result += body + "\n}\n"
        }
        return result + "\n"
    }

    private func uniformTypeName(_ t: GLSLType) -> String {
        if let n = t.arraySize { return "array<\(uniformTypeName(t.element)), \(n)>" }
        if let s = t.structDef {
            if let own = ast.structs.first(where: { $0.name == s.name }) { return structName(own) }
            return structName(s)
        }
        return typeName(t)
    }

    private func varyingDecl(_ t: GLSLType, name: String, loc: Int, flat: Bool, centroid: Bool, fragment: Bool) -> String {
        var attr = "user(locn\(loc))"
        if fragment {
            if flat || t.scalar == .int || t.scalar == .uint { attr += ", flat" }
            else if centroid { attr += ", centroid_perspective" }
        }
        if let n = t.arraySize {
            // Arrays: one member per element.
            var s = ""
            for i in 0..<n { s += "  \(typeName(t.element)) \(name)_\(i) [[user(locn\(loc)_\(i))\(fragment && (flat || t.element.scalar != .float) ? ", flat" : "")]];\n" }
            return s
        }
        return "  \(typeName(t)) \(name) [[\(attr)]];\n"
    }

    private func vertexEntry() -> String {
        var params = ["\(ns)::rn_In rn_in [[stage_in]]", "constant \(ns)::rn_Uniforms& rn_uniforms [[buffer(\(WebGLMetalSlots.uniforms))]]",
                      "uint rn_vid [[vertex_id]]", "uint rn_iid [[instance_id]]"]
        var setup = "  \(ns)::rn_Shader s;\n  s.rn_u = &rn_uniforms;\n"
        for b in ctx.blocks { if let slot = b.vertexSlot {
            params.append("constant uchar* rn_b\(slot) [[buffer(\(WebGLMetalSlots.firstBlock + slot))]]")
            setup += "  s.rn_blk_\(b.name) = rn_b\(slot);\n"
        } }
        setup += samplerSetup(&params, slots: ctx.samplerSlotsVS)
        setup += "  s.rn_VertexID = int(rn_vid); s.rn_InstanceID = int(rn_iid);\n"
        setup += "  s.rn_Position = float4(0.0f); s.rn_PointSize = 1.0f;\n"
        setup += "  s.rn_DepthRange.m_near = 0.0f; s.rn_DepthRange.m_far = 1.0f; s.rn_DepthRange.m_diff = 1.0f;\n"
        setup += "  s.rn_init();\n"
        for a in ctx.attributes where a.active {
            guard let g = ast.globals.first(where: { $0.name == a.name && $0.storage == .varyingIn }) else { continue }
            if let (c, r) = a.type.matrixDims {
                var cols: [String] = []
                for k in 0..<c { cols.append("rn_in.a\(a.location + k).\(String("xyzw".prefix(r)))") }
                setup += "  s.\(varName(g)) = float\(c)x\(r)(\(cols.joined(separator: ", ")));\n"
            } else {
                let n = a.type.vectorSize ?? 1
                setup += "  s.\(varName(g)) = rn_in.a\(a.location)\(n == 4 ? "" : "." + String("xyzw".prefix(n)));\n"
            }
        }
        var tail = "  s.f_main();\n  \(ns)::rn_Out o;\n"
        tail += "  float4 p = s.rn_Position;\n  o.rn_pos = float4(p.x, -p.y, (p.z + p.w) * 0.5f, p.w);\n  o.rn_psize = s.rn_PointSize;\n"
        for (i, v) in ctx.varyings.enumerated() {
            guard let g = ast.globals.first(where: { $0.name == v.name && $0.storage == .varyingOut }) else {
                if let n = v.type.arraySize { for k in 0..<n { tail += "  o.o\(i)_\(k) = {};\n" } } else { tail += "  o.o\(i) = {};\n" }
                continue
            }
            if let n = v.type.arraySize { for k in 0..<n { tail += "  o.o\(i)_\(k) = s.\(varName(g))[\(k)];\n" } }
            else { tail += "  o.o\(i) = s.\(varName(g));\n" }
        }
        tail += "  return o;\n}\n"
        return "vertex \(ns)::rn_Out rn_vertex(\(params.joined(separator: ", "))) {\n" + setup + tail
    }

    private func fragmentEntry() -> String {
        var params = ["\(ns)::rn_In rn_in [[stage_in]]", "constant \(ns)::rn_Uniforms& rn_uniforms [[buffer(\(WebGLMetalSlots.uniforms))]]",
                      "float4 rn_fc [[position]]", "bool rn_ff [[front_facing]]"]
        if ast.usedBuiltins.contains("gl_PointCoord") { params.append("float2 rn_pc [[point_coord]]") }
        var setup = "  \(ns)::rn_Shader s;\n  s.rn_u = &rn_uniforms;\n"
        for b in ctx.blocks { if let slot = b.fragmentSlot {
            params.append("constant uchar* rn_b\(slot) [[buffer(\(WebGLMetalSlots.firstBlock + slot))]]")
            setup += "  s.rn_blk_\(b.name) = rn_b\(slot);\n"
        } }
        setup += samplerSetup(&params, slots: ctx.samplerSlotsFS)
        setup += "  s.rn_FragCoord = rn_fc; s.rn_FrontFacing = rn_ff;\n"
        setup += ast.usedBuiltins.contains("gl_PointCoord") ? "  s.rn_PointCoord = float2(rn_pc.x, 1.0f - rn_pc.y);\n" : "  s.rn_PointCoord = float2(0.5f);\n"
        setup += "  s.rn_FragDepth = rn_fc.z;\n"
        setup += "  s.rn_DepthRange.m_near = 0.0f; s.rn_DepthRange.m_far = 1.0f; s.rn_DepthRange.m_diff = 1.0f;\n"
        setup += "  s.rn_init();\n"
        if ast.version == 100 { setup += "  s.rn_FragColor = float4(0.0f); s.rn_FragData = {};\n" }
        for (i, v) in ctx.varyings.enumerated() {
            guard let g = ast.globals.first(where: { $0.name == v.name && $0.storage == .varyingIn }) else { continue }
            if let n = v.type.arraySize { for k in 0..<n { setup += "  s.\(varName(g))[\(k)] = rn_in.o\(i)_\(k);\n" } }
            else { setup += "  s.\(varName(g)) = rn_in.o\(i);\n" }
        }
        var tail = "  s.f_main();\n  \(ns)::rn_Out o;\n"
        for o in ctx.outputs {
            if ast.version == 100 {
                tail += ast.usedBuiltins.contains("gl_FragData") ? "  o.c\(o.1) = s.rn_FragData[\(o.1)];\n" : "  o.c\(o.1) = s.rn_FragColor;\n"
            } else if let g = o.0 {
                let base = g.location ?? 0
                let access = g.type.isArray ? "s.\(varName(g))[\(o.1 - base)]" : "s.\(varName(g))"
                let st = o.2 == .float ? "float" : o.2 == .int ? "int" : "uint"
                switch o.3 {
                case 1: tail += "  o.c\(o.1) = \(st)4(\(access), 0, 0, 1);\n"
                case 2: tail += "  o.c\(o.1) = \(st)4(\(access), 0, 1);\n"
                case 3: tail += "  o.c\(o.1) = \(st)4(\(access), 1);\n"
                default: tail += "  o.c\(o.1) = \(access);\n"
                }
            }
        }
        if ast.usedBuiltins.contains("gl_FragDepth") || ast.usedBuiltins.contains("gl_FragDepthEXT") {
            tail += "  o.rn_depth = s.rn_FragDepth;\n"
        }
        tail += "  return o;\n}\n"
        return "fragment \(ns)::rn_Out rn_fragment(\(params.joined(separator: ", "))) {\n" + setup + tail
    }

    private func samplerSetup(_ params: inout [String], slots: [String: Int]) -> String {
        var s = ""
        for u in ctx.uniforms {
            let el = u.type.isArray ? u.type.element : u.type
            guard let k = el.samplerKind else { continue }
            if let n = u.type.arraySize {
                for i in 0..<n {
                    guard let slot = slots["\(u.name)[\(i)]"] else { continue }
                    params.append("\(Self.textureType(k)) rn_t\(slot) [[texture(\(slot))]]")
                    params.append("sampler rn_s\(slot) [[sampler(\(slot))]]")
                    s += "  s.v_\(u.name)[\(i)] = rn_t\(slot); s.rn_smp_\(u.name)[\(i)] = rn_s\(slot);\n"
                }
            } else if let slot = slots[u.name] {
                params.append("\(Self.textureType(k)) rn_t\(slot) [[texture(\(slot))]]")
                params.append("sampler rn_s\(slot) [[sampler(\(slot))]]")
                s += "  s.v_\(u.name) = rn_t\(slot); s.rn_smp_\(u.name) = rn_s\(slot);\n"
            }
        }
        return s
    }

    // MARK: Functions

    private func function(_ f: GLSLFunction) -> String {
        let ps = f.params.enumerated().map { (i, p) -> String in
            let name = p.name.isEmpty ? "rn_unnamed\(i)" : varName(p)
            if p.type.isSampler || (p.type.isArray && p.type.element.isSampler) {
                let smp = p.type.isArray ? "array<sampler, \(p.type.arraySize!)>" : "sampler"
                return "\(typeName(p.type)) \(name), \(smp) rn_smp_\(p.name.isEmpty ? "unnamed\(i)" : p.name)"
            }
            switch p.paramQualifier {
            case .in: return "\(typeName(p.type)) \(name)"
            case .out, .inout: return "thread \(typeName(p.type))& \(name)"
            }
        }
        var s = "  \(typeName(f.returnType)) f_\(f.name)(\(ps.joined(separator: ", "))) {\n"
        for p in f.params where p.paramQualifier == .out && !p.name.isEmpty {
            s += "    \(varName(p)) = {};\n"   // GL: out parameters start undefined; zero them like ANGLE
        }
        for st in f.body ?? [] { s += stmt(st, indent: "    ") }
        if !f.returnType.isVoid { s += "    return {};\n" }
        s += "  }\n"
        return s
    }

    // MARK: Statements

    private func stmt(_ s: GLSLStmt, indent: String) -> String {
        switch s {
        case .declaration(let vars):
            var out = ""
            for v in vars {
                if let i = v.initializer {
                    out += "\(indent)\(typeName(v.type)) \(varName(v)) = \(expr(i));\n"
                } else {
                    out += "\(indent)\(typeName(v.type)) \(varName(v)) = {};\n"
                }
            }
            return out
        case .expression(let e):
            return "\(indent)\(expr(e, top: true));\n"
        case .block(let list):
            var out = "\(indent){\n"
            for x in list { out += stmt(x, indent: indent + "  ") }
            return out + "\(indent)}\n"
        case .ifElse(let c, let t, let e):
            var out = "\(indent)if (\(expr(c, top: true))) {\n" + stmtBody(t, indent: indent + "  ") + "\(indent)}"
            if let e { out += " else {\n" + stmtBody(e, indent: indent + "  ") + "\(indent)}" }
            return out + "\n"
        case .forLoop(let i, let c, let inc, let body):
            // Declarations in the init-statement stay in the loop's scope: emit as a block.
            var out = "\(indent){\n"
            var initText = ""
            if let i {
                switch i {
                case .declaration:
                    out += stmt(i, indent: indent + "  ")
                case .expression(let e):
                    initText = expr(e, top: true)
                default: break
                }
            }
            out += "\(indent)  for (\(initText); \(c.map { expr($0, top: true) } ?? ""); \(inc.map { expr($0, top: true) } ?? "")) {\n"
            out += stmtBody(body, indent: indent + "    ")
            out += "\(indent)  }\n\(indent)}\n"
            return out
        case .whileLoop(let c, let body):
            return "\(indent)while (\(expr(c, top: true))) {\n" + stmtBody(body, indent: indent + "  ") + "\(indent)}\n"
        case .doWhile(let body, let c):
            return "\(indent)do {\n" + stmtBody(body, indent: indent + "  ") + "\(indent)} while (\(expr(c, top: true)));\n"
        case .returnStmt(let e):
            if let e { return "\(indent)return \(expr(e, top: true));\n" }
            return "\(indent)return;\n"
        case .breakStmt: return "\(indent)break;\n"
        case .continueStmt: return "\(indent)continue;\n"
        case .discard: return "\(indent)discard_fragment();\n"
        case .switchStmt(let e, let list):
            var out = "\(indent)switch (\(expr(e, top: true))) {\n"
            for x in list {
                if case .caseLabel(let c) = x {
                    out += c.map { "\(indent)case \(expr($0, top: true)):\n" } ?? "\(indent)default:\n"
                } else {
                    // Declarations inside a case need their own scope in C++.
                    if case .declaration = x { out += "\(indent)  {\n" + stmt(x, indent: indent + "    ") + "\(indent)  }\n" }
                    else { out += stmt(x, indent: indent + "  ") }
                }
            }
            return out + "\(indent)}\n"
        case .caseLabel: return ""
        case .empty: return ""
        }
    }

    private func stmtBody(_ s: GLSLStmt, indent: String) -> String {
        if case .block(let list) = s {
            var out = ""
            for x in list { out += stmt(x, indent: indent) }
            return out
        }
        return stmt(s, indent: indent)
    }

    // MARK: Expressions

    func expr(_ e: GLSLExpr, top: Bool = false) -> String {
        switch e.kind {
        case .intLit(let v): return v < 0 ? "(\(v))" : "\(v)"
        case .uintLit(let v): return "\(v)u"
        case .floatLit(let d): return Self.floatLiteral(d)
        case .boolLit(let b): return b ? "true" : "false"
        case .variable(let v):
            if v.storage == .blockMember, let b = v.block {
                return Std140.access(block: b, instanceIndex: nil, member: v, emitter: self)
            }
            if v.storage == .uniform && !v.isBuiltin {
                if v.type.isSampler || (v.type.isArray && v.type.element.isSampler) { return varName(v) }
                return "rn_u->" + varName(v)
            }
            if v.storage == .const && v.isBuiltin, let c = v.constValue { return "\(Int(c.values[0]))" }
            return varName(v)
        case .blockMember(let b, let idx, let m):
            return Std140.access(block: b, instanceIndex: idx.map { expr($0) }, member: m, emitter: self)
        case .binary(let op, let l, let r):
            return binary(op, l, r, type: e.type)
        case .unary(let op, let x):
            if op == "-" && x.type.isMatrix { return "rn_mat_neg(\(expr(x)))" }
            return "(\(op)\(expr(x)))"
        case .postfix(let op, let x):
            return "(\(expr(x))\(op))"
        case .assign(let op, let l, let r):
            return assign(op, l, r, top: top)
        case .ternary(let c, let a, let b):
            return "(\(expr(c)) ? \(expr(a)) : \(expr(b)))"
        case .call(let f, let args):
            let list = args.map { a -> String in
                if a.type.isSampler || (a.type.isArray && a.type.element.isSampler) { let (t, s) = samplerParts(a); return t + ", " + s }
                return expr(a)
            }
            return "f_\(f.name)(" + list.joined(separator: ", ") + ")"
        case .builtinCall(let name, let args):
            return builtin(name, args, type: e.type)
        case .construct(let t, let args):
            return construct(t, args)
        case .index(let b, let i):
            // Sampler arrays are indexed in parallel with their sampler arrays (handled by texture calls).
            return "\(expr(b))[\(expr(i))]"
        case .field(let b, let i):
            let s = b.type.structDef!
            return "\(expr(b)).m_\(s.fields[i].name)"
        case .swizzle(let b, let comps):
            return "\(expr(b)).\(String(comps.map { Array("xyzw")[$0] }))"
        case .comma(let a, let b):
            return "(\(expr(a)), \(expr(b)))"
        case .arrayLength(let b):
            return "\(b.type.arraySize ?? 0)"
        }
    }

    static func floatLiteral(_ d: Double) -> String {
        let f = Float(d)
        if f.isNaN { return "NAN" }
        if f.isInfinite { return f > 0 ? "INFINITY" : "(-INFINITY)" }
        if f == f.rounded() && abs(f) < 1e15 {
            let s = String(format: "%.1f", Double(f))
            return f < 0 ? "(\(s)f)" : s + "f"
        }
        let s = "\(f)"   // shortest round-trip
        let lit = s.contains("e") || s.contains(".") ? s : s + ".0"
        return f < 0 ? "(\(lit)f)" : lit + "f"
    }

    private func binary(_ op: String, _ l: GLSLExpr, _ r: GLSLExpr, type: GLSLType) -> String {
        let a = expr(l), b = expr(r)
        switch op {
        case "==":
            return equalityExpr(a, b, l.type)
        case "!=":
            return "(!\(equalityExpr(a, b, l.type)))"
        case "^^":
            return "(\(a) != \(b))"
        default: break
        }
        if l.type.isMatrix || r.type.isMatrix {
            switch op {
            case "*":
                if l.type.isMatrix && r.type.isMatrix, l.type == r.type, false { return "rn_compmul(\(a), \(b))" }
                return "(\(a) * \(b))"
            case "+":
                if l.type.isMatrix && r.type.isMatrix { return "(\(a) + \(b))" }
                return l.type.isMatrix ? "rn_mat_add_s(\(a), \(b))" : "rn_mat_add_s(\(b), \(a))"
            case "-":
                if l.type.isMatrix && r.type.isMatrix { return "(\(a) - \(b))" }
                return l.type.isMatrix ? "rn_mat_sub_s(\(a), \(b))" : "rn_s_sub_mat(\(a), \(b))"
            case "/":
                if l.type.isMatrix && r.type.isMatrix { return "rn_mat_div(\(a), \(b))" }
                return l.type.isMatrix ? "rn_mat_div_s(\(a), \(b))" : "rn_s_div_mat(\(a), \(b))"
            default: break
            }
        }
        return "(\(a) \(op) \(b))"
    }

    private func assign(_ op: String, _ l: GLSLExpr, _ r: GLSLExpr, top: Bool) -> String {
        let lhs = expr(l), rhs = expr(r)
        if op == "=" { return top ? "\(lhs) = \(rhs)" : "(\(lhs) = \(rhs))" }
        let bop = String(op.dropLast())
        // Matrix compound assignment and vector *= matrix go through the binary form.
        if l.type.isMatrix || r.type.isMatrix {
            let v = binary(bop, l, r, type: l.type)
            return top ? "\(lhs) = \(v)" : "(\(lhs) = \(v))"
        }
        return top ? "\(lhs) \(op) \(rhs)" : "(\(lhs) \(op) \(rhs))"
    }

    // MARK: Constructors

    private func construct(_ t: GLSLType, _ args: [GLSLExpr]) -> String {
        if t.isArray || t.isStruct {
            return "\(typeName(t)){\(args.map { expr($0) }.joined(separator: ", "))}"
        }
        let ts = t.scalar!
        let target = t.componentCount!
        let tn = typeName(t)
        if args.count == 1 {
            let a = args[0], s = expr(a)
            if a.type == t { return s }
            if t.isScalar {
                if a.type.isScalar { return "\(tn)(\(s))" }
                if a.type.isVector { return "\(tn)((\(s)).x)" }
                if a.type.isMatrix { return "\(tn)((\(s))[0][0])" }
            }
            if t.isVector {
                if a.type.isScalar { return "\(tn)(\(a.type.scalar == ts ? s : "\(ts.name)(\(s))"))" }
                if a.type.isVector {
                    let n = a.type.vectorSize!
                    let src = n == target ? s : "(\(s)).\(String("xyzw".prefix(target)))"
                    return "\(tn)(\(src))"
                }
            }
            if let (c, r) = t.matrixDims {
                if a.type.isScalar { return helperCall(t, args, diag: true) }
                if let (c2, r2) = a.type.matrixDims {
                    if c2 == c && r2 == r { return s }
                    return helperCall(t, args, diag: false)
                }
                _ = (c, r)
            }
            return helperCall(t, args, diag: false)
        }
        // Several arguments.
        if t.isVector && !args.contains(where: { $0.type.isMatrix }) {
            var parts: [String] = []
            var have = 0
            for (i, a) in args.enumerated() {
                let n = a.type.componentCount!
                var s = expr(a)
                if have + n > target {
                    let need = target - have
                    s = a.type.isScalar ? s : "(\(s)).\(String("xyzw".prefix(need)))"
                    let st = need == 1 ? ts.name : "\(ts.name)\(need)"
                    if a.type.scalar != ts { s = "\(st)(\(s))" }
                    parts.append(s)
                    have = target
                    _ = i
                    break
                }
                if a.type.scalar != ts { s = "\(n == 1 ? ts.name : "\(ts.name)\(n)")(\(s))" }
                parts.append(s)
                have += n
            }
            return "\(tn)(\(parts.joined(separator: ", ")))"
        }
        return helperCall(t, args, diag: false)
    }

    /// A generated function that builds `t` from the flattened components of `args`.
    private func helperCall(_ t: GLSLType, _ args: [GLSLExpr], diag: Bool) -> String {
        let key = "ctor_\(typeName(t))_" + args.map { typeName($0.type) }.joined(separator: "_") + (diag ? "_d" : "")
        let fn = "rn_ctor\(helperIndex(key))"
        if helpers[key] == nil {
            let ts = t.scalar!
            var params: [String] = []
            var comps: [String] = []
            for (i, a) in args.enumerated() {
                params.append("\(typeName(a.type)) a\(i)")
                if a.type.isScalar { comps.append("a\(i)") }
                else if let n = a.type.vectorSize, a.type.isVector { for k in 0..<n { comps.append("a\(i).\(Array("xyzw")[k])") } }
                else if let (c, r) = a.type.matrixDims { for ci in 0..<c { for ri in 0..<r { comps.append("a\(i)[\(ci)][\(ri)]") } } }
            }
            comps = comps.map { "\(ts.name)(\($0))" }
            var bodyExpr = ""
            if let (c, r) = t.matrixDims {
                var cols: [String] = []
                if diag {
                    for ci in 0..<c { cols.append("float\(r)(" + (0..<r).map { ri in ci == ri ? comps[0] : "0.0f" }.joined(separator: ", ") + ")") }
                } else if args.count == 1, let (c2, r2) = args[0].type.matrixDims {
                    for ci in 0..<c {
                        cols.append("float\(r)(" + (0..<r).map { ri in
                            ci < c2 && ri < r2 ? "a0[\(ci)][\(ri)]" : (ci == ri ? "1.0f" : "0.0f")
                        }.joined(separator: ", ") + ")")
                    }
                } else {
                    for ci in 0..<c { cols.append("float\(r)(" + (0..<r).map { ri in comps[min(ci * r + ri, comps.count - 1)] }.joined(separator: ", ") + ")") }
                }
                bodyExpr = "\(typeName(t))(\(cols.joined(separator: ", ")))"
            } else {
                let n = t.componentCount!
                if comps.count == 1 && n > 1 { bodyExpr = "\(typeName(t))(\(comps[0]))" }
                else { bodyExpr = "\(typeName(t))(\(comps.prefix(n).joined(separator: ", ")))" }
            }
            addHelper(key, "inline \(typeName(t)) \(fn)(\(params.joined(separator: ", "))) { return \(bodyExpr); }")
        }
        return "\(fn)(\(args.map { expr($0) }.joined(separator: ", ")))"
    }

    // MARK: Built-in functions

    /// The texture and sampler expressions for a sampler argument (`v_tex`, `v_tex[i]`).
    private func samplerParts(_ e: GLSLExpr) -> (String, String) {
        switch e.kind {
        case .variable(let v):
            return (varName(v), "rn_smp_" + v.name)
        case .index(let b, let i):
            if case .variable(let v) = b.kind {
                let ix = expr(i)
                return ("\(varName(v))[\(ix)]", "rn_smp_\(v.name)[\(ix)]")
            }
        default: break
        }
        return (expr(e), "rn_smp_unknown")
    }

    private func broadcast(_ e: GLSLExpr, to t: GLSLType) -> String {
        if e.type == t || !e.type.isScalar || t.isScalar { return expr(e) }
        return "\(typeName(t))(\(expr(e)))"
    }

    private func builtin(_ name: String, _ args: [GLSLExpr], type: GLSLType) -> String {
        let a = args.map { expr($0) }
        func call(_ fn: String) -> String { "\(fn)(\(a.joined(separator: ", ")))" }
        switch name {
        case "radians": return call("rn_radians")
        case "degrees": return call("rn_degrees")
        case "atan": return args.count == 2 ? "atan2(\(a[0]), \(a[1]))" : call("atan")
        case "inversesqrt": return call("rsqrt")
        case "mod": return "rn_mod(\(a[0]), \(broadcast(args[1], to: args[0].type)))"
        case "min", "max":
            return "\(name)(\(a[0]), \(broadcast(args[1], to: args[0].type)))"
        case "clamp":
            return "clamp(\(a[0]), \(broadcast(args[1], to: args[0].type)), \(broadcast(args[2], to: args[0].type)))"
        case "mix":
            if args[2].type.scalar == .bool { return "select(\(a[0]), \(a[1]), \(a[2]))" }
            return "mix(\(a[0]), \(a[1]), \(broadcast(args[2], to: args[0].type)))"
        case "step":
            return "step(\(broadcast(args[0], to: args[1].type)), \(a[1]))"
        case "smoothstep":
            return "smoothstep(\(broadcast(args[0], to: args[2].type)), \(broadcast(args[1], to: args[2].type)), \(a[2]))"
        case "roundEven": return call("rint")
        case "round": return call("round")
        case "isnan": return call("isnan")
        case "isinf": return call("isinf")
        case "floatBitsToInt": return "as_type<\(typeName(type))>(\(a[0]))"
        case "floatBitsToUint": return "as_type<\(typeName(type))>(\(a[0]))"
        case "intBitsToFloat", "uintBitsToFloat": return "as_type<\(typeName(type))>(\(a[0]))"
        case "packSnorm2x16": return call("pack_float_to_snorm2x16")
        case "unpackSnorm2x16": return call("unpack_snorm2x16_to_float")
        case "packUnorm2x16": return call("pack_float_to_unorm2x16")
        case "unpackUnorm2x16": return call("unpack_unorm2x16_to_float")
        case "packHalf2x16": return call("rn_packHalf2x16")
        case "unpackHalf2x16": return call("rn_unpackHalf2x16")
        case "length": return call("rn_length")
        case "distance": return call("rn_distance")
        case "dot": return call("rn_dot")
        case "normalize": return call("rn_normalize")
        case "faceforward": return call("rn_faceforward")
        case "reflect": return call("rn_reflect")
        case "refract": return call("rn_refract")
        case "matrixCompMult": return call("rn_compmul")
        case "outerProduct": return call("rn_outer")
        case "transpose": return call("transpose")
        case "determinant": return call("determinant")
        case "inverse": return call("rn_inverse")
        case "lessThan": return "(\(a[0]) < \(a[1]))"
        case "lessThanEqual": return "(\(a[0]) <= \(a[1]))"
        case "greaterThan": return "(\(a[0]) > \(a[1]))"
        case "greaterThanEqual": return "(\(a[0]) >= \(a[1]))"
        case "equal": return "(\(a[0]) == \(a[1]))"
        case "notEqual": return "(\(a[0]) != \(a[1]))"
        case "not": return "(!\(a[0]))"
        case "dFdx": return call("dfdx")
        case "dFdy": return call("dfdy")
        case "fwidth": return call("fwidth")
        case "modf": return call("modf")
        case "sign" where args[0].type.scalar == .int:
            return "\(typeName(type))(sign(\(typeName(GLSLType.vec(args[0].type.vectorSize ?? 1)))(\(a[0]))))"
        default: break
        }
        if name.hasPrefix("texture") || name.hasPrefix("texel") { return texture(name, args, type: type) }
        return call(name)
    }

    private func texture(_ name: String, _ args: [GLSLExpr], type: GLSLType) -> String {
        guard let kind = args[0].type.samplerKind else { return "float4(0)" }
        let (t, s) = samplerParts(args[0])
        let a = args.map { expr($0) }
        let frag = !isVertex
        var n = name
        if n.hasSuffix("EXT") { n.removeLast(3) }
        let lodName: Set<String> = ["texture2DLod", "textureCubeLod", "texture2DProjLod", "textureLod", "textureProjLod", "textureLodOffset", "textureProjLodOffset"]
        let gradName: Set<String> = ["texture2DGrad", "texture2DProjGrad", "textureCubeGrad", "textureGrad", "textureProjGrad", "textureGradOffset", "textureProjGradOffset"]
        let proj = n.contains("Proj")
        let offsetForm = n.hasSuffix("Offset")
        // Coordinates.
        var coord = a[1]
        var compare: String?
        let cs = kind.coordSize
        if kind.isShadow {
            // The reference is the last component of the coordinate (after projection).
            switch kind.dim {
            case .d2:
                if proj { coord = "((\(a[1])).xy / (\(a[1])).w)"; compare = "((\(a[1])).z / (\(a[1])).w)" }
                else { coord = "(\(a[1])).xy"; compare = "(\(a[1])).z" }
            case .cube, .array2D:
                coord = "(\(a[1])).xyz"; compare = "(\(a[1])).w"
            default: break
            }
        } else if proj {
            let q = args[1].type.vectorSize ?? 4
            let w = q == 4 ? "w" : "z"
            coord = "((\(a[1])).\(String("xyz".prefix(cs))) / (\(a[1])).\(w))"
        }
        // Array textures: layer = round(coord.z).
        var arrayLayer: String?
        if kind.dim == .array2D {
            arrayLayer = "uint(max(round((\(a[1])).z), 0.0f))"
            coord = "(\(a[1])).xy"
        }
        // Options.
        var option: String?
        var offset: String?
        if lodName.contains(n) {
            option = "level(\(a[2]))"
            if offsetForm { offset = a[3] }
        } else if gradName.contains(n) {
            let g = kind.dim == .cube ? "gradientcube" : kind.dim == .d3 ? "gradient3d" : "gradient2d"
            option = "\(g)(\(a[2]), \(a[3]))"
            if offsetForm { offset = a[4] }
        } else if n == "texelFetch" || n == "texelFetchOffset" {
            var p = a[1]
            if n == "texelFetchOffset" { p = "(\(a[1]) + \(a[3]))" }
            return "rn_fetch(\(t), \(p), \(a[2]))"
        } else if n == "textureSize" {
            switch kind.dim {
            case .d2, .cube: return "int2(int(\(t).get_width(\(a[1]))), int(\(t).get_height(\(a[1]))))"
            case .d3: return "int3(int(\(t).get_width(\(a[1]))), int(\(t).get_height(\(a[1]))), int(\(t).get_depth(\(a[1]))))"
            case .array2D: return "int3(int(\(t).get_width(\(a[1]))), int(\(t).get_height(\(a[1]))), int(\(t).get_array_size()))"
            }
        } else {
            // implicit LOD (+ optional bias); vertex shaders sample level 0
            if offsetForm { offset = a[2] }
            let biasIndex = offsetForm ? 3 : 2
            if !frag { option = "level(0.0f)" }
            else if args.count > biasIndex { option = "bias(\(a[biasIndex]))" }
        }
        var callArgs = [s, coord]
        if let arrayLayer { callArgs.append(arrayLayer) }
        if let compare { callArgs.append(compare) }
        if let option { callArgs.append(option) }
        if let offset { callArgs.append(offset) }
        let method = compare != nil ? (frag || option != nil ? "sample_compare" : "sample_compare") : "sample"
        var call = "\(t).\(method)(\(callArgs.joined(separator: ", ")))"
        if compare != nil && !frag && option == nil {
            // Vertex shaders: explicit level 0 for shadow lookups.
            callArgs.append("level(0)")
            call = "\(t).sample_compare(\(callArgs.joined(separator: ", ")))"
        }
        if kind.isShadow { return call }
        return call
    }
}
