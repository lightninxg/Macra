// Probe: which frame sizes does Apple's low-latency interpolation model accept on this Mac, and how fast is each?
// Also times Apple's optical-flow processor (macOS 15.4+) as an alternative motion source.
//
// Build: swiftc -O -parse-as-library probe.swift -o probe
// Run:   ./probe sizes 2>/dev/null        (interpolation size sweep)
//        ./probe flow 2>/dev/null         (optical flow timing)

import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

func makeBuffer(_ w: Int, _ h: Int, _ fmt: OSType, _ extra: [String: Any]) -> CVPixelBuffer? {
    var attrs = extra
    attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, fmt, attrs as CFDictionary, &pb)
    return pb
}

func fillNoise(_ pb: CVPixelBuffer, shift: Int) {
    CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    guard CVPixelBufferIsPlanar(pb) else { return }
    let yb = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    for y in 0..<h { for x in 0..<w {
        let xs = x - shift
        yb[y * ys + x] = UInt8(60 + ((xs / 24 + y / 24) % 2) * 60 + ((xs * 7 + y * 13) % 31))
    } }
    memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 128,
           CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
}

func process(_ p: VTFrameProcessor, _ params: VTFrameProcessorParameters) async -> Error? {
    await withCheckedContinuation { k in p.process(parameters: params) { _, e in k.resume(returning: e) } }
}

func probeInterp(_ w: Int, _ h: Int) async {
    let t0 = now()
    guard let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: 1) else {
        print("\(w)x\(h): rejected at configuration"); return
    }
    let p = VTFrameProcessor()
    do { try p.startSession(configuration: cfg) } catch { print("\(w)x\(h): startSession failed"); return }
    defer { p.endSession() }
    let fmt = cfg.supportedPixelFormats.first ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    guard let a = makeBuffer(w, h, fmt, cfg.sourcePixelBufferAttributes), let b = makeBuffer(w, h, fmt, cfg.sourcePixelBufferAttributes) else { return }
    fillNoise(a, shift: 0); fillNoise(b, shift: 12)
    var times: [Double] = []
    for i in 0..<14 {
        guard let d = makeBuffer(w, h, fmt, cfg.destinationPixelBufferAttributes),
              let params = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 + 2), timescale: 60))!,
                previousFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2), timescale: 60))!,
                interpolationPhase: [0.5],
                destinationFrames: [VTFrameProcessorFrame(buffer: d, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 + 1), timescale: 60))!])
        else { print("\(w)x\(h): parameters rejected"); return }
        let s = now()
        if await process(p, params) != nil { print(String(format: "%dx%d: unsupported (failed after %.0f ms)", w, h, now() - t0)); return }
        if i >= 4 { times.append(now() - s) }
    }
    times.sort()
    print(String(format: "%dx%d: OK  median %.1f ms  (%.2f ms per megapixel)", w, h, times[times.count / 2], times[times.count / 2] / (Double(w * h) / 1e6)))
}

func probeFlow(_ w: Int, _ h: Int, _ q: VTOpticalFlowConfiguration.QualityPrioritization) async {
    guard let cfg = VTOpticalFlowConfiguration(frameWidth: w, frameHeight: h, qualityPrioritization: q, revision: VTOpticalFlowConfiguration.defaultRevision) else {
        print("flow \(w)x\(h): rejected"); return
    }
    let p = VTFrameProcessor()
    do { try p.startSession(configuration: cfg) } catch { print("flow \(w)x\(h): startSession failed: \(error.localizedDescription)"); return }
    defer { p.endSession() }
    let fmt = cfg.frameSupportedPixelFormats.first?.uint32Value ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let dAttrs = cfg.destinationPixelBufferAttributes
    let dw = dAttrs[kCVPixelBufferWidthKey as String] as? Int ?? w, dh = dAttrs[kCVPixelBufferHeightKey as String] as? Int ?? h
    let dfmt = (dAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
        ?? ((dAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? [NSNumber])?.first?.uint32Value ?? kCVPixelFormatType_TwoComponent16Half)
    guard let a = makeBuffer(w, h, fmt, cfg.sourcePixelBufferAttributes), let b = makeBuffer(w, h, fmt, cfg.sourcePixelBufferAttributes) else { print("flow: src alloc failed"); return }
    fillNoise(a, shift: 0); fillNoise(b, shift: 12)
    var times: [Double] = []
    for i in 0..<14 {
        guard let f = makeBuffer(dw, dh, dfmt, dAttrs), let bk = makeBuffer(dw, dh, dfmt, dAttrs),
              let flow = VTFrameProcessorOpticalFlow(forwardFlow: f, backwardFlow: bk),
              let params = VTOpticalFlowParameters(
                sourceFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2), timescale: 60))!,
                nextFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 + 2), timescale: 60))!,
                submissionMode: .sequential, destinationOpticalFlow: flow)
        else { print("flow \(w)x\(h): buffers/params rejected (dest \(dw)x\(dh) fmt \(dfmt))"); return }
        let s = now()
        if let e = await process(p, params) { print("flow \(w)x\(h): failed: \(e.localizedDescription)"); return }
        if i >= 4 { times.append(now() - s) }
    }
    times.sort()
    print(String(format: "flow %dx%d (%@): median %.1f ms, output %dx%d", w, h, q == .normal ? "normal" : "quality", times[times.count / 2], dw, dh))
}

@main struct Main {
    static func main() async {
        let mode = CommandLine.arguments.dropFirst().first ?? "sizes"
        let explicit = CommandLine.arguments.dropFirst(2).compactMap { a -> (Int, Int)? in
            let p = a.split(separator: "x").compactMap { Int($0) }; return p.count == 2 ? (p[0], p[1]) : nil
        }
        if mode == "flow" {
            for (w, h) in explicit.isEmpty ? [(640, 360), (960, 540), (1280, 720), (1920, 1080)] : explicit {
                await probeFlow(w, h, .normal)
            }
            return
        }
        let sizes: [(Int, Int)] = explicit.isEmpty ? [
            // 16:9 between 720p and 1080p
            (1152, 648), (1344, 756), (1408, 792), (1536, 864), (1664, 936), (1728, 972), (1792, 1008), (2048, 1152),
            // candidate tiles for covering 1920x1080
            (1024, 1080), (1024, 1088), (1088, 1080), (1152, 1080), (1280, 1080), (960, 1080),
            (1920, 576), (1920, 544), (1920, 640), (1920, 608), (1920, 1088),
            (960, 544), (1024, 544), (1024, 608), (1024, 640), (1152, 640), (1280, 640), (1280, 704), (1280, 768),
            // other common sizes
            (1024, 768), (1280, 960), (1440, 1080), (1440, 900), (1680, 1050), (1366, 768), (1280, 1024),
            (854, 480), (848, 480), (768, 432), (832, 468), (896, 504), (512, 288), (1024, 1024), (768, 768),
        ] : explicit
        for (w, h) in sizes { await probeInterp(w, h) }
    }
}
