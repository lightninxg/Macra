// Benchmark: full 1080p frame interpolation on M1 by splitting into four overlapping 1024x576 tiles
// (a size Apple's low-latency model runs quickly), interpolating each, and feather-blending the seams.
// A bright square moves straight across the centre seams (worst case). Output is compared against the
// ideal in-between frame, alongside Apple's direct (slow) 1080p path as a quality reference.
//
// Build: swiftc -O -parse-as-library tilebench.swift -o tilebench
// Run:   ./tilebench 2>/dev/null

import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

let W = 1920, H = 1080
// Tile size: 1024x576 by default; TILE=1280x720 trades speed for a much wider overlap.
let tileArg = (ProcessInfo.processInfo.environment["TILE"] ?? "1024x576").split(separator: "x").compactMap { Int($0) }
let TW = tileArg[0], TH = tileArg[1]
let tileOrigins = [(0, 0), (W - TW, 0), (0, H - TH), (W - TW, H - TH)]
let fmt = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

final class ErrBox: @unchecked Sendable {
    private let lock = NSLock(); private var e: Error?
    func set(_ err: Error?) { guard let err else { return }; lock.lock(); e = err; lock.unlock() }
    var value: Error? { lock.lock(); defer { lock.unlock() }; return e }
}

func makeBuffer(_ w: Int, _ h: Int, _ extra: [String: Any] = [:]) -> CVPixelBuffer {
    var attrs = extra
    attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, fmt, attrs as CFDictionary, &pb)
    return pb!
}

func fill(_ pb: CVPixelBuffer, boxX: Int, boxSize: Int) {
    CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), boxY = boxCY - boxSize / 2
    let yb = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    for y in 0..<h { for x in 0..<w {
        let inBox = x >= boxX && x < boxX + boxSize && y >= boxY && y < boxY + boxSize
        yb[y * ys + x] = inBox ? 235 : UInt8(40 + ((x / 32 + y / 32) % 2) * 30 + (x * 20 / w))
    } }
    memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 128,
           CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
}

func crop(_ src: CVPixelBuffer, _ ox: Int, _ oy: Int, _ attrs: [String: Any]) -> CVPixelBuffer {
    let dst = makeBuffer(TW, TH, attrs)
    CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
    defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
    for plane in 0..<2 {
        let s = CVPixelBufferGetBaseAddressOfPlane(src, plane)!, d = CVPixelBufferGetBaseAddressOfPlane(dst, plane)!
        let ss = CVPixelBufferGetBytesPerRowOfPlane(src, plane), ds = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
        let rows = plane == 0 ? TH : TH / 2, y0 = plane == 0 ? oy : oy / 2
        for y in 0..<rows { memcpy(d + y * ds, s + (y0 + y) * ss + ox, TW) }   // UV row is also TW bytes wide
    }
    return dst
}

func luma(_ pb: CVPixelBuffer) -> [Float] {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let b = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let s = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    var out = [Float](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w { out[y * w + x] = Float(b[y * s + x]) } }
    return out
}

/// Feather-blend four tile lumas into one 1080p luma.
func stitch(_ tiles: [[Float]]) -> [Float] {
    var out = [Float](repeating: 0, count: W * H)
    let x0 = W - TW, y0 = H - TH   // overlap spans x0..<TW horizontally, y0..<TH vertically
    for y in 0..<H {
        let wy: Float = y < y0 ? 1 : (y >= TH ? 0 : 1 - Float(y - y0) / Float(TH - y0))   // weight of top row
        for x in 0..<W {
            let wx: Float = x < x0 ? 1 : (x >= TW ? 0 : 1 - Float(x - x0) / Float(TW - x0)) // weight of left col
            var v: Float = 0
            if wx > 0 && wy > 0 { v += wx * wy * tiles[0][y * TW + x] }
            if wx < 1 && wy > 0 { v += (1 - wx) * wy * tiles[1][y * TW + (x - x0)] }
            if wx > 0 && wy < 1 { v += wx * (1 - wy) * tiles[2][(y - y0) * TW + x] }
            if wx < 1 && wy < 1 { v += (1 - wx) * (1 - wy) * tiles[3][(y - y0) * TW + (x - x0)] }
            out[y * W + x] = v
        }
    }
    return out
}

