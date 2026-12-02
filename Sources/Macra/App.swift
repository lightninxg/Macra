// The Macra app: a launcher window with a built-in browser for Xbox Cloud Gaming / Remote Play.
// The game plays in the browser inside Macra's own window; Macra captures just the video area of that
// window, generates the extra frames, and shows the result in a click-through layer placed exactly over it.

import AppKit
import SwiftUI
import WebKit
import QuartzCore
import ScreenCaptureKit
import AVFoundation
import ImageIO
import GameController
import MacraCore

/// The two choices offered to the user, in everyday words.
enum Smoothing: String, CaseIterable, Identifiable {
    case lowLag, smoothest
    var id: String { rawValue }
    var title: String { self == .lowLag ? "Low lag" : "Smoothest" }
    var detail: String {
        self == .lowLag
            ? "Controls stay as quick as the stream allows. Fast-moving details can look a little less smooth."
            : "The cleanest, smoothest picture, but controls respond about 35 ms later."
    }
    var mode: Mode { self == .lowLag ? .predict : .guided }
}

/// Where the controller is connected.
enum ControllerRoute: String, CaseIterable, Identifiable {
    case macra, console
    var id: String { rawValue }
    var title: String { self == .macra ? "Through Macra" : "Through console" }
    var detail: String {
        self == .macra
            ? "Connect your controller to this Mac by Bluetooth or USB. Works for Cloud Gaming and My Xbox, from anywhere."
            : "Leave your controller paired to your Xbox. The quickest response, because button presses never travel over the network. Only for My Xbox, and only within reach of the console."
    }
}

struct Destination: Identifiable {
    let id: String, title: String, subtitle: String, symbol: String, url: URL
    static let all = [
        Destination(id: "cloud", title: "Xbox Cloud Gaming", subtitle: "Play from the cloud with Game Pass",
                    symbol: "cloud.fill", url: URL(string: "https://www.xbox.com/play")!),
        Destination(id: "console", title: "My Xbox", subtitle: "Remote Play from your own console",
                    symbol: "gamecontroller.fill", url: URL(string: "https://www.xbox.com/play/consoles")!),
    ]
}

