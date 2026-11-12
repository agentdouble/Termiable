import CoreGraphics
import Foundation

/// Termish's illustrated world: a grainy flat sky over a meadow, a cloud floating
/// above its own shadow and, at night, a meteor. Pure Core Graphics and
/// deterministic, shared by the interface and the app icon.
enum CumulusArt {
    struct Palette {
        var skyTop: UInt32
        var skyHorizon: UInt32
        var meadowTop: UInt32
        var meadowBottom: UInt32
        var cloudLight: UInt32
        var cloudShade: UInt32
        var shadow: UInt32
        var meteorTail: UInt32
        var meteorHead: UInt32
        var mountain: UInt32

        /// Periwinkle afternoon over a green meadow.
        static let day = Palette(skyTop: 0x8b8cf0, skyHorizon: 0xa9aaf6, meadowTop: 0x2f8d36, meadowBottom: 0x1f6e27,
                                 cloudLight: 0xf4efe0, cloudShade: 0xc7bd9f, shadow: 0x0d3b12,
                                 meteorTail: 0xf6d27a, meteorHead: 0xe0602c, mountain: 0xe7b59b)
        /// Teal-blue evening sky crossed by a meteor.
        static let night = Palette(skyTop: 0x133f5c, skyHorizon: 0x23658c, meadowTop: 0x1f5d2a, meadowBottom: 0x123c19,
                                   cloudLight: 0xdcd6c6, cloudShade: 0x8e98a1, shadow: 0x05140a,
                                   meteorTail: 0xf2c35b, meteorHead: 0xec6a3c, mountain: 0xc99a86)
    }

    struct Scene {
        var palette: Palette
        var showsMeteor = false
        var showsMountains = false
        /// Fraction of the height taken by the meadow.
        var horizon: CGFloat = 0.32
        /// Cloud width as a fraction of the canvas width, centered above the meadow.
        var cloudWidth: CGFloat = 0.46
        var cloudCenterY: CGFloat = 0.6
    }

    // MARK: - Scene

    static func draw(_ scene: Scene, in context: CGContext, size: CGSize, grain: CGImage? = nil) {
        let palette = scene.palette
        let horizon = (size.height * scene.horizon).rounded()
        fillVertical(context, CGRect(x: 0, y: horizon, width: size.width, height: size.height - horizon),
                     top: palette.skyTop, bottom: palette.skyHorizon)
        if scene.showsMountains { drawMountains(context, size: size, horizon: horizon, color: palette.mountain) }
        fillVertical(context, CGRect(x: 0, y: 0, width: size.width, height: horizon),
                     top: palette.meadowTop, bottom: palette.meadowBottom)

        let cloudWidth = size.width * scene.cloudWidth
        let cloudCenter = CGPoint(x: size.width / 2, y: size.height * scene.cloudCenterY)
        drawGroundShadow(context, center: CGPoint(x: cloudCenter.x, y: horizon * 0.5),
                         width: cloudWidth * 0.82, height: max(4, horizon * 0.22), color: palette.shadow, alpha: 0.55)
        drawCloud(context, center: cloudCenter, width: cloudWidth, palette: palette)
        if scene.showsMeteor {
            drawMeteor(context, from: CGPoint(x: size.width * 0.98, y: size.height * 0.97),
                       to: CGPoint(x: size.width * 0.8, y: size.height * 0.86),
                       width: max(1.5, size.width * 0.012), palette: palette)
        }
        if let grain {
            let tile = CGFloat(grain.width) / 2
            context.draw(grain, in: CGRect(x: 0, y: 0, width: tile, height: tile), byTiling: true)
        }
    }

