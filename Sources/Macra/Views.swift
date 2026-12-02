// The interface: one window with the player top-left, settings down the right side and a status strip
// along the bottom. Neon sunset-over-the-ocean look (original artwork drawn in code: no game logos or art).

import SwiftUI
import WebKit

enum Theme {
    static let night = Color(red: 0.07, green: 0.03, blue: 0.20)
    static let violet = Color(red: 0.33, green: 0.10, blue: 0.55)
    static let pink = Color(red: 1.00, green: 0.18, blue: 0.58)
    static let orange = Color(red: 1.00, green: 0.50, blue: 0.26)
    static let gold = Color(red: 1.00, green: 0.80, blue: 0.42)
    static let cyan = Color(red: 0.20, green: 0.90, blue: 0.98)
    static let sky = LinearGradient(stops: [.init(color: night, location: 0), .init(color: violet, location: 0.38),
                                            .init(color: pink, location: 0.68), .init(color: orange, location: 0.86),
                                            .init(color: gold, location: 1)], startPoint: .top, endPoint: .bottom)
    static let neon = LinearGradient(colors: [pink, cyan], startPoint: .leading, endPoint: .trailing)
    static let panel = LinearGradient(colors: [night, Color(red: 0.16, green: 0.05, blue: 0.33)], startPoint: .top, endPoint: .bottom)
}

// MARK: Artwork

/// A sun with the lower half cut into stripes.
struct StripedSun: Shape {
    func path(in r: CGRect) -> Path {
        var bars = Path()
        bars.addRect(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.52))
        var y = r.minY + r.height * 0.52
        var bar = r.height * 0.075, gap = r.height * 0.018
        while y < r.maxY {
            y += gap
            bars.addRect(CGRect(x: r.minX, y: y, width: r.width, height: bar))
            y += bar
            bar *= 0.80; gap *= 1.45
        }
        return Path(ellipseIn: r).intersection(bars)
    }
}

/// A palm tree silhouette.
struct Palm: Shape {
    var lean: CGFloat = 1
    func path(in r: CGRect) -> Path {
        var p = Path()
        let base = CGPoint(x: r.midX + lean * r.width * 0.10, y: r.maxY)
        let top = CGPoint(x: r.midX - lean * r.width * 0.06, y: r.minY + r.height * 0.30)
        let bend = CGPoint(x: r.midX + lean * r.width * 0.16, y: r.minY + r.height * 0.70)
        let half = r.width * 0.022
        p.move(to: CGPoint(x: base.x - half * 1.6, y: base.y))
        p.addQuadCurve(to: CGPoint(x: top.x - half * 0.7, y: top.y), control: CGPoint(x: bend.x - half, y: bend.y))
        p.addLine(to: CGPoint(x: top.x + half * 0.7, y: top.y))
        p.addQuadCurve(to: CGPoint(x: base.x + half * 1.6, y: base.y), control: CGPoint(x: bend.x + half, y: bend.y))
        p.closeSubpath()
        let length = r.width * 0.46
        for degrees in [-172.0, -148, -120, -95, -70, -42, -15, 12] {
            let a = degrees * .pi / 180
            let dir = CGPoint(x: cos(a), y: sin(a))
            let droop = length * (0.30 + 0.25 * abs(dir.x))
            let tip = CGPoint(x: top.x + dir.x * length, y: top.y + dir.y * length * 0.55 + droop)
            let outer = CGPoint(x: top.x + dir.x * length * 0.55, y: top.y + dir.y * length * 0.75 - length * 0.10)
            let inner = CGPoint(x: outer.x, y: outer.y + length * 0.16)
            p.move(to: top)
            p.addQuadCurve(to: tip, control: outer)
            p.addQuadCurve(to: top, control: inner)
        }
        return p
    }
}