final class AppModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Screen { case home, play }
    @Published var screen: Screen = .home
    @Published var destination = ""
    @Published var generationOn = true { didSet { defaults.set(generationOn, forKey: "generationOn"); applyMode(); evaluate() } }
    @Published var smoothing: Smoothing = .lowLag {
        didSet { adaptive.reset(); autopilotNote = ""; applyMode(); stats.reset(); defaults.set(smoothing.rawValue, forKey: "smoothing"); saveProfile() }
    }
    @Published var boost = true { didSet { engine.boostEnabled = boost; defaults.set(boost, forKey: "boost") } }
    /// How the game's own frame rate is decided: worked out from the stream (Auto), or fixed at 30 or 60.
    @Published var gameSpeed: Engine.GameSpeed = .auto {
        didSet { engine.gameSpeed = gameSpeed; stats.reset(); defaults.set(gameSpeed.rawValue, forKey: "gameSpeed"); saveProfile() }
    }
    /// What Macra currently makes of the stream: 30, 60, or 0 while it is still working it out.
    @Published var detectedSpeed = 0
    /// AutoPilot: lower the quality of the extra frames when the Mac cannot keep up, and raise it again when it can.
    @Published var autopilot = true { didSet { defaults.set(autopilot, forKey: "autopilot"); adaptive.reset(); autopilotNote = ""; applyMode() } }
    @Published var autopilotNote = ""
    /// The on-picture performance readout.
    @Published var showPerformance = false { didSet { defaults.set(showPerformance, forKey: "showPerformance"); refreshHUD() } }
    /// Ask Xbox for a higher-bitrate stream (experimental). Takes effect when the page is loaded again.
    @Published var higherStreamQuality = false { didSet { defaults.set(higherStreamQuality, forKey: "higherStreamQuality") } }
    @Published var loadedStreamQuality = false
    /// Use the cleaner second copy of each game frame that a stream sends.
    @Published var cleanerCopy = true { didSet { engine.useCleanerCopy = cleanerCopy; defaults.set(cleanerCopy, forKey: "cleanerCopy") } }
    /// How strongly still parts of the picture (HUD, minimap, text) are protected from being redrawn.
    @Published var hudProtection: FrameGenerator.HUDProtection = .balanced {
        didSet { engine.hudProtection = hudProtection; defaults.set(hudProtection.rawValue, forKey: "hudProtection") }
    }
    @Published var controllerStatus = ""
    @Published var network = ""
    @Published var theater = false
    /// What the user chose, and what the page that is open right now was loaded with.
    @Published var controllerRoute: ControllerRoute = .macra { didSet { defaults.set(controllerRoute.rawValue, forKey: "controllerRoute") } }
    @Published var loadedRoute: ControllerRoute = .macra
    /// True while the open page is Remote Play from the user's own console (the only case with a choice).
    @Published var onConsolePage = false
    @Published var useWholePage = false { didSet { evaluate() } }
    @Published var running = false
    @Published var status = ""
    @Published var needsPermission = false
    @Published var pageLoading = false
    @Published var fpsIn = 0.0
    @Published var fpsOut = 0.0
    @Published var delay = 0.0
    @Published var frameTime = 0.0
    @Published var sharpness = 0.0 { didSet { pictureChanged() } }
    @Published var brightness = 0.0 { didSet { pictureChanged() } }
    @Published var contrast = 1.0 { didSet { pictureChanged() } }
    @Published var colour = 1.0 { didSet { pictureChanged() } }
    @Published var vibrance = 0.0 { didSet { pictureChanged() } }
    @Published var gamma = 1.0 { didSet { pictureChanged() } }
    /// -1 cool, 0 neutral, +1 warm.
    @Published var temperature = 0.0 { didSet { pictureChanged() } }
    /// True while the picture comes from a capture card rather than the built-in browser.
    @Published var cardMode = false
    @Published var cardDetail = ""
    @Published var homeMessage = ""
    /// True while the built-in browser is being used as a plain web browser (any site, such as YouTube).
    @Published var browserMode = false
    @Published var address = ""
    /// The video on the page is stretched to fill the whole player.
    @Published var fillVideo = false
    @Published var recording = false
    @Published var recordingSeconds = 0
    /// Shown in the bottom strip after a recording ends: where it was saved, or what went wrong.
    @Published var recordingNote = ""
    @Published var lastRecording: URL?
    let recorder = Recorder()             // records the screen: used when Macra is not drawing the picture
    let frameRecorder = FrameRecorder()   // records Macra's own frames: used whenever it is (much lighter)
    private var recordingFeed: RecordingFeed!

    let gpu: GPU
    let stats = Stats()
    let presenter: Presenter
    let engine: Engine
    let webView: WKWebView
    weak var window: NSWindow?
    private let defaults = UserDefaults.standard
    private var overlay: NSPanel!
    private let pulse = CALayer()
    private var pulseFlip = false
    private var source: ScreenSource?
    private var card: CaptureCardSource?
    private let monitor = SystemMonitor()
    private let hud = PerformanceHUD()
    private var system = SystemMonitor.Reading()
    private var tickCount = 0
    // AutoPilot: the controller that decides, and the quality step it has chosen.
    private let adaptive = AdaptiveController()
    private var lastInput = AdaptiveController.Input()
    // The last 60 seconds, one entry per second, for the overlay's graph.
    private var frameHistory: [Double] = [], rateHistory: [Double] = []
    private var pictureIsOpaque = true
    // Network readout state.
    private var lastNetBytes = 0.0, lastNetLost = 0.0, lastNetReceived = 0.0, lastNetTime = 0.0
    private var loadedProfile = ""
    private var applyingProfile = false
    /// The area of the window where the capture card's picture goes.
    let cardView = NSView()
    private var crop = CGRect.zero
    private var videoRect: CGRect?       // where the playing video sits in the web view (points, origin top-left)
    private var timer: Timer?

    override init() {
        do {
            gpu = try GPU()
            presenter = Presenter(gpu: gpu)
            let saved = Smoothing(rawValue: UserDefaults.standard.string(forKey: "smoothing") ?? "") ?? .lowLag
            let savedBoost = UserDefaults.standard.object(forKey: "boost") as? Bool ?? true
            engine = try Engine(gpu: gpu, presenter: presenter, stats: stats, mode: saved.mode, boost: savedBoost)
            let config = WKWebViewConfiguration()
            config.mediaTypesRequiringUserActionForPlayback = []
            config.preferences.isElementFullscreenEnabled = false   // Macra's own full screen is used instead
            config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"   // present as Safari, which Xbox supports
            webView = WKWebView(frame: .zero, configuration: config)
            super.init()
            smoothing = saved
            boost = savedBoost
            generationOn = defaults.object(forKey: "generationOn") as? Bool ?? true
            gameSpeed = Engine.GameSpeed(rawValue: defaults.string(forKey: "gameSpeed") ?? "") ?? .auto
            autopilot = defaults.object(forKey: "autopilot") as? Bool ?? true
            showPerformance = defaults.bool(forKey: "showPerformance")
            hudProtection = FrameGenerator.HUDProtection(rawValue: defaults.string(forKey: "hudProtection") ?? "") ?? .balanced
            higherStreamQuality = defaults.bool(forKey: "higherStreamQuality")
            cleanerCopy = defaults.object(forKey: "cleanerCopy") as? Bool ?? true
            controllerRoute = ControllerRoute(rawValue: defaults.string(forKey: "controllerRoute") ?? "") ?? .macra
            if let saved = defaults.array(forKey: "picture") as? [Double], saved.count >= 4 {
                sharpness = saved[0]; brightness = saved[1]; contrast = saved[2]; colour = saved[3]
                if saved.count >= 7 { vibrance = saved[4]; gamma = saved[5]; temperature = saved[6] }
            }
        } catch { print("Macra cannot start: \(error)"); exit(1) }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        presenter.onShown = { [stats] generated, at, sourceShownAt in stats.shown(generated: generated, at: at, sourceShownAt: sourceShownAt) }
        presenter.onMissed = { [stats] in stats.missed() }
        presenter.onGaveUp = { [stats] in stats.skipped() }
        let feed = RecordingFeed(gpu: gpu, presenter: presenter, recorder: frameRecorder)
        recordingFeed = feed
        presenter.onPresent = { frame, at in feed.frame(frame, at: at) }
        webView.configuration.userContentController.add(self, name: "macraAudio")
        engine.onStatus = { text in if !text.isEmpty { print(text) } }
        engine.refreshInterval = 1.0 / Double(max(NSScreen.main?.maximumFramesPerSecond ?? 60, 30))
        buildOverlay()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    // MARK: Navigation

    func open(_ d: Destination) { open(url: d.url, title: d.title) }

    // With the controller paired to the console, the Xbox page must still believe a controller is present
    // (or it stops and asks for one), and must not see a controller that happens to be connected to this
    // Mac (or the game would get every button press twice). This script, run before the page's own code,
    // shows the page one controller that never presses anything and hides the real ones.
    private static let consoleControllerScript = """
    (function(){
      if (window.__macraPad) return;
      var pad = { id: "Xbox Wireless Controller (STANDARD GAMEPAD)", index: 0, connected: true, mapping: "standard",
                  axes: [0,0,0,0], buttons: [], timestamp: 0, hapticActuators: [],
                  vibrationActuator: { type: "dual-rumble", playEffect: function(){ return Promise.resolve("complete"); },
                                       reset: function(){ return Promise.resolve("complete"); } } };
      for (var i = 0; i < 17; i++) pad.buttons.push({ pressed: false, touched: false, value: 0 });
      window.__macraPad = pad;
      var get = function(){ return [pad, null, null, null]; };
      try { Object.defineProperty(Navigator.prototype, "getGamepads", { value: get, configurable: true, writable: true }); }
      catch (e) { try { navigator.getGamepads = get; } catch (e2) {} }
      window.addEventListener("gamepadconnected", function(e){ if (e.gamepad !== pad) e.stopImmediatePropagation(); }, true);
      window.addEventListener("gamepaddisconnected", function(e){ e.stopImmediatePropagation(); }, true);
      function announce(){ try { var ev = new Event("gamepadconnected"); ev.gamepad = pad; window.dispatchEvent(ev); } catch (e) {} }
      if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", announce); else announce();
      window.addEventListener("load", function(){ setTimeout(announce, 1000); });
    })();
    """

    /// Sets the page up for where the controller is connected. Takes effect on the next page load.
    private static func isConsolePage(_ url: URL?) -> Bool {
        guard let url, (url.host ?? "").contains("xbox.com") else { return false }
        return url.path.contains("/consoles") || url.path.contains("remoteplay")
    }

    private func prepareController(for url: URL) {
        onConsolePage = AppModel.isConsolePage(url)
        loadedRoute = onConsolePage ? controllerRoute : .macra
        let scripts = webView.configuration.userContentController
        scripts.removeAllUserScripts()
        loadedStreamQuality = higherStreamQuality
        let ask = "window.__macraBitrate = \(higherStreamQuality ? 20000 : 0);\n"      // kilobits per second
        scripts.addUserScript(WKUserScript(source: ask + AppModel.connectionScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if loadedRoute == .console {
            scripts.addUserScript(WKUserScript(source: AppModel.consoleControllerScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
    }

    /// Reloads the page so that a changed controller choice takes effect (this restarts the stream).
    func applyControllerChoice() {
        guard screen == .play, !cardMode, let url = webView.url ?? currentURL else { return }
        prepareController(for: url)
        webView.reload()
    }

    private var currentURL: URL?
    private var lastSeenAddress = ""

    func open(url: URL, title: String) {
        destination = title
        screen = .play
        videoRect = nil
        currentURL = url
        prepareController(for: url)
        if url.isFileURL { webView.loadFileURL(url, allowingReadAccessTo: URL(fileURLWithPath: "/")) }
        else { webView.load(URLRequest(url: url)) }
    }

    // MARK: Web browser

    func openBrowser() {
        open(url: URL(string: "https://www.youtube.com")!, title: "Browser")
        browserMode = true
        address = "https://www.youtube.com"
    }

    /// Turns what was typed into an address: a full address, a bare site name, or otherwise a web search.
    static func url(fromTyped text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.contains("://"), let u = URL(string: t) { return u }
        if !t.contains(" "), t.contains("."), let u = URL(string: "https://" + t) { return u }
        var search = URLComponents(string: "https://duckduckgo.com/")!
        search.queryItems = [URLQueryItem(name: "q", value: t)]
        return search.url
    }

    func goToAddress() {
        guard let url = AppModel.url(fromTyped: address) else { return }
        videoRect = nil
        useWholePage = false
        fillVideo = false
        currentURL = url
        prepareController(for: url)
        webView.load(URLRequest(url: url))
    }

    func goBack() { if webView.canGoBack { fillVideo = false; webView.goBack() } }
    func goForward() { if webView.canGoForward { fillVideo = false; webView.goForward() } }

    /// Shows the video enlarged over the whole player, hiding the rest of the page. The page itself is not
    /// changed: Macra simply draws its picture across the full play area instead of only over the video.
    /// (Needs extra frames on, because that picture is what gets enlarged.)
    func toggleFillVideo() {
        fillVideo = !fillVideo && running
        evaluate()
    }

    /// Plays a video file in the built-in browser, to try Macra without a console.
    func openVideoFile(_ file: URL) {
        let page = FileManager.default.temporaryDirectory.appendingPathComponent("macra-player.html")
        let html = """
        <!doctype html><html><body style="margin:0;background:#000;height:100vh;overflow:hidden">
        <video src="\(file.absoluteString)" autoplay loop playsinline style="width:100%;height:100%;object-fit:contain"></video>
        </body></html>
        """
        try? html.write(to: page, atomically: true, encoding: .utf8)
        open(url: page, title: file.lastPathComponent)
    }

    func chooseVideoFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        panel.message = "Choose a video to play through Macra"
        if panel.runModal() == .OK, let url = panel.url { openVideoFile(url) }
    }

    private func pictureChanged() {
        var p = PictureSettings()
        p.sharpness = Float(sharpness); p.brightness = Float(brightness); p.contrast = Float(contrast); p.saturation = Float(colour)
        p.vibrance = Float(vibrance); p.gamma = Float(gamma); p.temperature = Float(temperature)
        presenter.picture = p
        defaults.set([sharpness, brightness, contrast, colour, vibrance, gamma, temperature], forKey: "picture")
    }

    var pictureIsDefault: Bool {
        sharpness == 0 && brightness == 0 && contrast == 1 && colour == 1 && vibrance == 0 && gamma == 1 && temperature == 0
    }
    func resetPicture() { sharpness = 0; brightness = 0; contrast = 1; colour = 1; vibrance = 0; gamma = 1; temperature = 0 }

    /// The engine settings AutoPilot may step through for the chosen style, best quality first.
    private var ladder: [Mode] { smoothing == .lowLag ? [.predict, .predictLight] : [.guided, .guidedLight, .fast] }

    /// A capture card always shows its picture; with extra frames off it is passed straight through.
    private func applyMode() {
        if cardMode && !generationOn { engine.mode = .off; return }
        if autopilot && adaptive.passThrough { engine.mode = .off; return }     // critically hot: real frames only
        engine.mode = autopilot ? ladder[min(adaptive.level, ladder.count - 1)] : ladder[0]
    }

    // MARK: AutoPilot

    /// Once a second: hands the last second's measurements to the controller and applies what it decides.
    private func runAutopilot(_ d: Stats.Detail) {
        var input = AdaptiveController.Input()
        input.frameHigh = d.frameTimeHigh
        input.gpuHigh = d.gpuTimeHigh
        input.lateOrDropped = d.missed + d.dropped
        // The time an extra frame may take: a predicted frame must be ready within one refresh of the real
        // frame it follows; an in-between frame only has to be ready before the next real frame arrives,
        // so it gets one and a half (taking longer costs delay, not smoothness).
        input.budget = engine.refreshInterval * 1000 * (smoothing == .lowLag ? 1.0 : 1.5)
        input.samples = d.frameTimes.count
        input.thermal = system.thermal
        input.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        input.memoryPressure = system.memoryPressure
        lastInput = input
        guard autopilot, running, generationOn else { return }
        if adaptive.update(input, levels: ladder.count, now: CACurrentMediaTime()) {
            applyMode()
            stats.reset()
        }
        autopilotNote = adaptive.note(input)
    }

    /// The window moved to another display (or the display changed mode): follow its refresh rate.
    func screenChanged() {
        let fps = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        engine.refreshInterval = 1.0 / Double(max(fps, 30))
        stats.reset()
    }

    // MARK: Settings remembered per source

    /// What is being played, for remembering settings: the cloud game, the console, a website, the capture card.
    private var profileKey: String {
        if cardMode { return "card" }
        let url = webView.url ?? currentURL
        if browserMode { return "site:" + (url?.host ?? "") }
        if let url, (url.host ?? "").contains("xbox.com") {
            let parts = url.pathComponents
            if let i = parts.firstIndex(of: "launch"), i + 1 < parts.count { return "xbox-cloud:" + parts[i + 1] }
            return AppModel.isConsolePage(url) ? "xbox-console" : "xbox-cloud"
        }
        return "file"
    }

    private func saveProfile() {
        guard screen == .play, !applyingProfile, !loadedProfile.isEmpty else { return }
        var all = defaults.dictionary(forKey: "profiles") ?? [:]
        all[loadedProfile] = ["smoothing": smoothing.rawValue, "speed": gameSpeed.rawValue]
        defaults.set(all, forKey: "profiles")
    }

    /// When the source changes, bring back the style and game speed last used with it.
    private func loadProfileIfNeeded() {
        let key = profileKey
        guard key != loadedProfile else { return }
        loadedProfile = key
        guard let saved = (defaults.dictionary(forKey: "profiles") ?? [:])[key] as? [String: String] else { return }
        applyingProfile = true
        if let v = Smoothing(rawValue: saved["smoothing"] ?? ""), v != smoothing { smoothing = v }
        if let v = Engine.GameSpeed(rawValue: saved["speed"] ?? ""), v != gameSpeed { gameSpeed = v }
        applyingProfile = false
    }

    // MARK: Performance overlay, controller and network readouts

    private func refreshHUD() {
        hud.layer.isHidden = !(showPerformance && running)
        guard showPerformance, running else { return }
        let size = overlay.frame.size
        hud.layer.frame = CGRect(x: 12, y: max(size.height - PerformanceHUD.size.height - 12, 0),
                                 width: PerformanceHUD.size.width, height: PerformanceHUD.size.height)
        hud.setScale(window?.backingScaleFactor ?? 2)
        let d = stats.detail()
        let budget = engine.refreshInterval * 1000
        let speed = gameSpeed == .auto ? (detectedSpeed > 0 ? "\(detectedSpeed) fps (auto)" : "working it out") : (gameSpeed == .thirty ? "30 fps (set)" : "60 fps (set)")
        let hz = presenter.measuredHz
        let resolution = engine.processingResolution
        let gpuMemory = Double(gpu.device.currentAllocatedSize) / 1_048_576
        var lines = [
            String(format: "IN %2.0f   OUT %2.0f   GENERATED %2.0f fps        SCREEN %.0f Hz", d.real, d.onScreen, d.generated, hz > 0 ? hz : 1000 / budget),
            String(format: "FRAME TIME %.1f ms, slowest %.1f   (limit %.1f, varies ±%.1f)", d.frameTime, d.frameTimeHigh, budget, d.frameTimeSpread),
            String(format: "  of which GPU work %.1f ms, slowest %.1f", d.gpuTime, d.gpuTimeHigh),
            String(format: "ADDED DELAY about %.0f ms end to end      QUEUE %d", d.delay, presenter.queueDepth),
            String(format: "LATE %.1f/s  DROPPED %.1f/s  REPEATED %.0f/s  STILL %.0f/s", d.missed, d.dropped, d.repeated, d.still),
            String(format: "CLEANER COPIES USED %.0f/s", stats.refinedRate),
            String(format: "CPU Macra %.0f%%  whole Mac %.0f%%    GPU busy %@", system.appCPU, system.systemCPU,
                   system.gpu >= 0 ? String(format: "%.0f%%", system.gpu) + (boost ? " (incl. boost)" : "") : "n/a"),
            String(format: "MEMORY Macra %.0f MB + %.0f MB graphics  (%@)   HEAT %@", system.appMemoryMB, gpuMemory, system.memoryWord, system.thermalWord)
                + (lastInput.lowPower ? "  LOW POWER" : ""),
            "GAME \(speed) · \(smoothing.title)" + (resolution.isEmpty ? "" : " at \(resolution)")
                + (autopilot && !autopilotNote.isEmpty ? " · AutoPilot \(autopilotNote)" : ""),
        ]
        if !network.isEmpty { lines.append("NET " + network) }
        if !controllerStatus.isEmpty { lines.append("PAD " + controllerStatus) }
        hud.update(lines: lines, frameTimes: frameHistory, rates: rateHistory, budget: budget)
    }

    private func refreshController() {
        guard let pad = GCController.controllers().first else { controllerStatus = ""; return }
        let name = pad.vendorName ?? "Controller"
        if let battery = pad.battery, battery.batteryState != .unknown || battery.batteryLevel > 0 {
            controllerStatus = "\(name) · battery \(Int((battery.batteryLevel * 100).rounded()))%" + (battery.batteryState == .charging ? ", charging" : "")
        } else { controllerStatus = "\(name) · battery not reported" }
    }

    // Keeps a note of the page's stream connections, so their statistics can be read. Runs before the page's own code.
    private static let connectionScript = """
    (function(){
      if (window.__macraPC) return;
      var Original = window.RTCPeerConnection || window.webkitRTCPeerConnection;
      if (!Original) return;
      var list = window.__macraPC = [];
      var Wrapped = function(a, b){ var pc = new Original(a, b); try { list.push(pc); } catch (e) {} return pc; };
      Wrapped.prototype = Original.prototype;
      try { Object.getOwnPropertyNames(Original).forEach(function(k){ if (!(k in Wrapped)) { try { Wrapped[k] = Original[k]; } catch (e) {} } }); } catch (e) {}
      window.RTCPeerConnection = Wrapped;
      if (window.webkitRTCPeerConnection) window.webkitRTCPeerConnection = Wrapped;
      // Optional: ask the other end for a higher video bitrate, by stating in our offer how much we are
      // willing to receive. (More data per second is what most reduces blockiness in a stream.)
      function withBitrate(sdp, kbps){
        var lines = sdp.split('\\r\\n'), out = [], inVideo = false, pending = false;
        for (var i = 0; i < lines.length; i++) {
          var l = lines[i];
          if (l.indexOf('m=') === 0) { inVideo = l.indexOf('m=video') === 0; pending = inVideo; out.push(l); continue; }
          if (inVideo && l.indexOf('b=AS:') === 0) continue;
          if (pending && l.indexOf('i=') !== 0 && l.indexOf('c=') !== 0) { out.push('b=AS:' + kbps); pending = false; }
          out.push(l);
          if (pending && l.indexOf('c=') === 0) { out.push('b=AS:' + kbps); pending = false; }
        }
        return out.join('\\r\\n');
      }
      var createOffer = Original.prototype.createOffer;
      Original.prototype.createOffer = function(){
        var made = createOffer.apply(this, arguments);
        if (!made || typeof made.then !== 'function' || !(window.__macraBitrate > 0)) return made;
        return made.then(function(offer){
          try { if (offer && offer.sdp) { window.__macraAsked = window.__macraBitrate; return { type: offer.type, sdp: withBitrate(offer.sdp, window.__macraBitrate) }; } } catch (e) {}
          return offer;
        });
      };
    })();
    """
    private static let connectionStats = """
    var out = null, list = window.__macraPC || [];
    for (const pc of list) {
      if (pc.connectionState === 'closed' || pc.iceConnectionState === 'closed') continue;
      const stats = await pc.getStats(); var v = null, pair = null;
      stats.forEach(function(s){
        if (s.type === 'inbound-rtp' && (s.kind === 'video' || s.mediaType === 'video')) v = s;
        if (s.type === 'candidate-pair' && s.state === 'succeeded' && (s.nominated || s.selected)) pair = s; });
      if (v) { out = [v.bytesReceived || 0, v.packetsLost || 0, v.packetsReceived || 0, v.frameWidth || 0, v.frameHeight || 0,
                      v.framesPerSecond || 0, pair && pair.currentRoundTripTime != null ? pair.currentRoundTripTime * 1000 : -1]; break; }
    }
    return out ? out.join(',') : '';
    """

    private func refreshNetwork() {
        guard screen == .play, !cardMode, !browserMode, (webView.url?.host ?? "").contains("xbox.com") else { network = ""; return }
        webView.callAsyncJavaScript(AppModel.connectionStats, arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            guard case .success(let value) = result, let text = value as? String else { return }
            let v = text.split(separator: ",").compactMap { Double($0) }
            guard v.count == 7 else { self.network = ""; return }
            let now = CACurrentMediaTime()
            defer { self.lastNetBytes = v[0]; self.lastNetLost = v[1]; self.lastNetReceived = v[2]; self.lastNetTime = now }
            guard self.lastNetTime > 0, now > self.lastNetTime, v[0] >= self.lastNetBytes else { return }
            let megabits = (v[0] - self.lastNetBytes) * 8 / (now - self.lastNetTime) / 1_000_000
            let packets = (v[2] - self.lastNetReceived) + (v[1] - self.lastNetLost)
            let loss = packets > 0 ? max(0, v[1] - self.lastNetLost) / packets * 100 : 0
            var parts: [String] = []
            if v[6] >= 0 { parts.append(String(format: "ping %.0f ms", v[6])) }
            parts.append(String(format: "loss %.1f%%", loss))
            parts.append(String(format: "%.1f Mbit/s", megabits))
            if v[3] > 0 { parts.append(String(format: "%.0f×%.0f", v[3], v[4])) }
            self.network = parts.joined(separator: " · ")
        }
    }

    // MARK: Capture card

    /// Opens the capture card, or asks which one if several are plugged in.
    func chooseCaptureCard() {
        homeMessage = ""
        let devices = CaptureCardSource.devices()
        guard !devices.isEmpty else {
            homeMessage = "No capture card found. Plug it in, connect your console's HDMI cable to it, and try again."
            return
        }
        if devices.count == 1 { openCaptureCard(devices[0]); return }
        let menu = NSMenu()
        for d in devices {
            let item = NSMenuItem(title: d.localizedName, action: #selector(pickedCard(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = d
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func pickedCard(_ item: NSMenuItem) {
        if let d = item.representedObject as? AVCaptureDevice { openCaptureCard(d) }
    }

    func openCaptureCard(_ device: AVCaptureDevice) {
        CaptureCardSource.requestAccess { [weak self] allowed in
            guard let self else { return }
            guard allowed else {
                self.homeMessage = "Macra is not allowed to use video devices. Turn it on in System Settings › Privacy & Security › Camera."
                return
            }
            // Sound needs its own permission; the picture starts either way.
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { self.startCard(device) } }
            } else { self.startCard(device) }
        }
    }

    private func startCard(_ device: AVCaptureDevice) {
        stopGeneration()
        let c = CaptureCardSource(device: device)
        c.onAudio = { [frameRecorder] sample in frameRecorder.append(audio: sample) }
        do {
            try c.start { [engine] frame, receivedAt, shownAt in engine.submit(frame, receivedAt: receivedAt, shownAt: shownAt) }
        } catch {
            homeMessage = "Could not open \(device.localizedName): \(error.localizedDescription)"
            return
        }
        card = c
        cardMode = true
        // Nothing else is using the graphics chip with a capture card, so it needs keeping awake as well.
        engine.reshapeBoost(gpuLoad: 512, inFlight: 4, neural: true)
        cardDetail = c.formatDescription + (c.hasSound ? "" : " · no sound from the card")
        destination = device.localizedName
        screen = .play
        applyMode()
        stats.reset()
        engine.setActive(true)
        running = true
        status = ""
        DispatchQueue.main.async { self.evaluate() }
    }

    private func stopCard() {
        card?.stop()
        card = nil
        cardMode = false
        cardDetail = ""
        engine.setActive(false)
        overlay.parent?.removeChildWindow(overlay)
        overlay.orderOut(nil)
        running = false
        applyMode()
    }

    func goHome() {
        if recording { frameRecorder.stop(); recorder.stop() }
        if cardMode { stopCard() }
        stopGeneration()
        if theater { toggleTheater() }
        webView.loadHTMLString("", baseURL: nil)   // ends the stream
        videoRect = nil
        useWholePage = false
        onConsolePage = false
        currentURL = nil
        browserMode = false
        fillVideo = false
        loadedProfile = ""
        network = ""
        adaptive.reset()
        autopilotNote = ""
        frameHistory = []; rateHistory = []
        screen = .home
    }

    func reload() { if !cardMode { webView.reload() } }

    /// Full screen with the panels hidden. Escape brings them back; moving the mouse shows a small control bar.
    func toggleTheater() {
        theater.toggle()
        if let window, window.styleMask.contains(.fullScreen) != theater { window.toggleFullScreen(nil) }
        if theater { showTheaterBar() } else { hideTheaterBar() }
    }

    // The control bar for full screen sits in its own small window above the picture (the picture is a
    // separate layer on top of the main window, so nothing inside the main window could show over it).
    private var theaterBar: NSPanel?
    private var theaterBarHideAt = 0.0

    /// Shows the full-screen control bar for a few seconds (called when the mouse moves).
    func showTheaterBar() {
        guard theater, let window else { return }
        if theaterBar == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: TheaterBar().environmentObject(self))
            panel.contentView = host
            theaterBar = panel
        }
        guard let bar = theaterBar else { return }
        if let host = bar.contentView { bar.setContentSize(host.fittingSize) }
        let frame = window.frame
        bar.setFrameOrigin(NSPoint(x: frame.midX - bar.frame.width / 2, y: frame.minY + 26))
        if bar.parent == nil { window.addChildWindow(bar, ordered: .above) }
        bar.orderFront(nil)
        theaterBarHideAt = CACurrentMediaTime() + 3.5
    }

    private func hideTheaterBar() {
        guard let bar = theaterBar else { return }
        bar.parent?.removeChildWindow(bar)
        bar.orderOut(nil)
    }

    /// Hides the bar once the mouse has been still for a while, unless it is resting on the bar.
    private func tidyTheaterBar() {
        guard let bar = theaterBar, bar.isVisible else { return }
        if !theater { hideTheaterBar(); return }
        if bar.frame.contains(NSEvent.mouseLocation) { theaterBarHideAt = CACurrentMediaTime() + 2; return }
        if CACurrentMediaTime() > theaterBarHideAt { hideTheaterBar() }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    // MARK: Web view

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { pageLoading = true }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if browserMode { address = webView.url?.absoluteString ?? address; fillVideo = false }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoading = false
        if browserMode { destination = (webView.title?.isEmpty == false ? webView.title! : (webView.url?.host ?? "Browser")) }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { pageLoading = false }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { pageLoading = false }

    /// Links and sign-in steps that ask for a new window open in the same view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    /// Microphone and camera are not offered to web pages (no voice chat through Macra).
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    // Finds the largest playing video on the page and reports the area it actually covers.
    private static let findVideo = """
    (function(){var b=null,a=0;document.querySelectorAll('video').forEach(function(v){var r=v.getBoundingClientRect();
    if(v.videoWidth>0&&!v.paused&&!v.ended&&r.width>=320&&r.width*r.height>a){a=r.width*r.height;
    b=[r.left,r.top,r.width,r.height,v.videoWidth,v.videoHeight];}});return b?b.join(','):'';})()
    """

    private func tick() {
        tidyTheaterBar()
        guard screen == .play else { return }
        tickCount += 1
        let figures = stats.snapshot()
        fpsIn = figures.fpsIn; fpsOut = figures.fpsOut; delay = figures.delay; frameTime = figures.generate
        detectedSpeed = engine.detectedSpeed
        loadProfileIfNeeded()
        if tickCount % 2 == 0 {                      // once a second
            system = monitor.read()
            let d = stats.detail()
            runAutopilot(d)
            if running {
                frameHistory.append(d.frameTimeHigh); rateHistory.append(d.onScreen)
                if frameHistory.count > 60 { frameHistory.removeFirst(); rateHistory.removeFirst() }
            }
        }
        if tickCount % 4 == 0 { refreshNetwork() }    // every two seconds
        if tickCount % 10 == 0 { refreshController() }
        refreshHUD()
        if recording {
            recordingSeconds = Int(Date().timeIntervalSince(frameRecorder.startedAt ?? recorder.startedAt ?? Date()))
            if recorder.isRecording, let rect = pictureRectInWindow() { recorder.setCrop(rect) }
        }
        if cardMode { evaluate(); return }
        // Xbox moves between Cloud Gaming and Remote Play without loading a new page; keep up with it.
        if let url = webView.url, (url.host ?? "").contains("xbox.com") { onConsolePage = AppModel.isConsolePage(url) }
        if browserMode, let current = webView.url?.absoluteString, current != lastSeenAddress {
            lastSeenAddress = current
            address = current
            if let t = webView.title, !t.isEmpty { destination = t }
        }
        webView.evaluateJavaScript(AppModel.findVideo) { [weak self] result, _ in
            guard let self else { return }
            let v = ((result as? String) ?? "").split(separator: ",").compactMap { Double($0) }
            if v.count == 6, v[4] > 0, v[5] > 0 {
                // The picture is fitted inside the video element; find the part it really fills.
                let scale = min(v[2] / v[4], v[3] / v[5])
                let w = v[4] * scale, h = v[5] * scale
                self.videoRect = CGRect(x: v[0] + (v[2] - w) / 2, y: v[1] + (v[3] - h) / 2, width: w, height: h)
            } else { self.videoRect = nil }
            self.evaluate()
        }
    }

    // MARK: Recording

    // Live streams (Xbox) play their sound through a live-audio element, which the screen capture delivers
    // as silence. While recording, this listens to that sound inside the page and passes it to Macra as
    // 16-bit stereo. It only listens; what you hear is not changed.
    private static let audioTapStart = """
    (function(){
      var A = window.__macraAudio;
      if (!A) {
        A = window.__macraAudio = { ctx: null, node: null, sources: [], on: false };
        A.b64 = function(i16){ var u8 = new Uint8Array(i16.buffer), s = '', C = 0x8000;
          for (var i = 0; i < u8.length; i += C) s += String.fromCharCode.apply(null, u8.subarray(i, i + C)); return btoa(s); };
        A.stop = function(){ A.on = false; A.sources.forEach(function(s){ try { s.disconnect(); } catch (e) {} }); A.sources = []; return 'stopped'; };
        var wake = function(){ if (A.ctx && A.ctx.state !== 'running') A.ctx.resume(); };
        document.addEventListener('pointerdown', wake, true); document.addEventListener('keydown', wake, true);
      }
      var streams = [];
      document.querySelectorAll('audio,video').forEach(function(e){
        if (e.srcObject && e.srcObject.getAudioTracks && e.srcObject.getAudioTracks().length && !e.paused && !e.muted) streams.push(e.srcObject); });
      if (!streams.length) return 'none';
      if (!A.ctx) {
        var AC = window.AudioContext || window.webkitAudioContext;
        A.ctx = new AC();
        A.node = A.ctx.createScriptProcessor(4096, 2, 2);
        A.node.onaudioprocess = function(ev){
          if (!A.on) return;
          var L = ev.inputBuffer.getChannelData(0), R = ev.inputBuffer.numberOfChannels > 1 ? ev.inputBuffer.getChannelData(1) : L;
          var n = L.length, out = new Int16Array(n * 2);
          for (var i = 0; i < n; i++) { var l = L[i], r = R[i]; l = l < -1 ? -1 : (l > 1 ? 1 : l); r = r < -1 ? -1 : (r > 1 ? 1 : r);
            out[2 * i] = l * 32767; out[2 * i + 1] = r * 32767; }
          window.webkit.messageHandlers.macraAudio.postMessage({ rate: A.ctx.sampleRate, frames: n, data: A.b64(out) });
        };
        A.node.connect(A.ctx.destination);   // it has to be connected to run; it outputs silence
      }
      A.stop();
      streams.forEach(function(st){ var s = A.ctx.createMediaStreamSource(st); s.connect(A.node); A.sources.push(s); });
      if (A.ctx.state !== 'running') A.ctx.resume();
      A.on = true;
      return 'tapped ' + A.ctx.state + ' ' + A.ctx.sampleRate;
    })()
    """
    private static let audioTapStop = "(function(){ return window.__macraAudio ? window.__macraAudio.stop() : 'none'; })()"

    /// What the page said when asked for its sound (for troubleshooting).
    private(set) var lastAudioTap = ""

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "macraAudio", let body = message.body as? [String: Any],
              let rate = (body["rate"] as? NSNumber)?.doubleValue, let frames = (body["frames"] as? NSNumber)?.intValue,
              let text = body["data"] as? String, let data = Data(base64Encoded: text) else { return }
        frameRecorder.append(pagePCM: data, frames: frames, rate: rate, arrivedAt: CACurrentMediaTime())
    }

    /// The part of the window the player's picture occupies (points, origin at the window's top-left corner).
    private func pictureRectInWindow() -> CGRect? {
        guard let window else { return nil }
        let view: NSView = cardMode ? cardView : webView
        guard view.window != nil else { return nil }
        var r: CGRect
        if cardMode {
            // The card's picture is fitted, 16:9, inside the play area.
            let b = view.bounds, scale = min(b.width / 16, b.height / 9)
            r = CGRect(x: b.midX - 8 * scale, y: b.midY - 4.5 * scale, width: 16 * scale, height: 9 * scale)
        } else {
            r = (videoRect ?? CGRect(origin: .zero, size: view.bounds.size)).intersection(CGRect(origin: .zero, size: view.bounds.size))
            if !view.isFlipped { r.origin.y = view.bounds.height - r.maxY }
        }
        guard AppModel.isUsable(r) else { return nil }
        let inWindow = view.convert(r.integral, to: nil)
        let result = CGRect(x: inWindow.minX, y: window.frame.height - inWindow.maxY, width: inWindow.width, height: inWindow.height).integral
        return AppModel.isUsable(result) ? result : nil
    }

    func toggleRecording() {
        if recording {
            if frameRecorder.isRecording {
                frameRecorder.stop()
                webView.evaluateJavaScript(AppModel.audioTapStop, completionHandler: nil)
            } else { recorder.stop() }
            return
        }
        guard screen == .play else { return }
        recordingNote = ""
        let finished: (URL?, String?) -> Void = { [weak self] file, problem in
            guard let self else { return }
            self.recording = false
            self.lastRecording = file
            let silent = self.frameRecorder.usePageAudio && self.frameRecorder.audioPeak < 0.0005
            self.recordingNote = problem ?? (silent ? "Saved, but no sound was captured" : "Saved to Movies › Macra")
        }
        if running {
            // Macra is drawing the picture: record its own frames (no second screen capture, so no slowdown).
            do {
                frameRecorder.onFinish = finished
                frameRecorder.usePageAudio = false
                frameRecorder.pageAudioDelay = delay / 1000      // keep the sound in step with the delayed picture
                try frameRecorder.start()
                recording = true
                recordingSeconds = 0
                lastAudioTap = ""
                if !cardMode {
                    // If the page plays live-stream sound, take it from the page; otherwise the capture's sound is used.
                    webView.evaluateJavaScript(AppModel.audioTapStart) { [weak self] result, error in
                        guard let self else { return }
                        self.lastAudioTap = (result as? String) ?? "error: \(error?.localizedDescription ?? "?")"
                        if self.lastAudioTap.hasPrefix("tapped") { self.frameRecorder.usePageAudio = true }
                    }
                }
            } catch { recordingNote = "Could not start recording: \(error.localizedDescription)" }
            return
        }
        // Extra frames are off: record the page as it appears on screen.
        guard let window, let rect = pictureRectInWindow() else { return }
        do {
            let content = try ScreenSource.shareableContent()
            guard let me = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                recordingNote = "Could not find Macra's window to record"
                return
            }
            recorder.onFinish = finished
            try recorder.start(window: me, crop: rect)
            recording = true
            recordingSeconds = 0
        } catch {
            needsPermission = true
            recordingNote = "Macra needs permission to record the screen"
        }
    }

    func showLastRecording() {
        if let lastRecording { NSWorkspace.shared.activateFileViewerSelecting([lastRecording]) }
        else { NSWorkspace.shared.open(Recorder.folder) }
    }

    // MARK: Frame generation

    /// True while the page that is open belongs to Xbox (the controller settings only mean something there).
    var onXboxPage: Bool { screen == .play && !cardMode && !browserMode && (webView.url?.host ?? "").contains("xbox.com") }

    /// A rectangle that can safely be used as a window frame or capture area: real numbers, not empty.
    static func isUsable(_ r: CGRect) -> Bool {
        !r.isNull && !r.isInfinite && r.origin.x.isFinite && r.origin.y.isFinite
            && r.width.isFinite && r.height.isFinite && r.width >= 1 && r.height >= 1
    }

    /// Starts, moves or stops frame generation to match what is on screen and what the user asked for.
    func evaluate() {
        if cardMode {
            // The picture layer simply covers the play area; it scales and letterboxes by itself.
            guard screen == .play, let window, cardView.window != nil else { return }
            let onScreen = window.convertToScreen(cardView.convert(cardView.bounds, to: nil))
            if AppModel.isUsable(onScreen), overlay.frame != onScreen { overlay.setFrame(onScreen, display: true) }
            if overlay.parent == nil { window.addChildWindow(overlay, ordered: .above) }
            return
        }
        guard screen == .play, generationOn, let window, window.isVisible else { stopGeneration(); return }
        var area = videoRect
        if area == nil && useWholePage { area = CGRect(origin: .zero, size: webView.bounds.size) }
        guard var r = area, r.width >= 320, r.height >= 180 else {
            stopGeneration()
            status = "Waiting for the game to start"
            return
        }
        // Only the part of the video that is actually in view counts. A video scrolled off the page leaves
        // nothing (an "empty" rectangle with no valid position), and then there is nothing to do.
        r = r.intersection(CGRect(origin: .zero, size: webView.bounds.size))
        guard AppModel.isUsable(r), r.width >= 160, r.height >= 90 else {
            stopGeneration()
            status = "Waiting for the game to start"
            return
        }
        r = r.integral
        if !webView.isFlipped { r.origin.y = webView.bounds.height - r.maxY }
        let inWindow = webView.convert(r, to: nil)
        let newCrop = CGRect(x: inWindow.minX, y: window.frame.height - inWindow.maxY, width: inWindow.width, height: inWindow.height).integral
        if source == nil { startGeneration(newCrop) }
        else if newCrop != crop { crop = newCrop; source?.setCrop(newCrop) }
        guard source != nil else { return }
        var shownIn = inWindow
        if fillVideo {
            var whole = CGRect(origin: .zero, size: webView.bounds.size)
            if !webView.isFlipped { whole.origin.y = 0 }
            shownIn = webView.convert(whole, to: nil)
        }
        // If the picture would cover the entire page, leave a thin strip of the page showing at the bottom.
        // A page that is completely covered has its drawing slowed right down by the system (the game
        // picture underneath fades to a few frames a second), even though it is not paused.
        // A solid picture is cheapest to show. But if it covers the page completely, the system tells the
        // page it is hidden and a streaming page then pauses; in that case only, the picture is declared
        // see-through (which costs the system some blending work).
        let whole = webView.convert(webView.bounds, to: nil)
        let coversEverything = shownIn.minY <= whole.minY + 0.5 && shownIn.maxY >= whole.maxY - 0.5
            && shownIn.minX <= whole.minX + 0.5 && shownIn.maxX >= whole.maxX - 0.5
        if !forcedOpacity, coversEverything == pictureIsOpaque { setPictureOpaque(!coversEverything) }
        let onScreen = window.convertToScreen(shownIn)
        if AppModel.isUsable(onScreen), overlay.frame != onScreen { overlay.setFrame(onScreen, display: true) }
        if let bar = theaterBar, bar.isVisible { bar.order(.above, relativeTo: overlay.windowNumber) }
    }

    /// Test switch: whether the picture layer is declared solid (cheap to show, but can make the system
    /// treat a fully covered page as hidden) or see-through (never hides the page, costs blending).
    func setPictureOpaque(_ opaque: Bool) {
        presenter.layer.isOpaque = opaque
        overlay.alphaValue = opaque ? 1 : 0.996
        pictureIsOpaque = opaque
    }
    /// Test switch: stop choosing solid or see-through automatically.
    var forcedOpacity = false

    private func startGeneration(_ newCrop: CGRect) {
        guard let window else { return }
        do {
            let content = try ScreenSource.shareableContent()
            guard let me = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                status = "Could not find Macra's own window to capture"
                return
            }
            let s = ScreenSource(window: me, crop: newCrop)
            s.onError = { [weak self] text in DispatchQueue.main.async { print(text); self?.stopGeneration(); self?.status = "Capture stopped" } }
            s.onAudio = { [frameRecorder] sample in frameRecorder.append(audio: sample) }
            try s.start { [engine] frame, receivedAt, shownAt in engine.submit(frame, receivedAt: receivedAt, shownAt: shownAt) }
            source = s
            crop = newCrop
            needsPermission = false
        } catch {
            needsPermission = true
            status = "Macra needs permission to record the screen"
            return
        }
        stats.reset()
        // With a web page as the source, the browser's video and the screen capture already keep the
        // graphics chip at full speed; an extra load there only competes with the real work (measured:
        // about 52 fps on screen with it, about 60 without). Only the interpolation chip is kept awake.
        engine.reshapeBoost(gpuLoad: 0, inFlight: 1, neural: true)
        engine.setActive(true)
        window.addChildWindow(overlay, ordered: .above)
        running = true
        status = ""
    }

    func stopGeneration() {
        guard !cardMode, source != nil || running else { return }
        source?.stop()
        source = nil
        engine.setActive(false)
        overlay.parent?.removeChildWindow(overlay)
        overlay.orderOut(nil)
        running = false
        fillVideo = false
        status = generationOn ? "" : "Off — original picture"
    }

    private func buildOverlay() {
        // Never becomes active, ignores the mouse and is declared non-opaque: the browser underneath keeps
        // the keyboard, mouse and controller, and is not treated as hidden (so it keeps drawing the video).
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let view = NSView(frame: panel.contentLayoutRect)
        view.wantsLayer = true
        view.layer = presenter.layer
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        // The picture must never count as hiding the page underneath. When the video fills the whole window
        // (full screen on a 16:9 display) a solid layer on top makes the system tell the page it is hidden,
        // and streaming pages pause their video when hidden. So the layer is declared see-through (its
        // pixels are still fully solid) and the window is a hair less than fully opaque.
        presenter.layer.isOpaque = true      // switched to see-through only while it covers the whole page
        // A covered window's content is only refreshed when something visible changes, so a tiny layer is
        // changed on every display refresh to keep the video underneath (and the capture) updating.
        pulse.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        pulse.backgroundColor = NSColor.black.cgColor
        presenter.layer.addSublayer(pulse)
        presenter.layer.addSublayer(hud.layer)
        let link = view.displayLink(target: self, selector: #selector(pulseTick))
        link.add(to: .main, forMode: .common)
        overlay = panel
    }

    @objc private func pulseTick() {
        guard running else { return }
        pulseFlip.toggle()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulse.opacity = pulseFlip ? 0.02 : 0.04
        CATransaction.commit()
    }
}

final class MacraApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    var window: NSWindow!

    /// Saves a picture of Macra's own window (nothing else on screen) to a PNG file.
    static func saveWindowPicture(of window: NSWindow, to path: String) {
        guard let content = try? ScreenSource.shareableContent(),
              let me = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { return }
        let cfg = SCStreamConfiguration()
        cfg.width = Int(window.frame.width * window.backingScaleFactor)
        cfg.height = Int(window.frame.height * window.backingScaleFactor)
        cfg.includeChildWindows = true
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: me), configuration: cfg) { image, _ in
            guard let image, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard VTInterpSession.isSupported else {
            let alert = NSAlert()
            alert.messageText = "Macra cannot run on this Mac"
            alert.informativeText = "It needs macOS 26 or later on Apple silicon."
            alert.runModal()
            exit(1)
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 810),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Macra"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.minSize = NSSize(width: 1100, height: 790)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.contentView = NSHostingView(rootView: RootView().environmentObject(model))
        window.center()
        model.window = window
        buildMenu()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Macra's shortcuts are handled here, before the web page gets the key, so they always work
        // (the page would otherwise swallow some of them, and full screen has no visible buttons).
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [model] event in
            let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if event.keyCode == 53, model.theater { model.toggleTheater(); return nil }            // Escape
            if mods == [.command, .shift], key == "r", model.screen == .play { model.toggleRecording(); model.showTheaterBar(); return nil }
            if mods == [.command, .shift], key == "p" { model.showPerformance.toggle(); return nil }
            if mods == [.command], key == "g", model.screen == .play { model.generationOn.toggle(); return nil }
            if mods == [.command, .control], key == "f", model.screen == .play { model.toggleTheater(); return nil }
            return event
        }
        // In full screen, moving the mouse brings up the small control bar.
        window.acceptsMouseMovedEvents = true
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [model] event in
            if model.theater { model.showTheaterBar() }
            return event
        }
        installHotKey { [model] in model.generationOn.toggle() }

        if flags.contains("--gen-off") { model.generationOn = false }   // test switch
        if let route = ControllerRoute(rawValue: options["--controller"] ?? "") { model.controllerRoute = route }   // test switch
        if flags.contains("--card") { model.chooseCaptureCard() }        // go straight to the capture card
        if let site = options["--browse"] {                                // open the web browser on an address
            model.openBrowser()
            model.address = site
            model.goToAddress()
        }
        if flags.contains("--fullscreen") {                                // test switch: full-screen player after 5 s
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [model] in model.toggleTheater() }
        }
        if let target = options["--open"] {
            if target.hasPrefix("http") || target.hasSuffix(".html") {
                let url = target.hasPrefix("http") ? URL(string: target)! : URL(fileURLWithPath: target)
                model.open(url: url, title: Destination.all.first { target.contains($0.url.host ?? "-") && $0.url.path == url.path }?.title ?? (url.host ?? url.lastPathComponent))
            } else { model.openVideoFile(URL(fileURLWithPath: target)) }
        }
        // --log <file>: every two seconds, append one line describing what Macra is doing (for troubleshooting).
        // Only the site name and first part of the page address are recorded, never the full address.
        if let path = options["--log"] {
            FileManager.default.createFile(atPath: path, contents: nil)
            let started = Date()
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [model] _ in
                let js = "(function(){try{var g=navigator.getGamepads?Array.from(navigator.getGamepads()).filter(Boolean).map(function(p){return p.id}):[];var v=Array.from(document.querySelectorAll('video')).map(function(v){var r=v.getBoundingClientRect();return Math.round(r.width)+'x'+Math.round(r.height)+'@'+v.videoWidth+'x'+v.videoHeight+(v.paused?' paused':' playing')});return 'controllers=['+g.join(' | ')+'] videos=['+v.join(', ')+']'}catch(e){return 'js error '+e}})()"
                func write(_ page: String) {
                    let url = model.webView.url
                    let place = model.screen == .home ? "home" : (model.cardMode ? "capture card" : "\(url?.host ?? "-")/\(url?.pathComponents.dropFirst().first ?? "")")
                    let line = String(format: "%5.0fs  %@  route=%@  extra-frames=%@ running=%@  %.0f->%.0f fps  delay %.0f ms  frame %.1f ms  status=\"%@\"  %@\n",
                                      Date().timeIntervalSince(started), place, model.loadedRoute.rawValue, model.generationOn ? "on" : "off",
                                      model.running ? "yes" : "no", model.fpsIn, model.fpsOut, model.delay, model.frameTime,
                                      model.smoothing.title + (model.status.isEmpty ? "" : " / " + model.status),
                                      page + " changes=[" + model.engine.recentChangeSummary + "]")
                    if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
                }
                if model.screen == .play && !model.cardMode { model.webView.evaluateJavaScript(js) { r, _ in write(r as? String ?? "") } } else { write("") }
            }
        }
        // --control <file>: test hook. Commands written to the file are carried out and the file is removed.
        //   js:<code>   run in the page, result goes to the log     route:console|macra    smoothing:lowLag|smoothest
        //   gen:on|off  fullscreen  home  open:<url>  quit
        if let path = options["--control"] {
            let logPath = options["--log"]
            func note(_ text: String) {
                guard let logPath, let h = FileHandle(forWritingAtPath: logPath) else { return }
                h.seekToEndOfFile(); h.write((text + "\n").data(using: .utf8)!); try? h.close()
            }
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [model] _ in
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
                try? FileManager.default.removeItem(atPath: path)
                for line in text.split(separator: "\n").map(String.init) {
                    let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                    let arg = parts.count > 1 ? parts[1] : ""
                    switch parts[0] {
                    case "js": model.webView.evaluateJavaScript(arg) { r, e in note("RESULT: " + String((r.map { "\($0)" } ?? "error: \(e?.localizedDescription ?? "nil")").prefix(2500))) }
                    case "route": if let r = ControllerRoute(rawValue: arg) { model.controllerRoute = r; model.applyControllerChoice(); note("DONE: route \(arg)") }
                    case "smoothing": if let v = Smoothing(rawValue: arg) { model.smoothing = v; note("DONE: smoothing \(arg)") }
                    case "gen": model.generationOn = (arg == "on"); note("DONE: gen \(arg)")
                    case "perf": model.showPerformance = (arg != "off"); note("DONE: perf \(arg)")
                    case "speed": if let v = Engine.GameSpeed(rawValue: arg) { model.gameSpeed = v; note("DONE: speed \(arg)") }
                    case "autopilot": model.autopilot = (arg != "off"); note("DONE: autopilot \(arg)")
                    case "state": note("STATE: mode=\(model.engine.mode.rawValue) at \(model.engine.processingResolution) detected=\(model.detectedSpeed) speed=\(model.gameSpeed.rawValue) autopilot=\(model.autopilot) [\(model.autopilotNote)] net=[\(model.network)] pad=[\(model.controllerStatus)] cleaner=\(String(format: "%.0f", model.stats.refinedRate))/s")
                    case "opaque": model.forcedOpacity = arg != "auto"; if arg != "auto" { model.setPictureOpaque(arg == "on") }; note("DONE: opaque \(arg)")
                    case "boostload":      // <gpu burst size>x<bursts queued>[n = no neural load], e.g. 512x4, 0x1, 256x2n
                        let p = arg.replacingOccurrences(of: "n", with: "").split(separator: "x").compactMap { Int($0) }
                        if p.count == 2 { model.engine.reshapeBoost(gpuLoad: p[0], inFlight: p[1], neural: !arg.hasSuffix("n")); model.stats.reset(); note("DONE: boostload \(arg)") }
                    case "streamquality": model.higherStreamQuality = (arg == "on"); note("DONE: streamquality \(arg)")
                    case "cleaner": model.cleanerCopy = (arg != "off"); note("DONE: cleaner \(arg)")
                    case "hud": if let v = FrameGenerator.HUDProtection(rawValue: arg) { model.hudProtection = v; note("DONE: hud \(arg)") }
                    case "fill": model.toggleFillVideo(); note("DONE: fill toggled, now \(model.fillVideo)")
                    case "shot": if let w = model.window { MacraApp.saveWindowPicture(of: w, to: arg); note("DONE: shot") }
                    case "browse": model.openBrowser(); model.address = arg; model.goToAddress(); note("DONE: browse")
                    case "fullscreen": model.toggleTheater(); note("DONE: fullscreen toggled")
                    case "record":
                        model.toggleRecording()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            note("DONE: record toggled, recording=\(model.recording) note=\(model.recordingNote) | page sound: \(model.lastAudioTap) | written \(String(format: "%.1f", model.frameRecorder.audioSeconds)) s, peak \(String(format: "%.3f", model.frameRecorder.audioPeak))")
                        }
                    case "home": model.goHome(); note("DONE: home")
                    case "open": if let u = URL(string: arg) { model.open(url: u, title: "My Xbox"); note("DONE: open") }
                    case "quit": NSApp.terminate(nil)
                    default: note("unknown command: " + line)
                    }
                }
            }
        }
        if let seconds = Double(options["--seconds"] ?? "") {
            DispatchQueue.main.asyncAfter(deadline: .now() + min(4, seconds / 3)) { [model] in model.stats.reset() }
            // --shot <file>: save a picture of Macra's own window (nothing else on screen) just before quitting.
            if let shot = options["--shot"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds - 1.5) { [model] in
                    guard let window = model.window, let content = try? ScreenSource.shareableContent(),
                          let me = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { return }
                    let cfg = SCStreamConfiguration()
                    cfg.width = Int(window.frame.width * window.backingScaleFactor)
                    cfg.height = Int(window.frame.height * window.backingScaleFactor)
                    cfg.includeChildWindows = true
                    cfg.showsCursor = false
                    cfg.ignoreShadowsSingleWindow = true
                    SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: me), configuration: cfg) { image, _ in
                        guard let image, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: shot) as CFURL, "public.png" as CFString, 1, nil) else { return }
                        CGImageDestinationAddImage(dest, image, nil)
                        CGImageDestinationFinalize(dest)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [model] in
                print("generation \(model.running ? "running" : "not running"), \(model.smoothing.title), status: \(model.status.isEmpty ? "-" : model.status)")
                print(model.stats.report())
                // What the page sees as its controllers (used to check the controller choice).
                model.webView.evaluateJavaScript("(function(){try{var g=navigator.getGamepads?navigator.getGamepads():null;return 'gamepad support: '+(typeof navigator.getGamepads)+', controllers seen by the page: '+(g?Array.from(g).filter(Boolean).map(function(p){return p.id}).join(' | ')||'none':'n/a')}catch(e){return 'error '+e}})()") { result, error in
                    print("controller route loaded: \(model.loadedRoute.rawValue); \(result as? String ?? String(describing: error))")
                    exit(0)
                }
            }
        }
    }

    func windowDidResize(_ notification: Notification) { model.evaluate() }
    func windowDidChangeScreen(_ notification: Notification) { model.screenChanged() }
    func windowDidExitFullScreen(_ notification: Notification) { if model.theater { model.toggleTheater() } }
    func windowDidEnterFullScreen(_ notification: Notification) { model.showTheaterBar() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Give a recording in progress a moment to be saved properly before quitting.
        guard model.recording else { return .terminateNow }
        model.frameRecorder.stop()
        model.recorder.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { model.goHome() }

    private func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [(String, Selector?, String, NSEvent.ModifierFlags)]) {
            let item = NSMenuItem(), sub = NSMenu(title: title)
            for (t, action, key, mods) in items {
                if t == "-" { sub.addItem(.separator()); continue }
                let i = NSMenuItem(title: t, action: action, keyEquivalent: key)
                i.keyEquivalentModifierMask = mods
                sub.addItem(i)
            }
            item.submenu = sub
            main.addItem(item)
        }
        menu("Macra", [("Hide Macra", #selector(NSApplication.hide(_:)), "h", .command), ("-", nil, "", []),
                       ("Quit Macra", #selector(NSApplication.terminate(_:)), "q", .command)])
        menu("Edit", [("Undo", Selector(("undo:")), "z", .command), ("Redo", Selector(("redo:")), "Z", .command), ("-", nil, "", []),
                      ("Cut", #selector(NSText.cut(_:)), "x", .command), ("Copy", #selector(NSText.copy(_:)), "c", .command),
                      ("Paste", #selector(NSText.paste(_:)), "v", .command), ("Select All", #selector(NSText.selectAll(_:)), "a", .command)])
        menu("View", [("Reload Page", #selector(reloadPage), "r", .command), ("Home", #selector(goHome), "h", [.command, .shift]),
                      ("-", nil, "", []), ("Full Screen Player", #selector(toggleTheater), "f", [.command, .control]),
                      ("Turn Frame Generation On or Off", #selector(toggleGeneration), "g", .command),
                      ("Start or Stop Recording", #selector(toggleRecording), "r", [.command, .shift]),
                      ("Show or Hide Performance Overlay", #selector(togglePerformance), "p", [.command, .shift])])
        NSApp.mainMenu = main
    }

    @objc func reloadPage() { model.reload() }
    @objc func goHome() { model.goHome() }
    @objc func toggleTheater() { model.toggleTheater() }
    @objc func toggleGeneration() { model.generationOn.toggle() }
    @objc func toggleRecording() { model.toggleRecording() }
    @objc func togglePerformance() { model.showPerformance.toggle() }
}
