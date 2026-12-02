import Foundation
import AppKit
import Metal
import QuartzCore
import CoreVideo
import MacraCore

/// What the engine does with the stream.
enum Mode: String, CaseIterable {
    case off, predict, fast, guided, tiles

    var menuTitle: String {
        switch self {
        case .off: return "Off (pass-through)"
        case .predict: return "Predict — no added delay, motion slightly less even"
        case .fast: return "Fast — lowest processing time, softer generated frames"
        case .guided: return "Guided — smoothest, full 1080p detail, about one frame of delay"
        case .tiles: return "Tiles — most faithful on fast motion, slowest"
        }
    }
    var generation: GenerationMode? {
        switch self {
        case .off: return nil
        case .predict: return .predict
        case .fast: return .fast
        case .guided: return .guided
        case .tiles: return .tiles
        }
    }
}

/// Running measurements, shared between the engine thread, the presentation callbacks and the HUD.
final class Stats {
    private let lock = NSLock()
    private var realTimes: [Double] = [], shownTimes: [Double] = [], generatedShown: [Double] = []
    private(set) var processing: [Double] = []     // ms per generated frame
    private(set) var delay: [Double] = []          // ms from "source showed it" to "we showed it", real frames
    private(set) var realCount = 0, shownCount = 0, generatedCount = 0, duplicates = 0, skippedGenerated = 0, sceneCuts = 0
    private var began = CACurrentMediaTime()

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func trim(_ a: inout [Double], _ now: Double) { while let f = a.first, now - f > 2 { a.removeFirst() } }

    func real(at t: Double) { locked { realCount += 1; realTimes.append(t); trim(&realTimes, t) } }
    func duplicate() { locked { duplicates += 1 } }
    func skipped() { locked { skippedGenerated += 1 } }
    func cut() { locked { sceneCuts += 1 } }
    func processed(ms: Double) { locked { processing.append(ms); if processing.count > 20_000 { processing.removeFirst(10_000) } } }
    func shown(generated: Bool, at t: Double, sourceShownAt: Double) {
        locked {
            shownCount += 1; shownTimes.append(t); trim(&shownTimes, t)
            if generated { generatedCount += 1; generatedShown.append(t); trim(&generatedShown, t) }
            else { delay.append((t - sourceShownAt) * 1000); if delay.count > 20_000 { delay.removeFirst(10_000) } }
        }
    }
    func reset() {
        locked {
            realTimes = []; shownTimes = []; generatedShown = []; processing = []; delay = []
            realCount = 0; shownCount = 0; generatedCount = 0; duplicates = 0; skippedGenerated = 0; sceneCuts = 0
            began = CACurrentMediaTime()
        }
    }

    static func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
    static func percentile(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] }

    /// Recent figures for the user interface: frames per second in and out, added delay and generation time (ms).
    func snapshot() -> (fpsIn: Double, fpsOut: Double, delay: Double, generate: Double) {
        locked {
            let now = CACurrentMediaTime()
            func rate(_ a: [Double]) -> Double { Double(a.filter { now - $0 <= 2 }.count) / 2 }
            return (rate(realTimes), rate(shownTimes), Stats.median(Array(delay.suffix(60))), Stats.median(Array(processing.suffix(60))))
        }
    }

    /// One line for the on-screen display, from the last two seconds.
    func hudLine(mode: Mode, boost: Bool) -> String {
        locked {
            let now = CACurrentMediaTime()
            func rate(_ a: [Double]) -> Double { Double(a.filter { now - $0 <= 2 }.count) / 2 }
            let recentProc = Array(processing.suffix(60)), recentDelay = Array(delay.suffix(60))
            var s = String(format: "Macra · %@ · %.0f → %.0f fps", mode.rawValue, rate(realTimes), rate(shownTimes))
            if mode != .off { s += String(format: " · generate %.1f ms", Stats.median(recentProc)) }
            s += String(format: " · delay %.0f ms", Stats.median(recentDelay))
            if mode != .off { s += boost ? " · boost on" : " · boost off" }
            return s
        }
    }

    /// Multi-line summary of the whole run.
    func report() -> String {
        locked {
            let seconds = max(CACurrentMediaTime() - began, 0.001)
            var lines: [String] = []
            lines.append(String(format: "ran %.1f s", seconds))
            lines.append(String(format: "source: %.1f new frames/s (%d new, %d repeated frames ignored)", Double(realCount) / seconds, realCount, duplicates))
            lines.append(String(format: "shown:  %.1f frames/s (%d real + %d generated; %d generated skipped to catch up; %d scene cuts)",
                                Double(shownCount) / seconds, shownCount - generatedCount, generatedCount, skippedGenerated, sceneCuts))
            if !processing.isEmpty {
                lines.append(String(format: "generation time: median %.1f ms, 95%% under %.1f ms, worst %.1f ms",
                                    Stats.median(processing), Stats.percentile(processing, 0.95), processing.max() ?? 0))
            }
            if !delay.isEmpty {
                lines.append(String(format: "delay from source to screen, real frames: median %.1f ms, 95%% under %.1f ms, worst %.1f ms",
                                    Stats.median(delay), Stats.percentile(delay, 0.95), delay.max() ?? 0))
            }
            return lines.joined(separator: "\n")
        }
    }
}

