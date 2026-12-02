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

final class AppModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    enum Screen { case home, play }
    @Published var screen: Screen = .home
    @Published var destination = ""
    @Published var generationOn = true { didSet { defaults.set(generationOn, forKey: "generationOn"); applyMode(); evaluate() } }
    @Published var smoothing: Smoothing = .lowLag {
        didSet { applyMode(); stats.reset(); defaults.set(smoothing.rawValue, forKey: "smoothing") }
    }
    @Published var boost = true { didSet { engine.boostEnabled = boost; defaults.set(boost, forKey: "boost") } }
    /// The game runs at 30 frames a second (GTA 6 does): never count more than 30 real frames.
    @Published var gameIs30 = true { didSet { engine.lockTo30 = gameIs30; stats.reset(); defaults.set(gameIs30, forKey: "gameIs30") } }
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
    /// True while the picture comes from a capture card rather than the built-in browser.
    @Published var cardMode = false
    @Published var cardDetail = ""
    @Published var homeMessage = ""
    @Published var recording = false
    @Published var recordingSeconds = 0
    /// Shown in the bottom strip after a recording ends: where it was saved, or what went wrong.
    @Published var recordingNote = ""
    @Published var lastRecording: URL?
    let recorder = Recorder()             // records the screen: used when Macra is not drawing the picture
    let frameRecorder = FrameRecorder()   // records Macra's own frames: used whenever it is (much lighter)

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
            gameIs30 = defaults.object(forKey: "gameIs30") as? Bool ?? true
            controllerRoute = ControllerRoute(rawValue: defaults.string(forKey: "controllerRoute") ?? "") ?? .macra
            if let saved = defaults.array(forKey: "picture") as? [Double], saved.count == 4 {
                sharpness = saved[0]; brightness = saved[1]; contrast = saved[2]; colour = saved[3]
            }
        } catch { print("Macra cannot start: \(error)"); exit(1) }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        presenter.onShown = { [stats] generated, at, sourceShownAt in stats.shown(generated: generated, at: at, sourceShownAt: sourceShownAt) }
        presenter.onPresent = { [frameRecorder] frame, at in frameRecorder.append(frame: frame, at: at) }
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

    func open(url: URL, title: String) {
        destination = title
        screen = .play
        videoRect = nil
        currentURL = url
        prepareController(for: url)
        if url.isFileURL { webView.loadFileURL(url, allowingReadAccessTo: URL(fileURLWithPath: "/")) }
        else { webView.load(URLRequest(url: url)) }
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
        presenter.picture = p
        defaults.set([sharpness, brightness, contrast, colour], forKey: "picture")
    }

    var pictureIsDefault: Bool { sharpness == 0 && brightness == 0 && contrast == 1 && colour == 1 }
    func resetPicture() { sharpness = 0; brightness = 0; contrast = 1; colour = 1 }

    /// A capture card always shows its picture; with extra frames off it is passed straight through.
    private func applyMode() { engine.mode = (cardMode && !generationOn) ? .off : smoothing.mode }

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
        screen = .home
    }

    func reload() { if !cardMode { webView.reload() } }

    /// Full screen with the control bar hidden. Escape brings the bar back.
    func toggleTheater() {
        theater.toggle()
        if let window, window.styleMask.contains(.fullScreen) != theater { window.toggleFullScreen(nil) }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    // MARK: Web view

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { pageLoading = true }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pageLoading = false }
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
        guard screen == .play else { return }
        let figures = stats.snapshot()
        fpsIn = figures.fpsIn; fpsOut = figures.fpsOut; delay = figures.delay; frameTime = figures.generate
        if recording {
            recordingSeconds = Int(Date().timeIntervalSince(frameRecorder.startedAt ?? recorder.startedAt ?? Date()))
            if recorder.isRecording, let rect = pictureRectInWindow() { recorder.setCrop(rect) }
        }
        if cardMode { evaluate(); return }
        // Xbox moves between Cloud Gaming and Remote Play without loading a new page; keep up with it.
        if let url = webView.url, (url.host ?? "").contains("xbox.com") { onConsolePage = AppModel.isConsolePage(url) }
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
        let inWindow = view.convert(r.integral, to: nil)
        return CGRect(x: inWindow.minX, y: window.frame.height - inWindow.maxY, width: inWindow.width, height: inWindow.height).integral
    }

    func toggleRecording() {
        if recording {
            if frameRecorder.isRecording { frameRecorder.stop() } else { recorder.stop() }
            return
        }
        guard screen == .play else { return }
        recordingNote = ""
        let finished: (URL?, String?) -> Void = { [weak self] file, problem in
            guard let self else { return }
            self.recording = false
            self.lastRecording = file
            self.recordingNote = problem ?? "Saved to Movies › Macra"
        }
        if running {
            // Macra is drawing the picture: record its own frames (no second screen capture, so no slowdown).
            do {
                frameRecorder.onFinish = finished
                try frameRecorder.start()
                recording = true
                recordingSeconds = 0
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

    /// Starts, moves or stops frame generation to match what is on screen and what the user asked for.
    func evaluate() {
        if cardMode {
            // The picture layer simply covers the play area; it scales and letterboxes by itself.
            guard screen == .play, let window, cardView.window != nil else { return }
            let onScreen = window.convertToScreen(cardView.convert(cardView.bounds, to: nil))
            if overlay.frame != onScreen { overlay.setFrame(onScreen, display: true) }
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
        r = r.intersection(CGRect(origin: .zero, size: webView.bounds.size)).integral
        if !webView.isFlipped { r.origin.y = webView.bounds.height - r.maxY }
        let inWindow = webView.convert(r, to: nil)
        let newCrop = CGRect(x: inWindow.minX, y: window.frame.height - inWindow.maxY, width: inWindow.width, height: inWindow.height).integral
        if source == nil { startGeneration(newCrop) }
        else if newCrop != crop { crop = newCrop; source?.setCrop(newCrop) }
        guard source != nil else { return }
        let onScreen = window.convertToScreen(inWindow)
        if overlay.frame != onScreen { overlay.setFrame(onScreen, display: true) }
    }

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
        // A covered window's content is only refreshed when something visible changes, so a tiny layer is
        // changed on every display refresh to keep the video underneath (and the capture) updating.
        pulse.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        pulse.backgroundColor = NSColor.black.cgColor
        presenter.layer.addSublayer(pulse)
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

        // Escape leaves the bar-less full-screen view.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [model] event in
            if event.keyCode == 53, model.theater { model.toggleTheater(); return nil }
            return event
        }
        installHotKey { [model] in model.generationOn.toggle() }

        if flags.contains("--gen-off") { model.generationOn = false }   // test switch
        if let route = ControllerRoute(rawValue: options["--controller"] ?? "") { model.controllerRoute = route }   // test switch
        if flags.contains("--card") { model.chooseCaptureCard() }        // go straight to the capture card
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
                    case "fullscreen": model.toggleTheater(); note("DONE: fullscreen toggled")
                    case "record": model.toggleRecording(); note("DONE: record toggled, recording=\(model.recording) note=\(model.recordingNote)")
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
    func windowDidExitFullScreen(_ notification: Notification) { if model.theater { model.theater = false } }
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
                      ("Start or Stop Recording", #selector(toggleRecording), "r", [.command, .shift])])
        NSApp.mainMenu = main
    }

    @objc func reloadPage() { model.reload() }
    @objc func goHome() { model.goHome() }
    @objc func toggleTheater() { model.toggleTheater() }
    @objc func toggleGeneration() { model.generationOn.toggle() }
    @objc func toggleRecording() { model.toggleRecording() }
}
