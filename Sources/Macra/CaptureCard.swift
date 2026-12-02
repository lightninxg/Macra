// Reads a USB capture card directly (no window capture involved), which is the lowest-delay way in.

import Foundation
import AVFoundation
import CoreVideo
import QuartzCore

final class CaptureCardSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// The card's sound, for recording.
    var onAudio: ((CMSampleBuffer) -> Void)?
    private let audioQueue = DispatchQueue(label: "macra.capturecard.audio", qos: .userInitiated)
    let device: AVCaptureDevice
    var title: String { device.localizedName }
    /// What the card was set to, for display ("1920×1080 at 60 fps"), and whether its sound is being played.
    private(set) var formatDescription = ""
    private(set) var hasSound = false
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "macra.capturecard", qos: .userInteractive)
    private var handler: FrameHandler?

    /// Capture cards plugged in right now. Built-in and phone cameras are left out.
    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .filter { !$0.isContinuityCamera && !$0.isSuspended }
    }

    /// Asks for permission to use video devices if needed. Calls back on the main thread.
    static func requestAccess(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    init(device: AVCaptureDevice) { self.device = device }

    /// The card's best mode for a game: 1080p if it has it (otherwise the closest size), at the highest frame rate.
    private func bestFormat() -> (AVCaptureDevice.Format, AVFrameRateRange)? {
        var best: (AVCaptureDevice.Format, AVFrameRateRange, Double)?
        for format in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else { continue }
            let rate = min(range.maxFrameRate, 60)
            // Frame rate matters most (up to 60), then being exactly 1080p, then being close to it.
            let sizeScore = (d.width == 1920 && d.height == 1080) ? 1000.0 : -abs(Double(d.height) - 1080)
            let score = rate * 10_000 + sizeScore
            if best == nil || score > best!.2 { best = (format, range, score) }
        }
        return best.map { ($0.0, $0.1) }
    }

    /// The sound input that belongs to the card, if the system shows one.
    private func soundDevice() -> AVCaptureDevice? {
        if let linked = device.linkedDevices.first(where: { $0.hasMediaType(.audio) }) { return linked }
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .microphone], mediaType: .audio, position: .unspecified).devices
        let name = device.localizedName.lowercased()
        return all.first { $0.modelID == device.modelID && !$0.modelID.isEmpty }
            ?? all.first { a in
                let other = a.localizedName.lowercased()
                return other.contains(name) || name.contains(other) || name.split(separator: " ").first.map { other.hasPrefix($0) } == true
            }
    }

    func start(_ handler: @escaping FrameHandler) throws {
        self.handler = handler
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else { session.commitConfiguration(); throw NSError(domain: "Macra", code: 10, userInfo: [NSLocalizedDescriptionKey: "the capture card cannot be opened"]) }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        // Frames arrive as 1080p in the layout the engine works with, in memory the GPU can use directly.
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: 1920,
            kCVPixelBufferHeightKey as String: 1080,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { session.commitConfiguration(); throw NSError(domain: "Macra", code: 11, userInfo: [NSLocalizedDescriptionKey: "the capture card's picture cannot be read"]) }
        session.addOutput(output)

        // Sound: played straight through to the Mac's speakers or headphones.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, let sound = soundDevice(),
           let soundInput = try? AVCaptureDeviceInput(device: sound), session.canAddInput(soundInput) {
            session.addInput(soundInput)
            let preview = AVCaptureAudioPreviewOutput()
            preview.volume = 1
            if session.canAddOutput(preview) { session.addOutput(preview); hasSound = true }
            let tap = AVCaptureAudioDataOutput()
            tap.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(tap) { session.addOutput(tap) }
        }
        session.commitConfiguration()

        // Pick the card's mode. The device stays locked until capture is running, or the system may
        // switch it back to a default mode.
        if let (format, range) = bestFormat(), (try? device.lockForConfiguration()) != nil {
            device.activeFormat = format
            let duration = range.maxFrameRate > 60.5 ? CMTime(value: 1, timescale: 60) : range.minFrameDuration
            if CMTimeCompare(duration, range.minFrameDuration) >= 0 && CMTimeCompare(duration, range.maxFrameDuration) <= 0 {
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            formatDescription = "\(d.width)×\(d.height) at \(Int(min(range.maxFrameRate, 60).rounded())) fps"
            session.startRunning()
            device.unlockForConfiguration()
        } else {
            session.startRunning()
        }
    }

    func stop() {
        handler = nil
        if session.isRunning { session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput { onAudio?(sampleBuffer); return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        // The frame's own timestamp says when the card took it (same clock as `now`).
        let taken = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        handler?(pb, now, (taken.isFinite && taken > 0 && taken <= now && now - taken < 1) ? taken : now)
    }
}
