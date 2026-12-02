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
        let A = try gpu.planes(a), B = try gpu.planes(b)
        let cb = gpu.queue.makeCommandBuffer()!
        try gpu.encode(cb, "diff_stats", textures: [A.y, B.y, stats], params: Int32(0), width: Self.gridW, height: Self.gridH)
        gpu.finish(cb)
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
    let inner: Interpolator
    let gpu: GPU
    let detector: SceneChangeDetector
    let stillPassthrough: Bool
    var mask: MTLTexture?
    var outPool: BufferPool?
    public private(set) var cutsDetected = 0
    public var predictsAhead: Bool { inner.predictsAhead }

    public init(gpu: GPU, _ inner: Interpolator, stillPassthrough: Bool) throws {
        self.gpu = gpu; self.inner = inner; self.stillPassthrough = stillPassthrough
        detector = try SceneChangeDetector(gpu: gpu)
        name = inner.name + (stillPassthrough ? "+still" : "+cut")
    }

    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer {
        if try detector.isCut(prev, cur) { cutsDetected += 1; return predictsAhead ? cur : prev }
        let gen = try inner.interpolate(prev: prev, cur: cur)
        guard stillPassthrough else { return gen }
        let w = CVPixelBufferGetWidth(cur), h = CVPixelBufferGetHeight(cur)
        if outPool == nil { outPool = try BufferPool(width: w, height: h) }
        if mask == nil { mask = try gpu.makeTexture(w / 8, h / 8, .r8Unorm) }
        let out = try outPool!.make()
        let A = try gpu.planes(prev), B = try gpu.planes(cur), G = try gpu.planes(gen), O = try gpu.planes(out)
        let cb = gpu.queue.makeCommandBuffer()!
        try gpu.encode(cb, "still_mask", textures: [A.y, B.y, mask!], params: StillMaskParams(s1: 0.004, s2: 0.010), width: w / 8, height: h / 8)
        try gpu.encode(cb, "still_apply", textures: [G.y, A.y, B.y, mask!, O.y], params: Int32(0), width: w, height: h)
        try gpu.encode(cb, "still_apply", textures: [G.uv, A.uv, B.uv, mask!, O.uv], params: Int32(0), width: w / 2, height: h / 2)
        gpu.finish(cb)
        return out
    }
}