struct SunsetBackground: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Theme.sky
                StripedSun()
                    .fill(LinearGradient(colors: [Theme.gold, Theme.orange, Theme.pink], startPoint: .top, endPoint: .bottom))
                    .frame(width: h * 0.62, height: h * 0.62)
                    .position(x: w * 0.5, y: h * 0.66)
                    .shadow(color: Theme.orange.opacity(0.6), radius: 40)
                // The sea, with the sun's glow on it.
                LinearGradient(colors: [Theme.violet.opacity(0.95), Theme.night], startPoint: .top, endPoint: .bottom)
                    .frame(height: h * 0.16)
                    .overlay(LinearGradient(colors: [.clear, Theme.pink.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing))
                    .position(x: w * 0.5, y: h * 0.92)
                Palm(lean: 1).fill(Theme.night).frame(width: h * 0.50, height: h * 0.78).position(x: w * 0.07, y: h * 0.63)
                Palm(lean: 0.6).fill(Theme.night).frame(width: h * 0.34, height: h * 0.56).position(x: w * 0.20, y: h * 0.74)
                Palm(lean: -1).fill(Theme.night).frame(width: h * 0.52, height: h * 0.82).position(x: w * 0.93, y: h * 0.61)
                Palm(lean: -0.5).fill(Theme.night).frame(width: h * 0.32, height: h * 0.52).position(x: w * 0.80, y: h * 0.76)
                LinearGradient(colors: [Theme.night.opacity(0.55), .clear, Theme.night.opacity(0.35)], startPoint: .top, endPoint: .bottom)
            }
        }
        .clipped()
    }
}

// MARK: Small controls

struct NeonCard: ViewModifier {
    var hover: Bool
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.night.opacity(hover ? 0.82 : 0.64)))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.neon, lineWidth: hover ? 2.5 : 1.5))
            .shadow(color: Theme.pink.opacity(hover ? 0.75 : 0.35), radius: hover ? 20 : 9)
            .scaleEffect(hover ? 1.03 : 1)
            .animation(.easeOut(duration: 0.15), value: hover)
    }
}

struct Tile: View {
    let symbol: String, title: String, subtitle: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            VStack(spacing: 9) {
                Image(systemName: symbol).font(.system(size: 36, weight: .semibold)).foregroundStyle(Theme.neon)
                Text(title).font(.system(size: 16, weight: .heavy, design: .rounded)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                Text(subtitle).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity).frame(height: 150)
            .modifier(NeonCard(hover: hover))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// A two-way switch in the app's style.
struct TwoWayPicker<Choice: Identifiable & Equatable>: View {
    @Binding var selection: Choice
    let choices: [Choice]
    let title: (Choice) -> String
    var body: some View {
        HStack(spacing: 0) {
            ForEach(choices) { choice in
                Button { selection = choice } label: {
                    Text(title(choice))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(selection == choice ? Theme.night : .white.opacity(0.85))
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(Capsule().fill(selection == choice ? AnyShapeStyle(Theme.neon) : AnyShapeStyle(Color.clear)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.45)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
    }
}

/// A two-way switch between "Low lag" and "Smoothest".
struct SmoothingPicker: View {
    @Binding var selection: Smoothing
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Smoothing.allCases) { choice in
                Button { selection = choice } label: {
                    Text(choice.title)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(selection == choice ? Theme.night : .white.opacity(0.85))
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(Capsule().fill(selection == choice ? AnyShapeStyle(Theme.neon) : AnyShapeStyle(Color.clear)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.45)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
    }
}

struct PillButton: View {
    let symbol: String, label: String?
    var prominent = false
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: prominent ? 15 : 13, weight: .bold))
                if let label { Text(label).font(.system(size: prominent ? 15 : 13, weight: .bold, design: .rounded)) }
            }
            .foregroundStyle(prominent ? Theme.night : .white)
            .padding(.horizontal, prominent ? 18 : 12).padding(.vertical, prominent ? 11 : 7)
            .background(Capsule().fill(prominent ? AnyShapeStyle(Theme.neon) : AnyShapeStyle(Color.white.opacity(0.13))))
            .shadow(color: prominent ? Theme.pink.opacity(0.6) : .clear, radius: 10)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// A titled block in the side panel.
struct PanelSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .heavy, design: .rounded)).kerning(1.5)
                .foregroundStyle(Theme.neon)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.30)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
    }
}

