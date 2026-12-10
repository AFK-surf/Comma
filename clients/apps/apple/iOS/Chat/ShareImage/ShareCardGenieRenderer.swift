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
        /// The slit's middle in overlay coordinates.
        var slitPoint: SIMD2<Float>
        var cardRect: SIMD4<Float>
        /// Normalized rotation pivot inside the card's bounds (`(0, 0)` top-left, `(1, 0)` top-right).
        var pivotAnchor: SIMD2<Float>
        var shadowPad: Float
        var neckWidth: Float
        var slide: Float
        var pinch: Float
        var stretch: Float
        var opacity: Float
        /// How far the card is turned while its top edge is in the slit, in radians clockwise.
        var angle: Float
        /// How far the card has turned upright, from 0 in the slit to 1 at rest.
        var turn: Float
        var pad0: Float = 0
        var pad1: Float = 0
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

    /// Warps the floating share card snapshot out of (or back into) its slit: the Dynamic Island on an iPhone, the
    /// sensor housing on whichever edge an iPhone Duo has it, or the top screen edge elsewhere. The card's top edge
    /// is the last out of the slit and the first back in: beside a right-edge housing the card turns about its
    /// top-left corner (mirrored to top-right on a left-edge housing) so it swings downward into place without
    /// clipping the top edge, with a smooth top-leads-bottom width taper, elastic stretch along the travel, and
    /// 3-tap pre-filtering across it so text stays crisp in the narrow ribbon.
    private static let shaderSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct GenieUniforms {
        float2 stageSize;
        float2 slitPoint;
        float4 cardRect;
        float2 pivotAnchor;
        float shadowPad;
        float neckWidth;
        float slide;
        float pinch;
        float stretch;
        float opacity;
        float angle;
        float turn;
        float pad0;
        float pad1;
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

    // Turns a stage point about `pivot` by `angle` radians anticlockwise on the screen: into the frame of a card
    // turned that far clockwise.
    static float2 toCardFrame(float2 p, float2 pivot, float angle) {
        float2 d = p - pivot;
        float c = cos(angle);
        float s = sin(angle);
        return pivot + float2(c * d.x + s * d.y, c * d.y - s * d.x);
    }

    fragment half4 shareCardGenieFragment(
        VertexOut in [[stage_in]],
        constant GenieUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> snapshot [[texture(0)]]
    ) {
        if (u.opacity <= 0.0001) {
            return half4(0.0);
        }

        float2 stagePoint = in.uv * u.stageSize;
        float2 cardMin = u.cardRect.xy;
        float2 cardMax = u.cardRect.xy + u.cardRect.zw;
        float cardLeft = min(cardMin.x, cardMax.x);
        float cardTop = min(cardMin.y, cardMax.y);
        float cardW = max(abs(cardMax.x - cardMin.x), 1.0);
        float cardH = max(abs(cardMax.y - cardMin.y), 1.0);
        float cardBot = cardTop + cardH;
        float centerX = cardLeft + cardW * 0.5;
        float stretchedH = cardH * (1.0 + 0.18 * max(u.stretch, 0.0));
        float neckScale = clamp(u.neckWidth / cardW, 0.10, 1.0);

        float topAlpha;
        float srcX;
        float srcY;
        float scaleX;
        float blurPts = 0.0;

        if (abs(u.angle) <= 0.001) {
            float clipTop = u.slitPoint.y;
            float neckCenter = u.slitPoint.x;
            // Feather the emergence slit by 1 pt so the card and its baked shadow emerge cleanly from behind the island.
            topAlpha = smoothstep(clipTop - 0.5, clipTop + 0.5, stagePoint.y);
            if (topAlpha <= 0.0001) {
                return half4(0.0);
            }

            // Elastic vertical elongation (volume-conserving stretch as the card narrows into or shoots out of the island).
            // At slide == 0, destBot == clipTop (completely tucked away); at slide == 1 and stretch == 0, exact identity.
            float hiddenTop = clipTop - stretchedH;
            float destTop = mix(hiddenTop, cardTop, u.slide);
            float localY = (stagePoint.y - destTop) / max(stretchedH, 1.0);
            srcY = cardTop + localY * cardH;

            // Smooth top-leads-bottom width taper across the card's own height: bottom leads widening on open and lags
            // narrowing on close, converging cleanly to a straight pill-width ribbon at pinch == 1.
            float clampedY = clamp(localY, 0.0, 1.0);
            float taper = 0.5 - 0.5 * cos(clampedY * M_PI_F);
            float pinchTop = clamp(u.pinch * 1.22, 0.0, 1.0);
            float pinchBot = clamp((u.pinch - 0.18) / 0.82, 0.0, 1.0);
            float cardPinch = mix(pinchTop, pinchBot, taper);

            // Collar guard right under the Dynamic Island slit so pixels crossing the pill boundary never overhang its sides.
            float slitProx = 1.0 - smoothstep(clipTop, clipTop + 32.0, stagePoint.y);
            float effectivePinch = max(cardPinch, slitProx * clamp(u.pinch * 2.5, 0.0, 1.0));

            scaleX = mix(1.0, neckScale, effectivePinch);
            // The ribbon's middle runs from the slit's to the card's as it widens, so a card beside its slit bends to it.
            float axisX = mix(centerX, neckCenter, effectivePinch);
            srcX = centerX + (stagePoint.x - axisX) / max(scaleX, 0.05);
        } else {
            // Curved diagonal suction warp matching iOS on iPhone Duo: driven by a softly underdamped spring (`u.turn`)
            // so launch, flight, and settle feel organic (allowing subtle spring overshoot past 1.0 without hard clamp).
            float pRaw = max(u.turn, 0.0);
            float p = clamp(pRaw, 0.0, 1.0);
            if (p <= 0.0005) {
                return half4(0.0);
            }
            float2 slitDir = float2(-sin(u.angle), cos(u.angle));
            float slitDist = dot(stagePoint - u.slitPoint, slitDir);
            float emergeAlpha = smoothstep(0.0, 0.10, p);
            float slitAlpha = mix(smoothstep(-18.5, 0.5, slitDist), 1.0, smoothstep(0.35, 0.75, p));
            topAlpha = emergeAlpha * slitAlpha;
            if (topAlpha <= 0.0001) {
                return half4(0.0);
            }

            // Anchor interpolation at the card's leading edge (`pivotAnchor`: top-center for side housings,
            // bottom-center for bottom) so the card always hangs inside the screen and never overshoots the top.
            float2 restAnchor = float2(cardLeft + u.pivotAnchor.x * cardW, cardTop + u.pivotAnchor.y * cardH);
            float2 liveAnchor = mix(u.slitPoint, restAnchor, pRaw);
            float cardScale = mix(0.04, 1.0, pow(p, 0.85)) + max(0.0, pRaw - 1.0);

            // Gentle tilt toward the side housing (~26 deg max, mirrored for left vs right, 0 for bottom) with smooth
            // spring follow-through past upright.
            float side = abs(u.angle) > 2.5 ? 0.0 : (u.angle > 0.0 ? 1.0 : -1.0);
            float tiltCurve = pRaw <= 1.0 ? pow(1.0 - pRaw, 1.15) : -(pRaw - 1.0) * 1.15;
            float tilt = side * 0.46 * tiltCurve;
            float2 rel = toCardFrame(stagePoint, liveAnchor, tilt) - liveAnchor;

            float qx = rel.x / max(cardScale * cardW, 1.0);
            float qy = rel.y / max(cardScale * cardH, 1.0) + u.pivotAnchor.y;

            // Curved suction bend: leading edge bends toward the housing and tapers slightly narrower in mid-flight.
            float bend = (1.0 - p) * smoothstep(0.0, 0.22, p);
            float leadY = clamp(u.pivotAnchor.y < 0.5 ? (1.0 - qy) : qy, 0.0, 1.0);
            float qxBent = qx - side * bend * 0.26 * (leadY * leadY);
            float widthTaper = max(1.0 - bend * 0.30 * leadY, 0.25);
            float uNorm = qxBent / widthTaper + u.pivotAnchor.x;

            scaleX = clamp(cardScale * widthTaper, 0.05, 1.0);
            // Progressive transition blur as the card shrinks into or emerges from the camera housing, matching iOS.
            blurPts = pow(1.0 - p, 1.5) * 14.0;
            srcX = cardLeft + uNorm * cardW;
            srcY = cardTop + qy * cardH;
        }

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

        // 9-tap Gaussian blur during Duo curved housing suction, or 3-tap horizontal tent filter under heavy
        // horizontal minification on Dynamic Island so fine text strokes do not shimmer.
        half4 color;
        if (blurPts > 0.25) {
            float du = blurPts / texW;
            float dv = blurPts / texH;
            half4 c = snapshot.sample(s, float2(uCoord, vCoord)) * half(0.25);
            c += (snapshot.sample(s, float2(uCoord - du, vCoord))
                + snapshot.sample(s, float2(uCoord + du, vCoord))
                + snapshot.sample(s, float2(uCoord, vCoord - dv))
                + snapshot.sample(s, float2(uCoord, vCoord + dv))) * half(0.125);
            c += (snapshot.sample(s, float2(uCoord - du, vCoord - dv))
                + snapshot.sample(s, float2(uCoord + du, vCoord - dv))
                + snapshot.sample(s, float2(uCoord - du, vCoord + dv))
                + snapshot.sample(s, float2(uCoord + du, vCoord + dv))) * half(0.0625);
            color = c;
        } else if (scaleX < 0.85) {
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
        let pose = layout.slit.pose(card: frame, in: stageSize)
        var uniforms = ShareCardGenieRenderer.Uniforms(
            stageSize: SIMD2(Float(stageSize.width), Float(stageSize.height)),
            slitPoint: SIMD2(Float(pose.slitPoint.x), Float(pose.slitPoint.y)),
            cardRect: SIMD4(Float(frame.minX), Float(frame.minY), Float(frame.width), Float(frame.height)),
            pivotAnchor: SIMD2(Float(pose.pivotAnchor.x), Float(pose.pivotAnchor.y)),
            shadowPad: Float(shadowPad),
            neckWidth: Float(layout.neckWidth),
            slide: Float(genie.slide),
            pinch: Float(genie.pinch),
            stretch: Float(genie.stretch),
            opacity: Float(genie.opacity),
            angle: Float(pose.angle),
            turn: Float(genie.turn)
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
