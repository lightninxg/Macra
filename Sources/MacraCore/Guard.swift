import Foundation
import Metal
import CoreVideo

struct StillMaskParams { var s1: Float, s2: Float }

/// Measures how different two frames are, to recognise scene cuts and repeated frames.
public final class SceneChangeDetector {
    let gpu: GPU
    let stats: MTLTexture
    static let gridW = 64, gridH = 36
    /// Mean difference (0-1 scale) above which two frames are treated as different scenes.
    public var cutThreshold: Float = 0.14

    public init(gpu: GPU) throws {
        self.gpu = gpu
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: Self.gridW, height: Self.gridH, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .shared
        guard let t = gpu.device.makeTexture(descriptor: d) else { throw MacraError.allocation("stats texture") }
        stats = t
    }

    /// Absolute luma difference between the frames on a 64x36 grid of cells, 0-1 scale:
    /// the average over all cells and the largest single cell (which catches small local changes).
    public func measure(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> (mean: Float, max: Float) {
        let cb = gpu.queue.makeCommandBuffer()!
        try encode(a, b, into: cb)
        gpu.finish(cb)
        return read()
    }

    /// Queues the comparison on a command buffer the caller will run (so it can share one trip to the
    /// graphics chip with other work). Call `read()` once that buffer has finished.
    func encode(_ a: CVPixelBuffer, _ b: CVPixelBuffer, into cb: MTLCommandBuffer) throws {
        let A = try gpu.planes(a), B = try gpu.planes(b)
        try gpu.encode(cb, "diff_stats", textures: [A.y, B.y, stats], params: Int32(0), width: Self.gridW, height: Self.gridH)
    }

    func read() -> (mean: Float, max: Float) {
        let n = Self.gridW * Self.gridH
        var v = [Float](repeating: 0, count: n)
        stats.getBytes(&v, bytesPerRow: Self.gridW * 4, from: MTLRegionMake2D(0, 0, Self.gridW, Self.gridH), mipmapLevel: 0)
        return (v.reduce(0, +) / Float(n), v.max() ?? 0)
    }

    public func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> Float { try measure(a, b).mean }

    public func isCut(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> Bool {
        try measure(a, b).mean > cutThreshold
    }
}

/// Wraps any interpolator with two safeguards:
///  - on a scene cut the previous frame is repeated instead of blending two unrelated pictures;
///  - optionally, areas where the real frames are identical are copied through pixel-exact, so a HUD or
///    still scenery does not flicker between sharp real frames and softer generated ones.
public final class Guarded: Interpolator {
    public let name: String
    public let inner: Interpolator
    let gpu: GPU
    let detector: SceneChangeDetector
    let stillPassthrough: Bool
    var mask: MTLTexture?
    var outPool: BufferPool?
    public private(set) var cutsDetected = 0
    /// How alike two real frames must be at a spot (0-1 scale: fully still below the first value, moving
    /// above the second) for it to be copied through untouched. Nil switches the protection off.
    public var stillThresholds: (Float, Float)? = (0.004, 0.010)
    public var predictsAhead: Bool { inner.predictsAhead }

    public init(gpu: GPU, _ inner: Interpolator, stillPassthrough: Bool) throws {
        self.gpu = gpu; self.inner = inner; self.stillPassthrough = stillPassthrough
        detector = try SceneChangeDetector(gpu: gpu)
        name = inner.name + (stillPassthrough ? "+still" : "+cut")
    }

    /// How much `frame` differs from the one before it, when the caller has already measured that
    /// (saves a separate trip to the graphics chip just to check for a scene cut).
    var known: (frame: CVPixelBuffer, change: Float)?
    private var typicalChange: Float = 0

    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer {
        // A scene cut is a change that is both large in itself and far larger than recent frames have been
        // showing. The second part matters: fast driving changes most of the picture every frame, and must
        // not be mistaken for a cut (which would switch generation off exactly when it is most wanted).
        let change: Float
        if let known, known.frame === cur { change = known.change } else { change = try detector.measure(prev, cur).mean }
        let cut = change > max(detector.cutThreshold, 2.5 * typicalChange)
        if cut { cutsDetected += 1; return predictsAhead ? cur : prev }
        typicalChange = typicalChange == 0 ? change : 0.9 * typicalChange + 0.1 * change
        let gen = try inner.interpolate(prev: prev, cur: cur)
        guard stillPassthrough, let still = stillThresholds else { return gen }
        let w = CVPixelBufferGetWidth(cur), h = CVPixelBufferGetHeight(cur)
        if outPool == nil { outPool = try BufferPool(width: w, height: h) }
        if mask == nil { mask = try gpu.makeTexture(w / 8, h / 8, .r8Unorm) }
        let out = try outPool!.make()
        let A = try gpu.planes(prev), B = try gpu.planes(cur), G = try gpu.planes(gen), O = try gpu.planes(out)
        let cb = gpu.queue.makeCommandBuffer()!
        try gpu.encode(cb, "still_mask", textures: [A.y, B.y, mask!], params: StillMaskParams(s1: still.0, s2: still.1), width: w / 8, height: h / 8)
        try gpu.encode(cb, "still_apply", textures: [G.y, A.y, B.y, mask!, O.y], params: Int32(0), width: w, height: h)
        try gpu.encode(cb, "still_apply", textures: [G.uv, A.uv, B.uv, mask!, O.uv], params: Int32(0), width: w / 2, height: h / 2)
        gpu.finish(cb)
        return out
    }
}
