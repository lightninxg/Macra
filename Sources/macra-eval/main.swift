// macra-eval: measures speed and picture quality of each frame-generation pipeline on real 60 fps footage.
//
// The clip's even frames play the role of the 30 fps game; each pipeline has to recreate the odd frame in
// between, and is scored against the real one (PSNR in dB, higher is better; +1 dB is a visible step).
//
//   swift run -c release macra-eval <clip.mp4> [--start sec] [--pairs n] [--methods a,b,c]
//                                   [--dump dir --dump-at k [--crop x,y,w,h]] [--per-frame]

import Foundation
import AVFoundation
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import MacraCore

// ---------------------------------------------------------------- arguments

var positional: [String] = []
var options: [String: String] = [:]
var flags: Set<String> = []
do {
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        if a == "--per-frame" || a == "--profile" { flags.insert(a) }
        else if a.hasPrefix("--") { options[a] = it.next() ?? "" }
        else { positional.append(a) }
    }
}
guard let clipPath = positional.first else {
    print("usage: macra-eval <clip> [--start sec] [--pairs n] [--methods a,b,c] [--dump dir --dump-at k [--crop x,y,w,h]] [--per-frame]")
    exit(2)
}
let startSec = Double(options["--start"] ?? "0") ?? 0
let pairCount = Int(options["--pairs"] ?? "60") ?? 60
let dumpDir = options["--dump"]
let dumpAt = Int(options["--dump-at"] ?? "-1") ?? -1
let crop = (options["--crop"] ?? "").split(separator: ",").compactMap { Int($0) }

// ---------------------------------------------------------------- video input

final class VideoReader {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    init(url: URL, start: Double) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MacraError.unsupported("no video track") }
        reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: .positiveInfinity)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()
    }
    func next() -> CVPixelBuffer? {
        while let sb = output.copyNextSampleBuffer() {
            if let pb = CMSampleBufferGetImageBuffer(sb) { return pb }
        }
        return nil
    }
}

// ---------------------------------------------------------------- metrics