/// Shows frames in a Metal layer and keeps track of when each one will reach the screen.
///
/// A frame handed over at time x is shown at the first display refresh at or after x + handover time;
/// frames handed over back to back are shown on consecutive refreshes, in order. The presenter learns the
/// refresh timing and the handover time from the display's own reports, so the engine can refuse a
/// generated frame that would push a real frame back by a refresh.
final class Presenter {
    let layer = CAMetalLayer()
    private let gpu: GPU
    private let queue: MTLCommandQueue
    private let lock = NSLock()
    /// Seconds per display refresh.
    var refreshInterval = 1.0 / 60.0
    private var lastRefresh = 0.0            // time of a known display refresh (anchors the refresh grid)
    private var handoverSamples: [Double] = []
    private var handover = 1.0 / 60.0        // shortest recent time from hand-over to screen
    private var expected = 0.0               // when the newest handed-over frame should reach the screen
    private var sequence = 0
    var onShown: ((_ generated: Bool, _ at: Double, _ sourceShownAt: Double) -> Void)?
    /// Called for every frame handed to the display, with the time it should reach the screen (used for recording).
    var onPresent: ((_ frame: CVPixelBuffer, _ at: Double) -> Void)?
    private var pictureSettings = PictureSettings()
    /// Sharpness, brightness, contrast and colour applied to every frame shown.
    var picture: PictureSettings {
        get { lock.lock(); defer { lock.unlock() }; return pictureSettings }
        set { lock.lock(); pictureSettings = newValue; lock.unlock() }
    }

