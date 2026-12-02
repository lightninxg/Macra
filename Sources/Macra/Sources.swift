import Foundation
import AVFoundation
import CoreVideo
import CoreMedia
import QuartzCore
import ScreenCaptureKit

/// A captured frame, the moment we received it, and the moment the source showed it (both in
/// CACurrentMediaTime seconds). The gap between `shownAt` and our own presentation is the delay Macra adds.
typealias FrameHandler = (_ frame: CVPixelBuffer, _ receivedAt: Double, _ shownAt: Double) -> Void

protocol FrameSource: AnyObject {
    var title: String { get }
    func start(_ handler: @escaping FrameHandler) throws
    func stop()
}

/// Plays a video file as if it were a game stream: each content frame is delivered
/// `repeatCount` times at 60 Hz (2 = a 30 fps game inside a 60 Hz signal). For testing without a console.
final class FileSource: FrameSource {
    let url: URL
    let repeatCount: Int
    var title: String { "file: \(url.lastPathComponent)" }
    private var running = false
    private var thread: Thread?

    init(url: URL, repeatCount: Int) { self.url = url; self.repeatCount = max(1, repeatCount) }

    private func makeReader() throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let asset = AVURLAsset(url: url)
        var track: AVAssetTrack?
        let ready = DispatchSemaphore(value: 0)
        Task.detached { track = try? await asset.loadTracks(withMediaType: .video).first; ready.signal() }
        ready.wait()
        guard let track else { throw NSError(domain: "Macra", code: 1, userInfo: [NSLocalizedDescriptionKey: "no video track in \(url.path)"]) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()
        return (reader, output)
    }

    func start(_ handler: @escaping FrameHandler) throws {
        var (reader, output) = try makeReader()
        running = true
        let t = Thread { [weak self] in
            let interval = 1.0 / 60.0
            let begin = CACurrentMediaTime()
            var tick = 0
            var current: CVPixelBuffer?
            while let self, self.running {
                let due = begin + Double(tick) * interval
                let now = CACurrentMediaTime()
                if due > now { Thread.sleep(forTimeInterval: due - now) }
                if tick % self.repeatCount == 0 {
                    // Advance by `repeatCount` source frames so motion plays at normal speed.
                    for _ in 0..<self.repeatCount {
                        var sample = output.copyNextSampleBuffer()
                        if sample == nil, let fresh = try? self.makeReader() {   // end of file: loop
                            (reader, output) = fresh
                            sample = output.copyNextSampleBuffer()
                        }
                        if let sample, let pb = CMSampleBufferGetImageBuffer(sample) { current = pb }
                    }
                }
                if let current { let t = CACurrentMediaTime(); handler(current, t, t) }
                tick += 1
            }
            reader.cancelReading()
        }
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
    }

    func stop() { running = false }
}

/// Captures a window (or a whole display) with ScreenCaptureKit at 1920x1080, 60 Hz.
final class ScreenSource: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate {
    let title: String
    private let filter: SCContentFilter
    private let config = SCStreamConfiguration()
    private var stream: SCStream?
    private var handler: FrameHandler?
    private let queue = DispatchQueue(label: "macra.capture", qos: .userInteractive)
    var onError: ((String) -> Void)?
    /// The app's own sound (the game's audio), delivered while capturing Macra's own window. Used for recording.
    var onAudio: ((CMSampleBuffer) -> Void)?
    private let audioQueue = DispatchQueue(label: "macra.capture.audio", qos: .userInitiated)
    private var wantsAudio = false

    /// Everything on screen that can be captured. Blocks briefly; fails if Screen Recording is not allowed.
    static func shareableContent() throws -> SCShareableContent {
        var result: Result<SCShareableContent, Error>?
        let done = DispatchSemaphore(value: 0)
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
            if let content { result = .success(content) }
            else { result = .failure(error ?? NSError(domain: "Macra", code: 2, userInfo: [NSLocalizedDescriptionKey: "no shareable content"])) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success, let result else {
            throw NSError(domain: "Macra", code: 3, userInfo: [NSLocalizedDescriptionKey: "screen capture did not respond"])
        }
        return try result.get()
    }

    /// Windows worth offering as a source: ordinary app windows of a reasonable size, not our own.
    static func candidateWindows(_ content: SCShareableContent) -> [SCWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter {
            $0.windowLayer == 0 && $0.frame.width >= 320 && $0.frame.height >= 200
                && $0.owningApplication != nil && $0.owningApplication?.processID != me
        }
    }

    static func describe(_ w: SCWindow) -> String {
        let app = w.owningApplication?.applicationName ?? "?"
        let t = (w.title ?? "").isEmpty ? "untitled" : w.title!
        return "\(app) — \(t.prefix(60))"
    }

    private func configure() {
        config.width = 1920
        config.height = 1080
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)   // never the limiting factor
        config.queueDepth = 8          // we hold on to a few frames (previous frame, frames waiting to be shown)
        config.showsCursor = false
        config.capturesAudio = false   // sound keeps playing from the source app itself
        config.scalesToFit = true
    }

    /// The largest centred 16:9 area of a rectangle (a full-screen video on a 16:10 screen has bars above and below).
    static func centred16x9(in size: CGSize) -> CGRect {
        let h = size.width * 9 / 16
        if h <= size.height { return CGRect(x: 0, y: ((size.height - h) / 2).rounded(), width: size.width, height: h.rounded()) }
        let w = size.height * 16 / 9
        return CGRect(x: ((size.width - w) / 2).rounded(), y: 0, width: w.rounded(), height: size.height)
    }

    init(window: SCWindow, crop16x9: Bool) {
        filter = SCContentFilter(desktopIndependentWindow: window)
        title = ScreenSource.describe(window)
        super.init()
        configure()
        if crop16x9 { config.sourceRect = ScreenSource.centred16x9(in: window.frame.size) }
    }

    /// Captures the given part of a window (rectangle in points, origin at the window's top-left corner).
    init(window: SCWindow, crop: CGRect) {
        filter = SCContentFilter(desktopIndependentWindow: window)
        title = ScreenSource.describe(window)
        super.init()
        configure()
        config.sourceRect = crop
        // Macra's own picture layer is a child of the captured window; leave it out, or the capture would
        // see Macra's output instead of the game underneath.
        config.includeChildWindows = false
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        wantsAudio = true
    }

    /// Moves the captured area while capture is running.
    func setCrop(_ rect: CGRect) {
        config.sourceRect = rect
        stream?.updateConfiguration(config) { _ in }
    }

    init(display: SCDisplay, content: SCShareableContent, crop16x9: Bool) {
        let me = ProcessInfo.processInfo.processIdentifier
        filter = SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == me }, exceptingWindows: [])
        title = "display \(display.displayID)"
        super.init()
        configure()
        if crop16x9 { config.sourceRect = ScreenSource.centred16x9(in: CGSize(width: display.width, height: display.height)) }
    }

    func start(_ handler: @escaping FrameHandler) throws {
        self.handler = handler
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if wantsAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        stream = s
        s.startCapture { [weak self] error in
            if let error { self?.onError?("capture failed to start: \(error.localizedDescription)") }
        }
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { if sb.isValid { onAudio?(sb) }; return }
        guard type == .screen, sb.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let now = CACurrentMediaTime()
        // The sample's timestamp is the host time at which this picture was on the source's screen.
        let shown = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        handler?(pb, now, (shown.isFinite && shown > 0 && shown <= now && now - shown < 1) ? shown : now)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("capture stopped: \(error.localizedDescription)")
    }
}