/// Mean abs error over the whole frame, and worst mean error of any 16x16 block (catches local seams/ghosts).
func compare(_ a: [Float], _ b: [Float]) -> (mean: Float, worstBlock: Float) {
    var total: Float = 0, worst: Float = 0
    for by in stride(from: 0, to: H - 15, by: 16) { for bx in stride(from: 0, to: W - 15, by: 16) {
        var s: Float = 0
        for y in by..<(by + 16) { for x in bx..<(bx + 16) { s += abs(a[y * W + x] - b[y * W + x]) } }
        total += s; worst = max(worst, s / 256)
    } }
    return (total / Float((W / 16) * (H / 16) * 256), worst)
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func frame(_ b: CVPixelBuffer, _ v: Int) -> VTFrameProcessorFrame {
    VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(v), timescale: 240))!
}

func processAll(_ procs: [VTFrameProcessor], _ params: [VTLowLatencyFrameInterpolationParameters], concurrent: Bool) async -> Error? {
    let box = ErrBox()
    if concurrent {
        let g = DispatchGroup()
        for i in 0..<params.count { g.enter(); procs[i].process(parameters: params[i]) { _, e in box.set(e); g.leave() } }
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in g.notify(queue: .global()) { k.resume() } }
    } else {
        for i in 0..<params.count {
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
                procs[i].process(parameters: params[i]) { _, e in box.set(e); k.resume() }
            }
        }
    }
    return box.value
}

func runTiled(phases: [Float], concurrent: Bool, prev: CVPixelBuffer, cur: CVPixelBuffer, ideal: [[Float]]) async {
    let label = "1080p via 4 tiles of \(TW)x\(TH), +\(phases.count) frame(s), \(concurrent ? "tiles in parallel" : "tiles one by one")"
    guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
        frameWidth: TW, frameHeight: TH, numberOfInterpolatedFrames: phases.count == 1 ? 1 : 2) else {
        print("\(label): configuration rejected"); return
    }
    var procs: [VTFrameProcessor] = []
    for _ in 0..<4 {
        let p = VTFrameProcessor()
        do { try p.startSession(configuration: cfg) } catch { print("\(label): startSession failed: \(error.localizedDescription)"); return }
        procs.append(p)
    }
    defer { procs.forEach { $0.endSession() } }
    let prevTiles = tileOrigins.map { crop(prev, $0.0, $0.1, cfg.sourcePixelBufferAttributes) }
    let curTiles = tileOrigins.map { crop(cur, $0.0, $0.1, cfg.sourcePixelBufferAttributes) }
    var times: [Double] = [], last: [[CVPixelBuffer]] = []
    for i in 0..<45 {
        let dst = (0..<4).map { _ in phases.map { _ in makeBuffer(TW, TH, cfg.destinationPixelBufferAttributes) } }
        let params = (0..<4).map { t in
            VTLowLatencyFrameInterpolationParameters(
                sourceFrame: frame(curTiles[t], i * 8 + 8), previousFrame: frame(prevTiles[t], i * 8),
                interpolationPhase: phases,
                destinationFrames: dst[t].enumerated().map { frame($0.element, i * 8 + $0.offset + 1) })!
        }
        let s = now()
        if let e = await processAll(procs, params, concurrent: concurrent) { print("\(label): process failed: \(e.localizedDescription)"); return }
        if i >= 5 { times.append(now() - s) }
        last = dst
    }
    times.sort()
    print(String(format: "%@: median %.1f ms, p95 %.1f ms, max %.1f ms", label, times[times.count / 2], times[Int(Double(times.count) * 0.95)], times.last!))
    for (k, ph) in phases.enumerated() {
        let c = compare(stitch((0..<4).map { luma(last[$0][k]) }), ideal[k])
        print(String(format: "    phase %.2f vs ideal frame: mean error %.2f, worst 16x16 block %.1f (0-255 scale)", ph, c.mean, c.worstBlock))
    }
}

