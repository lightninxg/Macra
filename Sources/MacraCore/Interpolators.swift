import Foundation
import Metal
import CoreVideo

/// Produces one generated frame from two consecutive source frames, at the source size: either the frame
/// halfway between them, or (when `predictsAhead`) the frame half a step after the current one.
public protocol Interpolator: AnyObject {
    var name: String { get }
    var predictsAhead: Bool { get }
    func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer
}
public extension Interpolator {
    var predictsAhead: Bool { false }
}

/// Baseline for prediction: keep showing the current frame (what you see with no frame generation).
public final class HoldFrame: Interpolator {
    public let name = "hold"
    public let predictsAhead = true
    public init() {}
    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer { cur }
}

/// A pipeline whose first step (shrinking the new frame) can be queued early, alongside other work.
protocol Preparable: AnyObject {
    func prepare(_ frame: CVPixelBuffer, in cb: MTLCommandBuffer) throws
}

struct RectParams { var x: Float, y: Float, w: Float, h: Float }
struct StitchParams { var ox: Int32, oy: Int32, tw: Int32, th: Int32 }

/// Baseline: repeat the previous frame (what you see with no frame generation).
public final class RepeatFrame: Interpolator {
    public let name = "repeat"
    public init() {}
    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer { prev }
}

/// Baseline: plain 50/50 blend of the two frames (ghosting, no motion compensation).
public final class BlendFrames: Interpolator {
    public let name = "blend"
    let gpu: GPU
    var pool: BufferPool?
    public init(gpu: GPU) { self.gpu = gpu }
    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer {
        let w = CVPixelBufferGetWidth(cur), h = CVPixelBufferGetHeight(cur)
        if pool == nil { pool = try BufferPool(width: w, height: h) }
        let out = try pool!.make()
        let a = try gpu.planes(prev), b = try gpu.planes(cur), o = try gpu.planes(out)
        let cb = gpu.queue.makeCommandBuffer()!
        try gpu.encode(cb, "average2", textures: [a.y, b.y, o.y], params: Int32(0), width: w, height: h)
        try gpu.encode(cb, "average2", textures: [a.uv, b.uv, o.uv], params: Int32(0), width: w / 2, height: h / 2)
        gpu.finish(cb)
        return out
    }
}

/// Apple's model run directly at the source size. Full quality reference; far too slow at 1080p on an M1.
public final class DirectVT: Interpolator {
    public let name: String
    let session: VTInterpSession
    public init(width: Int, height: Int) throws {
        session = try VTInterpSession(width: width, height: height)
        name = "vt-direct"
    }
    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer {
        try session.interpolate(prev: prev, cur: cur)[0]
    }
}

/// Downscale -> Apple's model at a smaller size -> upscale back. Fast, handles large motion, softer picture.
public final class ScaledVT: Interpolator, Preparable {
    // Shrunk copies made ahead of time, for the last two frames seen (a frame and the cleaner copy of it
    // that a stream sends next can both end up being used).
    var prepared: [(CVPixelBuffer, CVPixelBuffer)] = []
    func prepare(_ frame: CVPixelBuffer, in cb: MTLCommandBuffer) throws {
        if lastSource === frame || prepared.contains(where: { $0.0 === frame }) { return }
        prepared.append((frame, try downscaled(frame, cb)))
        if prepared.count > 2 { prepared.removeFirst() }
    }

    public let name: String
    let gpu: GPU
    let session: VTInterpSession
    var outPool: BufferPool?
    // The downscaled copy of the last `cur` frame is next call's `prev`.
    var lastSource: CVPixelBuffer?
    var lastSmall: CVPixelBuffer?

    public init(gpu: GPU, processWidth: Int, processHeight: Int) throws {
        self.gpu = gpu
        session = try VTInterpSession(width: processWidth, height: processHeight)
        name = "vt-scaled-\(processHeight)p"
    }

