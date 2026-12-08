import Metal
import QuartzCore
import UIKit

/// Runtime-compiled Metal renderer for the Dynamic Island genie card transition.
///
/// Matches `DictationWaveformRenderer` by compiling its MSL source via `MTLDevice.makeLibrary(source:options:)` at
/// runtime, so building the app (including CI runners without a Metal Toolchain) requires zero `.metal` files.
@MainActor enum ShareCardGenieRenderer {
    /// 16-byte-aligned uniform block matching `GenieUniforms` in the MSL source below.
    struct Uniforms {
        var stageSize: SIMD2<Float>
        var shadowPad: Float
        var clipTop: Float
        var cardRect: SIMD4<Float>
        var neckWidth: Float
        var slide: Float
        var pinch: Float
        var stretch: Float
        var opacity: Float
        var _pad0: Float = 0
        var _pad1: Float = 0
        var _pad2: Float = 0
    }

    final class Compiled: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState

        init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState) {
            self.device = device
            self.queue = queue
            self.pipeline = pipeline
        }
    }

    private static var cached: Compiled?
    private static var prewarmStarted = false
    private static var failed = false

    /// Compiles the shader pipeline on a background thread ahead of the first open frame (while the system share sheet
    /// initializes over XPC) so frame 0 renders immediately with zero main-thread shader compilation stall.
    static func prewarm() {
        guard cached == nil, !failed, !prewarmStarted else { return }
        guard let device = MTLCreateSystemDefaultDevice() else {
            failed = true
            return
        }
        prewarmStarted = true
        device.makeLibrary(source: shaderSource, options: nil) { library, _ in
            let built = library.flatMap { buildPipeline(device: device, library: $0) }
            Task { @MainActor in
                if let built {
                    if cached == nil {
                        cached = built
                    }
                } else if cached == nil {
                    failed = true
                }
            }
        }
    }

    /// Returns the shared compiled pipeline, compiling synchronously once if `prewarm()` has not finished yet.
    static func shared() -> Compiled? {
        if let cached { return cached }
        guard !failed, let device = MTLCreateSystemDefaultDevice() else {
            failed = true
            return nil
        }
        guard let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let built = buildPipeline(device: device, library: library)
        else {
            failed = true
            return nil
        }
        cached = built
        return built
    }

    private nonisolated static func buildPipeline(device: MTLDevice, library: MTLLibrary) -> Compiled? {
        guard let queue = device.makeCommandQueue(),
              let vertex = library.makeFunction(name: "shareCardGenieVertex"),
              let fragment = library.makeFunction(name: "shareCardGenieFragment")
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        // Single fullscreen triangle over a freshly cleared transparent drawable; CAMetalLayer composites the
        // premultiplied alpha output directly onto the blurred backdrop.
        descriptor.colorAttachments[0].isBlendingEnabled = false
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        return Compiled(device: device, queue: queue, pipeline: pipeline)
    }

    /// Uploads a `UIImage` snapshot (card viewport + baked drop shadow) into an sRGB-compatible premultiplied
    /// `.bgra8Unorm` `MTLTexture`.
    static func makeTexture(from image: UIImage, device: MTLDevice) -> MTLTexture? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { return nil }

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else { return false }
            // CGBitmapContext stores row 0 at the top of the image; drawing `cgImage` upright puts top-down scanlines
            // into `pixels`, matching Metal texture UV (0, 0) at top-left.
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow
            )
        }
        return texture
    }

    /// Warps the floating share card snapshot out of (or back into) the top anchor (Dynamic Island on iPhone, or top
    /// screen edge on other layouts) with a smooth top-leads-bottom width taper, elastic vertical stretch, and 3-tap
    /// horizontal pre-filtering so text stays crisp when compressed into the narrow island ribbon.
    private static let shaderSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct GenieUniforms {
        float2 stageSize;
        float shadowPad;
        float clipTop;
        float4 cardRect;
        float neckWidth;
        float slide;
        float pinch;
        float stretch;
        float opacity;
        float _pad0;
        float _pad1;
        float _pad2;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut shareCardGenieVertex(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        VertexOut out;
        out.position = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    fragment half4 shareCardGenieFragment(
        VertexOut in [[stage_in]],
        constant GenieUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> snapshot [[texture(0)]]
    ) {
        float2 position = in.uv * u.stageSize;

        // Feather the emergence slit by 1 pt so the card and its baked shadow emerge cleanly from behind the island.
        float topAlpha = smoothstep(u.clipTop - 0.5, u.clipTop + 0.5, position.y);
        if (topAlpha <= 0.0001 || u.opacity <= 0.0001) {
            return half4(0.0);
        }

        float cardLeft = u.cardRect.x;
        float cardTop = u.cardRect.y;
        float cardW = max(u.cardRect.z, 1.0);
        float cardH = max(u.cardRect.w, 1.0);
        float cardBot = cardTop + cardH;
        float centerX = cardLeft + cardW * 0.5;

        // Elastic vertical elongation (volume-conserving stretch as the card narrows into or shoots out of the island).
        // At slide == 0, destBot == clipTop (completely tucked away); at slide == 1 and stretch == 0, exact identity.
        float stretchedH = cardH * (1.0 + 0.18 * max(u.stretch, 0.0));
        float hiddenTop = u.clipTop - stretchedH;
        float destTop = mix(hiddenTop, cardTop, u.slide);
        float localY = (position.y - destTop) / max(stretchedH, 1.0);
        float srcY = cardTop + localY * cardH;

        // Smooth top-leads-bottom width taper across the card's own height: bottom leads widening on open and lags
        // narrowing on close, converging cleanly to a straight pill-width ribbon at pinch == 1.
        float clampedY = clamp(localY, 0.0, 1.0);
        float taper = 0.5 - 0.5 * cos(clampedY * M_PI_F);
        float pinchTop = clamp(u.pinch * 1.22, 0.0, 1.0);
        float pinchBot = clamp((u.pinch - 0.18) / 0.82, 0.0, 1.0);
        float cardPinch = mix(pinchTop, pinchBot, taper);

        // Collar guard right under the Dynamic Island slit so pixels crossing the pill boundary never overhang its sides.
        float slitProx = 1.0 - smoothstep(u.clipTop, u.clipTop + 32.0, position.y);
        float effectivePinch = max(cardPinch, slitProx * clamp(u.pinch * 2.5, 0.0, 1.0));

        float neckScale = clamp(u.neckWidth / cardW, 0.22, 1.0);
        float scaleX = mix(1.0, neckScale, effectivePinch);
        float srcX = centerX + (position.x - centerX) / max(scaleX, 0.05);

        float pad = max(u.shadowPad, 2.0);
        float minX = cardLeft - pad;
        float maxX = cardLeft + cardW + pad;
        float minY = cardTop - pad;
        float maxY = cardBot + pad;
        if (srcX < minX || srcX > maxX || srcY < minY || srcY > maxY) {
            return half4(0.0);
        }

        float texW = cardW + pad * 2.0;
        float texH = cardH + pad * 2.0;
        float uCoord = (srcX - minX) / texW;
        float vCoord = (srcY - minY) / texH;
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_zero);

        // 3-tap horizontal tent filter under heavy horizontal minification so fine text strokes do not shimmer.
        half4 color;
        if (scaleX < 0.85) {
            float du = (0.35 / max(scaleX, 0.2)) / texW;
            half4 c0 = snapshot.sample(s, float2(uCoord - du, vCoord));
            half4 c1 = snapshot.sample(s, float2(uCoord, vCoord));
            half4 c2 = snapshot.sample(s, float2(uCoord + du, vCoord));
            color = c0 * half(0.25) + c1 * half(0.50) + c2 * half(0.25);
        } else {
            color = snapshot.sample(s, float2(uCoord, vCoord));
        }
        return color * half(topAlpha * u.opacity);
    }
    """#
}

/// Full-stage `CAMetalLayer` view that draws the 120 Hz genie card warp directly from a pre-rendered snapshot texture
/// with `presentsWithTransaction = true`, guaranteeing atomic frame-accurate handoffs with the live settled card.
@MainActor final class ShareCardGenieMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var compiled: ShareCardGenieRenderer.Compiled?
    private var snapshotTexture: MTLTexture?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncDrawableSize()
    }

    private func syncDrawableSize() {
        let scale = max(1, traitCollection.displayScale)
        metalLayer.contentsScale = scale
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        let target = CGSize(width: width, height: height)
        if metalLayer.drawableSize != target {
            metalLayer.drawableSize = target
        }
    }

    /// Uploads `snapshot` to GPU memory and binds the shared runtime-compiled Metal pipeline.
    /// Returns `false` if Metal is unavailable or the snapshot cannot be uploaded (caller falls back to crossfade).
    @discardableResult
    func uploadSnapshot(_ snapshot: UIImage?) -> Bool {
        guard let snapshot, let compiled = ShareCardGenieRenderer.shared() else {
            snapshotTexture = nil
            return false
        }
        self.compiled = compiled
        if metalLayer.device !== compiled.device {
            metalLayer.device = compiled.device
        }
        let texture = ShareCardGenieRenderer.makeTexture(from: snapshot, device: compiled.device)
        snapshotTexture = texture
        return texture != nil
    }

    /// Releases the transient snapshot GPU texture once the transition settles or finishes closing.
    func clearSnapshot() {
        snapshotTexture = nil
    }

    /// Renders one genie warp frame synchronously with the active CoreAnimation transaction.
    /// Returns `true` if a Metal drawable was presented.
    @discardableResult
    func render(
        layout: ShareCardPreviewLayout,
        shadowPad: CGFloat,
        genie: ShareCardGenieState,
        stageSize: CGSize
    ) -> Bool {
        guard UIApplication.shared.applicationState != .background,
              layout.showsPreview,
              stageSize.width > 0, stageSize.height > 0,
              bounds.width > 0, bounds.height > 0,
              let compiled,
              let snapshotTexture
        else { return false }

        syncDrawableSize()
        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = compiled.queue.makeCommandBuffer()
        else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        let frame = layout.cardFrame
        var uniforms = ShareCardGenieRenderer.Uniforms(
            stageSize: SIMD2(Float(stageSize.width), Float(stageSize.height)),
            shadowPad: Float(shadowPad),
            clipTop: Float(layout.clipTop),
            cardRect: SIMD4(Float(frame.minX), Float(frame.minY), Float(frame.width), Float(frame.height)),
            neckWidth: Float(layout.neckWidth),
            slide: Float(genie.slide),
            pinch: Float(genie.pinch),
            stretch: Float(genie.stretch),
            opacity: Float(genie.opacity)
        )
        encoder.setRenderPipelineState(compiled.pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShareCardGenieRenderer.Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(snapshotTexture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilScheduled()
        drawable.present()
        return true
    }
}
