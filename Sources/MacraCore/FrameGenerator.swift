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

    public var summary: String {
        switch self {
        case .fast: return "576p model, upscaled"
        case .fast720: return "720p model, upscaled"
        case .guided: return "576p guide + real 1080p pixels"
        case .tiles: return "full 1080p in four tiles"
        case .predict: return "prediction, no added display delay"
        }
    }
}

/// Turns consecutive real frames into the in-between frame, with scene-cut and still-area safeguards.
public final class FrameGenerator {
    public let mode: GenerationMode
    let interpolator: Interpolator
    public private(set) var sceneCuts = 0

    public init(gpu: GPU, mode: GenerationMode) throws {
        self.mode = mode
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
