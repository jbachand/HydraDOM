#if !os(watchOS)
import CoreGraphics
import Foundation
import Just

/// Drives the existing WebGL-to-Metal backend on the Just page thread.
nonisolated final class JustPageWebGLHost: JustCanvasWebGLHost, WebGLHost {
    private let token: AbortToken
    private let lock = NSLock()
    private var active = true
    private lazy var bridge = WebGLBridge(host: self, allowedExtensions: [
        "EXT_color_buffer_float", "EXT_texture_filter_anisotropic", "KHR_parallel_shader_compile",
    ])
    private weak var context: JustContext?
    private var getContextFunction: JustValue?
    private var dataURLFunction: JustValue?

    init(token: AbortToken) { self.token = token }

    func install(in context: JustContext) -> Bool {
        guard WebGLBridge.enabled else { return false }
        self.context = context
        context.registerNativeFunction("__rnGL", length: 2) { [weak self] context, _, values in
            guard let self, self.isActive else { return context.undefined }
            return JustWebGLArguments.value(self.bridge.call(JustWebGLArguments(context: context, arguments: values)), in: context)
        }
        let setup = context.eval(source: Self.constructInterfaces + "\n" + WebGLInterfaceConstants.source + "\n" + WebGLPolyfill.source + "\n[__rnWebGLGetContext, __rnWebGLDataURL]",
                                 filename: "<webgl>")
        defer {
            context.release(setup)
            for name in ["__rnGL", "__rnWebGLGetContext", "__rnWebGLDataURL", "__rnWebGLPresentAll"] {
                _ = context.delete(context.global, name)
            }
        }
        guard !context.hasException else { context.release(context.takeException()); return false }
        getContextFunction = context.get(setup, index: 0)
        dataURLFunction = context.get(setup, index: 1)
        return true
    }

    private var isActive: Bool { lock.withLock { active } }

    func makeContext(in context: JustContext, canvas: JustValue, version: Int, options: JustValue) -> JustValue {
        guard version == 1 || version == 2, isActive, let getContextFunction else { return context.null }
        let kind = context.string(version == 2 ? "webgl2" : "webgl")
        defer { context.release(kind) }
        return context.call(getContextFunction, this: context.undefined, args: [canvas, kind, options])
    }

    func dataURL(in context: JustContext, canvas: JustValue, type: String, quality: Double?) -> JustValue {
        guard isActive, let dataURLFunction else { return context.string("data:,") }
        let kind = context.string(type)
        defer { context.release(kind) }
        return context.call(dataURLFunction, this: context.undefined, args: [canvas, kind, quality.map(context.number) ?? context.undefined])
    }

    func canvasResized(_ node: JustHostNode) {
        guard isActive, let canvas = hnode(host: node) else { return }
        bridge.resize(canvas)
    }

    func close() {
        let wasActive = lock.withLock { let wasActive = active; active = false; return wasActive }
        guard wasActive else { return }
        bridge.teardown()
        if let context, !context.owner.isTornDown {
            if let getContextFunction { context.release(getContextFunction) }
            if let dataURLFunction { context.release(dataURLFunction) }
        }
        getContextFunction = nil
        dataURLFunction = nil
    }

    // The native 2D record verifies the owning document and permits readback of its current bitmap.
    func imagePixels(_ node: HNode, premultiplied: Bool) -> (rgba: [UInt8], width: Int, height: Int)? {
        guard !premultiplied, node.tagName == "canvas", isActive, !token.isRetired, let context else { return nil }
        let (width, height) = canvasSize(node)
        guard let pixels = context.canvasTexturePixels(node.host, width: width, height: height) else { return nil }
        return (pixels, width, height)
    }
    func evaluateGlue(_ source: String) {}

    func present(_ image: CGImage, canvas: HNode) {
        nonisolated(unsafe) let node = canvas
        nonisolated(unsafe) let frame = image
        HostHop.toMain { [weak self] in
            guard let self, self.isActive, !self.token.isRetired else { return }
            CanvasBitmapStore.shared.presentGLFrame(frame, for: node)
            if JustFrameCadence.debug { self.notePresented() }
        }
    }

    // `HYDRADOM_JUST_RAF_DEBUG=1`: WebGL frames that reached the canvas store on main, per second.
    nonisolated(unsafe) private var presentedCount = 0
    nonisolated(unsafe) private var presentedSince: CFTimeInterval = 0
    @MainActor private func notePresented() {
        let now = CFAbsoluteTimeGetCurrent()
        if presentedSince == 0 { presentedSince = now }
        presentedCount += 1
        if now - presentedSince >= 1 {
            print(String(format: "[JustRAF] WebGL presents on main: %d in %.0f ms", presentedCount, (now - presentedSince) * 1000))
            presentedCount = 0
            presentedSince = now
        }
    }
    func canvasSize(_ node: HNode) -> (Int, Int) { CanvasBitmapStore.bitmapSize(of: node) }

    static let constructInterfaces = #"""
    (() => {
        const objects = ['WebGLBuffer', 'WebGLTexture', 'WebGLFramebuffer', 'WebGLRenderbuffer',
            'WebGLProgram', 'WebGLShader'];
        const names = ['WebGLRenderingContext', 'WebGL2RenderingContext', 'WebGLObject', ...objects,
            'WebGLQuery', 'WebGLSampler', 'WebGLSync', 'WebGLTransformFeedback', 'WebGLVertexArrayObject',
            'WebGLUniformLocation', 'WebGLActiveInfo', 'WebGLShaderPrecisionFormat'];
        for (const name of names) {
            const constructor = {[name]: function () { throw new TypeError('Illegal constructor'); }}[name];
            Object.defineProperty(window, name, {value: constructor, writable: true, configurable: true});
            Object.defineProperty(constructor.prototype, Symbol.toStringTag, {value: name, configurable: true});
        }
        for (const name of objects) Object.setPrototypeOf(window[name].prototype, WebGLObject.prototype);
    })();
    """#
}

nonisolated struct JustWebGLArguments: WebGLArgs {
    let context: JustContext
    let arguments: UnsafeBufferPointer<JustValue>
    var count: Int { arguments.count }

    func num(_ index: Int) -> Double {
        guard index < count, !isNullish(index) else { return 0 }
        let value = arguments[index]
        if let number = value.asDouble { return number }
        if let flag = value.asBool { return flag ? 1 : 0 }
        // Some backend operations inspect numeric arguments while borrowing a view.
        return value.kind == .string ? context.toDouble(value) ?? .nan : .nan
    }
    func string(_ index: Int) -> String? {
        guard index < count, arguments[index].kind == .string else { return nil }
        return context.string(of: arguments[index])
    }
    func isNullish(_ index: Int) -> Bool {
        index >= count || arguments[index] == context.null || arguments[index] == context.undefined
    }
    func node(_ index: Int) -> HNode? { index < count ? hnode(host: context.hostNode(arguments[index])) : nil }

    func withBytes<R>(_ index: Int, _ body: (UnsafeRawBufferPointer, Int) -> R) -> R? {
        guard index < count else { return nil }
        return context.withBufferSourceBytes(arguments[index]) { bytes, kind -> R? in
            guard let mapped = Self.kind(kind) else { return nil }
            return body(bytes, mapped)
        } ?? nil
    }
    func withMutableBytes<R>(_ index: Int, _ body: (UnsafeMutableRawBufferPointer, Int) -> R) -> R? {
        guard index < count else { return nil }
        return context.withMutableBufferViewBytes(arguments[index]) { bytes, kind -> R? in
            guard let mapped = Self.kind(kind) else { return nil }
            return body(bytes, mapped)
        } ?? nil
    }

    private static func kind(_ kind: JustBufferSourceKind) -> Int? {
        switch kind {
        case .arrayBuffer, .dataView: return 0
        case .uint8: return 1
        case .int8: return 2
        case .uint16: return 3
        case .int16: return 4
        case .uint32: return 5
        case .int32: return 6
        case .float32: return 7
        case .uint8Clamped: return 8
        case .float64: return 9
        case .float16, .bigInt64, .bigUint64: return nil
        }
    }

    static func value(_ result: WebGLResult, in context: JustContext) -> JustValue {
        switch result {
        case .undefined: return context.undefined
        case .null: return context.null
        case .bool(let value): return context.bool(value)
        case .number(let value): return context.number(value)
        case .string(let value): return context.string(value)
        case .numbers(let values): return array(values.map { context.number($0) }, in: context)
        case .strings(let values): return array(values.map(context.string), in: context)
        case .list(let values): return array(values.map { value($0, in: context) }, in: context)
        }
    }

    private static func array(_ values: [JustValue], in context: JustContext) -> JustValue {
        let result = context.makeArray(capacity: values.count)
        for (index, value) in values.enumerated() { context.set(result, index: UInt32(index), value) }
        return result
    }
}
#endif
