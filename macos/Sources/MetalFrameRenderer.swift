import AppKit
import CoreVideo
import IOSurface
import Metal
import QuartzCore

/// Metal presenter for the MJPEG/VT display path: draws decoded BGRA
/// IOSurface-backed CVPixelBuffers into a CAMetalLayer as a textured quad.
///
/// Replaces the per-frame `layer.contents = IOSurface` swap (which costs a full
/// CA transaction commit + render-server update ~every frame at 4K60) with a
/// direct drawable present, and takes ownership of the scaling sampler:
///   - at >= 1:1 (upscale / integer): single bilinear tap — identical to the
///     compositor's filtering, byte-exact at 1:1;
///   - at fractional downscale: an NxN grid of bilinear taps box-averaged over
///     the destination pixel's source footprint (N = ceil(srcPerDst), cap 4).
///     The compositor's plain bilinear undersamples 4K content at typical
///     window sizes (shimmer/aliasing); the box filter integrates the full
///     footprint instead.
///
/// Zero-copy: MTLTextures are bound directly onto the decoder pixel buffers'
/// IOSurfaces and CACHED BY SURFACE ID — the VT pool recycles a handful of
/// surfaces, so steady-state texture creation is zero. (CVMetalTextureCache
/// was measured creating + destroying an AGX texture EVERY frame — its
/// housekeeping flush dropped each texture as soon as the frame's usage ref
/// was released — costing ~0.6% CPU in IOKit traps at 4K60.)
/// Strictly frame-arrival driven — no render loop, no
/// draws while idle/frozen/unfocused. The drawable is only resized OUTSIDE
/// live window resizes (during live tracking the previous drawable scales with
/// the layer exactly like the old path's contents); on resize end the caller
/// re-renders the retained last frame so static content snaps back to sharp.
///
/// Failure policy: init failure or `maxConsecutiveFailures` failed draws in a
/// row signal the caller (AppDelegate) to permanently fall back to the legacy
/// `displayLayer.contents` path. Color: bgra8Unorm (non-sRGB) texture and
/// drawable + layer.colorspace = sRGB — raw byte passthrough of the decoder's
/// sRGB-tagged output, matching what CA did with the tagged IOSurface.
final class MetalFrameRenderer {
    let layer: CAMetalLayer
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let pipeline420: MTLRenderPipelineState

    /// One decoded surface as Metal textures: BGRA = (main, nil);
    /// biplanar 420 = (luma R8, interleaved chroma RG).
    private struct TexPair {
        let main: MTLTexture
        let uv: MTLTexture?
    }
    // Reused per-draw objects (avoid per-frame allocs).
    private let passDescriptor = MTLRenderPassDescriptor()
    // MTLTexture views onto the VT pool's IOSurfaces, keyed by surface ID.
    // Each texture retains its IOSurface; the dict is cleared on source-size
    // change (new pool) and capped as a leak guard.
    private var textureBySurfaceID: [UInt32: TexPair] = [:]

    private(set) var consecutiveFailures = 0
    let maxConsecutiveFailures = 30

    /// Last frame delivered — retained so resize/backing changes can re-render
    /// sharp content even when the remote screen is static (no new frames).
    private var lastPixelBuffer: CVPixelBuffer?

    // Sampling state (recomputed when source or drawable size changes)
    private var srcW = 0, srcH = 0
    private var uniforms = FrameUniforms(footprintUV: .zero, taps: 1, pad: 0)
    private var drawCount = 0

    private struct FrameUniforms {
        var footprintUV: SIMD2<Float>  // dest-pixel footprint in UV units
        var taps: Int32                // taps per axis (1 = plain bilinear)
        var pad: Int32
    }

