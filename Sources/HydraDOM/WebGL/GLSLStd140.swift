// GLSLStd140.swift
//
// WebGL 2 (2026-10-22): uniform blocks. A block's buffer holds the bytes the page uploads with
// std140 offsets (GLSL ES 3.00 §4.3.7 / GL ES 3.0 §2.12.6.4), so the shader reads it as raw bytes
// at those offsets (`constant uchar*` + typed loads) — no Metal struct has to reproduce std140.

import Foundation

nonisolated enum Std140 {

    /// (size, base alignment) under std140.
    static func sizeAlign(_ t: GLSLType, rowMajor: Bool) -> (Int, Int) {
        if let n = t.arraySize {
            let (s, a) = sizeAlign(t.element, rowMajor: rowMajor)
            let align = MSLLayout.roundUp(a, 16)
            let stride = MSLLayout.roundUp(s, align)
            return (stride * n, align)
        }
        switch t.base {
        case .scalar: return (4, 4)
        case .vector(_, let n): return n == 2 ? (8, 8) : n == 3 ? (12, 16) : (16, 16)
        case .matrix(let c, let r):
            let vectors = rowMajor ? r : c
            return (vectors * 16, 16)
        case .structure(let st):
            var off = 0, align = 16
            for f in st.fields {
                let (s, a) = sizeAlign(f.type, rowMajor: rowMajor)
                off = MSLLayout.roundUp(off, a) + s
                align = max(align, a)
            }
            return (MSLLayout.roundUp(off, align), align)
        default: return (0, 4)
        }
    }

    static func arrayStride(_ t: GLSLType, rowMajor: Bool) -> Int {
        let (s, a) = sizeAlign(t.element, rowMajor: rowMajor)
        return MSLLayout.roundUp(s, MSLLayout.roundUp(a, 16))
    }

    static func fieldOffsets(_ st: GLSLStruct, rowMajor: Bool) -> [Int] {
        var off = 0
        var out: [Int] = []
        for f in st.fields {
            let (s, a) = sizeAlign(f.type, rowMajor: rowMajor)
            off = MSLLayout.roundUp(off, a)
            out.append(off)
            off += s
        }
        return out
    }

    static func layout(_ b: GLSLInterfaceBlock) -> GLSLUniformBlockInfo {
        var members: [(name: String, type: GLSLType, arraySize: Int, offset: Int, arrayStride: Int, matrixStride: Int, rowMajor: Bool)] = []
        var off = 0
        let prefix = b.instanceName != nil ? b.blockName + "." : ""
        func leaves(_ name: String, _ t: GLSLType, _ base: Int) {
            if let n = t.arraySize {
                let stride = arrayStride(t, rowMajor: b.rowMajor)
                if t.element.isStruct {
                    for i in 0..<n { leaves("\(name)[\(i)]", t.element, base + i * stride) }
                } else {
                    members.append((name + "[0]", t.element, n, base, stride, t.element.isMatrix ? 16 : 0, b.rowMajor && t.element.isMatrix))
                }
                return
            }
            if let st = t.structDef {
                let offs = fieldOffsets(st, rowMajor: b.rowMajor)
                for (i, f) in st.fields.enumerated() { leaves("\(name).\(f.name)", f.type, base + offs[i]) }
                return
            }
            members.append((name, t, 1, base, 0, t.isMatrix ? 16 : 0, b.rowMajor && t.isMatrix))
        }
        for m in b.members {
            let (s, a) = sizeAlign(m.type, rowMajor: b.rowMajor)
            off = MSLLayout.roundUp(off, a)
            leaves(prefix + m.name, m.type, off)
            off += s
        }
        return GLSLUniformBlockInfo(name: b.blockName, size: MSLLayout.roundUp(off, 16), vertexSlot: nil, fragmentSlot: nil, members: members)
    }

    /// Byte offset of a member inside its block.
    static func memberOffset(_ b: GLSLInterfaceBlock, _ m: GLSLVariable) -> Int {
        var off = 0
        for x in b.members {
            let (s, a) = sizeAlign(x.type, rowMajor: b.rowMajor)
            off = MSLLayout.roundUp(off, a)
            if x === m { return off }
            off += s
        }
        return 0
    }

    static func storageName(_ b: GLSLUniformBlockInfo) -> String { "uchar" }

    static func emitStorage(_ b: GLSLUniformBlockInfo, emitter: StageEmitter) -> String { "" }

    /// The whole member, loaded.
    static func access(block b: GLSLInterfaceBlock, instanceIndex: String?, member m: GLSLVariable, emitter: StageEmitter) -> String {
        load(type: m.type, pointer: "rn_blk_\(b.blockName)", offset: "\(memberOffset(b, m))", rowMajor: b.rowMajor, emitter: emitter)
    }

    /// A typed load of `type` at `pointer + offset` (offset: an int expression).
    static func load(type t: GLSLType, pointer p: String, offset: String, rowMajor: Bool, emitter: StageEmitter) -> String {
        let at = "(\(p) + \(offset))"
        if t.isArray || t.isStruct {
            return emitter.std140Loader(t, rowMajor: rowMajor) + "(\(p), \(offset))"
        }
        switch t.base {
        case .scalar(let s):
            switch s {
            case .bool: return "(*(constant uint*)\(at) != 0u)"
            default: return "(*(constant \(s.name)*)\(at))"
            }
        case .vector(let s, let n):
            let st = s == .bool ? "uint" : s.name
            let raw = n == 3 ? "\(st)3(*(constant packed_\(st)3*)\(at))" : "(*(constant \(st)\(n)*)\(at))"
            return s == .bool ? "(\(raw) != 0u)" : raw
        case .matrix(let c, let r):
            if rowMajor {
                // R rows of C components, each row 16-byte aligned.
                var cols: [String] = []
                for ci in 0..<c {
                    cols.append("float\(r)(" + (0..<r).map { ri in "(*(constant float*)(\(p) + \(offset) + \(ri * 16 + ci * 4)))" }.joined(separator: ", ") + ")")
                }
                return "float\(c)x\(r)(\(cols.joined(separator: ", ")))"
            }
            var cols: [String] = []
            for ci in 0..<c {
                let a = "(\(p) + \(offset) + \(ci * 16))"
                cols.append(r == 3 ? "float3(*(constant packed_float3*)\(a))" : "(*(constant float\(r)*)\(a))")
            }
            return "float\(c)x\(r)(\(cols.joined(separator: ", ")))"
        default:
            return "{}"
        }
    }
}

extension StageEmitter {
    /// A generated function loading a std140 struct / array value.
    func std140Loader(_ t: GLSLType, rowMajor: Bool) -> String {
        let key = "std140_\(typeName(t))_\(rowMajor)"
        let fn = "rn_ld\(std140HelperIndex(key))"
        if !hasHelper(key) {
            var body = "inline \(typeName(t)) \(fn)(constant uchar* p, int o) {\n  \(typeName(t)) r;\n"
            if let n = t.arraySize {
                let stride = Std140.arrayStride(t, rowMajor: rowMajor)
                body += "  for (int i = 0; i < \(n); i++) r[i] = \(Std140.load(type: t.element, pointer: "p", offset: "o + i * \(stride)", rowMajor: rowMajor, emitter: self));\n"
            } else if let st = t.structDef {
                let offs = Std140.fieldOffsets(st, rowMajor: rowMajor)
                for (i, f) in st.fields.enumerated() {
                    body += "  r.m_\(f.name) = \(Std140.load(type: f.type, pointer: "p", offset: "o + \(offs[i])", rowMajor: rowMajor, emitter: self));\n"
                }
            }
            body += "  return r;\n}"
            registerHelper(key, body)
        }
        return fn
    }
}
