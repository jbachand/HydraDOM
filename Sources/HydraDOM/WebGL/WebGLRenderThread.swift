// WebGLRenderThread.swift
//
// WebGL (2026-10-23): Metal encoding runs on its own thread, like Chrome's GPU process. The page
// thread keeps the whole GL state machine (objects, validation, errors, uniforms, program
// reflection) and records each draw / clear / blit / upload as a closure; one serial
// `hydradom.webgl` queue (user-interactive QoS, shared by every context) replays them into Metal
// command buffers. A draw whose shader is still compiling waits here, not in the page's script,
// so a page that links many programs in one frame (three.js) compiles them all at once and its
// script runs on meanwhile. Sync points (readPixels, finish) drain the queue first. Resource
// hazards are unchanged: everything recorded while `commandSerial` == N lands in command buffer N,
// so the existing `lastUse` / `completed` checks still decide copy-on-write and staged uploads.
// The page thread may run at most `maxQueuedCommits` command buffers ahead.
// `HYDRADOM_WEBGL_THREAD=0` = encode inline on the page thread (A/B).

import Foundation
import Metal

nonisolated enum WebGLRenderThread {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_WEBGL_THREAD"] != "0"
    static let queue = DispatchQueue(label: "hydradom.webgl", qos: .userInteractive)
    static let maxQueuedCommits = 2
    static let recordBatchSize = 256
}

/// The Metal side of one context: the command buffer being encoded and its open render pass.
/// Touched only on `WebGLRenderThread.queue` (or inline when the thread is off).
nonisolated final class WebGLGPUWorker: @unchecked Sendable {
    let queue: MTLCommandQueue
    let completed: WebGLCompletion
    private let inFlight = DispatchSemaphore(value: 3)
    private var cb: MTLCommandBuffer?
    private(set) var encoder: MTLRenderCommandEncoder?

    init(queue: MTLCommandQueue, completed: WebGLCompletion) {
        self.queue = queue
        self.completed = completed
    }

    func commandBuffer() -> MTLCommandBuffer? {
        if let cb { return cb }
        inFlight.wait()
        cb = queue.makeCommandBuffer()
        if cb == nil { inFlight.signal() }
        return cb
    }

    func beginPass(_ pd: MTLRenderPassDescriptor, label: String) {
        endPass()
        guard let cb = commandBuffer() else { return }
        encoder = cb.makeRenderCommandEncoder(descriptor: pd)
        encoder?.label = label
    }

    func endPass() {
        encoder?.endEncoding()
        encoder = nil
    }

    /// Submits command buffer `serial` (completion handlers added by the recorded work run first).
    func commit(serial: UInt64) {
        endPass()
        // An empty buffer still completes in order (a later serial never passes an earlier one).
        guard let c = cb ?? commandBuffer() else { completed.complete(serial); return }
        cb = nil
        let done = completed, sem = inFlight
        c.addCompletedHandler { _ in
            done.complete(serial)
            sem.signal()
        }
        c.commit()
        lastCommitted = c
    }

    /// Waits until the GPU finished every submitted command buffer (one queue completes in order).
    func waitIdle() {
        lastCommitted?.waitUntilCompleted()
        lastCommitted = nil
    }
    private var lastCommitted: MTLCommandBuffer?
}

/// The Metal result of one link: compiled off-thread, waited for by the first draw that uses it
/// (on the WebGL thread). Pipelines are cached here, touched only by the encoding side.
nonisolated final class WebGLCompiledProgram: @unchecked Sendable {
    let group = DispatchGroup()
    var library: MTLLibrary?
    var vertexFunction: MTLFunction?
    var fragmentFunction: MTLFunction?
    var error: String?
    var pipelines: [WebGLPipelineKey: MTLRenderPipelineState] = [:]
    var failedPipelines: Set<WebGLPipelineKey> = []
}