struct SwitchRow: View {
    let title: String
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title).font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).tint(Theme.pink)
    }
}

struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.62))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 12.5, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.9))
            Slider(value: $value, in: range).tint(Theme.pink).controlSize(.small)
        }
    }
}

// MARK: Player area

/// Shown in the player before anything is playing: where do you want to play?
struct SourceChooser: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ZStack {
            SunsetBackground()
            VStack(spacing: 0) {
                Spacer(minLength: 12)
                Text("MACRA")
                    .font(.system(size: 70, weight: .black, design: .rounded)).italic()
                    .kerning(5)
                    .foregroundStyle(LinearGradient(colors: [Theme.cyan, .white, Theme.pink], startPoint: .top, endPoint: .bottom))
                    .shadow(color: Theme.pink, radius: 16).shadow(color: Theme.pink.opacity(0.6), radius: 36)
                Text("Smoother Xbox streaming on your Mac")
                    .font(.system(size: 17, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.92))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 172, maximum: 196), spacing: 14)], spacing: 14) {
                    ForEach(Destination.all) { d in
                        Tile(symbol: d.symbol, title: d.title, subtitle: d.subtitle) { model.open(d) }
                    }
                    Tile(symbol: "cable.connector", title: "Capture card", subtitle: "Console plugged in by HDMI. The lowest-lag way to play") { model.chooseCaptureCard() }
                    Tile(symbol: "globe", title: "Browser", subtitle: "Any website with video, such as YouTube") { model.openBrowser() }
                    Tile(symbol: "play.rectangle.fill", title: "Video file", subtitle: "Try Macra on a video without a console") { model.chooseVideoFile() }
                }
                .frame(maxWidth: 1040)
                .padding(.top, 30)
                if !model.homeMessage.isEmpty {
                    Text(model.homeMessage)
                        .font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.pink.opacity(0.88)))
                        .padding(.top, 16).padding(.horizontal, 40)
                }
                Spacer(minLength: 12)
            }
            .padding(.horizontal, 20)
        }
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// The empty area that the capture card's picture is placed over.
struct CardArea: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct PlayerArea: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if model.screen == .home { SourceChooser() }
            else if model.cardMode { CardArea(view: model.cardView) }
            else { WebViewHost(webView: model.webView) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black, ignoresSafeAreaEdges: [])   // must not spill up over the title strip
        .clipped()
    }
}

// MARK: Panels

/// Address bar for the web browser: back, forward, where you are, and a button to enlarge the video.
struct BrowserBar: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 8) {
            PillButton(symbol: "chevron.left", label: nil, help: "Back") { model.goBack() }
            PillButton(symbol: "chevron.right", label: nil, help: "Forward") { model.goForward() }
            TextField("Type a website or search", text: $model.address)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.45)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                .onSubmit { model.goToAddress() }
            PillButton(symbol: model.fillVideo ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       label: model.fillVideo ? "Show page" : "Fill player",
                       help: "Enlarge the video over the whole player, hiding the rest of the page (needs extra frames on and a video playing)") { model.toggleFillVideo() }
                .disabled(!model.running).opacity(model.running ? 1 : 0.45)
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(Theme.night, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1) }
    }
}

struct TitleStrip: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 8) {
            Text("MACRA").font(.system(size: 14, weight: .black, design: .rounded)).italic().kerning(2).foregroundStyle(Theme.neon)
            if model.screen == .play {
                Text("·").foregroundStyle(.white.opacity(0.5))
                Text(model.destination).font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(.white).lineLimit(1)
                if model.pageLoading { ProgressView().controlSize(.small) }
            }
            Spacer()
        }
        .padding(.leading, 82).padding(.trailing, 12)   // room for the window's close/minimise/zoom buttons
        .frame(height: 32)
        .background(Theme.night)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.neon).frame(height: 2) }
    }
}

