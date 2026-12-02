import Foundation
import Metal
import CoreVideo
import IOSurface
import QuartzCore

public enum MacraError: Error, CustomStringConvertible {
    case noMetal
    case shader(String)
    case allocation(String)
    case videoToolbox(String)
    case unsupported(String)

    public var description: String {
        switch self {
        case .noMetal: return "Metal is not available"
        case .shader(let s): return "Shader error: \(s)"
        case .allocation(let s): return "Allocation failed: \(s)"
        case .videoToolbox(let s): return "VideoToolbox: \(s)"
        case .unsupported(let s): return "Unsupported: \(s)"
        }
    }
}

struct PresentParams { var x: Float, y: Float, w: Float, h: Float, bicubic: Int32, brightness: Float, contrast: Float, saturation: Float, sharpness: Float }

/// Adjustments applied when a frame is drawn to the screen. The defaults leave the picture untouched.
public struct PictureSettings: Equatable {
    public var brightness: Float = 0    // added to every colour, -0.15 ... 0.15
    public var contrast: Float = 1      // 0.7 ... 1.3
    public var saturation: Float = 1    // 0 = grey, 1 = unchanged, 2 = vivid
    public var sharpness: Float = 0     // 0 = unchanged ... 1.5 = strong
    public init() {}
}

/// The two planes of a 4:2:0 biplanar pixel buffer, viewed as Metal textures without copying.
public struct Planes {
    public let y: MTLTexture    // r8Unorm, full size
    public let uv: MTLTexture   // rg8Unorm, half size
}

/// Owns the Metal device, the compiled kernels, and zero-copy texture views of pixel buffers.
public final class GPU {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    private let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private var textureCache: [UInt64: MTLTexture] = [:]
    private let lock = NSLock()
    private var probeTextures: [MTLTexture] = []

