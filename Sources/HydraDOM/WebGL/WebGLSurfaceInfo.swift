// WebGLSurfaceInfo.swift
//
// WebGL: what the context reports about itself — strings, limits, shader precisions and the extension list — as Mobile
// Safari on an iPhone reports them (captured from a WKWebView on iOS 26: `Scripts/navecho/webgl_caps.html`).

import Foundation

nonisolated enum WebGLSurfaceInfo {
    static let vendor = "WebKit"
    static let renderer = "WebKit WebGL"
    static let unmaskedVendor = "Apple Inc."
    static let unmaskedRenderer = "Apple GPU"

    static let limits: WebGLShaderLimits = {
        var l = WebGLShaderLimits()
        l.maxVertexAttribs = 16
        l.maxVertexUniformVectors = 1024
        l.maxFragmentUniformVectors = 1024
        l.maxVaryingVectors = 30
        l.maxVertexTextureImageUnits = 16
        l.maxTextureImageUnits = 16
        l.maxCombinedTextureImageUnits = 32
        l.maxDrawBuffers = 8
        return l
    }()

    /// Captured WebGL 2 integer limits not modelled elsewhere.
    static let ints: [String: Int] = [
        "MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS": 53248, "MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS": 53248,
        "MAX_ELEMENTS_INDICES": 2147483647, "MAX_ELEMENTS_VERTICES": 2147483647, "MAX_ELEMENT_INDEX": 4294967294,
        "MAX_TEXTURE_LOD_BIAS": 14, "MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS": 128,
        "UNIFORM_BUFFER_OFFSET_ALIGNMENT": 16,
        // The iOS 26.2 simulator's WKWebView reports 8192; checked on a device below when captured.
        "MAX_TEXTURE_SIZE": 8192,
    ]
    static func int(_ name: String, _ fallback: Int) -> Int { ints[name] ?? fallback }

    /// getShaderPrecisionFormat: [rangeMin, rangeMax, precision].
    static func floatPrecision(_ p: Int) -> [Double] {
        // Safari reports every precision as highp (ANGLE on Metal runs mediump / lowp as float).
        [127, 127, 23]
    }
    static func intPrecision(_ p: Int) -> [Double] {
        [31, 30, 0]
    }

    /// getSupportedExtensions(), in Safari's order (nil = the context's built-in list).
    static func extensions(webgl2: Bool) -> [String]? {
        webgl2 ? webgl2Extensions : webgl1Extensions
    }

    static let webgl1Extensions: [String]? = [
        "ANGLE_instanced_arrays", "EXT_blend_minmax", "EXT_clip_control", "EXT_color_buffer_half_float", "EXT_depth_clamp",
        "EXT_frag_depth", "EXT_polygon_offset_clamp", "EXT_shader_texture_lod", "EXT_texture_filter_anisotropic",
        "EXT_texture_mirror_clamp_to_edge", "EXT_sRGB", "KHR_parallel_shader_compile", "OES_element_index_uint",
        "OES_fbo_render_mipmap", "OES_standard_derivatives", "OES_texture_float", "OES_texture_half_float",
        "OES_texture_half_float_linear", "OES_vertex_array_object", "WEBGL_blend_func_extended", "WEBGL_color_buffer_float",
        "WEBGL_compressed_texture_astc", "WEBGL_compressed_texture_etc", "WEBGL_compressed_texture_etc1",
        "WEBGL_debug_renderer_info", "WEBGL_debug_shaders", "WEBGL_depth_texture", "WEBGL_draw_buffers", "WEBGL_lose_context",
        "WEBGL_multi_draw", "WEBGL_polygon_mode",
    ]
    static let webgl2Extensions: [String]? = [
        "EXT_clip_control", "EXT_color_buffer_float", "EXT_color_buffer_half_float", "EXT_conservative_depth", "EXT_depth_clamp",
        "EXT_polygon_offset_clamp", "EXT_render_snorm", "EXT_texture_filter_anisotropic", "EXT_texture_mirror_clamp_to_edge",
        "EXT_texture_norm16", "KHR_parallel_shader_compile", "NV_shader_noperspective_interpolation", "OES_draw_buffers_indexed",
        "OES_sample_variables", "WEBGL_blend_func_extended", "WEBGL_clip_cull_distance", "WEBGL_compressed_texture_astc",
        "WEBGL_compressed_texture_etc", "WEBGL_compressed_texture_etc1", "WEBGL_debug_renderer_info", "WEBGL_debug_shaders",
        "WEBGL_lose_context", "WEBGL_multi_draw", "WEBGL_polygon_mode", "WEBGL_provoking_vertex", "WEBGL_stencil_texturing",
    ]
}