/// A row of small choices in the app's style (used for game speed and colour temperature).
struct ChoiceRow<Value: Hashable>: View {
    @Binding var selection: Value
    let choices: [(Value, String)]
    var body: some View {
        HStack(spacing: 0) {
            ForEach(choices, id: \.0) { value, title in
                Button { selection = value } label: {
                    Text(title)
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .foregroundStyle(selection == value ? Theme.night : .white.opacity(0.85))
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                        .background(Capsule().fill(selection == value ? AnyShapeStyle(Theme.neon) : AnyShapeStyle(Color.clear)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.45)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
    }
}

struct RowTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 12.5, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.9))
    }
}

struct SidePanel: View {
    @EnvironmentObject var model: AppModel
    private var speedNote: String {
        switch model.gameSpeed {
        case .auto:
            if !model.running { return "Macra works out whether the game runs at 30 or 60 by itself." }
            return model.detectedSpeed == 0 ? "Working it out…" : "Looks like a \(model.detectedSpeed) fps game."
        case .thirty: return "Treats the game as 30 fps and always fills in between."
        case .sixty: return "Treats the game as 60 fps. Nothing is added on a 60 Hz screen."
        }
    }
    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                PanelSection(title: "Extra frames") {
                    SwitchRow(title: "Extra frames", isOn: $model.generationOn)
                    SmoothingPicker(selection: $model.smoothing)
                    Caption(model.smoothing.detail)
                    Divider().overlay(Color.white.opacity(0.15))
                    RowTitle("Game speed")
                    ChoiceRow(selection: $model.gameSpeed, choices: [(.auto, "Auto"), (.thirty, "30"), (.sixty, "60")])
                    Caption(speedNote)
                    Divider().overlay(Color.white.opacity(0.15))
                    SwitchRow(title: "AutoPilot", isOn: $model.autopilot)
                    Caption(model.autopilot && model.running && !model.autopilotNote.isEmpty
                            ? "Now: \(model.autopilotNote)."
                            : "Lowers the quality of extra frames when the Mac is hot or can't keep up, and raises it again when it can.")
                    SwitchRow(title: "Performance boost", isOn: $model.boost)
                    Caption("Keeps extra frames on time. Uses more battery, so plug in.")
                    SwitchRow(title: "Performance overlay", isOn: $model.showPerformance)
                    Caption("Shows frame rates, frame times, processor, graphics, memory and delay on the picture.")
                }
                PanelSection(title: "Controller") {
                    let cloud = model.screen == .play && !model.cardMode && !model.onConsolePage
                    TwoWayPicker(selection: $model.controllerRoute, choices: ControllerRoute.allCases) { $0.title }
                        .disabled(cloud || model.cardMode).opacity(cloud || model.cardMode ? 0.45 : 1)
                    if model.browserMode || (model.screen == .play && !model.cardMode && !model.onXboxPage) {
                        Caption("Not used for websites or video files.")
                    } else if model.cardMode {
                        Caption("With a capture card the controller is always connected to the console.")
                    } else if cloud {
                        Caption("Cloud Gaming has no console of yours, so the controller goes through Macra: connect it to this Mac.")
                    } else {
                        Caption(model.controllerRoute.detail)
                        if model.onConsolePage && model.loadedRoute != model.controllerRoute {
                            Button("Reload page to apply") { model.applyControllerChoice() }
                                .buttonStyle(.plain)
                                .font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Theme.cyan)
                        }
                    }
                    if !model.controllerStatus.isEmpty {
                        Caption("On this Mac: " + model.controllerStatus)
                    } else if model.controllerRoute == .console && (model.screen == .home || model.onConsolePage) {
                        Caption("Battery level can't be read while the controller is paired to the console.")
                    }
                }
                if !model.network.isEmpty {
                    PanelSection(title: "Connection") { Caption(model.network) }
                }
                PanelSection(title: "Stream quality") {
                    SwitchRow(title: "Higher stream quality", isOn: $model.higherStreamQuality)
                    Caption("Experimental. Asks Xbox to send more data per second, which is what most reduces blockiness. Needs a fast, steady connection.")
                    if model.screen == .play && !model.cardMode && !model.browserMode && model.loadedStreamQuality != model.higherStreamQuality {
                        Button("Reload page to apply") { model.applyControllerChoice() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Theme.cyan)
                    }
                    SwitchRow(title: "Use the cleaner copy", isOn: $model.cleanerCopy)
                    Caption("A stream sends each game frame twice, and the second copy is the cleaner one. Macra uses it wherever it can.")
                }
                PanelSection(title: "Picture") {
                    SliderRow(title: "Sharpness", value: $model.sharpness, range: 0...1.5)
                    Caption("Gentle by design: strong sharpening makes a stream's compression marks stand out.")
                    SliderRow(title: "Brightness", value: $model.brightness, range: -0.15...0.15)
                    SliderRow(title: "Contrast", value: $model.contrast, range: 0.7...1.3)
                    SliderRow(title: "Colour", value: $model.colour, range: 0...2)
                    SliderRow(title: "Vibrance", value: $model.vibrance, range: -0.5...1)
                    SliderRow(title: "Gamma", value: $model.gamma, range: 0.7...1.4)
                    RowTitle("HUD protection")
                    ChoiceRow(selection: $model.hudProtection, choices: [(.off, "Off"), (.conservative, "Low"), (.balanced, "Medium"), (.aggressive, "High")])
                    Caption("Keeps still things such as the minimap, health bar and text exactly as the game drew them. Higher also protects areas that only look still.")
                    RowTitle("Colour temperature")
                    ChoiceRow(selection: $model.temperature, choices: [(-1.0, "Cool"), (0.0, "Neutral"), (1.0, "Warm")])
                    HStack {
                        Caption("Works while extra frames are on, or with a capture card.")
                        Spacer(minLength: 6)
                        Button("Reset") { model.resetPicture() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(model.pictureIsDefault ? .white.opacity(0.35) : Theme.cyan)
                            .disabled(model.pictureIsDefault)
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 292)
        .background(Theme.panel, ignoresSafeAreaEdges: [])
        .overlay(alignment: .leading) { Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1) }
    }
}

