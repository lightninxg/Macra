import Foundation
import Metal
import CoreVideo

struct SearchParams {
    var vecScale: Float = 1, cellScale: Float = 1, gridInScale: Float = 1, windowStep: Float = 1
    var baseRadius: Int32 = 0, offsetRadius: Int32 = 1, neighbourOffsetRadius: Int32 = 0, windowRadius: Int32 = 1
    var ca: Int32 = 0, cb: Int32 = 1, cg: Int32 = 2
    var tryZero: Int32 = 1
    var lambda: Float = 1, mu: Float = 0, zeta: Float = 0, eta: Float = 0
    var truncAB: Float = 0.10, truncG: Float = 0.10, oob: Float = 0.30, confScale: Float = 0.02
    var unit: Float = 1
}
struct FillParams { var radius: Int32, step: Int32, gain: Float }
struct LKParams { var vecScale: Float, cellScale: Float, windowStep: Float, maxStep: Float, windowRadius: Int32 }
struct TrustParams { var flowToLevel: Float, t1: Float, t2: Float, shareEps: Float, cellFull: Float, s1: Float, s2: Float }
struct CompositeParams { var flowScale: Float, bicubic: Int32, lowCorrect: Float }
struct LowDiffParams { var up: Float }
struct AheadParams { var flowScale: Float, bicubic: Int32 }
struct BConfParams { var gain: Float, t1: Float, t2: Float, agree1: Float, agree2: Float, fullW: Float, fullH: Float }
struct BSmoothParams { var gain: Float }
struct BFlowParams { var bias: Float }

/// Full-resolution frame generation guided by Apple's model at low resolution.
///
/// Apple's model runs on downscaled frames (fast, and large motion becomes small). Its output is only used
/// as a guide: a GPU motion search finds where each part of that guide sits in the two real full-resolution
/// frames, and the output is assembled from those real pixels, so it keeps full sharpness and leaves still
/// areas pixel-exact. Wherever the rebuilt pixels disagree with the guide, the (softer) guide is used instead.
public final class GuidedVT: Interpolator, Preparable {
    // Shrunk copies made ahead of time, for the last two frames seen (a frame and the cleaner copy of it
    // that a stream sends next can both end up being used).
    var prepared: [(CVPixelBuffer, CVPixelBuffer)] = []
    func prepare(_ frame: CVPixelBuffer, in cb: MTLCommandBuffer) throws {
        if lastSource === frame || prepared.contains(where: { $0.0 === frame }) { return }
        prepared.append((frame, try downscaled(frame, cb)))
        if prepared.count > 2 { prepared.removeFirst() }
    }

    public let name: String
    /// Display name used by the evaluation tool when comparing tuning variants.
    public var label: String?

    /// Tuning values; see `defaults` for the meaning of each.
    public var tune: [String: Float] = GuidedVT.defaults
    public static let defaults: [String: Float] = [
        "coarseRadius": 6,      // exhaustive search range at 1/16 guide size, in pixels of that level
        "win4": 1, "win3": 1, "win2": 1,   // matching-window half-size at 1/16, 1/8, 1/4 guide size
        "stepCoarse": 1,                   // spacing of window samples in those three levels
        "base3": 1, "base2": 1,            // neighbour vectors tried when refining (1 = four neighbours, 2 = eight)
        "fill": 2, "fillRadius": 2, "fillGain": 0.6,   // passes / reach / strength of borrowing motion from confident neighbours
        "winFine1": 1, "winFine0": 1,      // window half-size for the two finest search steps
        "lk": 2, "lkRadius": 2, "lkStep": 3,   // sub-pixel alignment: iterations, window half-size, sample spacing
        "t1": 0.012, "t2": 0.03, "shareEps": 0.0001,   // trust in rebuilt pixels (difference from the guide, 0-1 scale)
        "s1": 0.004, "s2": 0.010,          // real frames differing by less than this count as still (0-1 scale)
        "lambda": 1, "mu": 0.00005, "zeta": 0.004, "eta": 0.002,   // search cost: guide weight, length, still, stay-put
        "truncAB": 0.10, "truncG": 0.10, "oob": 0.30, "confScale": 0.02,
        "bicubic": 1,                      // bicubic (sharper) sampling of the real frames
        "aheadGain": 0.75,                 // prediction: fraction of the measured motion to continue with
        "aheadT1": 0.03, "aheadT2": 0.07,  // prediction: a pixel explained worse than this (0-1 scale) is not moved
        "agree1": 1.0, "agree2": 3.0,      // prediction: motion disagreement (pixels) at which a pixel is not moved
        "aheadBias": 0.006,                // prediction: preference for the coarse field's own motion
        "lowCorrect": 0,                   // 1 = coarse structure of the output always follows the guide
    ]

