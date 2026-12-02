// Records what the player shows (game picture with the extra frames, plus sound) to an MP4 file.

import Foundation
import ScreenCaptureKit
import AVFoundation

final class Recorder: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private let config = SCStreamConfiguration()
    private(set) var url: URL?
    private(set) var startedAt: Date?
    /// Called on the main thread when a recording has been saved (file, nil) or has failed (nil, reason).
    var onFinish: ((URL?, String?) -> Void)?
    var isRecording: Bool { stream != nil }

    /// Where recordings go: the user's Movies folder, in a "Macra" folder.
    static var folder: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("Macra", isDirectory: true)
    }

    /// Starts recording part of a window (rectangle in points, origin at the window's top-left corner).
    /// The window's attached layers are included, so the generated frames are what gets recorded.
    func start(window: SCWindow, crop: CGRect) throws {
        guard stream == nil else { return }
        try FileManager.default.createDirectory(at: Recorder.folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = Recorder.folder.appendingPathComponent("Macra \(stamp.string(from: Date())).mp4")

        config.width = 1920
        config.height = 1080
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6
        config.showsCursor = false
        config.scalesToFit = true
        config.includeChildWindows = true
        config.sourceRect = crop
        config.capturesAudio = true            // the game's sound, as played by Macra
        config.sampleRate = 48_000
        config.channelCount = 2

        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: self)
        let settings = SCRecordingOutputConfiguration()
        settings.outputURL = file
        settings.videoCodecType = .h264        // H.264 video with AAC sound in an MP4: what YouTube asks for
        settings.outputFileType = .mp4
        let out = SCRecordingOutput(configuration: settings, delegate: self)
        try s.addRecordingOutput(out)
        stream = s
        output = out
        url = file
        startedAt = Date()
        s.startCapture { [weak self] error in
            if let error { self?.finish(error: "Recording could not start: \(error.localizedDescription)") }
        }
    }

    /// Follows the player when it moves or changes size.
    func setCrop(_ rect: CGRect) {
        guard let stream, config.sourceRect != rect else { return }
        config.sourceRect = rect
        stream.updateConfiguration(config) { _ in }
    }

    /// Stops and saves. `onFinish` is called once the file is complete.
    func stop() {
        guard let stream else { return }
        if let output { try? stream.removeRecordingOutput(output) }
        stream.stopCapture { _ in }
    }

    private func finish(error: String?) {
        DispatchQueue.main.async {
            guard self.stream != nil else { return }
            let file = self.url
            self.stream = nil
            self.output = nil
            self.startedAt = nil
            self.onFinish?(error == nil ? file : nil, error)
        }
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { finish(error: nil) }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        finish(error: "Recording stopped: \(error.localizedDescription)")
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        finish(error: "Recording stopped: \(error.localizedDescription)")
    }
}
