import CoreMedia
import CoreVideo
import EzcapKit
import Metal
import QuartzCore
import simd

/// Turns captured frames into BGRA images on the GPU, draws them to the
/// preview layer and hands them to the virtual camera.
///
/// Raw frames from the helper are unpacked straight from its shared memory
/// (NV12, YUY2, bottom-up BGR24, P010); frames from macOS's capture arrive as
/// IOSurface-backed pixel buffers (420v, yuvs). Both end up in one BGRA
/// pixel buffer per frame, so the preview and the camera see the same image.
/// Frames are presented as soon as they're ready, without waiting for vsync.
final class VideoPipeline: @unchecked Sendable {
    struct Stats {
        var frames = 0
        var presented = 0
        var bytes = 0
        var dropped = 0
        /// Frame arrival (end of USB transfer) to on screen, seconds.
        var latency: Double = 0
        /// Frame arrival to this process receiving it, seconds.
        var delivery: Double = 0
        var size = CGSize.zero
        var format = ""
    }

    let device: MTLDevice
    let layer = CAMetalLayer()
    /// Called with each finished BGRA frame (after the GPU is done).
    var onOutput: ((CVPixelBuffer, CMTime) -> Void)?
    /// Called on the capture thread when the frame size changes.
    var onSizeChange: ((CGSize) -> Void)?

    private let queue: MTLCommandQueue
    private let unpackRaw: MTLComputePipelineState
    private let convertBiplanar: MTLComputePipelineState
    private let convertPacked: MTLComputePipelineState
    private let draw: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var lastSequence: UInt32?