/// Mean squared error and mean absolute difference of the luma planes.
func compare(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> (mse: Double, mad: Double) {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
    let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var sq = 0, ab = 0
    for y in 0..<h {
        let ra = pa + y * sa, rb = pb + y * sb
        var rsq = 0, rab = 0
        for x in 0..<w { let d = Int(ra[x]) - Int(rb[x]); rsq += d * d; rab += abs(d) }
        sq += rsq; ab += rab
    }
    let n = Double(w * h)
    return (Double(sq) / n, Double(ab) / n)
}

/// Mean squared error after averaging 2x2 blocks: insensitive to exactly where fine detail sits, so it
/// scores structure (ghosting, misplaced objects) rather than sharpness.
func compareHalf(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(a) / 2, h = CVPixelBufferGetHeight(a) / 2
    let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var sq = 0
    for y in 0..<h {
        let a0 = pa + 2 * y * sa, a1 = a0 + sa, b0 = pb + 2 * y * sb, b1 = b0 + sb
        var rsq = 0
        for x in 0..<w {
            let d = Int(a0[2 * x]) + Int(a0[2 * x + 1]) + Int(a1[2 * x]) + Int(a1[2 * x + 1])
                  - Int(b0[2 * x]) - Int(b0[2 * x + 1]) - Int(b1[2 * x]) - Int(b1[2 * x + 1])
            rsq += d * d
        }
        sq += rsq
    }
    return Double(sq) / 16.0 / Double(w * h)
}

func psnr(_ mse: Double) -> Double { mse <= 0 ? 99 : 10 * log10(255.0 * 255.0 / mse) }

/// Fine-detail energy: mean absolute difference between neighbouring pixels. Used as output/truth ratio.
func detail(_ a: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(a, .readOnly); defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
    let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
    let p = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let s = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
    var sum = 0
    for y in 0..<(h - 1) {
        let r = p + y * s, r2 = p + (y + 1) * s
        var rs = 0
        for x in 0..<(w - 1) { rs += abs(Int(r[x]) - Int(r[x + 1])) + abs(Int(r[x]) - Int(r2[x])) }
        sum += rs
    }
    return Double(sum) / Double((w - 1) * (h - 1))
}

func writePNG(_ pb: CVPixelBuffer, to path: String, crop: [Int]) {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let fw = CVPixelBufferGetWidth(pb), fh = CVPixelBufferGetHeight(pb)
    let (cx, cy, cw, ch) = crop.count == 4 ? (crop[0], crop[1], min(crop[2], fw - crop[0]), min(crop[3], fh - crop[1])) : (0, 0, fw, fh)
    let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
    var rgba = [UInt8](repeating: 255, count: cw * ch * 4)
    for y in 0..<ch { for x in 0..<cw {
        let sx = cx + x, sy = cy + y
        let Y = (Double(yp[sy * ys + sx]) - 16) * 1.164383
        let cb = Double(cp[(sy / 2) * cs + (sx / 2) * 2]) - 128, cr = Double(cp[(sy / 2) * cs + (sx / 2) * 2 + 1]) - 128
        let o = (y * cw + x) * 4
        rgba[o] = UInt8(max(0, min(255, Y + 1.792741 * cr)))
        rgba[o + 1] = UInt8(max(0, min(255, Y - 0.213249 * cb - 0.532909 * cr)))
        rgba[o + 2] = UInt8(max(0, min(255, Y + 2.112402 * cb)))
    } }
    let provider = CGDataProvider(data: Data(rgba) as CFData)!
    let img = CGImage(width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cw * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
}

func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
func percentile(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] }
func mean(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }

// ---------------------------------------------------------------- run

let gpu = try GPU()
if clipPath == "gpubench" {
    for (w, h, r) in [(1920, 1080, 1), (1920, 1080, 2), (1024, 576, 3), (256, 144, 6)] {
        let a = try gpu.benchmarkFetchRate(width: w, height: h, radius: r, linear: false)
        let b = try gpu.benchmarkFetchRate(width: w, height: h, radius: r, linear: true)
        print(String(format: "%4dx%-4d window %2dx%-2d  point: %5.2f ms (%.1f G fetches/s)   bilinear: %5.2f ms (%.1f G fetches/s)",
                     w, h, 2 * r + 1, 2 * r + 1, a.ms, a.fetchesPerSecond / 1e9, b.ms, b.fetchesPerSecond / 1e9))
    }
    exit(0)
}
// ---------------------------------------------------------------- wake-up probe
//
//   macra-eval rtprobe [--hz 30] [--qos interactive|default]
//
// Runs a fixed GPU workload and a fixed neural-model call at the given rate, each on its own, and shows
// how their duration depends on the idle gap before them (chips clocking down between frames).
if clipPath == "rtprobe" {
    let interactive = (options["--qos"] ?? "interactive") == "interactive"
    let rates = (options["--hz"] ?? "1000,120,60,30").split(separator: ",").compactMap { Double($0) }
    let result = DispatchSemaphore(value: 0)
    let thread = Thread {
        do {
            let session = try VTInterpSession(width: 1024, height: 576)
            let a = try session.sourcePool.make(), b = try session.sourcePool.make()
            func model() -> Double {
                let t = nowMs()
                _ = try? session.interpolate(prev: a, cur: b)
                return nowMs() - t
            }
            _ = model(); _ = try gpu.probeBurst()
            print("thread priority: \(interactive ? "user-interactive" : "default")")
            print("rate      GPU: start delay / execution / total (ms)        model call (ms)")
            for hz in rates {
                var sd: [Double] = [], ex: [Double] = [], wl: [Double] = [], md: [Double] = []
                let n = max(40, Int(min(hz, 200) * 1.5))
                for i in 0..<n {
                    if hz < 900 { Thread.sleep(forTimeInterval: 1.0 / hz) }
                    if i % 2 == 0 { let r = try gpu.probeBurst(); sd.append(r.startDelay); ex.append(r.execution); wl.append(r.wall) }
                    else { md.append(model()) }
                }
                print(String(format: "%4.0f Hz        %5.2f / %5.2f / %5.2f                         %5.2f", hz, median(sd), median(ex), median(wl), median(md)))
            }
        } catch { print("probe failed: \(error)") }
        result.signal()
    }
    thread.qualityOfService = interactive ? .userInteractive : .default
    thread.start()
    result.wait()
    exit(0)
}

// ---------------------------------------------------------------- clock-scaling experiment
//
//   macra-eval dvfs
//
// Shows how the GPU ramps up under back-to-back load, then how a keep-awake load of various strengths
// changes the duration of a fixed GPU burst and a fixed model call issued 30 times per second.
if clipPath == "dvfs" {
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        do {
            let session = try VTInterpSession(width: 1024, height: 576)
            let a = try session.sourcePool.make(), b = try session.sourcePool.make()
            func model() -> Double {
                let t = nowMs()
                _ = try? session.interpolate(prev: a, cur: b)
                return nowMs() - t
            }
            _ = model(); _ = try gpu.probeBurst()
            Thread.sleep(forTimeInterval: 0.5)
            var ramp: [Double] = []
            for _ in 0..<24 { ramp.append(try gpu.probeBurst().execution) }
            print("GPU burst, back to back (ms each): " + ramp.map { String(format: "%.1f", $0) }.joined(separator: " "))
            Thread.sleep(forTimeInterval: 0.5)
            var mramp: [Double] = []
            for _ in 0..<24 { mramp.append(model()) }
            print("model call, back to back (ms each): " + mramp.map { String(format: "%.1f", $0) }.joined(separator: " "))
            print("")
            print("at 30 calls per second:")
            print("keep-awake load              GPU burst execution   model call")
            for (label, idle, size) in [("none", -1, 0), ("light (256px, 2 ms gaps)", 2000, 256), ("medium (256px, 0.5 ms gaps)", 500, 256),
                                        ("continuous (256px)", 0, 256), ("continuous (512px)", 0, 512), ("continuous (1024px)", 0, 1024)] {
                if idle >= 0 { try gpu.startKeepAwake(idleMicroseconds: idle, size: size) } else { gpu.stopKeepAwake() }
                Thread.sleep(forTimeInterval: 0.6)
                var ex: [Double] = [], md: [Double] = []
                for i in 0..<60 {
                    Thread.sleep(forTimeInterval: 1.0 / 30)
                    if i % 2 == 0 { ex.append(try gpu.probeBurst().execution) } else { md.append(model()) }
                }
                print(label.padding(toLength: 28, withPad: " ", startingAt: 0) + String(format: "   %5.2f ms             %5.2f ms", median(ex), median(md)))
            }
            gpu.stopKeepAwake()
        } catch { print("failed: \(error)") }
        done.signal()
    }
    thread.qualityOfService = .userInteractive
    thread.start()
    done.wait()
    exit(0)
}