struct StatTile: View {
    let label: String, value: String, unit: String
    var body: some View {
        VStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: 24, weight: .heavy, design: .rounded)).monospacedDigit().foregroundStyle(.white)
                Text(unit).font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(.white.opacity(0.6))
            }
            Text(label.uppercased()).font(.system(size: 9.5, weight: .heavy, design: .rounded)).kerning(1).foregroundStyle(Theme.cyan.opacity(0.9))
        }
        .frame(width: 92, height: 58)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.32)))
    }
}

struct StatusLine: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 7) {
            if model.screen == .home {
                Text("Choose where to play").foregroundStyle(.white.opacity(0.75))
            } else if model.running {
                Circle().fill(Theme.cyan).frame(width: 8, height: 8).shadow(color: Theme.cyan, radius: 4)
                if model.cardMode {
                    Text(model.generationOn ? "Extra frames on" : "Original picture")
                    if !model.cardDetail.isEmpty { Text("· " + model.cardDetail).foregroundStyle(.white.opacity(0.65)) }
                } else { Text("Extra frames on") }
            } else if model.needsPermission {
                Text("Macra needs permission to record the screen")
                Button("Open Settings") { model.openPrivacySettings() }.buttonStyle(.link)
            } else if !model.generationOn {
                Text("Off — original picture").foregroundStyle(.white.opacity(0.75))
            } else {
                Text(model.status.isEmpty ? "Waiting for the game to start" : model.status).foregroundStyle(.white.opacity(0.85))
                if !model.useWholePage {
                    Button("Start anyway") { model.useWholePage = true }.buttonStyle(.link)
                        .help("Use the whole page if Macra does not notice the game by itself")
                }
            }
        }
        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
        .foregroundStyle(.white)
        .lineLimit(1)
    }
}

