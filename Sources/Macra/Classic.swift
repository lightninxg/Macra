// The original bare-bones front end: a menu-bar item and a full-screen overlay over another app's window.
// Still used for capturing other apps (for example a capture-card viewer) and for automated test runs.

import AppKit
import QuartzCore
import ScreenCaptureKit
import MacraCore

final class ClassicDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let gpu: GPU
    let stats = Stats()
    let presenter: Presenter
    let engine: Engine
    var source: FrameSource?
    var window: NSWindow!
    let hud = CATextLayer()
    var statusItem: NSStatusItem!
    var status = ""
    var showHUD = true
    var crop16x9 = !flags.contains("--no-crop")
    let windowed = flags.contains("--windowed")
    var menuWindows: [SCWindow] = []
    let pulse = CALayer()
    var pulseLink: CADisplayLink?
    var pulseFlip = false

    override init() {
        do {
            gpu = try GPU()
            presenter = Presenter(gpu: gpu)
            engine = try Engine(gpu: gpu, presenter: presenter, stats: stats,
                                mode: Mode(rawValue: options["--mode"] ?? "predict") ?? .predict,
                                boost: !flags.contains("--no-boost"))
        } catch { print("Macra cannot start: \(error)"); exit(1) }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard VTInterpSession.isSupported else { print("This Mac does not support Apple's frame interpolation (needs macOS 26 on Apple silicon)."); exit(1) }
        buildWindow()
        buildMenu()
        presenter.onShown = { [stats] generated, at, sourceShownAt in stats.shown(generated: generated, at: at, sourceShownAt: sourceShownAt) }
        engine.onStatus = { [weak self] text in DispatchQueue.main.async { self?.status = text; if !text.isEmpty { print(text) } } }
        engine.refreshInterval = 1.0 / Double(max(NSScreen.main?.maximumFramesPerSecond ?? 60, 30))
        // Experiment switch: --boost-load <gpu burst size>x<bursts queued>[n]   (trailing n = no neural load)
        if let spec = options["--boost-load"] {
            let parts = spec.replacingOccurrences(of: "n", with: "").split(separator: "x").compactMap { Int($0) }
            if parts.count == 2 { engine.boostGPULoad = parts[0]; engine.boostInFlight = parts[1] }
            engine.boostNeural = !spec.hasSuffix("n")
        }
        installHotKey { [weak self] in self?.toggleOverlay() }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshHUD() }

        if let path = options["--file"] {
            start(FileSource(url: URL(fileURLWithPath: path), repeatCount: Int(options["--file-repeat"] ?? "2") ?? 2))
        } else if let needle = options["--window"] {
            do {
                let content = try ScreenSource.shareableContent()
                guard let w = ScreenSource.candidateWindows(content).first(where: { ScreenSource.describe($0).localizedCaseInsensitiveContains(needle) }) else {
                    print("no window matching \"\(needle)\". Open windows:")
                    ScreenSource.candidateWindows(content).forEach { print("  " + ScreenSource.describe($0)) }
                    exit(1)
                }
                start(screenSource(ScreenSource(window: w, crop16x9: crop16x9)))
            } catch { print(permissionHelp(error)); exit(1) }
        } else if flags.contains("--display") {
            do {
                let content = try ScreenSource.shareableContent()
                guard let d = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { print("no display"); exit(1) }
                start(screenSource(ScreenSource(display: d, content: content, crop16x9: crop16x9)))
            } catch { print(permissionHelp(error)); exit(1) }
        }
        if let seconds = Double(options["--seconds"] ?? "") {
            // Measure the steady state: forget the first second (model loading, clocks ramping up).
            DispatchQueue.main.asyncAfter(deadline: .now() + min(4, seconds / 3)) { [stats] in stats.reset() }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self else { return }
                print("mode \(self.engine.mode.rawValue), boost \(self.engine.boostEnabled ? "on" : "off"), source \(self.source?.title ?? "none")")
                print(self.stats.report())
                print(String(format: "shortest hand-over to screen: %.1f ms", self.presenter.handoverMs))
                if self.windowed {
                    // Tells whether the system still counts this window as visible (used to check that the
                    // overlay of another Macra covering it does not make it look hidden).
                    print("this window counted as visible by the system: \(self.window.occlusionState.contains(.visible) ? "yes" : "no")")
                }
                exit(0)
            }
        }
    }

    func permissionHelp(_ error: Error) -> String {
        "Screen capture is not available: \(error.localizedDescription)\n"
        + "Allow it in System Settings › Privacy & Security › Screen & System Audio Recording, then start Macra again."
    }

    func screenSource(_ s: ScreenSource) -> ScreenSource {
        s.onError = { [weak self] text in DispatchQueue.main.async { print(text); self?.status = text } }
        return s
    }

    // MARK: Source

    func start(_ newSource: FrameSource) {
        stopSource()
        do {
            try newSource.start { [engine] frame, receivedAt, shownAt in engine.submit(frame, receivedAt: receivedAt, shownAt: shownAt) }
        } catch { print("could not start \(newSource.title): \(error.localizedDescription)"); status = "could not start source"; return }
        source = newSource
        stats.reset()
        engine.setActive(true)
        window.orderFrontRegardless()
        print("source: \(newSource.title)")
    }

    func stopSource() {
        source?.stop()
        source = nil
        engine.setActive(false)
        window?.orderOut(nil)
    }

    func toggleOverlay() {
        guard source != nil else { return }
        if window.isVisible { window.orderOut(nil) } else { window.orderFrontRegardless() }
    }

    // MARK: Window

    func buildWindow() {
        let screen = NSScreen.main!
        if windowed {
            let wh = (options["--window-size"] ?? "960x540").split(separator: "x").compactMap { Double($0) }
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: wh.count == 2 ? wh[0] : 960, height: wh.count == 2 ? wh[1] : 540), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
            window.title = "Macra"
        } else {
            // A panel that never becomes active, ignores the mouse and is declared non-opaque: the game window
            // underneath stays frontmost, keeps getting input, and is not treated as hidden (browsers stop
            // drawing video in windows the system reports as fully covered).
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)   // the menu bar stays reachable
            panel.ignoresMouseEvents = true
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.sharingType = .none    // never capture our own output
            window = panel
        }
        let view = NSView(frame: window.contentLayoutRect)
        view.wantsLayer = true
        view.layer = presenter.layer
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        hud.fontSize = 13
        hud.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        hud.foregroundColor = NSColor.white.cgColor
        hud.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        hud.cornerRadius = 5
        hud.alignmentMode = .center
        hud.contentsScale = screen.backingScaleFactor
        presenter.layer.addSublayer(hud)
        // The system only refreshes the content of a covered window when something visible changes. The
        // overlay covers the game window, so a tiny, practically invisible layer is changed on every
        // display refresh to keep those updates (and with them the capture) flowing at full rate.
        pulse.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        pulse.backgroundColor = NSColor.black.cgColor
        presenter.layer.addSublayer(pulse)
        let link = view.displayLink(target: self, selector: #selector(pulseTick))
        link.add(to: .main, forMode: .common)
        pulseLink = link
        layoutLayers()
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in self?.layoutLayers() }
    }

    func layoutLayers() {
        let size = window.contentLayoutRect.size, scale = window.backingScaleFactor
        presenter.layer.contentsScale = scale
        hud.frame = CGRect(x: 12, y: size.height - 34, width: 560, height: 22)
    }

    @objc func pulseTick() {
        guard source != nil, window.isVisible else { return }
        pulseFlip.toggle()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulse.opacity = pulseFlip ? 0.02 : 0.04
        CATransaction.commit()
    }

    func refreshHUD() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hud.isHidden = !showHUD || source == nil
        hud.string = status.isEmpty ? stats.hudLine(mode: engine.mode, boost: engine.boostEnabled) : status
        CATransaction.commit()
    }

    // MARK: Menu

    func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "Macra"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false, tag: Int = 0, to m: NSMenu) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.state = on ? .on : .off; item.tag = tag
            m.addItem(item)
        }
        add(source.map { "Source: \($0.title)" } ?? "No source — choose a window below", nil, to: menu)
        if source != nil { add("Stop", #selector(stopFromMenu), to: menu) }
        menu.addItem(.separator())
        add("Capture window:", nil, to: menu)
        do {
            let content = try ScreenSource.shareableContent()
            menuWindows = ScreenSource.candidateWindows(content)
            for (i, w) in menuWindows.enumerated() { add("   " + ScreenSource.describe(w), #selector(chooseWindow(_:)), tag: i, to: menu) }
            if menuWindows.isEmpty { add("   (no windows found)", nil, to: menu) }
        } catch {
            add("   Screen recording is not allowed for Macra", nil, to: menu)
            add("   Open Privacy settings…", #selector(openPrivacy), to: menu)
        }
        menu.addItem(.separator())
        for (i, m) in Mode.allCases.enumerated() { add(m.menuTitle, #selector(chooseMode(_:)), on: engine.mode == m, tag: i, to: menu) }
        menu.addItem(.separator())
        add("Boost (faster, uses more battery)", #selector(toggleBoost), on: engine.boostEnabled, to: menu)
        add("Crop to centred 16:9", #selector(toggleCrop), on: crop16x9, to: menu)
        add("Show statistics", #selector(toggleHUD), on: showHUD, to: menu)
        add("Show / hide overlay   ⌃⌥⌘M", #selector(toggleOverlayFromMenu), to: menu)
        menu.addItem(.separator())
        add("Quit Macra", #selector(quit), to: menu)
    }

    @objc func chooseWindow(_ item: NSMenuItem) {
        guard menuWindows.indices.contains(item.tag) else { return }
        start(screenSource(ScreenSource(window: menuWindows[item.tag], crop16x9: crop16x9)))
    }
    @objc func chooseMode(_ item: NSMenuItem) { engine.mode = Mode.allCases[item.tag]; stats.reset() }
    @objc func toggleBoost() { engine.boostEnabled.toggle() }
    @objc func toggleCrop() { crop16x9.toggle() }
    @objc func toggleHUD() { showHUD.toggle(); refreshHUD() }
    @objc func toggleOverlayFromMenu() { toggleOverlay() }
    @objc func stopFromMenu() { stopSource() }
    @objc func openPrivacy() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
    @objc func quit() { stopSource(); NSApp.terminate(nil) }
}