// ---------------------------------------------------------------- real-time test
//
//   macra-eval realtime <clip> [--mode fast|fast720|guided|tiles] [--seconds n] [--start sec]
//
// Feeds real frames at exactly 30 per second, as a 30 fps game stream would, and reports how long each
// generated frame takes from the moment its source frame arrives. This is the number that adds to input
// lag, measured under the same bursty load pattern as real use (unlike back-to-back benchmarking).
if clipPath == "realtime" {
    guard positional.count >= 2 else { print("usage: macra-eval realtime <clip> [--mode m] [--boost none,gpu,neural,both] [--seconds n]"); exit(2) }
    let seconds = Double(options["--seconds"] ?? "20") ?? 20
    let modes = (options["--mode"] ?? "fast,fast720,guided,tiles").split(separator: ",").compactMap { GenerationMode(rawValue: String($0)) }
    let boosts = (options["--boost"] ?? "none").split(separator: ",").map(String.init)
    let rt = try await VideoReader(url: URL(fileURLWithPath: positional[1]), start: startSec)
    var frames: [CVPixelBuffer] = []
    while frames.count < 60, let a = rt.next(), let _ = rt.next() { frames.append(a) }   // every other frame = the "30 fps game"
    guard frames.count >= 8 else { print("clip too short"); exit(1) }
    print("real-time test: \(frames.count) source frames looped at 30 fps for \(Int(seconds)) s per row")
    print("mode      boost     median    p95     p99     max    over 16.7 ms    by 10 s windows (median)")
    let finished = DispatchSemaphore(value: 0)
    let worker = Thread {
        do {
            let boost = PerformanceBoost(gpu: gpu)
            for mode in modes { for b in boosts {
                let gen = try FrameGenerator(gpu: gpu, mode: mode)
                _ = try gen.generate(prev: frames[0], cur: frames[1])   // warm-up (model load, pipeline compile)
                try boost.start(gpu: b == "gpu" || b == "both", neural: b == "neural" || b == "both")
                Thread.sleep(forTimeInterval: 0.5)
                var times: [Double] = [], windows: [[Double]] = [[]]
                let interval = 1.0 / 30.0
                let begin = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
                var k = 1, dir = 1, tick = 0
                while true {
                    let due = begin + Double(tick) * interval
                    let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
                    if now - begin > seconds { break }
                    if due > now { Thread.sleep(forTimeInterval: due - now) }
                    // ping-pong through the clip so consecutive frames are always neighbours (no fake scene cuts)
                    let prev = frames[k]
                    if k + dir < 0 || k + dir >= frames.count { dir = -dir }
                    k += dir
                    let t = nowMs()
                    _ = try gen.generate(prev: prev, cur: frames[k])
                    let ms = nowMs() - t
                    times.append(ms)
                    if Int((now - begin) / 10) >= windows.count { windows.append([]) }
                    windows[windows.count - 1].append(ms)
                    tick += 1
                }
                boost.stop()
                let late = times.filter { $0 > 16.7 }.count
                print(mode.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0) + " " + b.padding(toLength: 8, withPad: " ", startingAt: 0)
                      + String(format: "  %5.1f   %5.1f   %5.1f   %5.1f   %4d of %-4d    ", median(times), percentile(times, 0.95), percentile(times, 0.99), times.max() ?? 0, late, times.count)
                      + windows.map { String(format: "%.1f", median($0)) }.joined(separator: " "))
            } }
        } catch { print("failed: \(error)") }
        finished.signal()
    }
    worker.qualityOfService = .userInteractive
    worker.start()
    finished.wait()
    exit(0)
}