    private let lock = NSLock()
    private var _stats = Stats()
    private var drawableSize = CGSize.zero

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EzcapError("Metal isn't available on this Mac.")
        }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: Self.shaders, options: nil)
        func compute(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        unpackRaw = try compute("unpackRaw")
        convertBiplanar = try compute("convertBiplanar")
        convertPacked = try compute("convertPacked")
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "fullscreenQuad")
        desc.fragmentFunction = library.makeFunction(name: "drawRGB")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        draw = try device.makeRenderPipelineState(descriptor: desc)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.displaySyncEnabled = false
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    var stats: Stats {
        lock.lock()
        defer { lock.unlock() }
        return _stats
    }

    func resetStats() {
        lock.lock()
        let size = _stats.size, format = _stats.format
        _stats = Stats()
        _stats.size = size
        _stats.format = format
        lastSequence = nil
        lock.unlock()
    }

    /// Call from the main thread when the preview's backing size changes.
    func setDrawableSize(_ size: CGSize) {
        lock.lock()
        drawableSize = size
        lock.unlock()
        layer.drawableSize = size
    }

    // MARK: - Frames

    /// A frame from the helper (its shared memory, or a copy).
    func process(_ frame: RawClient.Frame) {
        let format: UInt32 = switch frame.format {
        case .nv12: 0
        case .yuy2: 1
        case .bgr24: 2
        case .p010: 3
        }
        let label = switch frame.format {
        case .nv12: "NV12"
        case .yuy2: "YUY2"
        case .bgr24: "RGB24"
        case .p010: "P010"
        }
        if let last = lastSequence, frame.sequence > last + 1 {
            lock.lock()
            _stats.dropped += Int(frame.sequence - last - 1)
            lock.unlock()
        }
        lastSequence = frame.sequence
        guard let (output, texture, keep) = begin(width: frame.width, height: frame.height, format: label,
                                                  bytes: frame.size, timestamp: frame.timestamp),
            let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { return }
        var info = SIMD4<UInt32>(UInt32(frame.width), UInt32(frame.height), format, 0)
        // Uncompressed video from the card is BT.709, limited range.
        var conversion = Self.conversion(bt601: false, fullRange: false)
        encoder.setComputePipelineState(unpackRaw)
        encoder.setBuffer(frame.buffer, offset: frame.offset, index: 0)
        encoder.setBytes(&info, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 1)
        encoder.setBytes(&conversion, length: MemoryLayout<Conversion>.stride, index: 2)
        encoder.setTexture(texture, index: 0)
        dispatch(encoder, unpackRaw, frame.width, frame.height)
        encoder.endEncoding()
        finish(commands, output: output, texture: texture, keep: keep, timestamp: frame.timestamp)
    }

    /// A frame from macOS's capture (AVFoundation).
    func process(_ pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        guard let cache = textureCache else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        let type = CVPixelBufferGetPixelFormatType(pixelBuffer)
        var inputs: [CVMetalTexture] = []
        func plane(_ index: Int, _ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
            var texture: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, format, w, h, index, &texture)
            guard let texture else { return nil }
            inputs.append(texture)
            return CVMetalTextureGetTexture(texture)
        }
        let pipeline: MTLComputePipelineState
        let planes: [MTLTexture?]
        let label: String
        switch type {
        case kCVPixelFormatType_422YpCbCr8_yuvs:
            (pipeline, planes, label) = (convertPacked, [plane(0, .gbgr422, width, height)], "yuvs")
        case kCVPixelFormatType_422YpCbCr8:
            (pipeline, planes, label) = (convertPacked, [plane(0, .bgrg422, width, height)], "2vuy")
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            (pipeline, planes, label) = (convertBiplanar, [plane(0, .r8Unorm, width, height),
                                                           plane(1, .rg8Unorm, width / 2, height / 2)], "420v")
        default:
            return
        }
        guard planes.allSatisfy({ $0 != nil }),
            let (output, texture, keep) = begin(width: width, height: height, format: label, bytes: 0, timestamp: timestamp),
            let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { return }
        let matrix = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        var conversion = Self.conversion(bt601: matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String),
                                         fullRange: type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        encoder.setComputePipelineState(pipeline)
        for (i, texture) in planes.enumerated() { encoder.setTexture(texture, index: i) }
        encoder.setTexture(texture, index: 2)
        encoder.setBytes(&conversion, length: MemoryLayout<Conversion>.stride, index: 0)
        dispatch(encoder, pipeline, width, height)
        encoder.endEncoding()
        finish(commands, output: output, texture: texture, keep: keep + inputs, timestamp: timestamp)
    }

    /// Stats, and an output pixel buffer wrapped as a writable texture.
    private func begin(width: Int, height: Int, format: String, bytes: Int, timestamp: CMTime)
        -> (CVPixelBuffer, MTLTexture, [CVMetalTexture])?
    {
        let size = CGSize(width: width, height: height)
        lock.lock()
        let sizeChanged = _stats.size != size
        _stats.size = size
        _stats.format = format
        _stats.frames += 1
        _stats.bytes += bytes
        _stats.delivery = CACurrentMediaTime() - timestamp.seconds
        lock.unlock()
        if sizeChanged { onSizeChange?(size) }

        if pool == nil || poolSize != (width, height) {
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary,
                                    attributes as CFDictionary, &pool)
            poolSize = (width, height)
        }
        var output: CVPixelBuffer?
        guard let pool, let cache = textureCache,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output
        else { return nil }
        var wrapped: CVMetalTexture?
        let usage = [kCVMetalTextureUsage as String: MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue]
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, output, usage as CFDictionary, .bgra8Unorm,
                                                  width, height, 0, &wrapped)
        guard let wrapped, let texture = CVMetalTextureGetTexture(wrapped) else { return nil }
        return (output, texture, [wrapped])
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ w: Int, _ h: Int) {
        encoder.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    /// Draw the converted frame to the preview, present, and pass it on.
    private func finish(_ commands: MTLCommandBuffer, output: CVPixelBuffer, texture: MTLTexture,
                        keep: [CVMetalTexture], timestamp: CMTime) {
        lock.lock()
        let target = drawableSize
        lock.unlock()
        if target.width > 0, target.height > 0, let drawable = layer.nextDrawable() {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            pass.colorAttachments[0].storeAction = .store
            if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
                let video = CGSize(width: texture.width, height: texture.height)
                let fit = aspectFit(video, in: CGSize(width: drawable.texture.width, height: drawable.texture.height))
                encoder.setViewport(MTLViewport(originX: fit.minX, originY: fit.minY, width: fit.width,
                                                height: fit.height, znear: 0, zfar: 1))
                encoder.setRenderPipelineState(draw)
                encoder.setFragmentTexture(texture, index: 0)
                // Bicubic only when enlarging; it doesn't help when shrinking.
                var bicubic: UInt32 = fit.width > video.width + 0.5 ? 1 : 0
                encoder.setFragmentBytes(&bicubic, length: 4, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.endEncoding()
            }
            let arrival = timestamp.seconds
            drawable.addPresentedHandler { [weak self] presented in
                guard let self, presented.presentedTime > 0 else { return }
                lock.lock()
                _stats.presented += 1
                _stats.latency = presented.presentedTime - arrival
                lock.unlock()
            }
            commands.present(drawable)
        }
        let onOutput = self.onOutput
        commands.addCompletedHandler { _ in
            withExtendedLifetime(keep) {}
            onOutput?(output, timestamp)
        }
        commands.commit()
    }

    // MARK: - Colour

    struct Conversion {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
    }

    /// rgb = matrix * (ycbcr - offset), with the range expansion folded in.
    static func conversion(bt601: Bool, fullRange: Bool) -> Conversion {
        let (kr, kb): (Float, Float) = bt601 ? (0.299, 0.114) : (0.2126, 0.0722)
        let kg = 1 - kr - kb
        let crR = 2 * (1 - kr), cbB = 2 * (1 - kb)
        let yuv = simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -cbB * kb / kg, cbB), SIMD3(crR, -crR * kr / kg, 0)))
        if fullRange { return Conversion(matrix: yuv, offset: SIMD3(0, 0.5, 0.5)) }
        let range = simd_float3x3(diagonal: SIMD3(255 / 219, 255 / 224, 255 / 224))
        return Conversion(matrix: yuv * range, offset: SIMD3(16 / 255, 128 / 255, 128 / 255))
    }

    static let shaders = """
        #include <metal_stdlib>
        using namespace metal;

        struct Conversion { float3x3 matrix; float3 offset; };
        constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);

        // Frames from the helper. info: width, height, layout
        // (0 NV12, 1 YUY2, 2 BGR24 bottom row first, 3 P010).
        kernel void unpackRaw(device const uchar *src [[buffer(0)]],
                              constant uint4 &info [[buffer(1)]],
                              constant Conversion &conv [[buffer(2)]],
                              texture2d<float, access::write> dst [[texture(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
            uint w = info.x, h = info.y, x = gid.x, y = gid.y;
            if (x >= w || y >= h) return;
            float3 rgb;
            if (info.z == 2) {
                uint i = ((h - 1 - y) * w + x) * 3;
                rgb = float3(src[i + 2], src[i + 1], src[i]) / 255.0;
            } else {
                float luma;
                float2 chroma = 0;
                if (info.z == 0 || info.z == 3) {
                    bool wide = info.z == 3;   // P010: 16-bit little-endian, top 10 bits used
                    device const ushort *src16 = (device const ushort *)src;
                    luma = wide ? (src16[y * w + x] >> 6) * (255.0 / 1023.0) : src[y * w + x];
                    // Bilinear chroma, as a sampler does for 420v from macOS.
                    int cw = w / 2, ch = h / 2;
                    float2 pos = (float2(x, y) + 0.5) / 2.0 - 0.5;
                    int2 p0 = int2(floor(pos));
                    float2 f = pos - float2(p0);
                    for (int dy = 0; dy < 2; dy++) {
                        for (int dx = 0; dx < 2; dx++) {
                            int cx = clamp(p0.x + dx, 0, cw - 1), cy = clamp(p0.y + dy, 0, ch - 1);
                            float weight = (dx ? f.x : 1 - f.x) * (dy ? f.y : 1 - f.y);
                            uint k = (cy * cw + cx) * 2;
                            float2 c = wide ? float2(src16[w * h + k] >> 6, src16[w * h + k + 1] >> 6) * (255.0 / 1023.0)
                                            : float2(src[w * h + k], src[w * h + k + 1]);
                            chroma += weight * c;
                        }
                    }
                } else {
                    // Y0 Cb Y1 Cr; odd pixels take the mean of their pair's and the next pair's chroma.
                    uint i = (y * w + (x & ~1u)) * 2;
                    luma = src[i + (x & 1u) * 2];
                    chroma = float2(src[i + 1], src[i + 3]);
                    if ((x & 1u) && x + 1 < w) chroma = (chroma + float2(src[i + 5], src[i + 7])) / 2;
                }
                rgb = saturate(conv.matrix * (float3(luma, chroma) / 255.0 - conv.offset));
            }
            dst.write(float4(rgb, 1), gid);
        }

        // 420v from macOS: luma plane plus half-size CbCr plane.
        kernel void convertBiplanar(texture2d<float> luma [[texture(0)]],
                                    texture2d<float> chroma [[texture(1)]],
                                    texture2d<float, access::write> dst [[texture(2)]],
                                    constant Conversion &conv [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
            float3 ycc = float3(luma.sample(linearSampler, uv).r, chroma.sample(linearSampler, uv).rg);
            dst.write(float4(saturate(conv.matrix * (ycc - conv.offset)), 1), gid);
        }

        // yuvs/2vuy from macOS, sampled as gbgr422/bgrg422: G = Y, B = Cb, R = Cr.
        kernel void convertPacked(texture2d<float> packed [[texture(0)]],
                                  texture2d<float, access::write> dst [[texture(2)]],
                                  constant Conversion &conv [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
            float4 p = packed.sample(linearSampler, uv);
            dst.write(float4(saturate(conv.matrix * (float3(p.g, p.b, p.r) - conv.offset)), 1), gid);
        }

        struct VOut { float4 position [[position]]; float2 uv; };

        vertex VOut fullscreenQuad(uint vid [[vertex_id]]) {
            float2 uv = float2(vid & 1, vid >> 1);
            VOut out;
            out.position = float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1);
            out.uv = uv;
            return out;
        }

        // Catmull-Rom bicubic in 9 bilinear taps: keeps text sharp when enlarged.
        float4 catmullRom(texture2d<float> tex, float2 uv) {
            float2 size = float2(tex.get_width(), tex.get_height());
            float2 pos = uv * size;
            float2 p1 = floor(pos - 0.5) + 0.5;
            float2 f = pos - p1;
            float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
            float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
            float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
            float2 w3 = f * f * (-0.5 + 0.5 * f);
            float2 w12 = w1 + w2;
            float2 t0 = (p1 - 1) / size, t3 = (p1 + 2) / size, t12 = (p1 + w2 / w12) / size;
            float4 r = 0;
            r += tex.sample(linearSampler, float2(t0.x, t0.y)) * w0.x * w0.y;
            r += tex.sample(linearSampler, float2(t12.x, t0.y)) * w12.x * w0.y;
            r += tex.sample(linearSampler, float2(t3.x, t0.y)) * w3.x * w0.y;
            r += tex.sample(linearSampler, float2(t0.x, t12.y)) * w0.x * w12.y;
            r += tex.sample(linearSampler, float2(t12.x, t12.y)) * w12.x * w12.y;
            r += tex.sample(linearSampler, float2(t3.x, t12.y)) * w3.x * w12.y;
            r += tex.sample(linearSampler, float2(t0.x, t3.y)) * w0.x * w3.y;
            r += tex.sample(linearSampler, float2(t12.x, t3.y)) * w12.x * w3.y;
            r += tex.sample(linearSampler, float2(t3.x, t3.y)) * w3.x * w3.y;
            return r;
        }

        fragment float4 drawRGB(VOut in [[stage_in]],
                                texture2d<float> tex [[texture(0)]],
                                constant uint &bicubic [[buffer(0)]]) {
            float4 c = bicubic ? catmullRom(tex, in.uv) : tex.sample(linearSampler, in.uv);
            return float4(saturate(c.rgb), 1);
        }
        """
}

/// Largest rect with `content`'s aspect ratio centred in `bounds`.
func aspectFit(_ content: CGSize, in bounds: CGSize) -> CGRect {
    guard content.width > 0, content.height > 0 else { return CGRect(origin: .zero, size: bounds) }
    let scale = min(bounds.width / content.width, bounds.height / content.height)
    let size = CGSize(width: content.width * scale, height: content.height * scale)
    return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                  width: size.width, height: size.height)
}
