// AutoPilot's decision-making: keeps the output steady by lowering the cost of extra frames when the Mac
// cannot meet its deadlines, and restoring quality once it has had room to spare for a good while.

import Foundation

final class AdaptiveController {
    /// One second's worth of measurements.
    struct Input {
        var frameHigh = 0.0         // ms: the slowest 5% of extra frames (time waited, end to end)
        var gpuHigh = 0.0           // ms: the slowest 5% in pure graphics-chip time
        var lateOrDropped = 0.0     // per second: frames shown late plus extra frames dropped
        var budget = 16.7           // ms available per frame (one display refresh)
        var samples = 0             // how many frame times the figures are based on
        var thermal = ProcessInfo.ThermalState.nominal
        var lowPower = false
        var memoryPressure = 1      // 1 normal, 2 warning, 4 critical
    }

    /// How far quality has been lowered: 0 is full quality.
    private(set) var level = 0
    /// True when the Mac is critically hot: stop making extra frames and just pass the real ones through.
    private(set) var passThrough = false
    private var overCount = 0, calmCount = 0
    private var lastChange = 0.0, lastStepUp = -1000.0
    private var calmNeeded = 20          // seconds of comfortable running before trying a higher quality again

    func reset() { level = 0; passThrough = false; overCount = 0; calmCount = 0; calmNeeded = 20 }

    /// Feeds in one second of measurements. Returns true when the level (or pass-through) changed.
    func update(_ i: Input, levels: Int, now: Double) -> Bool {
        let before = (level, passThrough)
        // Conditions that set a floor regardless of timing: a hot Mac works at reduced resolution, and
        // Low Power Mode or critical memory pressure get the lightest setting.
        var floor = 0
        if i.thermal == .serious || i.thermal == .critical { floor = min(1, levels - 1) }
        if i.lowPower || i.memoryPressure >= 4 { floor = levels - 1 }
        passThrough = i.thermal == .critical

        // Timing decides the rest. Heat alone is not a reason to lower quality; missed deadlines are.
        // A warm Mac is watched more closely (a tighter limit) because it tends to get slower still.
        let limit = i.budget * (i.thermal == .fair ? 0.72 : 0.80)
        let enough = i.samples >= 30
        let over = enough && (i.frameHigh > limit || i.gpuHigh > limit || i.lateOrDropped > 3)
        let calm = enough && !over && i.frameHigh < i.budget * 0.5 && i.lateOrDropped < 0.5
            && (i.thermal == .nominal || i.thermal == .fair)
        overCount = over ? overCount + 1 : 0
        calmCount = calm ? calmCount + 1 : 0

        // Down: three seconds in a row over the limit (one slow frame never triggers it).
        if overCount >= 3, level < levels - 1, now - lastChange > 8 {
            // Fell back soon after trying a higher quality: wait twice as long before trying again.
            if now - lastStepUp < 90 { calmNeeded = min(calmNeeded * 2, 240) }
            level += 1; lastChange = now; overCount = 0; calmCount = 0
        }
        // Up: a long comfortable stretch, with enough spare time for the costlier setting (about 1.6x).
        if calmCount >= calmNeeded, level > floor {
            level -= 1; lastChange = now; lastStepUp = now; calmCount = 0
        }
        if level < floor { level = floor; lastChange = now }
        level = min(level, max(levels - 1, 0))
        return before != (level, passThrough)
    }

    func note(_ i: Input) -> String {
        if passThrough { return "paused: the Mac is too hot" }
        var words = ["full quality", "lighter, to keep up", "lightest, to keep up"][min(level, 2)]
        if i.lowPower { words += " (Low Power Mode)" }
        else if i.thermal == .serious { words += " (Mac is hot)" }
        else if i.memoryPressure >= 4 { words += " (memory is short)" }
        return words
    }
}