let reader = try await VideoReader(url: URL(fileURLWithPath: clipPath), start: startSec)
guard var f0 = reader.next() else { print("could not decode \(clipPath)"); exit(1) }
let W = CVPixelBufferGetWidth(f0), H = CVPixelBufferGetHeight(f0)

func build(_ fullName: String) throws -> Interpolator {
    // A "+still" or "+cut" suffix wraps the method with the scene-cut guard (and still-area passthrough).
    for (suffix, still) in [("+still", true), ("+cut", false)] where fullName.hasSuffix(suffix) {
        return try Guarded(gpu: gpu, try build(String(fullName.dropLast(suffix.count))), stillPassthrough: still)
    }
    let name = fullName
    switch name {
    case "repeat": return RepeatFrame()
    case "hold": return HoldFrame()
    case "blend": return BlendFrames(gpu: gpu)
    case "vt-direct": return try DirectVT(width: W, height: H)
    case "vt-scaled-720p": return try ScaledVT(gpu: gpu, processWidth: 1280, processHeight: 720)
    case "vt-scaled-648p": return try ScaledVT(gpu: gpu, processWidth: 1152, processHeight: 648)
    case "vt-scaled-576p": return try ScaledVT(gpu: gpu, processWidth: 1024, processHeight: 576)
    case "vt-scaled-360p": return try ScaledVT(gpu: gpu, processWidth: 640, processHeight: 360)
    case "vt-tiles-576p": return try TiledVT(gpu: gpu, tileWidth: 1024, tileHeight: 576)
    case "vt-tiles-648p": return try TiledVT(gpu: gpu, tileWidth: 1152, tileHeight: 648)
    case "vt-tiles-720p": return try TiledVT(gpu: gpu, tileWidth: 1280, tileHeight: 720)
    default:
        // guided-<height>p, optionally followed by :key=value tuning overrides, e.g. guided-576p:lk=1:win2=2
        let parts = name.split(separator: ":").map(String.init)
        let sizes = ["432p": (768, 432), "576p": (1024, 576), "720p": (1280, 720)]
        let kind = parts[0].split(separator: "-").map(String.init)
        guard kind.count == 2, ["guided", "predict"].contains(kind[0]), let size = sizes[kind[1]] else { throw MacraError.unsupported("unknown method \(name)") }
        let g = try GuidedVT(gpu: gpu, guideWidth: size.0, guideHeight: size.1, predictAhead: kind[0] == "predict")
        for kv in (options["--tune"] ?? "").split(separator: ",").map(String.init) + parts.dropFirst() {
            let p = kv.split(separator: "=")
            if p.count == 2, let v = Float(p[1]) { g.tune[String(p[0])] = v }
        }
        g.label = name
        return g
    }
}

func label(_ m: Interpolator) -> String { (m as? GuidedVT)?.label ?? m.name }
let defaultMethods = "repeat,blend,vt-scaled-576p,vt-scaled-720p,vt-tiles-576p,vt-tiles-720p"
let methodNames = (options["--methods"] ?? defaultMethods).split(separator: ",").map(String.init)
var methods: [Interpolator] = []
for n in methodNames {
    do { methods.append(try build(n)) } catch { print("skipping \(n): \(error)") }
}
if options["--profile"] != nil || CommandLine.arguments.contains("--profile") {
    for m in methods { (m as? GuidedVT)?.profile = true }
}

