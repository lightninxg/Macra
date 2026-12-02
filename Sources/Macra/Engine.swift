import Foundation
import AppKit
import Metal
import QuartzCore
import CoreVideo
import MacraCore
import os

/// What the engine does with the stream.
enum Mode: String, CaseIterable {
    case off, predict, predictLight, fast, guided, guidedLight, tiles

    var menuTitle: String {
        switch self {
        case .off: return "Off (pass-through)"
        case .predict: return "Predict — no added delay, motion slightly less even"
        case .predictLight: return "Predict (lighter)"
        case .guidedLight: return "Guided (lighter)"
        case .fast: return "Fast — lowest processing time, softer generated frames"
        case .guided: return "Guided — smoothest, full 1080p detail, about one frame of delay"
        case .tiles: return "Tiles — most faithful on fast motion, slowest"
        }
    }
    var generation: GenerationMode? {
        switch self {
        case .off: return nil
        case .predict: return .predict
        case .predictLight: return .predictLight
        case .guidedLight: return .guidedLight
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
    private var duplicateTimes: [Double] = [], skippedTimes: [Double] = [], missedTimes: [Double] = [], stillTimes: [Double] = []
    private var gpuTimes: [Double] = []            // ms of GPU execution per generated frame
    /// A frame reached the screen a refresh or more later than planned.
    func missed() { locked { let t = CACurrentMediaTime(); missedTimes.append(t); trim(&missedTimes, t) } }
    private var refinedTimes: [Double] = []
    /// A cleaner second copy of a game frame was put to use.
    func refined() { locked { let t = CACurrentMediaTime(); refinedTimes.append(t); trim(&refinedTimes, t) } }
    var refinedRate: Double { locked { let now = CACurrentMediaTime(); return Double(refinedTimes.filter { now - $0 <= 2 }.count) / 2 } }
    /// An extra frame was not made because nothing in the picture was moving.
    func still() { locked { let t = CACurrentMediaTime(); stillTimes.append(t); trim(&stillTimes, t) } }
    func gpu(ms: Double) { locked { gpuTimes.append(ms); if gpuTimes.count > 2000 { gpuTimes.removeFirst(1000) } } }
    func duplicate() { locked { duplicates += 1; let t = CACurrentMediaTime(); duplicateTimes.append(t); trim(&duplicateTimes, t) } }
    func skipped() { locked { skippedGenerated += 1; let t = CACurrentMediaTime(); skippedTimes.append(t); trim(&skippedTimes, t) } }

    /// Everything the performance overlay shows, from the last two seconds.
    struct Detail {
        var real = 0.0, generated = 0.0, onScreen = 0.0     // frames per second: game, extra frames shown, total shown
        var dropped = 0.0, repeated = 0.0                   // per second: extra frames skipped, copies ignored
        var missed = 0.0, still = 0.0                       // per second: frames shown late, extra frames not needed
        var delay = 0.0                                     // ms from the source showing a frame to Macra showing it
        var frameTime = 0.0, frameTimeHigh = 0.0            // ms waited per extra frame: typical, and the slowest 5%
        var frameTimeSpread = 0.0                           // ms: how much frame time varies (standard deviation)
        var gpuTime = 0.0, gpuTimeHigh = 0.0                // ms the graphics chip actually worked per extra frame
        var frameTimes: [Double] = []
    }
    func detail() -> Detail {
        locked {
            let now = CACurrentMediaTime()
            func rate(_ a: [Double]) -> Double { Double(a.filter { now - $0 <= 2 }.count) / 2 }
            let recent = Array(processing.suffix(120)), gpuRecent = Array(gpuTimes.suffix(120))
            let mean = recent.isEmpty ? 0 : recent.reduce(0, +) / Double(recent.count)
            let spread = recent.isEmpty ? 0 : (recent.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(recent.count)).squareRoot()
            return Detail(real: rate(realTimes), generated: rate(generatedShown), onScreen: rate(shownTimes),
                          dropped: rate(skippedTimes), repeated: rate(duplicateTimes),
                          missed: rate(missedTimes), still: rate(stillTimes),
                          delay: Stats.median(Array(delay.suffix(60))),
                          frameTime: Stats.median(recent), frameTimeHigh: Stats.percentile(recent, 0.95), frameTimeSpread: spread,
                          gpuTime: Stats.median(gpuRecent), gpuTimeHigh: Stats.percentile(gpuRecent, 0.95), frameTimes: recent)
        }
    }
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
            duplicateTimes = []; skippedTimes = []; missedTimes = []; stillTimes = []; gpuTimes = []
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
    /// Called when a frame reached the screen a refresh or more later than planned.
    var onMissed: (() -> Void)?
    private var waiting: [(slot: Double, generated: Bool)] = []    // handed over, not yet due on screen
    private var gaps: [Double] = []
    private var lastShown = 0.0
    /// Frames handed over that are not yet due on screen.
    var queueDepth: Int {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        return waiting.filter { $0.slot > now }.count
    }
    /// Finished frames being held by the pacer for their refresh.
    var heldCount: Int { pacing.lock(); defer { pacing.unlock() }; return held.count }
    /// The display's refresh rate as actually observed (frames reaching the screen), or 0 if not yet known.
    var measuredHz: Double {
        lock.lock(); defer { lock.unlock() }
        guard gaps.count >= 30, let shortest = gaps.min() else { return 0 }
        return 1 / shortest
    }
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

    // Where source timestamps usually fall between two refreshes, as a point on a circle (so that an
    // average exists even when they straddle a refresh).
    private var phaseX = 0.0, phaseY = 0.0

    /// The display refresh a source frame with timestamp `x` belongs to (or `x` itself while refresh times
    /// are not yet known). Source timestamps sit at a fairly constant offset from the display's refreshes;
    /// if that offset is near half a refresh, plain rounding would flip between two neighbours from frame
    /// to frame. So the usual offset is tracked and removed before rounding.
    func refresh(nearest x: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard lastRefresh > 0 else { return x }
        let position = (x - lastRefresh) / refreshInterval
        let angle = 2 * Double.pi * (position - position.rounded(.down))
        phaseX = 0.97 * phaseX + 0.03 * cos(angle)
        phaseY = 0.97 * phaseY + 0.03 * sin(angle)
        var usual = atan2(phaseY, phaseX) / (2 * Double.pi)        // -0.5 ... 0.5 of a refresh
        if usual < 0 { usual += 1 }
        return lastRefresh + (position - usual).rounded() * refreshInterval
    }

    /// The refresh at which a frame handed over at time `x` would be shown if nothing were queued ahead of it.
    func earliestOnScreen(at x: Double) -> Double { lock.lock(); defer { lock.unlock() }; return earliestLocked(x) }

    // MARK: Pacing
    //
    // Frames that are to be shown straight away are drawn at once. Frames given a time ("not before") wait
    // in a short queue of finished frames and are released by a dedicated thread at the last moment they
    // can still make their refresh. Holding them here, not in the display layer, matters: the layer can
    // only have three frames in flight, and a regular schedule sometimes needs more than that waiting.

    private struct Held {
        let frame: CVPixelBuffer, generated: Bool, sourceShownAt: Double, slot: Double, release: Double
    }
    private var held: [Held] = []
    private let pacing = NSCondition()
    private let drawing = NSLock()
    private var pacerStarted = false
    /// Most finished frames that may wait at once; beyond it the oldest generated frame is given up.
    private let heldLimit = 6
    /// Called when a waiting generated frame had to be given up to keep the queue short.
    var onGaveUp: (() -> Void)?

    private func startPacerIfNeeded() {
        guard !pacerStarted else { return }
        pacerStarted = true
        let t = Thread { [weak self] in
            while let self {
                self.pacing.lock()
                while self.held.isEmpty { self.pacing.wait() }
                let next = self.held[0]
                let wait = next.release - CACurrentMediaTime()
                if wait > 0.0005 {
                    self.pacing.wait(until: Date(timeIntervalSinceNow: wait))   // woken early if the queue changes
                    self.pacing.unlock()
                    continue
                }
                self.held.removeFirst()
                self.pacing.unlock()
                self.draw(next.frame, generated: next.generated, sourceShownAt: next.sourceShownAt, slot: next.slot, releasedAt: next.release)
            }
        }
        t.name = "macra.pacer"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Hands a frame over for display and returns the refresh it is planned for. A generated frame is
    /// refused (nil) if it could not be on screen by `deadline`: a late extra frame is worse than none.
    /// With `notBefore`, the frame is held and shown on the first refresh at or after that time.
    @discardableResult
    func present(_ frame: CVPixelBuffer, generated: Bool, sourceShownAt: Double, deadline: Double = .infinity,
                 notBefore: Double? = nil) -> Double? {
        let now = CACurrentMediaTime()
        lock.lock()
        let slot = max(earliestLocked(now), expected + refreshInterval * 0.97, notBefore ?? 0)
        waiting.removeAll { $0.slot <= now }
        // An unscheduled extra frame may not queue behind another one: at most one is ever pending.
        let generatedWaiting = notBefore == nil && waiting.contains { $0.generated }
        if generated && (slot > deadline + refreshInterval * 0.25 || generatedWaiting) { lock.unlock(); return nil }
        expected = slot
        waiting.append((slot, generated))
        // The system needs `handover` between receiving a frame and showing it; release just before that.
        let release = notBefore == nil ? now : max(now, slot - handover - refreshInterval * 0.2)
        lock.unlock()

        pacing.lock()
        let mustQueue = release > now + 0.001 || !held.isEmpty      // keep order behind frames already waiting
        if mustQueue {
            held.append(Held(frame: frame, generated: generated, sourceShownAt: sourceShownAt, slot: slot, release: release))
            var gaveUp = 0
            while held.count > heldLimit, let index = held.firstIndex(where: { $0.generated }) { held.remove(at: index); gaveUp += 1 }
            pacing.signal()
            pacing.unlock()
            startPacerIfNeeded()
            for _ in 0..<gaveUp { onGaveUp?() }
        } else {
            pacing.unlock()
            draw(frame, generated: generated, sourceShownAt: sourceShownAt, slot: slot, releasedAt: now)
        }
        return slot
    }

    /// If `old` is still waiting to be shown, shows `better` in its place (same moment, same picture,
    /// cleaner copy). Returns whether the swap happened.
    @discardableResult
    func replaceWaiting(_ old: CVPixelBuffer, with better: CVPixelBuffer) -> Bool {
        pacing.lock(); defer { pacing.unlock() }
        guard let index = held.firstIndex(where: { $0.frame === old }) else { return false }
        let h = held[index]
        held[index] = Held(frame: better, generated: h.generated, sourceShownAt: h.sourceShownAt, slot: h.slot, release: h.release)
        return true
    }

    /// Forgets frames that are waiting (when the source stops or the mode changes).
    func flush() {
        pacing.lock(); held.removeAll(); pacing.signal(); pacing.unlock()
        lock.lock(); waiting.removeAll(); expected = 0; lock.unlock()
    }

    private func draw(_ frame: CVPixelBuffer, generated: Bool, sourceShownAt: Double, slot: Double, releasedAt: Double) {
        drawing.lock(); defer { drawing.unlock() }
        // Draw at the frame's own size and let the system scale the layer to the screen: that keeps our
        // own drawing short, which matters because a frame that finishes a few milliseconds late misses
        // the system's cut-off for the next refresh.
        let size = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        if layer.drawableSize != size { layer.drawableSize = size }
        guard let drawable = layer.nextDrawable(), let cb = queue.makeCommandBuffer() else { return }
        do { try gpu.present(frame, into: drawable.texture, commandBuffer: cb, picture: picture) } catch { return }
        lock.lock()
        sequence += 1
        let mine = sequence
        lock.unlock()
        let handedOver = CACurrentMediaTime()
        drawable.addPresentedHandler { [weak self] d in
            guard let self else { return }
            // Some displays (AirPlay to a TV, for one) do not report when a frame reached the screen.
            // The frame is still shown; its planned time is used for the statistics instead.
            guard d.presentedTime > 0 else { self.onShown?(generated, slot, sourceShownAt); return }
            if d.presentedTime - slot > self.refreshInterval * 0.6 { self.onMissed?() }   // shown a refresh or more late
            self.lock.lock()
            // The shortest gap between two frames reaching the screen is one display refresh.
            if self.lastShown > 0 {
                let gap = d.presentedTime - self.lastShown
                if gap > 0.003, gap < 0.1 { self.gaps.append(gap); if self.gaps.count > 180 { self.gaps.removeFirst() } }
            }
            self.lastShown = d.presentedTime
            self.lastRefresh = d.presentedTime
            self.handoverSamples.append(d.presentedTime - handedOver)
            if self.handoverSamples.count > 600 { self.handoverSamples.removeFirst() }
            self.handover = max(0.001, self.handoverSamples.min() ?? self.refreshInterval)
            if mine == self.sequence { self.expected = max(self.expected, d.presentedTime) }
            self.lock.unlock()
            self.onShown?(generated, d.presentedTime, sourceShownAt)
        }
        cb.present(drawable)
        cb.commit()
        onPresent?(frame, slot)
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
    /// How the game's own frame rate is decided: worked out from the stream, or fixed by the user.
    enum GameSpeed: String, CaseIterable { case auto, thirty, sixty }
    private var wantedSpeed = GameSpeed.auto
    var gameSpeed: GameSpeed {
        get { condition.lock(); defer { condition.unlock() }; return wantedSpeed }
        set { condition.lock(); wantedSpeed = newValue; condition.unlock() }
    }
    private var detected = 0
    /// What the stream looks like right now: 30, 60, or 0 when it is too early to say.
    var detectedSpeed: Int { condition.lock(); defer { condition.unlock() }; return detected }
    private var evenFrames = 0      // consecutive frames that looked like a true 60 fps stream
    private let buildQueue = DispatchQueue(label: "macra.engine.build", qos: .userInitiated)
    private var prepared: (Mode, FrameGenerator)?
    private var preparing: Mode?
    private var resolutionNow = ""
    private var wantedProtection = FrameGenerator.HUDProtection.balanced
    private var appliedProtection: FrameGenerator.HUDProtection?
    private var lastChange: Float = 1
    private var wantCleanerCopy = true
    /// Use the second, cleaner copy of each game frame that a stream sends.
    var useCleanerCopy: Bool {
        get { condition.lock(); defer { condition.unlock() }; return wantCleanerCopy }
        set { condition.lock(); wantCleanerCopy = newValue; condition.unlock() }
    }
    /// Below this average change between two real frames (0-1 scale) the picture counts as standing still.
    var stillThreshold: Float = 0.0004
    private let signposter = OSSignposter(subsystem: "local.macra.app", category: "frames")
    private var realChange: Float = 0      // how much real frames have been changing lately
    private var previousWasCopy = false
    private var previousChange: Float = 0
    private var rhythm: [(Int, Float, Double)] = []
    private var lastRealShownAt = 0.0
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
            if !isActive {
                if previous != nil { presenter.flush() }
                previous = nil; lastCaptured = nil; rhythm = []; rhythmLocked = false; evenFrames = 0; recentLead = []; setDetected(0)
            }
            guard let (frame, receivedAt, shownAt) = item else { continue }
            do { try handle(frame, receivedAt: receivedAt, shownAt: shownAt, mode: mode) }
            catch { onStatus?("engine error: \(error)") }
        }
    }

    /// Test hook: change the shape of the boost load while running.
    func reshapeBoost(gpuLoad: Int, inFlight: Int, neural: Bool) {
        condition.lock(); boostGPULoad = gpuLoad; boostInFlight = inFlight; boostNeural = neural; boostShapeChanged = true; condition.unlock()
    }
    private var boostShapeChanged = false

    private func syncBoost(_ want: Bool) {
        condition.lock(); let reshape = boostShapeChanged; boostShapeChanged = false; condition.unlock()
        if reshape, boostOn { boost.stop(); boostOn = false }
        guard want != boostOn else { return }
        if want {
            do { try boost.start(gpu: boostGPULoad > 0, neural: boostNeural, gpuLoad: max(boostGPULoad, 64), inFlight: boostInFlight) }
            catch { onStatus?("boost unavailable: \(error)") }
        }
        else { boost.stop() }
        boostOn = want
    }

    /// Moves to the wanted mode without ever stalling the frame loop: the new pipeline (which has to load
    /// a model) is prepared on another thread while the current one keeps working, then swapped in.
    private func syncGenerator(_ mode: Mode) {
        guard mode != generatorMode else { return }
        guard let wanted = mode.generation else { generator = nil; generatorMode = mode; return }
        condition.lock()
        if let ready = prepared, ready.0 == mode {
            prepared = nil
            condition.unlock()
            generator = ready.1
            generatorMode = mode
            appliedProtection = nil
            return
        }
        let alreadyPreparing = preparing == mode
        if !alreadyPreparing { preparing = mode }
        condition.unlock()
        guard !alreadyPreparing else { return }
        let gpu = self.gpu
        buildQueue.async { [weak self] in
            let made = try? FrameGenerator(gpu: gpu, mode: wanted)
            guard let self else { return }
            self.condition.lock()
            if let made { self.prepared = (mode, made) }
            if self.preparing == mode { self.preparing = nil }
            self.condition.unlock()
            if made == nil { self.onStatus?("could not start \(mode.rawValue) mode") }
        }
    }

    /// The size the motion work is being done at right now ("576p"), or "" when nothing is generated.
    var processingResolution: String { condition.lock(); defer { condition.unlock() }; return resolutionNow }

    /// How strongly still parts of the picture (HUD, minimap, text) are protected.
    var hudProtection: FrameGenerator.HUDProtection {
        get { condition.lock(); defer { condition.unlock() }; return wantedProtection }
        set { condition.lock(); wantedProtection = newValue; condition.unlock() }
    }

    // MARK: Pacing for interpolation
    //
    // An in-between frame that takes about half a refresh to make will sometimes just catch the next
    // refresh and sometimes just miss it. Shown "as soon as ready", its timing flips between two slots, and
    // each flip costs a dropped frame or a stutter. Instead every frame is tied to its source frame's own
    // timestamp plus a fixed number of refreshes: the largest number needed over the last few seconds.
    // The picture is then perfectly regular, at the price of holding the quicker frames back a little.

    private var recentLead: [Int] = []

    /// The refresh on which the in-between frame for a source frame should be shown. The real frame follows
    /// one refresh later.
    private func schedule(sourceShownAt: Double, readyAt: Double) -> Double {
        let origin = presenter.refresh(nearest: sourceShownAt)
        let earliest = presenter.earliestOnScreen(at: readyAt)
        let needed = max(0, Int(((earliest - origin) / refreshInterval).rounded()))
        recentLead.append(needed)
        if recentLead.count > 150 { recentLead.removeFirst() }      // about five seconds of a 30 fps game
        return origin + Double(recentLead.max() ?? needed) * refreshInterval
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
        rhythm.append((refresh, change.mean, shownAt))
        if rhythm.count > 12 { rhythm.removeFirst() }
        if change.max < repeatThreshold { previousWasCopy = true; return true }   // identical picture

        // The capture behaves in one of two ways. Either it delivers every refresh, copies included
        // ("dense": about 60 a second), or it only delivers when the picture changed ("sparse": about 30 a
        // second for a 30 fps game, all of them real). The rhythm test only makes sense for the first.
        let span = rhythm.last!.2 - rhythm.first!.2
        let dense = rhythm.count >= 6 && span / Double(rhythm.count - 1) < 1.4 * refreshInterval
        let speed = gameSpeed
        guard dense else {
            // Only new pictures are arriving. Their spacing says what the game is doing.
            rhythmLocked = false
            lastRealShownAt = shownAt
            if rhythm.count >= 6 { setDetected(span / Double(rhythm.count - 1) > 1.6 * refreshInterval ? 30 : 60) }
            return false
        }
        if speed == .sixty { rhythmLocked = false; setDetected(60); lastRealShownAt = shownAt; return false }

        var sums: [Float] = [0, 0], counts = [0, 0]
        for (index, value, _) in rhythm { sums[index & 1] += value; counts[index & 1] += 1 }
        if counts[0] >= 3, counts[1] >= 3 {
            let even = sums[0] / Float(counts[0]), odd = sums[1] / Float(counts[1])
            let high = max(even, odd), low = min(even, odd)
            if speed == .thirty {
                // The user has said the game runs at 30: only decide WHICH refreshes carry the copies,
                // and only change that decision on clear evidence, so it cannot flicker.
                if high > 0.00005, low < 0.85 * high { copiesOnOddRefreshes = odd < even }
                rhythmLocked = true
            } else if high > 0.00005 {                            // something is actually moving
                // In a real Xbox stream the copies were seen changing about half as much as the real frames
                // (the encoder sharpens the picture on the second copy), so the bar is set above that.
                // Locking on is immediate; letting go needs the stream to look like true 60 for a full
                // second, so a short stretch of unusual motion cannot switch generation off and on.
                if low < 0.72 * high { copiesOnOddRefreshes = odd < even; rhythmLocked = true; evenFrames = 0 }
                else if low > 0.88 * high { evenFrames += 1; if evenFrames > 60 { rhythmLocked = false } }
                else { evenFrames = 0 }
            }
        }
        setDetected(rhythmLocked ? 30 : 60)
        var copy = rhythmLocked && ((refresh & 1) == 1) == copiesOnOddRefreshes
        // The rhythm sometimes slips by one refresh (video and display clocks drift apart), putting two
        // real frames back to back. A frame on the "copy" beat that changed about as much as the real frame
        // just before it is no copy: accept it and move the beat at once, instead of losing frames while
        // the averages catch up.
        if copy, !previousWasCopy, previousChange > 0.00005, change.mean >= 0.85 * previousChange {
            copy = false
            copiesOnOddRefreshes.toggle()
        }
        // Likewise if a real frame was missed altogether (the engine was busy): its copy is then the first
        // we see of that picture, and it changed as much as a real frame does. Keep it.
        if copy, realChange > 0.00005, change.mean >= 0.85 * realChange { copy = false }
        if !copy { realChange = realChange == 0 ? change.mean : 0.8 * realChange + 0.2 * change.mean }
        // Safety net: never go more than about three refreshes without accepting a frame.
        if copy && shownAt - lastRealShownAt > 3.2 * refreshInterval { copy = false }
        if !copy { lastRealShownAt = shownAt }
        previousWasCopy = copy
        previousChange = change.mean
        return copy
    }

    private func setDetected(_ value: Int) { condition.lock(); detected = value; condition.unlock() }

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
                // Measured through the active pipeline when there is one: it uses the same trip to the
                // graphics chip to get this frame ready for generation.
                let before = lastCaptured ?? previous
                let change = try generator?.measure(before, frame) ?? detector.measure(before, frame)
                lastCaptured = frame
                if isRepeat(change, at: shownAt) {
                    note(change.mean, repeated: true)
                    stats.duplicate()
                    // A stream sends each game frame twice, and the second copy is the cleaner one (the
                    // encoder uses it to repair the first). Where it clearly is the same picture, it takes
                    // over as the reference for the next extra frame, and if the first copy has not been
                    // shown yet (Smoothest holds frames briefly), it is shown instead.
                    if useCleanerCopy, change.max >= repeatThreshold, realChange > 0, change.mean <= 0.65 * realChange {
                        presenter.replaceWaiting(previous, with: frame)
                        self.previous = frame
                        stats.refined()
                    }
                    return
                }
                note(change.mean, repeated: false)
                lastChange = change.mean
            }
        }
        let gap = receivedAt - lastRealAt
        lastRealAt = receivedAt
        stats.real(at: receivedAt)
        syncGenerator(mode)
        let protection = hudProtection
        if let generator, appliedProtection != protection { generator.setHUDProtection(protection); appliedProtection = protection }
        condition.lock(); resolutionNow = generator?.processingResolution ?? ""; condition.unlock()