    func downscaled(_ pb: CVPixelBuffer, _ cb: MTLCommandBuffer) throws -> CVPixelBuffer {
        let small = try session.sourcePool.make()
        let s = try gpu.planes(pb), d = try gpu.planes(small)
        let w = Float(s.y.width), h = Float(s.y.height)
        try gpu.encode(cb, "downscale", textures: [s.y, d.y], params: RectParams(x: 0, y: 0, w: w, h: h), width: d.y.width, height: d.y.height)
        try gpu.encode(cb, "downscale", textures: [s.uv, d.uv], params: RectParams(x: 0, y: 0, w: w / 2, h: h / 2), width: d.uv.width, height: d.uv.height)
        return small
    }

    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer {
        let w = CVPixelBufferGetWidth(cur), h = CVPixelBufferGetHeight(cur)
        if outPool == nil { outPool = try BufferPool(width: w, height: h) }
        // Shrunk copies are reused when they exist already (from the last call, or queued ahead by `prepare`);
        // only if one is missing is there a separate trip to the graphics chip here.
        var pre: MTLCommandBuffer?
        func small(_ frame: CVPixelBuffer) throws -> CVPixelBuffer {
            if lastSource === frame, let lastSmall { return lastSmall }
            if let ready = prepared.first(where: { $0.0 === frame }) { return ready.1 }
            if pre == nil { pre = gpu.queue.makeCommandBuffer() }
            return try downscaled(frame, pre!)
        }
        let smallPrev = try small(prev), smallCur = try small(cur)
        if let pre { gpu.finish(pre) }
        lastSource = cur; lastSmall = smallCur
        prepared.removeAll { $0.0 === cur || $0.0 === prev }

        let mid = try session.interpolate(prev: smallPrev, cur: smallCur)[0]

        let out = try outPool!.make()
        let m = try gpu.planes(mid), o = try gpu.planes(out)
        let post = gpu.queue.makeCommandBuffer()!
        try gpu.encode(post, "upscale", textures: [m.y, o.y], params: RectParams(x: 0, y: 0, w: Float(m.y.width), h: Float(m.y.height)), width: w, height: h)
        try gpu.encode(post, "upscale", textures: [m.uv, o.uv], params: RectParams(x: 0, y: 0, w: Float(m.uv.width), h: Float(m.uv.height)), width: w / 2, height: h / 2)
        gpu.finish(post)
        return out
    }
}

/// Four overlapping tiles through Apple's model at full resolution, feather-blended. Sharp, but motion that
/// is large relative to a tile is handled worse than in a single pass.
public final class TiledVT: Interpolator {
    public let name: String
    let gpu: GPU
    let sessions: [VTInterpSession]
    let tw: Int, th: Int
    var outPool: BufferPool?
    var lastSource: CVPixelBuffer?
    var lastTiles: [CVPixelBuffer]?

    public init(gpu: GPU, tileWidth: Int, tileHeight: Int) throws {
        self.gpu = gpu
        tw = tileWidth; th = tileHeight
        sessions = try (0..<4).map { _ in try VTInterpSession(width: tileWidth, height: tileHeight) }
        name = "vt-tiles-\(tileHeight)p"
    }

    func crops(_ pb: CVPixelBuffer, _ cb: MTLCommandBuffer) throws -> [CVPixelBuffer] {
        let s = try gpu.planes(pb)
        let ox = s.y.width - tw, oy = s.y.height - th
        return try [(0, 0), (ox, 0), (0, oy), (ox, oy)].enumerated().map { (i, o) in
            let tile = try sessions[i].sourcePool.make()
            let d = try gpu.planes(tile)
            try gpu.encode(cb, "downscale", textures: [s.y, d.y],
                           params: RectParams(x: Float(o.0), y: Float(o.1), w: Float(tw), h: Float(th)), width: tw, height: th)
            try gpu.encode(cb, "downscale", textures: [s.uv, d.uv],
                           params: RectParams(x: Float(o.0 / 2), y: Float(o.1 / 2), w: Float(tw / 2), h: Float(th / 2)), width: tw / 2, height: th / 2)
            return tile
        }
    }

    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer {
        let w = CVPixelBufferGetWidth(cur), h = CVPixelBufferGetHeight(cur)
        if outPool == nil { outPool = try BufferPool(width: w, height: h) }
        let pre = gpu.queue.makeCommandBuffer()!
        let prevTiles = (lastSource === prev && lastTiles != nil) ? lastTiles! : try crops(prev, pre)
        let curTiles = try crops(cur, pre)
        gpu.finish(pre)
        lastSource = cur; lastTiles = curTiles

        // The model runs on one shared accelerator, so the four calls execute back to back either way;
        // submitting them together just removes the gaps between them.
        let group = DispatchGroup()
        var failure: Error?
        let lock = NSLock()
        var mids: [CVPixelBuffer] = []
        for i in 0..<4 {
            group.enter()
            do {
                mids.append(try sessions[i].submit(prev: prevTiles[i], cur: curTiles[i]) { e in
                    if let e { lock.lock(); failure = e; lock.unlock() }
                    group.leave()
                }[0])
            } catch { group.leave(); throw error }
        }
        group.wait()
        if let failure { throw MacraError.videoToolbox("tile: \(failure.localizedDescription)") }

        let out = try outPool!.make()
        let t = try mids.map { try gpu.planes($0) }, o = try gpu.planes(out)
        let post = gpu.queue.makeCommandBuffer()!
        try gpu.encode(post, "stitch4", textures: t.map(\.y) + [o.y],
                       params: StitchParams(ox: Int32(w - tw), oy: Int32(h - th), tw: Int32(tw), th: Int32(th)), width: w, height: h)
        try gpu.encode(post, "stitch4", textures: t.map(\.uv) + [o.uv],
                       params: StitchParams(ox: Int32((w - tw) / 2), oy: Int32((h - th) / 2), tw: Int32(tw / 2), th: Int32(th / 2)), width: w / 2, height: h / 2)
        gpu.finish(post)
        return out
    }
}