struct Result { var psnr: [Double] = [], structure: [Double] = [], time: [Double] = [], detail: [Double] = [] }
var results = [Result](repeating: Result(), count: methods.count)
var change: [Double] = []   // how different the two source frames are (proxy for amount of motion)

print("clip: \(clipPath)  \(W)x\(H)  from \(startSec)s, \(pairCount) frame pairs")
if let dumpDir { try FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true) }
// Methods that predict ahead are scored one pair later, against the frame that really followed.
var awaiting: [Int: (out: CVPixelBuffer, ms: Double, pair: Int)] = [:]
for k in 0..<pairCount {
    guard let f1 = reader.next(), let f2 = reader.next() else { print("clip ended after \(k) pairs"); break }
    change.append(compare(f0, f2).mad)
    let truthDetail = detail(f1)
    var line = String(format: "%4d  change %5.1f ", k, change.last!)
    func score(_ i: Int, _ out: CVPixelBuffer, _ ms: Double, pair: Int) {
        let p = psnr(compare(out, f1).mse)
        results[i].psnr.append(p)
        results[i].structure.append(psnr(compareHalf(out, f1)))
        if pair >= 2 { results[i].time.append(ms) }
        results[i].detail.append(detail(out) / max(truthDetail, 1e-6))
        line += String(format: " %@ %.1f", label(methods[i]), p)
        if let dumpDir, pair == dumpAt {
            try? FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true)
            writePNG(out, to: "\(dumpDir)/\(label(methods[i]).replacingOccurrences(of: ":", with: "_")).png", crop: crop)
            if methods[i].predictsAhead { writePNG(f1, to: "\(dumpDir)/truth-ahead.png", crop: crop) }
        }
    }
    for (i, m) in methods.enumerated() {
        if let waiting = awaiting[i] { score(i, waiting.out, waiting.ms, pair: waiting.pair); awaiting[i] = nil }
        let t = nowMs()
        let out: CVPixelBuffer
        do { out = try m.interpolate(prev: f0, cur: f2) }
        catch { print("\(label(m)) failed: \(error)"); exit(1) }
        let ms = nowMs() - t
        if m.predictsAhead { awaiting[i] = (out, ms, k) } else { score(i, out, ms, pair: k) }
    }
    if let dumpDir, k == dumpAt {
        writePNG(f1, to: "\(dumpDir)/truth.png", crop: crop)
        writePNG(f0, to: "\(dumpDir)/prev.png", crop: crop)
        writePNG(f2, to: "\(dumpDir)/next.png", crop: crop)
    }
    if flags.contains("--per-frame") { print(line) }
    f0 = f2
}

// Hard subset: the quarter of pairs with the most change between source frames.
let threshold = percentile(change, 0.75)
let hardAll = change.indices.filter { change[$0] >= threshold }
print(String(format: "source-frame change: median %.1f, hard-quarter threshold %.1f (0-255 scale)", median(change), threshold))
print("method".padding(toLength: 30, withPad: " ", startingAt: 0) + "  structure  (hard)     PSNR   (hard)   (worst)  detail    time   p95")
for (i, m) in methods.enumerated() {
    let r = results[i]
    guard !r.psnr.isEmpty else { continue }
    let hard = hardAll.filter { $0 < r.psnr.count }
    print(label(m).padding(toLength: 30, withPad: " ", startingAt: 0) + String(
        format: "  %6.2f    %6.2f    %6.2f  %6.2f   %6.2f    %4.0f%%  %5.1f ms  %5.1f",
        mean(r.structure), mean(hard.map { r.structure[$0] }), mean(r.psnr), mean(hard.map { r.psnr[$0] }), r.psnr.min()!,
        mean(r.detail) * 100, median(r.time), percentile(r.time, 0.95)))
}

for m in methods {
    if let g = m as? GuidedVT {
        print(label(g) + " stages (last frame): " + g.lastStages.map { String(format: "%@ %.2f ms", $0.0, $0.1) }.joined(separator: ", "))
        if !g.lastProfile.isEmpty {
            print(label(g) + " GPU time per stage: " + g.lastProfile.map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: ", "))
        }
    }
}
