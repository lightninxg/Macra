import Foundation
import CoreVideo

/// The frame-generation modes, fastest first.
public enum GenerationMode: String, CaseIterable {
    /// Apple's model at 576p, upscaled. Lowest processing time, softest generated frames.
    case fast
    /// Apple's model at 720p, upscaled.
    case fast720
    /// Apple's model at 576p as a guide, output rebuilt from the real 1080p frames.
    case guided
    /// Apple's model on four full-resolution tiles. Most faithful on fast motion, slowest.
    case tiles
    /// Prediction: the frame half a step after the newest real frame, so real frames are never held back.
    case predict
    /// Lighter versions of prediction and guided interpolation (smaller guide: quicker, a little less precise).
    case predictLight
    case guidedLight

    public var summary: String {
        switch self {
        case .fast: return "576p model, upscaled"
        case .fast720: return "720p model, upscaled"
        case .guided: return "576p guide + real 1080p pixels"
        case .tiles: return "full 1080p in four tiles"
        case .predict: return "prediction, no added display delay"
        case .predictLight: return "prediction, lighter"
        case .guidedLight: return "432p guide + real 1080p pixels"
        }
    }
}

/// Turns consecutive real frames into the in-between frame, with scene-cut and still-area safeguards.
public final class FrameGenerator {
    public let mode: GenerationMode
    let interpolator: Interpolator
    let gpu: GPU
    public private(set) var sceneCuts = 0

    public init(gpu: GPU, mode: GenerationMode) throws {
        self.mode = mode
        self.gpu = gpu
        switch mode {
        case .fast:
            interpolator = try Guarded(gpu: gpu, ScaledVT(gpu: gpu, processWidth: 1024, processHeight: 576), stillPassthrough: true)
        case .fast720:
            interpolator = try Guarded(gpu: gpu, ScaledVT(gpu: gpu, processWidth: 1280, processHeight: 720), stillPassthrough: true)
        case .guided:
            interpolator = try Guarded(gpu: gpu, GuidedVT(gpu: gpu, guideWidth: 1024, guideHeight: 576), stillPassthrough: false)
        case .tiles:
            interpolator = try Guarded(gpu: gpu, TiledVT(gpu: gpu, tileWidth: 1024, tileHeight: 576), stillPassthrough: true)
        case .predict:
            interpolator = try Guarded(gpu: gpu, GuidedVT(gpu: gpu, guideWidth: 1024, guideHeight: 576, predictAhead: true), stillPassthrough: false)
        case .predictLight:
            interpolator = try Guarded(gpu: gpu, GuidedVT(gpu: gpu, guideWidth: 768, guideHeight: 432, predictAhead: true), stillPassthrough: false)
        case .guidedLight:
            interpolator = try Guarded(gpu: gpu, GuidedVT(gpu: gpu, guideWidth: 768, guideHeight: 432), stillPassthrough: false)
        }
    }

    /// Measures how much `frame` differs from `before` (average and largest local difference, 0-1 scale),
    /// and in the same trip to the graphics chip gets `frame` ready for `generate`. Waiting on the chip is
    /// what costs time when it is shared with a browser and screen capture, so the trips are kept to few.
    public func measure(_ before: CVPixelBuffer, _ frame: CVPixelBuffer) throws -> (mean: Float, max: Float) {
        guard let wrapper = interpolator as? Guarded, let cb = gpu.queue.makeCommandBuffer() else {
            return try SceneChangeDetector(gpu: gpu).measure(before, frame)
        }
        try wrapper.detector.encode(before, frame, into: cb)
        try (wrapper.inner as? Preparable)?.prepare(frame, in: cb)
        gpu.finish(cb)
        let result = wrapper.detector.read()
        wrapper.known = (frame, result.mean)
        return result
    }

    /// How strongly still parts of the picture (HUD, minimap, text) are protected from being redrawn.
    public enum HUDProtection: String, CaseIterable { case off, conservative, balanced, aggressive
        var thresholds: (Float, Float)? {
            switch self {
            case .off: return nil
            case .conservative: return (0.002, 0.005)   // only what is practically identical
            case .balanced: return (0.004, 0.010)
            case .aggressive: return (0.008, 0.020)     // tolerates the noise of a compressed stream
            }
        }
    }

    /// Applies a protection level to whichever pipeline is in use.
    public func setHUDProtection(_ level: HUDProtection) {
        guard let wrapper = interpolator as? Guarded else { return }
        wrapper.stillThresholds = level.thresholds
        if let guided = wrapper.inner as? GuidedVT {
            // "Off" is expressed as thresholds no difference can get under.
            guided.tune["s1"] = level.thresholds?.0 ?? -2
            guided.tune["s2"] = level.thresholds?.1 ?? -1
        }
    }

    /// The size the motion work is done at, for display ("576p").
    public var processingResolution: String {
        switch mode {
        case .fast, .guided, .predict, .tiles: return "576p"
        case .fast720: return "720p"
        case .predictLight, .guidedLight: return "432p"
        }
    }

    /// True when the generated frame comes after `cur` (show the real frame first), false when it goes
    /// between `prev` and `cur` (show the generated frame first).
    public var predictsAhead: Bool { interpolator.predictsAhead }

    /// The generated frame for this pair, or nil when the two frames belong to different scenes
    /// (keep showing a real frame rather than a mix of two unrelated pictures).
    public func generate(prev: CVPixelBuffer, cur: CVPixelBuffer) throws -> CVPixelBuffer? {
        let out = try interpolator.interpolate(prev: prev, cur: cur)
        if out === prev || out === cur { sceneCuts += 1; return nil }
        return out
    }
}