    init(gpu: GPU) {
        self.gpu = gpu
        queue = gpu.device.makeCommandQueue()!
        layer.device = gpu.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = false
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.isOpaque = true
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    private func earliestLocked(_ x: Double) -> Double {
        guard lastRefresh > 0 else { return x + handover }
        let refreshes = ((x + handover - lastRefresh) / refreshInterval - 0.03).rounded(.up)
        return lastRefresh + refreshes * refreshInterval
    }

    /// Shortest recent time from handing a frame over to it being on screen, in milliseconds.
    var handoverMs: Double { lock.lock(); defer { lock.unlock() }; return handover * 1000 }

    /// The refresh at which a frame handed over at time `x` would be shown if nothing were queued ahead of it.
    func earliestOnScreen(at x: Double) -> Double { lock.lock(); defer { lock.unlock() }; return earliestLocked(x) }

    /// Hands a frame over for display and returns when it should reach the screen. A generated frame is
    /// refused (nil) if it could not be on screen by `deadline`.
    @discardableResult
    func present(_ frame: CVPixelBuffer, generated: Bool, sourceShownAt: Double, deadline: Double = .infinity) -> Double? {
        let now = CACurrentMediaTime()
        lock.lock()
        let slot = max(earliestLocked(now), expected + refreshInterval * 0.97)
        lock.unlock()
        if generated && slot > deadline + refreshInterval * 0.25 { return nil }
        // Draw at the frame's own size and let the system scale the layer to the screen: that keeps our
        // own drawing short, which matters because a frame that finishes a few milliseconds late misses
        // the system's cut-off for the next refresh.
        let size = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        if layer.drawableSize != size { layer.drawableSize = size }
        guard let drawable = layer.nextDrawable(), let cb = queue.makeCommandBuffer() else { return nil }
        do { try gpu.present(frame, into: drawable.texture, commandBuffer: cb, picture: picture) } catch { return nil }
        lock.lock()
        expected = slot
        sequence += 1
        let mine = sequence
        lock.unlock()
        drawable.addPresentedHandler { [weak self] d in
            guard let self, d.presentedTime > 0 else { return }
            self.lock.lock()
            self.lastRefresh = d.presentedTime
            self.handoverSamples.append(d.presentedTime - now)
            if self.handoverSamples.count > 600 { self.handoverSamples.removeFirst() }
            self.handover = max(0.001, self.handoverSamples.min() ?? self.refreshInterval)
            if mine == self.sequence { self.expected = d.presentedTime }
            self.lock.unlock()
            self.onShown?(generated, d.presentedTime, sourceShownAt)
        }
        cb.present(drawable)
        cb.commit()
        onPresent?(frame, slot)
        return slot
    }
}

/// The real-time loop: takes captured frames, drops repeats, generates the in-between frame and hands
/// both to the presenter. Runs on its own high-priority thread; only the newest waiting frame is kept.
final class Engine {
    let gpu: GPU
    let presenter: Presenter
    let stats: Stats
    private let detector: SceneChangeDetector
    private let boost: PerformanceBoost
    private let condition = NSCondition()
    private var mailbox: (CVPixelBuffer, Double, Double)?
    private var wantedMode: Mode
    private var wantedBoost: Bool
    private var active = false

    // Engine-thread state.
    private var generator: FrameGenerator?
    private var generatorMode: Mode = .off
    private var boostOn = false
    private var previous: CVPixelBuffer?
    private var lastRealAt = 0.0
    /// Seconds per display refresh; a generated frame only makes sense when real frames are further apart than this.
    var refreshInterval = 1.0 / 60.0 { didSet { presenter.refreshInterval = refreshInterval } }
    /// Frames whose largest local difference from the previous frame is below this (0-1 scale) are repeats.
    var repeatThreshold: Float = 0.0015
    private var wantedLock30 = true
    /// Treat the game as running at 30 frames a second: at most one real frame every other refresh.
    var lockTo30: Bool {
        get { condition.lock(); defer { condition.unlock() }; return wantedLock30 }
        set { condition.lock(); wantedLock30 = newValue; condition.unlock() }
    }
    private var rhythm: [(Int, Float)] = []
    private var rhythmLocked = false
    private var copiesOnOddRefreshes = false
    private var lastCaptured: CVPixelBuffer?
    private var recentChanges: [(Float, Bool)] = []
    var onStatus: ((String) -> Void)?
    /// Shape of the boost load (set before a source starts): GPU burst size in pixels (0 = no GPU load),
    /// bursts queued at once, and whether the neural accelerator is kept busy too.
    var boostGPULoad = 512, boostInFlight = 4, boostNeural = true

    init(gpu: GPU, presenter: Presenter, stats: Stats, mode: Mode, boost: Bool) throws {
        self.gpu = gpu; self.presenter = presenter; self.stats = stats
        wantedMode = mode; wantedBoost = boost
        detector = try SceneChangeDetector(gpu: gpu)
        self.boost = PerformanceBoost(gpu: gpu)
        let t = Thread { [unowned self] in self.run() }
        t.name = "macra.engine"
        t.qualityOfService = .userInteractive
        t.start()
    }