        // Generate only when there is a refresh to fill: real frames at least ~1.4 refreshes apart
        // (and not after a long pause, where the two frames are unrelated in time).
        var canGenerate = generator != nil && previous != nil && gap > refreshInterval * 1.4 && gap < 0.2
            && CVPixelBufferGetWidth(previous!) == CVPixelBufferGetWidth(frame)
        // Nothing is moving: an extra frame would be identical to the real ones, so save the work.
        if canGenerate && lastChange < stillThreshold { canGenerate = false; stats.still() }
        guard canGenerate, let generator, let previous else {
            if let generator = self.generator, !generator.predictsAhead {
                // Interpolation runs on a schedule (see below); a real frame shown without an in-between
                // frame keeps its place on it, or it would jump ahead of the frames before it.
                let plan = schedule(sourceShownAt: shownAt, readyAt: CACurrentMediaTime())
                presenter.present(frame, generated: false, sourceShownAt: shownAt, notBefore: plan + refreshInterval)
            } else {
                presenter.present(frame, generated: false, sourceShownAt: shownAt)
            }
            self.previous = frame
            return
        }
        if generator.predictsAhead {
            // Prediction: the real frame goes out at once. The predicted next half-step follows it, but only
            // if it can be on screen before the refresh that the next real frame is due to take.
            let slot = presenter.present(frame, generated: false, sourceShownAt: shownAt) ?? presenter.earliestOnScreen(at: receivedAt)
            let refreshesPerFrame = max(2, (gap / refreshInterval).rounded())
            let t = CACurrentMediaTime(), gpuBefore = gpu.gpuMillisecondsTotal
            let interval = signposter.beginInterval("Generate")
            let made = try generator.generate(prev: previous, cur: frame)
            signposter.endInterval("Generate", interval)
            if let ahead = made {
                stats.processed(ms: (CACurrentMediaTime() - t) * 1000)
                stats.gpu(ms: gpu.gpuMillisecondsTotal - gpuBefore)
                let lastFreeRefresh = presenter.earliestOnScreen(at: receivedAt) + (refreshesPerFrame - 1) * refreshInterval
                if slot > lastFreeRefresh - refreshInterval * 0.5
                    || presenter.present(ahead, generated: true, sourceShownAt: shownAt, deadline: lastFreeRefresh) == nil { stats.skipped() }
            } else { stats.cut() }
        } else {
            // Interpolation: the in-between frame goes out first, then the real one.
            let t = CACurrentMediaTime(), gpuBefore = gpu.gpuMillisecondsTotal
            let interval = signposter.beginInterval("Generate")
            let made = try generator.generate(prev: previous, cur: frame)
            signposter.endInterval("Generate", interval)
            if let middle = made {
                let now = CACurrentMediaTime()
                stats.processed(ms: (now - t) * 1000)
                stats.gpu(ms: gpu.gpuMillisecondsTotal - gpuBefore)
                // The in-between frame goes on the refresh the schedule gives it and the real frame on the
                // one after. It is dropped only if it has become too late even for that.
                let plan = schedule(sourceShownAt: shownAt, readyAt: now)
                if presenter.present(middle, generated: true, sourceShownAt: shownAt, deadline: plan, notBefore: plan) == nil { stats.skipped() }
                presenter.present(frame, generated: false, sourceShownAt: shownAt, notBefore: plan + refreshInterval)
            } else {
                stats.cut()
                let plan = schedule(sourceShownAt: shownAt, readyAt: CACurrentMediaTime())
                presenter.present(frame, generated: false, sourceShownAt: shownAt, notBefore: plan + refreshInterval)
            }
        }
        self.previous = frame
    }
}
