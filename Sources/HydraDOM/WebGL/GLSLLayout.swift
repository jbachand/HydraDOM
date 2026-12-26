// GLSLLayout.swift
//
// WebGL (2026-10-22): memory layout of the default uniform block. Every non-sampler uniform of a
// program lives in ONE Metal struct (`rn_Uniforms`) shared by both stages; its byte layout is
// MSL's own (C struct rules with Metal's vector alignments: float3 is 16 bytes, float3x3 three
// 16-byte columns, bool one byte). The context writes `uniform*` calls straight into a byte array
// with this layout and binds it with setVertexBytes / setFragmentBytes, so this file and the MSL
// compiler must agree byte for byte (checked by `WebGLSelfTest` against pipeline reflection).

import Foundation

nonisolated enum MSLLayout {
    /// (size, alignment) of `type` in a Metal buffer.
    static func sizeAlign(_ t: GLSLType) -> (Int, Int) {
        if let n = t.arraySize {
            let (s, a) = sizeAlign(t.element)
            let stride = roundUp(s, a)
            return (stride * max(n, 1), a)
        }
        switch t.base {
        case .void, .sampler: return (0, 1)
        case .scalar(let s): return s == .bool ? (1, 1) : (4, 4)
        case .vector(let s, let n):
            let comp = s == .bool ? 1 : 4
            let slots = n == 3 ? 4 : n
            return (comp * slots, comp * slots)
        case .matrix(let c, let r):
            let (colSize, colAlign) = sizeAlign(.vec(r))
            return (colSize * c, colAlign)
        case .structure(let st):
            var off = 0, align = 1
            for f in st.fields where !f.type.isSampler {
                let (s, a) = sizeAlign(f.type)
                off = roundUp(off, a) + s
                align = max(align, a)
            }
            return (roundUp(max(off, 1), align), align)
        }
    }

    /// Byte offsets of a struct's fields (samplers: -1, they are not in the buffer).
    static func fieldOffsets(_ st: GLSLStruct) -> [Int] {
        var off = 0
        var out: [Int] = []
        for f in st.fields {
            if f.type.isSampler || f.type.containsSampler && !f.type.isStruct { out.append(-1); continue }
            let (s, a) = sizeAlign(f.type)
            off = roundUp(off, a)
            out.append(off)
            off += s
        }
        return out
    }

    static func roundUp(_ x: Int, _ a: Int) -> Int { a <= 1 ? x : (x + a - 1) / a * a }

    /// Stride between the columns of a float matrix with `rows` rows.
    static func columnStride(rows: Int) -> Int { rows == 3 ? 16 : rows * 4 }
}

/// One leaf of the program's uniform tree, as getActiveUniform lists it.
nonisolated struct WebGLUniformLeaf {
    var name: String                 // "lights[0].color", arrays end in "[0]"
    var baseName: String             // without a trailing "[0]"
    var type: GLSLType               // the element type (basic)
    var arraySize: Int               // 1 when not an array
    var offset: Int                  // byte offset in the uniform buffer (-1 for samplers)
    var stride: Int                  // array element stride in bytes
    /// Samplers: index of the first element's unit slot in `samplerUnits`.
    var samplerIndex: Int = -1
    var isSampler: Bool { type.isSampler }
}