    var mode: Mode {
        get { condition.lock(); defer { condition.unlock() }; return wantedMode }
        set { condition.lock(); wantedMode = newValue; condition.unlock() }
    }
    var boostEnabled: Bool {
        get { condition.lock(); defer { condition.unlock() }; return wantedBoost }
        set { condition.lock(); wantedBoost = newValue; condition.unlock() }
    }
    /// Whether a source is feeding frames (the boost load only runs while it is).
    func setActive(_ on: Bool) { condition.lock(); active = on; mailbox = nil; condition.signal(); condition.unlock() }

    /// Called by the source for every captured frame, from any thread.
    func submit(_ frame: CVPixelBuffer, receivedAt: Double, shownAt: Double) {
        condition.lock()
        mailbox = (frame, receivedAt, shownAt)
        condition.signal()
        condition.unlock()
    }

    private func run() {
        while true {
            condition.lock()
            while mailbox == nil { condition.wait(until: Date(timeIntervalSinceNow: 0.5)); if mailbox == nil { break } }
            let item = mailbox
            mailbox = nil
            let mode = wantedMode, wantBoost = wantedBoost && active && wantedMode != .off, isActive = active
            condition.unlock()
            syncBoost(wantBoost)
            if !isActive { previous = nil; lastCaptured = nil; rhythm = []; rhythmLocked = false }
            guard let (frame, receivedAt, shownAt) = item else { continue }
            do { try handle(frame, receivedAt: receivedAt, shownAt: shownAt, mode: mode) }
            catch { onStatus?("engine error: \(error)") }
        }
    }

    private func syncBoost(_ want: Bool) {
        guard want != boostOn else { return }
        if want {
            do { try boost.start(gpu: boostGPULoad > 0, neural: boostNeural, gpuLoad: max(boostGPULoad, 64), inFlight: boostInFlight) }
            catch { onStatus?("boost unavailable: \(error)") }
        }
        else { boost.stop() }
        boostOn = want
    }

    private func syncGenerator(_ mode: Mode) {
        guard mode != generatorMode else { return }
        generator = nil
        generatorMode = mode
        guard let g = mode.generation else { return }
        onStatus?("loading \(mode.rawValue) mode…")
        do { generator = try FrameGenerator(gpu: gpu, mode: g); onStatus?("") }
        catch { onStatus?("could not start \(mode.rawValue) mode: \(error)") }
    }

    /// Decides whether a frame is a second copy of the one before it.
    ///
    /// Copies in a captured window are pixel-identical. Copies in a compressed video stream are not: the
    /// encoder uses the second copy to touch up the picture, so it differs a little everywhere, and how
    /// much depends on the scene. What gives a 30 fps game away at any scale is the rhythm: big change,
    /// small change, big, small, one per display refresh. So the changes on even and on odd refreshes are
    /// added up separately; when one side is clearly smaller, the frames on that side are the copies.
    /// A game that really runs at 60 changes about equally on both sides and is left alone.
    private func isRepeat(_ change: (mean: Float, max: Float), at shownAt: Double) -> Bool {
        let refresh = Int((shownAt / refreshInterval).rounded())
        rhythm.append((refresh, change.mean))
        if rhythm.count > 12 { rhythm.removeFirst() }
        var sums: [Float] = [0, 0], counts = [0, 0]
        for (index, value) in rhythm { sums[index & 1] += value; counts[index & 1] += 1 }
        let force30 = lockTo30
        if counts[0] >= 3, counts[1] >= 3 {
            let even = sums[0] / Float(counts[0]), odd = sums[1] / Float(counts[1])
            let high = max(even, odd), low = min(even, odd)
            if force30 {
                // The user has said the game runs at 30: only decide WHICH refreshes carry the copies,
                // and only change that decision on clear evidence, so it cannot flicker.
                if high > 0.00005, low < 0.85 * high { copiesOnOddRefreshes = odd < even }
                rhythmLocked = true
            } else if high > 0.00005 {                            // something is actually moving
                // In a real Xbox stream the copies were seen changing about half as much as the real frames
                // (the encoder sharpens the picture on the second copy), so the bar is set above that.
                if low < 0.72 * high { copiesOnOddRefreshes = odd < even; rhythmLocked = true }
                else if low > 0.88 * high { rhythmLocked = false }
            }
        }
        if force30 { return ((refresh & 1) == 1) == copiesOnOddRefreshes }
        if change.max < repeatThreshold { return true }           // identical picture
        return rhythmLocked && ((refresh & 1) == 1) == copiesOnOddRefreshes
    }