    /// A soft elliptical shadow, like a cloud's on the grass.
    static func drawGroundShadow(_ context: CGContext, center: CGPoint, width: CGFloat, height: CGFloat,
                                 color hex: UInt32, alpha: CGFloat) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: [color(hex, alpha: alpha), color(hex, alpha: 0)] as CFArray,
                                        locations: [0.35, 1]) else { return }
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: height / width)
        context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                   endRadius: width / 2, options: [])
        context.restoreGState()
    }

    /// A cumulus: puffy lobes over a flat base, lit from above.
    static func drawCloud(_ context: CGContext, center: CGPoint, width: CGFloat, palette: Palette) {
        let height = width * 0.42
        let base = center.y - height * 0.4
        // Outline lobes from left to right, then the body that fills them.
        let lobes: [(x: CGFloat, y: CGFloat, r: CGFloat)] = [
            (-0.45, 0.26, 0.08), (-0.37, 0.40, 0.11), (-0.26, 0.55, 0.14), (-0.12, 0.70, 0.16),
            (0.03, 0.78, 0.15), (0.15, 0.68, 0.14), (0.27, 0.56, 0.12), (0.37, 0.44, 0.1), (0.45, 0.3, 0.07),
            (0.0, 0.36, 0.28), (-0.24, 0.3, 0.17), (0.24, 0.3, 0.17), (-0.06, 0.48, 0.24),
        ]
        let shape = CGMutablePath()
        // A rounded base keeps the underside flat without steps at the ends.
        shape.addRoundedRect(in: CGRect(x: center.x - width * 0.44, y: base, width: width * 0.88, height: height * 0.42),
                             cornerWidth: height * 0.2, cornerHeight: height * 0.2)
        for lobe in lobes {
            let radius = lobe.r * width
            shape.addEllipse(in: CGRect(x: center.x + lobe.x * width - radius, y: base + lobe.y * height - radius,
                                        width: radius * 2, height: radius * 2))
        }
        context.saveGState()
        context.clip(to: CGRect(x: center.x - width, y: base + height * 0.1, width: width * 2, height: height * 3))
        context.addPath(shape)
        context.clip(using: .winding)
        context.setFillColor(color(palette.cloudLight))
        context.fill(CGRect(x: center.x - width, y: base, width: width * 2, height: height * 3))
        // Shaded underside, then a highlight on each lobe.
        if let shade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [color(palette.cloudShade, alpha: 0.95), color(palette.cloudShade, alpha: 0)] as CFArray,
                                  locations: [0, 1]) {
            context.drawLinearGradient(shade, start: CGPoint(x: center.x, y: base + height * 0.1),
                                       end: CGPoint(x: center.x, y: base + height * 0.62), options: [])
        }
        if let light = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [color(0xffffff, alpha: 0.5), color(0xffffff, alpha: 0)] as CFArray,
                                  locations: [0, 1]) {
            for lobe in lobes.prefix(9) where lobe.y > 0.3 {
                let radius = lobe.r * width
                let point = CGPoint(x: center.x + lobe.x * width - radius * 0.3, y: base + lobe.y * height + radius * 0.35)
                context.drawRadialGradient(light, startCenter: point, startRadius: 0, endCenter: point,
                                           endRadius: radius * 0.9, options: [])
            }
        }
        context.restoreGState()
    }

    /// A tapered streak whose glowing head points down and to the left.
    static func drawMeteor(_ context: CGContext, from tail: CGPoint, to head: CGPoint, width: CGFloat, palette: Palette) {
        let dx = head.x - tail.x, dy = head.y - tail.y
        let length = max(hypot(dx, dy), 1)
        let nx = -dy / length * width / 2, ny = dx / length * width / 2
        let streak = CGMutablePath()
        streak.move(to: tail)
        streak.addLine(to: CGPoint(x: head.x + nx, y: head.y + ny))
        streak.addLine(to: CGPoint(x: head.x - nx, y: head.y - ny))
        streak.closeSubpath()
        context.saveGState()
        context.addPath(streak)
        context.clip()
        if let trail = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [color(palette.meteorTail, alpha: 0), color(palette.meteorTail)] as CFArray,
                                  locations: [0, 1]) {
            context.drawLinearGradient(trail, start: tail, end: head, options: [.drawsAfterEndLocation])
        }
        context.restoreGState()
        let radius = width * 0.9
        context.saveGState()
        context.setShadow(offset: .zero, blur: radius * 3, color: color(palette.meteorTail, alpha: 0.9))
        context.setFillColor(color(palette.meteorHead))
        context.fillEllipse(in: CGRect(x: head.x - radius, y: head.y - radius, width: radius * 2, height: radius * 2))
        context.restoreGState()
    }

    private static func drawMountains(_ context: CGContext, size: CGSize, horizon: CGFloat, color hex: UInt32) {
        let peaks: [(x: CGFloat, w: CGFloat, h: CGFloat)] = [(0.02, 0.22, 0.13), (0.14, 0.16, 0.08), (0.84, 0.2, 0.07)]
        for peak in peaks {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: size.width * (peak.x - peak.w / 2), y: horizon))
            path.addLine(to: CGPoint(x: size.width * peak.x, y: horizon + size.height * peak.h))
            path.addLine(to: CGPoint(x: size.width * (peak.x + peak.w / 2), y: horizon))
            path.closeSubpath()
            context.addPath(path)
            context.setFillColor(color(hex))
            context.fillPath()
        }
    }

    // MARK: - Grain

    /// Film grain: sparse light and dark specks, tiled over flat color.
    static func grainTile(pixels: Int = 256, intensity: CGFloat = 0.07, seed: UInt64 = 0x51ee_d0c1_0ad5_9a1d) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: pixels * pixels * 4)
        var state = seed
        for index in stride(from: 0, to: bytes.count, by: 4) {
            state &+= 0x9e37_79b9_7f4a_7c15
            var value = state
            value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
            value ^= value >> 31
            let level = CGFloat(value & 0xffff) / 0xffff
            let alpha = UInt8(min(255, (pow(level, 3) * intensity * 255 * 2.2).rounded()))
            let light: UInt8 = (value >> 20) & 1 == 0 ? 255 : 0
            // Premultiplied RGBA.
            let channel = light == 255 ? alpha : 0
            bytes[index] = channel
            bytes[index + 1] = channel
            bytes[index + 2] = channel
            bytes[index + 3] = alpha
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: pixels, height: pixels, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixels * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: - Helpers

    static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    private static func fillVertical(_ context: CGContext, _ rect: CGRect, top: UInt32, bottom: UInt32) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: [color(bottom), color(top)] as CFArray, locations: [0, 1]) else { return }
        context.saveGState()
        context.clip(to: rect)
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.maxY), options: [])
        context.restoreGState()
    }
}
