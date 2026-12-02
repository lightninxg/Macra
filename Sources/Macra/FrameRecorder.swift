// Records the frames Macra is already showing, plus the game's sound, to an MP4 file.
//
// Unlike `Recorder` (which captures the screen a second time), this takes each frame at the moment Macra
// hands it to the display and passes it to the Mac's hardware video encoder, so recording costs almost
// nothing. It is used whenever Macra is drawing the picture (extra frames on, or a capture card).

import Foundation
import AVFoundation
import CoreVideo

final class FrameRecorder {
    private let queue = DispatchQueue(label: "macra.framerecorder", qos: .userInitiated)
    private let lock = NSLock()
    private var active = false
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStart = CMTime.invalid
    private var lastVideoTime = CMTime.invalid
    private(set) var url: URL?
    private(set) var startedAt: Date?
    /// Called on the main thread when a recording has been saved (file, nil) or has failed (nil, reason).
    var onFinish: ((URL?, String?) -> Void)?

    var isRecording: Bool { lock.lock(); defer { lock.unlock() }; return active }

    func start(width: Int = 1920, height: Int = 1080) throws {
        guard !isRecording else { return }
        try FileManager.default.createDirectory(at: Recorder.folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = Recorder.folder.appendingPathComponent("Macra \(stamp.string(from: Date())).mp4")

        let w = try AVAssetWriter(outputURL: file, fileType: .mp4)
        // H.264 video with AAC sound in an MP4: what YouTube asks for. 16 Mbit/s suits 1080p at 60.
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 16_000_000,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 120,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ])
        audio.expectsMediaDataInRealTime = true
        guard w.canAdd(video), w.canAdd(audio) else {
            throw NSError(domain: "Macra", code: 20, userInfo: [NSLocalizedDescriptionKey: "this Mac cannot write that kind of video file"])
        }
        w.add(video)
        w.add(audio)
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard w.startWriting() else {
            throw w.error ?? NSError(domain: "Macra", code: 21, userInfo: [NSLocalizedDescriptionKey: "the video file could not be started"])
        }
        queue.sync {
            writer = w; videoInput = video; audioInput = audio; adaptor = a
            sessionStart = .invalid; lastVideoTime = .invalid
        }
        url = file
        startedAt = Date()
        lock.lock(); active = true; lock.unlock()
    }

    /// A frame Macra is showing, with the time (CACurrentMediaTime seconds) it reaches the screen.
    func append(frame: CVPixelBuffer, at seconds: Double) {
        guard isRecording else { return }
        queue.async { [self] in
            guard let writer, writer.status == .writing, let videoInput, let adaptor else { return }
            var time = CMTime(seconds: seconds, preferredTimescale: 90_000)
            if lastVideoTime.isValid, time <= lastVideoTime { time = lastVideoTime + CMTime(value: 375, timescale: 90_000) }   // keep order
            if !sessionStart.isValid { writer.startSession(atSourceTime: time); sessionStart = time }
            guard videoInput.isReadyForMoreMediaData else { return }      // encoder busy: skip rather than stall the game
            if adaptor.append(frame, withPresentationTime: time) { lastVideoTime = time }
        }
    }

    /// Game sound, as delivered by the capture (same clock as the frames).
    func append(audio sample: CMSampleBuffer) {
        guard isRecording else { return }
        queue.async { [self] in
            guard let writer, writer.status == .writing, let audioInput, sessionStart.isValid,
                  CMSampleBufferGetPresentationTimeStamp(sample) >= sessionStart, audioInput.isReadyForMoreMediaData else { return }
            audioInput.append(sample)
        }
    }

    /// Stops and saves. `onFinish` is called once the file is complete.
    func stop() {
        lock.lock(); let wasActive = active; active = false; lock.unlock()
        guard wasActive else { return }
        queue.async { [self] in
            guard let w = writer else { return }
            let file = url, hadFrames = sessionStart.isValid
            writer = nil
            let done: (String?) -> Void = { problem in
                DispatchQueue.main.async {
                    self.startedAt = nil
                    self.onFinish?(problem == nil ? file : nil, problem)
                }
            }
            guard hadFrames, w.status == .writing else {
                w.cancelWriting()
                if let file { try? FileManager.default.removeItem(at: file) }
                done(hadFrames ? "Recording failed: \(w.error?.localizedDescription ?? "unknown error")" : "Nothing was recorded")
                return
            }
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            w.finishWriting { done(w.status == .completed ? nil : "Recording failed: \(w.error?.localizedDescription ?? "unknown error")") }
        }
    }
}