    private func note(_ change: Float, repeated: Bool) {
        condition.lock()
        recentChanges.append((change, repeated))
        if recentChanges.count > 16 { recentChanges.removeFirst() }
        condition.unlock()
    }

    /// The last few frame-to-frame changes (hundred-thousandths of full scale), copies marked with "r". For troubleshooting.
    var recentChangeSummary: String {
        condition.lock(); defer { condition.unlock() }
        return recentChanges.map { String(format: "%.0f%@", $0.0 * 100_000, $0.1 ? "r" : "") }.joined(separator: " ")
    }

    private func handle(_ frame: CVPixelBuffer, receivedAt: Double, shownAt: Double, mode: Mode) throws {
        // A 30 fps game inside a 60 Hz stream sends every picture twice; only the first copy is new.
        if let previous {
            if previous === frame { stats.duplicate(); return }
            if CVPixelBufferGetWidth(previous) == CVPixelBufferGetWidth(frame),
               CVPixelBufferGetHeight(previous) == CVPixelBufferGetHeight(frame) {
                // Compared with the frame captured just before it, whether or not that one was a copy.
                let change = try detector.measure(lastCaptured ?? previous, frame)
                lastCaptured = frame
                if isRepeat(change, at: shownAt) { note(change.mean, repeated: true); stats.duplicate(); return }
                note(change.mean, repeated: false)
            }
        }
        let gap = receivedAt - lastRealAt
        lastRealAt = receivedAt
        stats.real(at: receivedAt)
        syncGenerator(mode)

        // Generate only when there is a refresh to fill: real frames at least ~1.4 refreshes apart
        // (and not after a long pause, where the two frames are unrelated in time).
        let canGenerate = generator != nil && previous != nil && gap > refreshInterval * 1.4 && gap < 0.2
            && CVPixelBufferGetWidth(previous!) == CVPixelBufferGetWidth(frame)
        guard canGenerate, let generator, let previous else {
            presenter.present(frame, generated: false, sourceShownAt: shownAt)
            self.previous = frame
            return
        }
        if generator.predictsAhead {
            // Prediction: the real frame goes out at once. The predicted next half-step follows it, but only
            // if it can be on screen before the refresh that the next real frame is due to take.
            let slot = presenter.present(frame, generated: false, sourceShownAt: shownAt) ?? presenter.earliestOnScreen(at: receivedAt)
            let refreshesPerFrame = max(2, (gap / refreshInterval).rounded())
            let t = CACurrentMediaTime()
            if let ahead = try generator.generate(prev: previous, cur: frame) {
                stats.processed(ms: (CACurrentMediaTime() - t) * 1000)
                let lastFreeRefresh = presenter.earliestOnScreen(at: receivedAt) + (refreshesPerFrame - 1) * refreshInterval
                if slot > lastFreeRefresh - refreshInterval * 0.5
                    || presenter.present(ahead, generated: true, sourceShownAt: shownAt, deadline: lastFreeRefresh) == nil { stats.skipped() }
            } else { stats.cut() }
        } else {
            // Interpolation: the in-between frame goes out first, then the real one.
            let t = CACurrentMediaTime()
            if let middle = try generator.generate(prev: previous, cur: frame) {
                let now = CACurrentMediaTime()
                stats.processed(ms: (now - t) * 1000)
                // The in-between frame is dropped if the display is still busy with earlier frames. (Letting it
                // wait a refresh instead was tried: frames queued up and everything stalled.)
                if presenter.present(middle, generated: true, sourceShownAt: shownAt, deadline: presenter.earliestOnScreen(at: now)) == nil { stats.skipped() }
            } else { stats.cut() }
            presenter.present(frame, generated: false, sourceShownAt: shownAt)
        }
        self.previous = frame
    }
}
