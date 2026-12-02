import Foundation
import CoreVideo

/// Keeps the GPU and the neural accelerator clocked up between frames.
///
/// Both chips drop to low-power states when they are only busy for a few milliseconds 30 times a second,
/// which makes each real burst of work two to three times slower. A continuous dummy load prevents that.
/// It trades battery life and heat for lower processing time, so it is optional.
public final class PerformanceBoost {
    let gpu: GPU
    private var neuralRunning = false
    private var neuralThread: Thread?
    public private(set) var gpuActive = false
    public private(set) var neuralActive = false

    public init(gpu: GPU) { self.gpu = gpu }

    /// - Parameters:
    ///   - gpuLoad: edge length in pixels of one dummy GPU burst.
    ///   - inFlight: how many bursts are queued at once.
    public func start(gpu useGPU: Bool, neural useNeural: Bool, gpuLoad: Int = 1024, inFlight: Int = 1) throws {
        stop()
        if useGPU {
            try gpu.startKeepAwake(idleMicroseconds: 0, size: gpuLoad, inFlight: inFlight)
            gpuActive = true
        }
        if useNeural {
            let session = try VTInterpSession(width: 512, height: 288)
            let a = try session.sourcePool.make(), b = try session.sourcePool.make()
            neuralRunning = true
            let t = Thread { [weak self] in
                while let self, self.neuralRunning { _ = try? session.interpolate(prev: a, cur: b) }
            }
            t.qualityOfService = .utility
            t.start()
            neuralThread = t
            neuralActive = true
        }
    }

    public func stop() {
        gpu.stopKeepAwake()
        neuralRunning = false
        neuralThread = nil
        gpuActive = false
        neuralActive = false
    }

    deinit { stop() }
}
