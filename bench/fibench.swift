// Benchmark: Apple VTLowLatencyFrameInterpolation on this Mac.
// Measures per-call time to generate in-between frames and checks the output is real
// (a bright square moves between the two inputs; the interpolated frame should show it midway).
//
// Build: swiftc -O -parse-as-library fibench.swift -o fibench
// Run:   ./fibench

import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

func fourCC(_ v: OSType) -> String {
    let b = [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? "\(v)"
}

func makeBuffer(_ w: Int, _ h: Int, _ fmt: OSType, _ extra: [String: Any]) -> CVPixelBuffer? {
    var attrs = extra
    attrs[kCVPixelBufferWidthKey as String] = w
    attrs[kCVPixelBufferHeightKey as String] = h
    attrs[kCVPixelBufferPixelFormatTypeKey as String] = fmt
    attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, fmt, attrs as CFDictionary, &pb)
    return pb
}

/// Textured background plus a bright square whose left edge is at `boxX`.
func fill(_ pb: CVPixelBuffer, boxX: Int, boxSize: Int) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let fmt = CVPixelBufferGetPixelFormatType(pb)
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let boxY = h / 2 - boxSize / 2
    func luma(_ x: Int, _ y: Int) -> UInt8 {
        if x >= boxX && x < boxX + boxSize && y >= boxY && y < boxY + boxSize { return 235 }
        return UInt8(40 + ((x / 32 + y / 32) % 2) * 30 + (x * 20 / w))
    }
    if CVPixelBufferIsPlanar(pb) {
        let yb = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for y in 0..<h { for x in 0..<w { yb[y * ys + x] = luma(x, y) } }
        let cb = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!
        memset(cb, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
    } else {
        precondition(fmt == kCVPixelFormatType_32BGRA, "unhandled format \(fourCC(fmt))")
        let b = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let s = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<h { for x in 0..<w {
            let l = luma(x, y); let o = y * s + x * 4
            b[o] = l; b[o + 1] = l; b[o + 2] = l; b[o + 3] = 255
        } }
    }
}

/// Horizontal centroid of bright pixels on the middle row band; nil if nothing bright (blank output).
func boxCentroid(_ pb: CVPixelBuffer) -> Double? {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let planar = CVPixelBufferIsPlanar(pb)
    let base = (planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0)! : CVPixelBufferGetBaseAddress(pb)!)
        .assumingMemoryBound(to: UInt8.self)
    let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
    let step = planar ? 1 : 4
    var sum = 0.0, n = 0.0
    for y in (h / 2 - 4)..<(h / 2 + 4) { for x in 0..<w where base[y * stride + x * step] > 180 {
        sum += Double(x); n += 1
    } }
    return n > 0 ? sum / n : nil
}

func pct(_ sorted: [Double], _ p: Double) -> Double {
    sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
}

func run(_ w: Int, _ h: Int, phases: [Float], iterations: Int, scale: Int = 1) async {
    let label = "\(w)x\(h) +\(phases.count) frame(s)" + (scale > 1 ? " with \(scale)x upscale -> \(w*scale)x\(h*scale)" : "")
    // Per the header, requesting N "interpolated frames" exposes 2^N - 1 phase points.
    let n = phases.count == 1 ? 1 : 2
    guard let cfg = (scale > 1
        ? VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, spatialScaleFactor: scale)
        : VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: n)) else {
        print("\(label): configuration rejected (unsupported size)"); return
    }
    let fmts = cfg.supportedPixelFormats
    guard let fmt = fmts.first else { print("\(label): no pixel formats"); return }
    let proc = VTFrameProcessor()
    let t0 = DispatchTime.now().uptimeNanoseconds
    do { try proc.startSession(configuration: cfg) } catch {
        print("\(label): startSession failed: \(error.localizedDescription)"); return
    }
    let loadMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    defer { proc.endSession() }

    let srcAttrs = cfg.sourcePixelBufferAttributes, dstAttrs = cfg.destinationPixelBufferAttributes
    let box = h / 6, x0 = w / 4, x1 = w / 4 + w / 16   // box moves w/16 px between frames
    guard let prev = makeBuffer(w, h, fmt, srcAttrs), let cur = makeBuffer(w, h, fmt, srcAttrs) else {
        print("\(label): buffer alloc failed"); return
    }
    fill(prev, boxX: x0, boxSize: box); fill(cur, boxX: x1, boxSize: box)

    var times: [Double] = []
    var lastDst: [CVPixelBuffer] = []
    for i in 0..<(iterations + 5) {
        // In scale mode one extra destination receives the upscaled source frame.
        let dst = (0..<(phases.count + (scale > 1 ? 1 : 0))).compactMap { _ in makeBuffer(w * scale, h * scale, fmt, dstAttrs) }
        let pts = CMTime(value: CMTimeValue(i * 2), timescale: 60)
        guard let pf = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: pts),
              let cf = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 + 2), timescale: 60))
        else { print("\(label): frame wrap failed"); return }
        let df = dst.enumerated().compactMap { (k, b) in
            VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 * 4 + (k + 1)), timescale: 240))
        }
        guard let params = VTLowLatencyFrameInterpolationParameters(
            sourceFrame: cf, previousFrame: pf, interpolationPhase: phases, destinationFrames: df) else {
            print("\(label): parameters rejected"); return
        }
        let s = DispatchTime.now().uptimeNanoseconds
        let err: Error? = await withCheckedContinuation { k in
            proc.process(parameters: params) { _, e in k.resume(returning: e) }
        }
        if let err { print("\(label): process failed: \(err.localizedDescription)"); return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6
        if i >= 5 { times.append(ms) }   // skip warm-up
        lastDst = dst
    }
    times.sort()
    // Output check: box centre should sit at the phase-weighted position between the inputs.
    var checks: [String] = []
    for (k, b) in lastDst.enumerated() {
        let ph = k < phases.count ? phases[k] : 1.0
        let expect = (Double(x0) + Double(x1 - x0) * Double(ph) + Double(box) / 2 - 0.5) * Double(scale)
        if let c = boxCentroid(b) { checks.append(String(format: "phase %.2f: box at %.0f (expected %.0f)", ph, c, expect)) }
        else { checks.append(String(format: "phase %.2f: BLANK OUTPUT", ph)) }
    }
    print(String(format: "%@ [%@]: median %.1f ms, p95 %.1f ms, max %.1f ms, model load %.0f ms",
                 label, fourCC(fmt), pct(times, 0.5), pct(times, 0.95), times.last!, loadMs))
    for c in checks { print("    " + c) }
}

@main struct Main {
    static func main() async {
        print("VTLowLatencyFrameInterpolation supported: \(VTLowLatencyFrameInterpolationConfiguration.isSupported)")
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else { return }
        // Usage: fibench [WxH ...]   (default: a sweep of common sizes)
        var sizes = [(640, 360), (960, 540), (1024, 576), (1280, 720), (1280, 800), (1440, 810), (1920, 1080)]
        let args = CommandLine.arguments.dropFirst().compactMap { a -> (Int, Int)? in
            let p = a.split(separator: "x").compactMap { Int($0) }; return p.count == 2 ? (p[0], p[1]) : nil
        }
        if !args.isEmpty { sizes = args }
        for (w, h) in sizes {
            await run(w, h, phases: [0.5], iterations: 60)                  // 30 -> 60
            await run(w, h, phases: [0.25, 0.5, 0.75], iterations: 60)      // 30 -> 120
            await run(w, h, phases: [0.5], iterations: 60, scale: 2)        // 30 -> 60 plus 2x upscale
        }
    }
}