    public init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw MacraError.noMetal }
        device = d
        queue = q
        let opts = MTLCompileOptions()
        opts.mathMode = .fast
        do { library = try d.makeLibrary(source: Shaders.source, options: opts) }
        catch { throw MacraError.shader("\(error)") }
    }

    func pipeline(_ name: String) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = pipelines[name] { return p }
        guard let fn = library.makeFunction(name: name) else { throw MacraError.shader("missing kernel \(name)") }
        let p = try device.makeComputePipelineState(function: fn)
        pipelines[name] = p
        return p
    }

    /// Zero-copy Metal views of a biplanar 4:2:0 pixel buffer. The buffer must be IOSurface-backed.
    public func planes(_ pb: CVPixelBuffer) throws -> Planes {
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else {
            throw MacraError.allocation("pixel buffer is not IOSurface-backed")
        }
        return Planes(y: try texture(surface, plane: 0, format: .r8Unorm),
                      uv: try texture(surface, plane: 1, format: .rg8Unorm))
    }

    private func texture(_ surface: IOSurfaceRef, plane: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let key = UInt64(IOSurfaceGetID(surface)) << 8 | UInt64(plane)
        lock.lock(); defer { lock.unlock() }
        if let t = textureCache[key], t.iosurface === surface { return t }
        if textureCache.count > 512 { textureCache.removeAll() }   // textures keep their surfaces alive; stay bounded
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: IOSurfaceGetWidthOfPlane(surface, plane),
            height: IOSurfaceGetHeightOfPlane(surface, plane),
            mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d, iosurface: surface, plane: plane) else {
            throw MacraError.allocation("texture view of plane \(plane)")
        }
        textureCache[key] = t
        return t
    }

    /// A GPU-only texture (not visible to VideoToolbox), for intermediate results.
    public func makeTexture(_ w: Int, _ h: Int, _ format: MTLPixelFormat) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw MacraError.allocation("texture \(w)x\(h)") }
        return t
    }

    /// Encodes one compute kernel covering a `width` x `height` grid.
    func encode<P>(_ cb: MTLCommandBuffer, _ kernel: String, textures: [MTLTexture], params: P, width: Int, height: Int) throws {
        let p = try pipeline(kernel)
        guard let enc = cb.makeComputeCommandEncoder() else { throw MacraError.allocation("compute encoder") }
        enc.setComputePipelineState(p)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        var params = params
        withUnsafeBytes(of: &params) { enc.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        let tw = p.threadExecutionWidth, th = max(1, p.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: min(th, 16), depth: 1))
        enc.endEncoding()
    }

    /// Commits and blocks until the GPU is done. Returns GPU execution time in milliseconds.
    @discardableResult
    func finish(_ cb: MTLCommandBuffer) -> Double {
        cb.commit()
        cb.waitUntilCompleted()
        return (cb.gpuEndTime - cb.gpuStartTime) * 1000
    }

    /// Draws a video frame into an RGB texture (for example a display drawable), aspect-fitted and centred.
    public func present(_ pb: CVPixelBuffer, into texture: MTLTexture, commandBuffer cb: MTLCommandBuffer, bicubic: Bool = true,
                        picture: PictureSettings = PictureSettings()) throws {
        let p = try planes(pb)
        let sw = Float(p.y.width), sh = Float(p.y.height), dw = Float(texture.width), dh = Float(texture.height)
        let scale = min(dw / sw, dh / sh)
        let w = (sw * scale).rounded(), h = (sh * scale).rounded()
        let exact = Int(w) == p.y.width && Int(h) == p.y.height
        try encode(cb, "present_nv12", textures: [p.y, p.uv, texture],
                   params: PresentParams(x: ((dw - w) / 2).rounded(), y: ((dh - h) / 2).rounded(), w: w, h: h, bicubic: (bicubic && !exact) ? 1 : 0,
                                         brightness: picture.brightness, contrast: picture.contrast, saturation: picture.saturation, sharpness: picture.sharpness),
                   width: texture.width, height: texture.height)
    }

    // MARK: Keep-awake load
    //
    // Apple-silicon GPUs clock down sharply when they are only busy in short bursts (a few ms, 30 times a
    // second), which makes each burst take about three times longer than at full clock. A small continuous
    // dummy load keeps the clock up. It costs power, so it is optional.

    private var spinnerRunning = false
    private var spinnerThread: Thread?
    private lazy var spinnerQueue: MTLCommandQueue? = device.makeCommandQueue()

    /// Starts the keep-awake load: dummy bursts of `size` x `size` pixels, `inFlight` of them queued at any
    /// time (0 pause between them when `idleMicroseconds` is 0). Smaller bursts with more in flight keep
    /// the GPU just as busy while making real work wait less for a burst to finish.
    public func startKeepAwake(idleMicroseconds: Int, size: Int = 256, radius: Int = 2, inFlight: Int = 1) throws {
        stopKeepAwake()
        let textures = try [makeTexture(size, size, .r8Unorm), makeTexture(size, size, .r8Unorm), makeTexture(size, size, .r8Unorm)]
        guard let q = spinnerQueue else { throw MacraError.noMetal }
        spinnerRunning = true
        let t = Thread { [weak self] in
            var queued: [MTLCommandBuffer] = []
            while let self, self.spinnerRunning {
                guard let cb = q.makeCommandBuffer() else { break }
                try? self.encode(cb, "bench_sad", textures: textures, params: Int32(radius), width: size, height: size)
                cb.commit()
                queued.append(cb)
                if queued.count >= max(1, inFlight) { queued.removeFirst().waitUntilCompleted() }
                if idleMicroseconds > 0 { usleep(UInt32(idleMicroseconds)) }
            }
        }
        t.qualityOfService = .utility
        t.start()
        spinnerThread = t
    }

    public func stopKeepAwake() {
        spinnerRunning = false
        spinnerThread = nil
    }

    /// Diagnostic: runs a fixed 1080p workload synchronously and reports where the time went, in ms:
    /// wait before the GPU started, GPU execution, and total wall time.
    public func probeBurst(radius: Int = 2) throws -> (startDelay: Double, execution: Double, wall: Double) {
        if probeTextures.isEmpty {
            probeTextures = try [makeTexture(1920, 1080, .r8Unorm), makeTexture(1920, 1080, .r8Unorm), makeTexture(1920, 1080, .r8Unorm)]
        }
        let cb = queue.makeCommandBuffer()!
        try encode(cb, "bench_sad", textures: probeTextures, params: Int32(radius), width: 1920, height: 1080)
        let t0 = CACurrentMediaTime()
        cb.commit()
        cb.waitUntilCompleted()
        let t1 = CACurrentMediaTime()
        return ((cb.gpuStartTime - t0) * 1000, (cb.gpuEndTime - cb.gpuStartTime) * 1000, (t1 - t0) * 1000)
    }

    /// Calibration: texture fetches per second this GPU sustains in a block-matching style loop.
    public func benchmarkFetchRate(width: Int, height: Int, radius: Int, linear: Bool) throws -> (ms: Double, fetchesPerSecond: Double) {
        let a = try makeTexture(width, height, .r8Unorm), b = try makeTexture(width, height, .r8Unorm), d = try makeTexture(width, height, .r8Unorm)
        var best = Double.infinity
        for _ in 0..<6 {
            let cb = queue.makeCommandBuffer()!
            try encode(cb, linear ? "bench_sad_linear" : "bench_sad", textures: [a, b, d], params: Int32(radius), width: width, height: height)
            best = min(best, finish(cb))
        }
        let n = 2 * radius + 1
        return (best, Double(width * height * n * n * 2) / (best / 1000))
    }
}

/// Pool of IOSurface-backed 4:2:0 buffers that both Metal and VideoToolbox can use.
public final class BufferPool {
    public let width: Int, height: Int
    private let pool: CVPixelBufferPool

    public init(width: Int, height: Int, extra: [String: Any] = [:]) throws {
        self.width = width; self.height = height
        var attrs = extra
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        guard let p else { throw MacraError.allocation("pixel buffer pool \(width)x\(height)") }
        pool = p
    }

    public func make() throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { throw MacraError.allocation("pixel buffer \(width)x\(height)") }
        return pb
    }
}