func runDirect(prev: CVPixelBuffer, cur: CVPixelBuffer, ideal: [Float]) async {
    guard let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: W, frameHeight: H, numberOfInterpolatedFrames: 1) else { return }
    let p = VTFrameProcessor()
    do { try p.startSession(configuration: cfg) } catch { print("direct 1080p: startSession failed"); return }
    defer { p.endSession() }
    let a = makeBuffer(W, H, cfg.sourcePixelBufferAttributes), b = makeBuffer(W, H, cfg.sourcePixelBufferAttributes)
    fill(a, boxX: boxX0, boxSize: boxSize); fill(b, boxX: boxX1, boxSize: boxSize)
    _ = prev; _ = cur
    var times: [Double] = [], out = makeBuffer(W, H, cfg.destinationPixelBufferAttributes)
    for i in 0..<12 {
        out = makeBuffer(W, H, cfg.destinationPixelBufferAttributes)
        let params = VTLowLatencyFrameInterpolationParameters(
            sourceFrame: frame(b, i * 8 + 8), previousFrame: frame(a, i * 8), interpolationPhase: [0.5], destinationFrames: [frame(out, i * 8 + 4)])!
        let s = now()
        if let e = await processAll([p], [params], concurrent: false) { print("direct 1080p: process failed: \(e.localizedDescription)"); return }
        if i >= 2 { times.append(now() - s) }
    }
    times.sort()
    let c = compare(luma(out), ideal)
    print(String(format: "Reference - Apple's direct 1080p path, +1 frame: median %.1f ms", times[times.count / 2]))
    print(String(format: "    phase 0.50 vs ideal frame: mean error %.2f, worst 16x16 block %.1f", c.mean, c.worstBlock))
}

// Square is 180 px and moves 120 px between frames, straddling both centre seams.
// Usage: tilebench [x0 x1 [centreY]]  - left edge of the square in the two input frames, and its vertical centre.
let argv = CommandLine.arguments.dropFirst().compactMap { Int($0) }
let boxSize = 180
let boxX0 = argv.count >= 2 ? argv[0] : 840, boxX1 = argv.count >= 2 ? argv[1] : 960
let boxCY = argv.count >= 3 ? argv[2] : 540

@main struct Main {
    static func main() async {
        let prev = makeBuffer(W, H), cur = makeBuffer(W, H)
        fill(prev, boxX: boxX0, boxSize: boxSize); fill(cur, boxX: boxX1, boxSize: boxSize)
        func ideal(_ ph: Float) -> [Float] {
            let b = makeBuffer(W, H); fill(b, boxX: boxX0 + Int((Float(boxX1 - boxX0) * ph).rounded()), boxSize: boxSize); return luma(b)
        }
        // Baseline for the error numbers: how wrong is it to just repeat the previous frame?
        let dup = compare(luma(prev), ideal(0.5))
        print(String(format: "Baseline - repeating the previous frame instead of interpolating: mean error %.2f, worst 16x16 block %.1f", dup.mean, dup.worstBlock))
        await runDirect(prev: prev, cur: cur, ideal: ideal(0.5))
        print("Square moves x \(boxX0) -> \(boxX1) (\(boxX1 - boxX0) px), vertical centre \(boxCY)")
        for concurrent in (ProcessInfo.processInfo.environment["FULL"] != nil ? [false, true] : [false]) {
            await runTiled(phases: [0.5], concurrent: concurrent, prev: prev, cur: cur, ideal: [ideal(0.5)])
            await runTiled(phases: [0.25, 0.5, 0.75], concurrent: concurrent, prev: prev, cur: cur, ideal: [ideal(0.25), ideal(0.5), ideal(0.75)])
        }
    }
}
