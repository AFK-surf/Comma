import AppKit
import Metal
import QuartzCore

/// Renders a Core Animation layer tree offscreen with `CARenderer`, the same
/// render path the window server uses, so private filters (`variableBlur`,
/// `colorMatrix`, `luminanceMap`) and backdrop layers draw as they do on screen. A
/// backdrop layer here samples the layers below it in the same tree, where
/// on screen it samples the other apps' windows below the panel.
@MainActor
enum OffscreenRender {
    private static let device = MTLCreateSystemDefaultDevice()

    /// - Parameters:
    ///   - root: laid out in points, y up, filling `size`.
    ///   - time: the media time to render at (for animations in the tree).
    static func image(of root: CALayer, size: CGSize, scale: CGFloat, at time: CFTimeInterval) -> CGImage? {
        guard let device else { return nil }
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        // One more row above the scene holds a marker pixel: once it is drawn
        // the frame is complete (CARenderer has no completion callback).
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height + 1, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }

        let holder = CALayer()
        holder.anchorPoint = .zero
        holder.bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height + 1 / scale)
        holder.position = .zero
        holder.transform = CATransform3DMakeScale(scale, scale, 1)
        holder.addSublayer(root)
        let marker = CALayer()
        marker.frame = CGRect(x: 0, y: size.height, width: 1 / scale, height: 1 / scale)
        marker.backgroundColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        holder.addSublayer(marker)

        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: space])
        renderer.layer = holder
        renderer.bounds = CGRect(x: 0, y: 0, width: width, height: height + 1)
        CATransaction.flush()
        renderer.beginFrame(atTime: time, timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()

        var probe = [UInt8](repeating: 0, count: 4)
        for _ in 0..<400 {
            texture.getBytes(&probe, bytesPerRow: 4, from: MTLRegionMake2D(0, height, 1, 1), mipmapLevel: 0)
            if probe[3] == 255 { break }
            usleep(5_000)
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        holder.sublayers = nil
        // Texture rows run from the bottom (y up); images run from the top. BGRA → RGBA.
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            let source = (height - 1 - row) * width * 4
            let target = row * width * 4
            for column in 0..<width {
                let s = source + column * 4, t = target + column * 4
                rgba[t] = bytes[s + 2]
                rgba[t + 1] = bytes[s + 1]
                rgba[t + 2] = bytes[s]
                rgba[t + 3] = bytes[s + 3]
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}
