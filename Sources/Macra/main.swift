// Macra: frame generation for a game stream.
//
//   Macra                      the app: a launcher with Xbox Cloud Gaming and Remote Play built in
//   Macra --open <url|file>    the app, going straight to a web address or a video file
//
// Bare-bones mode (menu-bar item + full-screen overlay over another app's window; also used for tests):
//   Macra --window "Safari"    capture the first window whose app or title contains the text
//   Macra --display            capture the whole main display
//   Macra --file clip.mp4      play a 60 fps video as if it were a 30 fps game stream
// Options: --mode off|predict|fast|guided|tiles   --no-boost   --no-crop   --windowed   --seconds n (run, report, quit)

import AppKit
import Carbon.HIToolbox
import QuartzCore
import ScreenCaptureKit
import MacraCore

// ---------------------------------------------------------------- command line

var options: [String: String] = [:]
var flags: Set<String> = []
do {
    let valueOptions: Set<String> = ["--window", "--file", "--mode", "--seconds", "--file-repeat", "--boost-load", "--window-size", "--open", "--shot", "--controller", "--log", "--control", "--browse"]
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        if valueOptions.contains(a) { options[a] = it.next() ?? "" } else { flags.insert(a) }
    }
}

// ---------------------------------------------------------------- global hot key (Control-Option-Command-M)

var hotKeyAction: (() -> Void)?
var hotKeyRef: EventHotKeyRef?
func installHotKey(_ action: @escaping () -> Void) {
    hotKeyAction = action
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in hotKeyAction?(); return noErr }, 1, &spec, nil, nil)
    RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey | cmdKey),
                        EventHotKeyID(signature: OSType(0x4D41_4352), id: 1), GetApplicationEventTarget(), 0, &hotKeyRef)
}

// ---------------------------------------------------------------- app

// ---------------------------------------------------------------- launch

let app = NSApplication.shared
let classic = options["--window"] != nil || options["--file"] != nil || flags.contains("--display")
let delegate: NSApplicationDelegate = classic ? ClassicDelegate() : MacraApp()
app.delegate = delegate
app.setActivationPolicy(classic && !flags.contains("--windowed") ? .accessory : .regular)
app.run()
