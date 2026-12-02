// What the Mac is doing while Macra runs: processor, graphics chip, memory and heat. Used by the performance
// overlay and by AutoPilot.

import Foundation
import IOKit
import QuartzCore
import AppKit

final class SystemMonitor {
    struct Reading {
        var appCPU = 0.0            // Macra's share of one processor core, percent (can exceed 100)
        var systemCPU = 0.0         // all cores together, percent busy
        var gpu = -1.0              // graphics chip, percent busy (-1 when the system does not say)
        var appMemoryMB = 0.0
        var memoryPressure = 1      // 1 normal, 2 warning, 4 critical
        var thermal = ProcessInfo.ThermalState.nominal

        var memoryWord: String { memoryPressure >= 4 ? "critical" : (memoryPressure >= 2 ? "warning" : "normal") }
        var thermalWord: String {
            switch thermal {
            case .nominal: return "cool"
            case .fair: return "warm"
            case .serious: return "hot"
            case .critical: return "very hot"
            @unknown default: return "?"
            }
        }
    }

    private var lastWall = 0.0, lastAppSeconds = 0.0
    private var lastTicks: [UInt32] = []

    func read() -> Reading {
        var r = Reading()
        let now = CACurrentMediaTime()

        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let appSeconds = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
                       + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        if lastWall > 0, now > lastWall { r.appCPU = (appSeconds - lastAppSeconds) / (now - lastWall) * 100 }
        lastWall = now; lastAppSeconds = appSeconds

        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        if ok == KERN_SUCCESS {
            let ticks = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]   // user, system, idle, nice
            if lastTicks.count == 4 {
                let d = zip(ticks, lastTicks).map { Double($0 &- $1) }
                let total = d.reduce(0, +)
                if total > 0 { r.systemCPU = (total - d[2]) / total * 100 }
            }
            lastTicks = ticks
        }

        r.gpu = SystemMonitor.gpuBusy() ?? -1

        var info = task_vm_info_data_t()
        var infoCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let got = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &infoCount) }
        }
        if got == KERN_SUCCESS { r.appMemoryMB = Double(info.phys_footprint) / 1_048_576 }

        var pressure: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0 { r.memoryPressure = Int(pressure) }
        r.thermal = ProcessInfo.processInfo.thermalState
        return r
    }

    /// How busy the graphics chip is, as the system's own driver reports it.
    static func gpuBusy() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var busiest: Double?
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let all = properties?.takeRetainedValue() as? [String: Any],
                  let performance = all["PerformanceStatistics"] as? [String: Any],
                  let busy = performance["Device Utilization %"] as? NSNumber else { continue }
            busiest = max(busiest ?? 0, busy.doubleValue)
        }
        return busiest
    }
}

/// The on-picture performance readout: a block of figures above a graph of the last 60 seconds.
final class PerformanceHUD {
    let layer = CALayer()
    private let text = CATextLayer()
    private let caption = CATextLayer()
    private let frameLine = CAShapeLayer()      // time per extra frame
    private let rateLine = CAShapeLayer()       // frames per second on screen
    private let budgetLine = CAShapeLayer()
    private let graphBox = CGRect(x: 12, y: 24, width: 536, height: 52)
    static let size = CGSize(width: 560, height: 276)

    init() {
        layer.backgroundColor = NSColor.black.withAlphaComponent(0.66).cgColor
        layer.cornerRadius = 10
        layer.isHidden = true
        for (t, size) in [(text, 11.0), (caption, 9.5)] {
            t.font = NSFont.monospacedSystemFont(ofSize: size, weight: .medium)
            t.fontSize = size
            t.foregroundColor = NSColor.white.cgColor
            t.isWrapped = false
        }
        text.frame = CGRect(x: 12, y: 82, width: 540, height: 186)
        caption.frame = CGRect(x: 12, y: 6, width: 540, height: 14)
        caption.foregroundColor = NSColor.white.withAlphaComponent(0.7).cgColor
        let cyan = NSColor(calibratedRed: 0.2, green: 0.9, blue: 0.98, alpha: 1).cgColor
        let pink = NSColor(calibratedRed: 1, green: 0.18, blue: 0.58, alpha: 1).cgColor
        for (line, colour) in [(frameLine, cyan), (rateLine, pink)] { line.fillColor = nil; line.lineWidth = 1.5; line.strokeColor = colour }
        budgetLine.fillColor = nil
        budgetLine.lineWidth = 1
        budgetLine.lineDashPattern = [3, 3]
        budgetLine.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
        for l in [text, caption, budgetLine, rateLine, frameLine] as [CALayer] { layer.addSublayer(l) }
    }

    func setScale(_ scale: CGFloat) {
        for l in [text, caption, frameLine, rateLine, budgetLine] as [CALayer] { l.contentsScale = scale }
    }

    /// - Parameters:
    ///   - lines: the figures, one per line.
    ///   - frameTimes: slow-frame time for each of the last 60 seconds, milliseconds, oldest first.
    ///   - rates: frames per second on screen for each of those seconds.
    ///   - budget: the time available per frame (one display refresh), milliseconds; the dashed line.
    func update(lines: [String], frameTimes: [Double], rates: [Double], budget: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        text.string = lines.joined(separator: "\n")
        caption.string = "last 60 s · blue: time per extra frame · pink: frames on screen · dashes: limit"
        let top = max(budget * 2, 1), fullRate = max(1000 / max(budget, 1), 1)
        func path(_ values: [Double], _ scale: (Double) -> Double) -> CGPath {
            let p = CGMutablePath()
            for (i, v) in values.suffix(60).enumerated() {
                let point = CGPoint(x: graphBox.minX + graphBox.width * CGFloat(i) / 59,
                                    y: graphBox.minY + CGFloat(min(max(scale(v), 0), 1)) * graphBox.height)
                if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
            }
            return p
        }
        frameLine.path = path(frameTimes) { $0 / top }                 // the dashed line (half height) is the time limit
        rateLine.path = path(rates) { $0 / fullRate * 0.5 }            // ...and also the display's full rate
        let line = CGMutablePath()
        line.move(to: CGPoint(x: graphBox.minX, y: graphBox.midY))
        line.addLine(to: CGPoint(x: graphBox.maxX, y: graphBox.midY))
        budgetLine.path = line
        CATransaction.commit()
    }
}
