import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

/// One session of Apple's low-latency ML frame interpolation at a fixed frame size.
public final class VTInterpSession {
    public let width: Int, height: Int
    /// Buffers for frames you hand to `interpolate` (already carrying the attributes the model needs).
    public let sourcePool: BufferPool
    private let destinationPool: BufferPool
    private let processor = VTFrameProcessor()
    private var tick: Int64 = 0

    public static var isSupported: Bool { VTLowLatencyFrameInterpolationConfiguration.isSupported }

    /// - Parameter quarterPhases: allow phases 0.25 / 0.5 / 0.75 (for 4x); otherwise only 0.5.
    public init(width: Int, height: Int, quarterPhases: Bool = false) throws {
        self.width = width; self.height = height
        guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: quarterPhases ? 2 : 1) else {
            throw MacraError.unsupported("interpolation at \(width)x\(height)")
        }
        do { try processor.startSession(configuration: cfg) }
        catch { throw MacraError.videoToolbox("start \(width)x\(height): \(error.localizedDescription)") }
        sourcePool = try BufferPool(width: width, height: height, extra: cfg.sourcePixelBufferAttributes)
        destinationPool = try BufferPool(width: width, height: height, extra: cfg.destinationPixelBufferAttributes)
    }

    deinit { processor.endSession() }

    /// Starts generating frames between `prev` and `cur` at the given phases (0 = prev, 1 = cur).
    /// Returns the output buffers immediately; they are valid once `completion` has been called.
    public func submit(prev: CVPixelBuffer, cur: CVPixelBuffer, phases: [Float] = [0.5],
                       completion: @escaping (Error?) -> Void) throws -> [CVPixelBuffer] {
        let base = tick
        tick += 1000
        func ts(_ offset: Float) -> CMTime { CMTime(value: base + CMTimeValue(offset * 1000), timescale: 30_000) }
        let outputs = try phases.map { _ in try destinationPool.make() }
        guard let prevFrame = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: ts(0)),
              let curFrame = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: ts(1)) else {
            throw MacraError.videoToolbox("input frames must be IOSurface-backed")
        }
        let destinations = zip(outputs, phases).compactMap { VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: ts($1)) }
        guard destinations.count == phases.count,
              let params = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: curFrame, previousFrame: prevFrame,
                interpolationPhase: phases, destinationFrames: destinations) else {
            throw MacraError.videoToolbox("parameters rejected")
        }
        processor.process(parameters: params) { _, e in completion(e) }
        return outputs
    }

    /// Generates frames between `prev` and `cur`, blocking until they are ready.
    public func interpolate(prev: CVPixelBuffer, cur: CVPixelBuffer, phases: [Float] = [0.5]) throws -> [CVPixelBuffer] {
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        let outputs = try submit(prev: prev, cur: cur, phases: phases) { failure = $0; done.signal() }
        done.wait()
        if let failure { throw MacraError.videoToolbox("process \(width)x\(height): \(failure.localizedDescription)") }
        return outputs
    }
}
