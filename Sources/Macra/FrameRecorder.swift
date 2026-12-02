// Records the frames Macra is already showing, plus the game's sound, to an MP4 file.
//
// Unlike `Recorder` (which captures the screen a second time), this takes each frame at the moment Macra
// hands it to the display and passes it to the Mac's hardware video encoder, so recording costs almost
// nothing. It is used whenever Macra is drawing the picture (extra frames on, or a capture card).

import Foundation
import AVFoundation
import CoreVideo
import MacraCore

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
    /// When the page itself supplies the sound (see `append(pagePCM:)`), sound from the screen capture is ignored.
    var usePageAudio = false
    /// Seconds by which page sound is shifted so it lines up with the (slightly delayed) picture.
    var pageAudioDelay = 0.0
    private var nextPageAudioTime = CMTime.invalid
    /// How much sound has been written, for diagnostics: seconds and the loudest sample seen (0-1).
    private(set) var audioSeconds = 0.0
    private(set) var audioPeak: Float = 0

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
            nextPageAudioTime = .invalid; audioSeconds = 0; audioPeak = 0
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

    /// Game sound taken from the web page itself: 16-bit stereo samples, interleaved, with the time they arrived.
    /// Needed for live streams (Xbox), whose sound the screen capture delivers as silence.
    func append(pagePCM data: Data, frames: Int, rate: Double, arrivedAt: Double) {
        guard isRecording, usePageAudio, frames > 0, rate > 1000, data.count >= frames * 4 else { return }
        queue.async { [self] in
            guard let writer, writer.status == .writing, let audioInput, sessionStart.isValid else { return }
            let duration = CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate))
            // Chunks follow each other without gaps; only re-anchor to the clock if they have drifted apart.
            let byClock = CMTime(seconds: arrivedAt + pageAudioDelay, preferredTimescale: 90_000) - duration
            var time = nextPageAudioTime.isValid ? nextPageAudioTime : byClock
            if abs((time - byClock).seconds) > 0.15 { time = byClock }
            nextPageAudioTime = time + duration
            guard time >= sessionStart, audioInput.isReadyForMoreMediaData else { return }

            var format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                                     mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                                     mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                     mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
            var description: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                           magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
            var block: CMBlockBuffer?
            let length = frames * 4
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block)
            guard let description, let block else { return }
            var peak: Int16 = 0
            data.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
                let samples = raw.bindMemory(to: Int16.self)
                var i = 0
                while i < frames * 2 { let v = samples[i] == Int16.min ? Int16.max : abs(samples[i]); if v > peak { peak = v }; i += 16 }
            }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: description,
                                                                 sampleCount: frames, presentationTimeStamp: time,
                                                                 packetDescriptions: nil, sampleBufferOut: &sample)
            if let sample, audioInput.append(sample) {
                audioSeconds += duration.seconds
                audioPeak = max(audioPeak, Float(peak) / 32767)
            }
        }
    }

    /// Game sound, as delivered by the capture (same clock as the frames).
    func append(audio sample: CMSampleBuffer) {
        guard isRecording, !usePageAudio else { return }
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

/// Hands each frame Macra shows to the recorder, with the picture settings (sharpness, brightness, contrast,
/// colour) applied when any are set, so the recording looks like what was on screen.
final class RecordingFeed {
    private let gpu: GPU
    private let presenter: Presenter
    private let recorder: FrameRecorder
    private var pool: BufferPool?

    init(gpu: GPU, presenter: Presenter, recorder: FrameRecorder) {
        self.gpu = gpu; self.presenter = presenter; self.recorder = recorder
    }

    /// Called on the engine thread for every frame handed to the display.
    func frame(_ frame: CVPixelBuffer, at time: Double) {
        guard recorder.isRecording else { return }
        let picture = presenter.picture
        guard !picture.isNeutral else { recorder.append(frame: frame, at: time); return }
        do {
            let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
            if pool == nil || pool!.width != w || pool!.height != h { pool = try BufferPool(width: w, height: h) }
            let adjusted = try pool!.make()
            try gpu.applyPicture(picture, from: frame, into: adjusted) { [recorder] in recorder.append(frame: adjusted, at: time) }
        } catch {
            recorder.append(frame: frame, at: time)
        }
    }
}