    /// Milliseconds spent in each stage of the last call.
    public private(set) var lastStages: [(String, Double)] = []
    /// When set, every GPU stage is submitted separately and timed (slower overall; for tuning only).
    public var profile = false
    public private(set) var lastProfile: [(String, Double)] = []

    let gpu: GPU
    let session: VTInterpSession
    let gw: Int, gh: Int
    let pyramid: [MTLTexture]            // packed (A, B, guide) at 1/2, 1/4, 1/8, 1/16 of guide size
    let flow4: [MTLTexture], flow3: [MTLTexture], flow2: [MTLTexture]   // ping-pong pairs per level
    let weights: MTLTexture              // at 1/4 guide size
    let lowdiff: MTLTexture              // guide minus rebuilt frame, at guide size
    var bflow: [MTLTexture] = []         // prediction only: per-pixel motion, trust and final displacement, half size
    var outPool: BufferPool?
    var lastSource: CVPixelBuffer?
    var lastSmall: CVPixelBuffer?

    /// When set, the output is the frame half a step after `cur` (prediction) instead of the one between
    /// `prev` and `cur`. A predicted frame can be shown after the real one, so it adds no display delay.
    public let predictsAhead: Bool

    public init(gpu: GPU, guideWidth: Int, guideHeight: Int, predictAhead: Bool = false) throws {
        predictsAhead = predictAhead
        guard guideWidth % 16 == 0, guideHeight % 16 == 0 else {
            throw MacraError.unsupported("guide size must divide evenly through four pyramid levels")
        }
        self.gpu = gpu
        gw = guideWidth; gh = guideHeight
        session = try VTInterpSession(width: guideWidth, height: guideHeight)
        pyramid = try (1...4).map { try gpu.makeTexture(guideWidth >> $0, guideHeight >> $0, .rgba8Unorm) }
        func pair(_ shift: Int) throws -> [MTLTexture] {
            try (0..<2).map { _ in try gpu.makeTexture(guideWidth >> shift, guideHeight >> shift, .rgba16Float) }
        }
        flow4 = try pair(4); flow3 = try pair(3); flow2 = try pair(2)
        weights = try gpu.makeTexture(guideWidth >> 2, guideHeight >> 2, .rgba8Unorm)
        lowdiff = try gpu.makeTexture(guideWidth, guideHeight, .r16Float)
        name = (predictAhead ? "predict-" : "guided-") + "\(guideHeight)p"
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
        let t0 = DispatchTime.now().uptimeNanoseconds
        func since(_ t: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 }
        func T(_ k: String) -> Float { tune[k] ?? GuidedVT.defaults[k] ?? 0 }
        func I(_ k: String) -> Int32 { Int32(T(k)) }
        let w = CVPixelBufferGetWidth(cur), h = CVPixelBufferGetHeight(cur)
        if outPool == nil { outPool = try BufferPool(width: w, height: h) }

        // 1. Downscale the new frame (the previous one was downscaled last time).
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
        let t1 = DispatchTime.now().uptimeNanoseconds

        // 2. Low-resolution guess of the in-between frame.
        let guide = try session.interpolate(prev: smallPrev, cur: smallCur)[0]
        let t2 = DispatchTime.now().uptimeNanoseconds

        // 3. Motion search, sub-pixel refinement and full-resolution assembly, in one GPU submission.
        let out = try outPool!.make()
        let A = try gpu.planes(prev), B = try gpu.planes(cur), O = try gpu.planes(out)
        let a = try gpu.planes(smallPrev), b = try gpu.planes(smallCur), g = try gpu.planes(guide)
        var cb = gpu.queue.makeCommandBuffer()!
        var prof: [(String, Double)] = []
        func mark(_ label: String) {
            guard profile else { return }
            prof.append((label, gpu.finish(cb)))
            cb = gpu.queue.makeCommandBuffer()!
        }
        var base = SearchParams()
        base.lambda = T("lambda"); base.mu = T("mu"); base.zeta = T("zeta"); base.eta = T("eta")
        base.truncAB = T("truncAB"); base.truncG = T("truncG"); base.oob = T("oob"); base.confScale = T("confScale")
        func search(_ label: String, _ img: [MTLTexture], _ fin: MTLTexture, _ fout: MTLTexture,
                    _ configure: (inout SearchParams) -> Void) throws {
            var p = base
            configure(&p)
            try gpu.encode(cb, "hy_search", textures: img + [fin, fout], params: p, width: fout.width, height: fout.height)
            mark(label)
        }
        /// Runs the fill-in passes on a ping-pong pair; returns the index holding the result.
        func fill(_ pair: [MTLTexture], from start: Int) throws -> Int {
            var i = start
            for _ in 0..<Int(T("fill")) {
                try gpu.encode(cb, "hy_fill", textures: [pair[i], pair[1 - i]],
                               params: FillParams(radius: I("fillRadius"), step: 1, gain: T("fillGain")),
                               width: pair[i].width, height: pair[i].height)
                i = 1 - i
            }
            mark("fill")
            return i
        }

        try gpu.encode(cb, "hy_pack_down", textures: [a.y, b.y, g.y, pyramid[0]], params: Int32(0), width: gw >> 1, height: gh >> 1)
        for i in 1..<4 {
            try gpu.encode(cb, "hy_down", textures: [pyramid[i - 1], pyramid[i]], params: Int32(0), width: gw >> (i + 1), height: gh >> (i + 1))
        }
        mark("pyramid")
        let p4 = [pyramid[3], pyramid[3], pyramid[3]], p3 = [pyramid[2], pyramid[2], pyramid[2]]
        let p2 = [pyramid[1], pyramid[1], pyramid[1]], p1 = [pyramid[0], pyramid[0], pyramid[0]]
        let step = T("stepCoarse")

        // 1/16 size: exhaustive search (the input flow texture is bound but not read at this level).
        try search("search 1/16", p4, flow4[1], flow4[0]) {
            $0.baseRadius = -1; $0.offsetRadius = I("coarseRadius"); $0.windowRadius = I("win4"); $0.windowStep = step; $0.unit = 16
        }
        let i4 = try fill(flow4, from: 0)
        // 1/8 and 1/4 size: refine around the coarser result and its neighbours.
        try search("search 1/8", p3, flow4[i4], flow3[0]) {
            $0.vecScale = 2; $0.gridInScale = 0.5; $0.baseRadius = I("base3"); $0.offsetRadius = 1
            $0.windowRadius = I("win3"); $0.windowStep = step; $0.unit = 8
        }
        let i3 = try fill(flow3, from: 0)
        try search("search 1/4", p2, flow3[i3], flow2[0]) {
            $0.vecScale = 2; $0.gridInScale = 0.5; $0.baseRadius = I("base2"); $0.offsetRadius = 1
            $0.windowRadius = I("win2"); $0.windowStep = step; $0.unit = 4
        }
        var i2 = try fill(flow2, from: 0)
        // Same grid, finer images: 1/2 guide size, then full guide size.
        try search("refine 1/2", p1, flow2[i2], flow2[1 - i2]) {
            $0.vecScale = 2; $0.cellScale = 2; $0.baseRadius = 0; $0.offsetRadius = 1; $0.tryZero = 0
            $0.windowRadius = I("winFine1"); $0.unit = 2
        }
        i2 = 1 - i2
        try search("refine 1/1", [a.y, b.y, g.y], flow2[i2], flow2[1 - i2]) {
            $0.vecScale = 2; $0.cellScale = 4; $0.windowStep = 2; $0.baseRadius = 0; $0.offsetRadius = 1; $0.tryZero = 0
            $0.windowRadius = I("winFine0"); $0.ca = 0; $0.cb = 0; $0.cg = 0; $0.unit = 1
        }
        i2 = 1 - i2

        // Sub-pixel alignment on the real full-resolution frames (also converts vectors to full-res pixels).
        let up = Float(w) / Float(gw)
        var vecScale = up
        let iterations = Int(T("lk"))
        for _ in 0..<max(iterations, 1) {
            try gpu.encode(cb, "hy_lk", textures: [A.y, B.y, flow2[i2], flow2[1 - i2]],
                           params: LKParams(vecScale: vecScale, cellScale: 4 * up, windowStep: T("lkStep"),
                                            maxStep: iterations == 0 ? 0 : 1.5, windowRadius: I("lkRadius")),
                           width: flow2[0].width, height: flow2[0].height)
            i2 = 1 - i2
            vecScale = 1
        }
        mark("sub-pixel")
        let flow = flow2[i2]   // full-resolution pixels, on the 1/4-guide grid

        try gpu.encode(cb, "hy_trust", textures: [pyramid[1], flow, A.y, B.y, weights],
                       params: TrustParams(flowToLevel: 1 / (up * 4), t1: T("t1"), t2: T("t2"), shareEps: T("shareEps"),
                                           cellFull: 4 * up, s1: T("s1"), s2: T("s2")),
                       width: weights.width, height: weights.height)
        let lowCorrect = T("lowCorrect")
        if lowCorrect > 0 {
            try gpu.encode(cb, "hy_lowdiff", textures: [A.y, B.y, g.y, flow, weights, lowdiff], params: LowDiffParams(up: up), width: gw, height: gh)
        }
        mark("trust")
        if predictsAhead {
            if bflow.isEmpty { bflow = try (0..<3).map { _ in try gpu.makeTexture(w / 2, h / 2, .rgba16Float) } }
            try gpu.encode(cb, "hy_bflow", textures: [A.y, B.y, flow, bflow[0]], params: BFlowParams(bias: T("aheadBias")), width: w / 2, height: h / 2)
            try gpu.encode(cb, "hy_bconf", textures: [bflow[0], weights, bflow[1]],
                           params: BConfParams(gain: T("aheadGain"), t1: T("aheadT1"), t2: T("aheadT2"), agree1: T("agree1"), agree2: T("agree2"),
                                               fullW: Float(w), fullH: Float(h)), width: w / 2, height: h / 2)
            try gpu.encode(cb, "hy_bsmooth", textures: [bflow[1], bflow[2]], params: BSmoothParams(gain: T("aheadGain")), width: w / 2, height: h / 2)
            mark("pixel motion")
            try gpu.encode(cb, "hy_ahead", textures: [B.y, bflow[2], O.y], params: AheadParams(flowScale: 1, bicubic: I("bicubic")), width: w, height: h)
            try gpu.encode(cb, "hy_ahead", textures: [B.uv, bflow[2], O.uv], params: AheadParams(flowScale: 0.5, bicubic: 0), width: w / 2, height: h / 2)
        } else {
            try gpu.encode(cb, "hy_composite", textures: [A.y, B.y, g.y, flow, weights, lowdiff, O.y],
                           params: CompositeParams(flowScale: 1, bicubic: I("bicubic"), lowCorrect: lowCorrect), width: w, height: h)
            try gpu.encode(cb, "hy_composite", textures: [A.uv, B.uv, g.uv, flow, weights, lowdiff, O.uv],
                           params: CompositeParams(flowScale: 0.5, bicubic: 0, lowCorrect: 0), width: w / 2, height: h / 2)
        }
        let gpuMs = gpu.finish(cb)
        if profile { prof.append(("assemble", gpuMs)); lastProfile = prof }
        lastStages = [("downscale", Double(t1 - t0) / 1e6), ("guide model", Double(t2 - t1) / 1e6),
                      ("search+assemble", since(t2)), ("  of which GPU busy", gpuMs)]
        return out
    }
}