/// The record button: a red dot when idle, a running clock while recording.
struct RecordButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Button { model.toggleRecording() } label: {
            HStack(spacing: 7) {
                if model.recording {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white).frame(width: 12, height: 12)
                    Text(String(format: "%d:%02d", model.recordingSeconds / 60, model.recordingSeconds % 60)).monospacedDigit()
                } else {
                    Circle().fill(Color.red).frame(width: 13, height: 13)
                    Text("Record")
                }
            }
            .font(.system(size: 15, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(Capsule().fill(model.recording ? Color.red.opacity(0.85) : Color.white.opacity(0.13)))
            .overlay(Capsule().strokeBorder(Color.red.opacity(model.recording ? 0 : 0.7), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .help(model.recording ? "Stop and save the recording" : "Record the game with its sound to a video file (Shift-Command-R)")
    }
}

struct BottomPanel: View {
    @EnvironmentObject var model: AppModel
    private func number(_ v: Double) -> String { model.running ? String(format: "%.0f", v) : "–" }
    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    PillButton(symbol: "house.fill", label: "Home", help: "Back to the start screen (ends the stream)") { model.goHome() }
                        .disabled(model.screen == .home).opacity(model.screen == .home ? 0.4 : 1)
                    if model.screen == .play && !model.cardMode {
                        PillButton(symbol: "arrow.clockwise", label: nil, help: "Reload the page") { model.reload() }
                    }
                }
                StatusLine()
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                StatTile(label: "Game", value: number(model.fpsIn), unit: "fps")
                StatTile(label: "On screen", value: number(model.fpsOut), unit: "fps")
                StatTile(label: "Added delay", value: number(model.delay), unit: "ms")
                    .help("Time from a frame arriving to Macra showing it")
                StatTile(label: "Frame time", value: model.running && model.frameTime > 0 ? String(format: "%.0f", model.frameTime) : "–", unit: "ms")
                    .help("How long Macra takes to make each extra frame")
            }
            Spacer(minLength: 8)
            VStack(spacing: 5) {
                RecordButton().disabled(model.screen == .home).opacity(model.screen == .home ? 0.45 : 1)
                if !model.recordingNote.isEmpty && !model.recording {
                    Button(model.recordingNote) { model.showLastRecording() }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded)).foregroundStyle(Theme.cyan)
                        .help("Show the recording in Finder")
                }
            }
            PillButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Full screen", prominent: true,
                       help: "Fill the screen with the player (Escape to come back)") { model.toggleTheater() }
                .disabled(model.screen == .home).opacity(model.screen == .home ? 0.45 : 1)
        }
        .padding(.horizontal, 16)
        .frame(height: 96)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1) }
    }
}

/// The small control bar shown in full screen when the mouse moves: record, the live numbers, and the way out.
struct TheaterBar: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 12) {
            RecordButton()
            if model.running {
                Text(String(format: "%.0f → %.0f fps · %.0f ms", model.fpsIn, model.fpsOut, model.delay))
                    .font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(.white)
            } else {
                StatusLine()
            }
            PillButton(symbol: "arrow.down.right.and.arrow.up.left", label: "Exit full screen",
                       help: "Back to the window with settings (Escape)") { model.toggleTheater() }
        }
        .fixedSize()      // never squeeze the labels
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Capsule().fill(Theme.night.opacity(0.88)))
        .overlay(Capsule().strokeBorder(Theme.neon, lineWidth: 1.5))
        .shadow(color: .black.opacity(0.5), radius: 12)
        .padding(14)      // room for the shadow inside the panel
        .preferredColorScheme(.dark)
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            if !model.theater { TitleStrip() }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !model.theater && model.browserMode && model.screen == .play { BrowserBar() }
                    PlayerArea()
                    if !model.theater { BottomPanel() }
                }
                if !model.theater { SidePanel() }
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
        .frame(minWidth: 1100, minHeight: 790)
        .preferredColorScheme(.dark)
    }
}