    /// Mirrors Shaders.metal frameVertex/frameFragment — runtime fallback when
    /// no precompiled default.metallib is bundled (same pattern as YUY2 path).
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct FV { float4 pos [[position]]; float2 uv; };
    vertex FV frameVertex(uint vid [[vertex_id]]) {
        float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
        float2 u[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
        return FV { float4(p[vid],0,1), u[vid] };
    }
    struct FrameUniforms { float2 footprintUV; int taps; int pad; };
    fragment float4 frameFragment(FV in [[stage_in]],
                                  texture2d<float> tex [[texture(0)]],
                                  constant FrameUniforms& U [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        if (U.taps <= 1) return float4(tex.sample(s, in.uv).rgb, 1.0);
        float3 acc = float3(0.0);
        for (int j = 0; j < U.taps; j++) {
            for (int i = 0; i < U.taps; i++) {
                float2 off = (float2(float(i), float(j)) + 0.5) / float(U.taps) - 0.5;
                acc += tex.sample(s, in.uv + off * U.footprintUV).rgb;
            }
        }
        return float4(acc / float(U.taps * U.taps), 1.0);
    }
    // Biplanar 420 (full-range BT.601, matching JPEG/JFIF and the YUY2 path):
    // tex0 = luma (R8), tex1 = interleaved CbCr (RG). Same footprintUV taps
    // work for both planes: a Y-texel offset normalized by srcW equals the
    // UV-texel offset normalized by srcW/2.
    fragment float4 frameFragment420(FV in [[stage_in]],
                                     texture2d<float> yTex [[texture(0)]],
                                     texture2d<float> uvTex [[texture(1)]],
                                     constant FrameUniforms& U [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float yAcc = 0.0;
        float2 uvAcc = float2(0.0);
        int taps = max(U.taps, 1);
        for (int j = 0; j < taps; j++) {
            for (int i = 0; i < taps; i++) {
                float2 off = (taps <= 1) ? float2(0.0)
                    : (float2(float(i), float(j)) + 0.5) / float(taps) - 0.5;
                float2 tuv = in.uv + off * U.footprintUV;
                yAcc += yTex.sample(s, tuv).r;
                uvAcc += uvTex.sample(s, tuv).rg;
            }
        }
        float y = yAcc / float(taps * taps);
        float2 uvv = uvAcc / float(taps * taps);
        float cb = uvv.r - 0.5, cr = uvv.g - 0.5;
        return float4(saturate(float3(y + 1.402 * cr, y - 0.344136 * cb - 0.714136 * cr, y + 1.772 * cb)), 1.0);
    }
    """

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            print("Display: MetalFrameRenderer — no Metal device/queue")
            return nil
        }
        device = dev
        commandQueue = queue

        // Prefer the precompiled metallib; fall back to runtime compilation
        // when ANY needed function is missing (an older bundled metallib
        // lacks frameFragment420).
        var lib = dev.makeDefaultLibrary()
        if lib?.makeFunction(name: "frameVertex") == nil
            || lib?.makeFunction(name: "frameFragment") == nil
            || lib?.makeFunction(name: "frameFragment420") == nil {
            lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil)
        }
        guard let library = lib,
              let vfn = library.makeFunction(name: "frameVertex"),
              let ffn = library.makeFunction(name: "frameFragment"),
              let ffn420 = library.makeFunction(name: "frameFragment420") else {
            print("Display: MetalFrameRenderer — shader load failed")
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipe = try? dev.makeRenderPipelineState(descriptor: desc) else {
            print("Display: MetalFrameRenderer — pipeline create failed")
            return nil
        }
        pipeline = pipe
        desc.fragmentFunction = ffn420
        guard let pipe420 = try? dev.makeRenderPipelineState(descriptor: desc) else {
            print("Display: MetalFrameRenderer — 420 pipeline create failed")
            return nil
        }
        pipeline420 = pipe420

        let ml = CAMetalLayer()
        ml.device = dev
        ml.pixelFormat = .bgra8Unorm
        ml.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        ml.framebufferOnly = true
        ml.presentsWithTransaction = false
        // Present immediately on commit instead of scheduling through the
        // windowserver's vsync/frame-pacing machinery (FPCAMetalLayerState +
        // IOGPU notification workers cost ~0.9% CPU at 4K60 with sync on).
        // Frames arrive at <= 60fps and the compositor samples the latest
        // drawable each refresh — visually identical to layer.contents swaps,
        // which were never vsync-gated either.
        ml.displaySyncEnabled = false
        // nextDrawable returns nil promptly instead of blocking up to the
        // timeout when no drawable can be granted (occluded/minimized).
        ml.allowsNextDrawableTimeout = true
        ml.isOpaque = true
        // Frame updates must be instantaneous (matches displayLayer).
        ml.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                      "contents": NSNull(), "hidden": NSNull()]
        layer = ml
    }

    /// Sync layer geometry to the aspect-fit rect. The layer frame always
    /// tracks (cheap, in-transaction — identical live-resize behavior to the
    /// old path's contents scaling). The drawable is only reallocated outside
    /// live resize; when it changes, the retained last frame is re-rendered so
    /// static content regains full sharpness without waiting for a new frame.
    func setLayout(frame: CGRect, scale: CGFloat, deferDrawable: Bool) {
        if layer.frame != frame { layer.frame = frame }
        guard !deferDrawable else { return }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        let size = CGSize(width: max(1, round(frame.width * scale)),
                          height: max(1, round(frame.height * scale)))
        if layer.drawableSize != size {
            layer.drawableSize = size
            recomputeSampling()
            redrawLastFrame()
        }
    }

    /// Render a newly decoded frame. Returns false on failure (caller checks
    /// consecutiveFailures against maxConsecutiveFailures for fallback).
    @discardableResult
    func render(pixelBuffer pb: CVPixelBuffer) -> Bool {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        if w != srcW || h != srcH {
            srcW = w; srcH = h
            textureBySurfaceID.removeAll()  // new resolution => new VT pool
            recomputeSampling()
        }
        lastPixelBuffer = pb
        return draw(pb)
    }

    /// Re-render the retained last frame (resize end, backing change).
    func redrawLastFrame() {
        guard let pb = lastPixelBuffer else { return }
        _ = draw(pb)
    }

    func teardown() {
        layer.removeFromSuperlayer()
        lastPixelBuffer = nil
        invalidateTextureCache()
    }

    /// Drop all cached IOSurface textures. Call whenever the decoder
    /// session/pool is recreated at the SAME resolution (wake, mode
    /// re-select, decoder reset) — otherwise dead-pool surfaces stay
    /// pinned by the cache (~15-33 MB each at 4K).
    func invalidateTextureCache() {
        textureBySurfaceID.removeAll()
    }

    /// taps/footprint for the current src -> drawable scale. Aspect-fit keeps
    /// both axes at the same factor; use width. f = source texels per dest px.
    private func recomputeSampling() {
        let dw = layer.drawableSize.width
        guard srcW > 0, srcH > 0, dw > 0 else { return }
        let f = Float(srcW) / Float(dw)
        let taps: Int32 = f <= 1.05 ? 1 : Int32(min(4, Int(f.rounded(.up))))
        uniforms.taps = taps
        uniforms.footprintUV = SIMD2<Float>(f / Float(srcW), f / Float(srcH))
        if drawCount > 0 {  // skip pre-first-frame noise
            print("Display: Metal sampling — src \(srcW)x\(srcH) -> drawable \(Int(dw))x\(Int(layer.drawableSize.height)), f=\(String(format: "%.2f", f)), taps=\(taps)x\(taps)")
        }
    }

    /// MTLTexture views onto the pixel buffer's IOSurface, cached by surface ID
    /// (the VT pool recycles surfaces, so this hits steady-state). BGRA buffers
    /// back one .bgra8Unorm texture; biplanar 420 buffers back R8 luma +
    /// RG interleaved chroma so VT never pays a YUV→BGRA conversion.
    private func textures(for pb: CVPixelBuffer) -> TexPair? {
        let format = CVPixelBufferGetPixelFormatType(pb)
        let is420 = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard format == kCVPixelFormatType_32BGRA || is420 else { return nil }
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return nil }
        let sid = IOSurfaceGetID(surface)
        if let cached = textureBySurfaceID[sid] { return cached }
        func makeTex(_ pixelFormat: MTLPixelFormat, plane: Int, w: Int, h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat, width: w, height: h, mipmapped: false)
            desc.usage = .shaderRead
            desc.storageMode = .shared
            return device.makeTexture(descriptor: desc, iosurface: surface, plane: plane)
        }
        let pair: TexPair?
        if is420 {
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            let uw = CVPixelBufferGetWidthOfPlane(pb, 1), uh = CVPixelBufferGetHeightOfPlane(pb, 1)
            if let y = makeTex(.r8Unorm, plane: 0, w: w, h: h),
               let uv = makeTex(.rg8Unorm, plane: 1, w: uw, h: uh) {
                pair = TexPair(main: y, uv: uv)
            } else { pair = nil }
        } else if let tex = makeTex(.bgra8Unorm, plane: 0,
                                   w: IOSurfaceGetWidth(surface), h: IOSurfaceGetHeight(surface)) {
            pair = TexPair(main: tex, uv: nil)
        } else { pair = nil }
        guard let pair else { return nil }
        // Cap near pool size + slack: 32 entries pinned up to ~470MB-1GB
        // of dead-pool surfaces at 4K between resolution changes.
        if textureBySurfaceID.count >= 8 { textureBySurfaceID.removeAll() }
        textureBySurfaceID[sid] = pair
        return pair
    }

    private func draw(_ pb: CVPixelBuffer) -> Bool {
        // Zero drawable size (offscreen/minimized transition): skip
        // WITHOUT counting a failure — counting drove the permanent
        // legacy fallback after 30 occluded frames.
        guard layer.drawableSize.width > 0, layer.drawableSize.height > 0 else { return true }
        guard let texPair = textures(for: pb) else {
            return fail("IOSurface texture create")
        }
        // nextDrawable can block ~vsync under back-pressure and returns nil
        // after the drawable timeout (device loss, offscreen edge cases).
        guard let drawable = layer.nextDrawable() else {
            return fail("nextDrawable nil")
        }
        guard let cmdBuf = commandQueue.makeCommandBuffer() else {
            return fail("command buffer")
        }
        passDescriptor.colorAttachments[0].texture = drawable.texture
        passDescriptor.colorAttachments[0].loadAction = .dontCare  // quad covers everything
        passDescriptor.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return fail("encoder")
        }
        enc.setRenderPipelineState(texPair.uv == nil ? pipeline : pipeline420)
        enc.setFragmentTexture(texPair.main, index: 0)
        if let uvTex = texPair.uv { enc.setFragmentTexture(uvTex, index: 1) }
        var u = uniforms
        enc.setFragmentBytes(&u, length: MemoryLayout<FrameUniforms>.size, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmdBuf.present(drawable)
        // Hold the pixel buffer itself (not just its IOSurface via the
        // cached texture) until the GPU finishes: the VT pool may recycle
        // the surface under back-pressure or redrawLastFrame timing that
        // outlasts the caller's 2-frame retention.
        cmdBuf.addCompletedHandler { _ in _ = pb }
        cmdBuf.commit()
        consecutiveFailures = 0
        drawCount += 1
        if drawCount == 1 {
            print("Display: Metal render path active — src \(srcW)x\(srcH), drawable \(Int(layer.drawableSize.width))x\(Int(layer.drawableSize.height)), taps=\(uniforms.taps)")
        }
        return true
    }

    private func fail(_ what: String) -> Bool {
        consecutiveFailures += 1
        if consecutiveFailures <= 3 || consecutiveFailures % 10 == 0 {
            print("Display: Metal draw failed (\(what), \(consecutiveFailures) consecutive)")
        }
        return false
    }
}
