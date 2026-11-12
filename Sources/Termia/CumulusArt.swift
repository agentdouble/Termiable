import CoreGraphics
import Foundation

/// Termish's sky, as on an old film photo: saturated azure that pales toward a
/// sun haze in the top-right corner, fine grain with specks of dust, and a bank
/// of cumulus rising from the bottom right. Pure Core Graphics and deterministic,
/// shared by the interface and the app icon.
enum CumulusArt {
    struct Palette {
        /// Bottom-left, where the sky is deepest.
        var skyDeep: UInt32
        var skyMid: UInt32
        /// Top-right, toward the sun.
        var skyPale: UInt32
        var haze: UInt32
        var hazeAlpha: CGFloat
        var cloudLight: UInt32
        var cloudShade: UInt32
        var cloudCore: UInt32

        static let day = Palette(skyDeep: 0x2560cf, skyMid: 0x3a77dc, skyPale: 0x8eaeee, haze: 0xffffff, hazeAlpha: 0.6,
                                 cloudLight: 0xffffff, cloudShade: 0xb3c1de, cloudCore: 0x8d9fc6)
        static let night = Palette(skyDeep: 0x0a1a40, skyMid: 0x132d64, skyPale: 0x2c4c8e, haze: 0xbccbff, hazeAlpha: 0.22,
                                   cloudLight: 0xc9d4ec, cloudShade: 0x6a7ca6, cloudCore: 0x4b5d88)
    }

    // MARK: - Sky

    /// The diagonal sky and its sun haze, laid out over `window` so that separate
    /// views painting parts of the same window line up.
    static func drawSky(_ context: CGContext, window: CGRect, palette: Palette) {
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        if let gradient = CGGradient(colorsSpace: space,
                                     colors: [color(palette.skyDeep), color(palette.skyMid), color(palette.skyPale)] as CFArray,
                                     locations: [0, 0.55, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: window.minX, y: window.minY),
                                       end: CGPoint(x: window.maxX, y: window.maxY),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        if let haze = CGGradient(colorsSpace: space,
                                 colors: [color(palette.haze, alpha: palette.hazeAlpha), color(palette.haze, alpha: 0)] as CFArray,
                                 locations: [0, 1]) {
            let corner = CGPoint(x: window.maxX, y: window.maxY)
            context.drawRadialGradient(haze, startCenter: corner, startRadius: 0, endCenter: corner,
                                       endRadius: max(window.width, window.height) * 0.55, options: [])
        }
    }

    // MARK: - Clouds

    /// A bank of cumulus filling `size`: tall on the right, thinning to flat wisps on the left.
    /// Each billow is a shaded disc under a sunlit one; later, lower billows overlap earlier
    /// ones, which leaves blue-grey hollows between them like on a photo.
    static func drawCloudBank(_ context: CGContext, size: CGSize, palette: Palette, seed: UInt64 = 0xc10d_ba4c_51e7_0001) {
        var random = Random(seed: seed)
        struct Billow { var x, y, r, stretch: CGFloat }
        var billows: [Billow] = []
        let count = max(10, Int(size.width / 14))
        for _ in 0..<count {
            let u = pow(random.next(), 0.5)
            let envelope = smoothstep(0.05, 0.85, u)
            let r = size.height * (0.07 + 0.3 * envelope) * (0.65 + 0.55 * random.next())
            let top = size.height * (0.1 + 0.85 * envelope) * (0.78 + 0.27 * random.next())
            let billow = Billow(x: size.width * u, y: max(r * 0.2, top - r), r: r, stretch: 1 + (1 - envelope) * 1.2)
            billows.append(billow)
            // Cauliflower crowns along the upper edge of the larger billows.
            if envelope > 0.35 {
                for _ in 0..<2 {
                    let angle = CGFloat.pi * (0.2 + 0.6 * random.next())
                    let child = r * (0.32 + 0.2 * random.next())
                    billows.append(Billow(x: billow.x + cos(angle) * r * 0.72, y: billow.y + sin(angle) * r * 0.72,
                                          r: child, stretch: 1))
                }
            }
        }
        // A solid base so the bank never shows sky along the bottom edge on the right.
        for index in 0..<8 {
            let u = 0.45 + 0.08 * CGFloat(index)
            billows.append(Billow(x: size.width * u, y: 0, r: size.height * 0.3, stretch: 1.4))
        }
        // Far (higher) billows first; nearer, lower ones overlap them with a faint shaded rim.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        for billow in billows.sorted(by: { $0.y > $1.y }) {
            context.saveGState()
            context.translateBy(x: billow.x, y: billow.y)
            context.scaleBy(x: billow.stretch, y: 1)
            let r = billow.r
            soft(context, CGPoint(x: r * 0.06, y: -r * 0.1), radius: r, color: palette.cloudShade, alpha: 0.9, core: 0.62)
            soft(context, CGPoint(x: -r * 0.05, y: r * 0.07), radius: r * 0.93, color: palette.cloudLight, alpha: 1, core: 0.66)
            context.restoreGState()
        }
        // Light comes from above: undersides turn blue-grey, with irregular hollows inside the mass.
        context.setBlendMode(.sourceAtop)
        if let underside = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                      colors: [color(palette.cloudShade, alpha: 0.85), color(palette.cloudShade, alpha: 0)] as CFArray,
                                      locations: [0, 1]) {
            context.drawLinearGradient(underside, start: .zero, end: CGPoint(x: 0, y: size.height * 0.62), options: [])
        }
        for _ in 0..<max(4, count / 3) {
            let u = 0.35 + 0.65 * random.next()
            let center = CGPoint(x: size.width * u, y: size.height * (0.15 + 0.45 * random.next() * u))
            soft(context, center, radius: size.height * (0.12 + 0.16 * random.next()), color: palette.cloudCore,
                 alpha: 0.28, core: 0.1)
        }
        context.endTransparencyLayer()
    }

    /// A puff with a soft edge: solid up to `core`, fading out at `radius`.
    private static func soft(_ context: CGContext, _ center: CGPoint, radius: CGFloat, color hex: UInt32,
                             alpha: CGFloat, core: CGFloat) {
        guard radius > 0.5, let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                                      colors: [color(hex, alpha: alpha), color(hex, alpha: alpha),
                                                               color(hex, alpha: 0)] as CFArray,
                                                      locations: [0, core, 1]) else { return }
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                                   endRadius: radius, options: [])
    }

    // MARK: - Scene

    /// A small photo of the sky: haze, a cloud bank in the bottom-right corner and grain.
    static func drawScene(_ context: CGContext, size: CGSize, palette: Palette, grain: CGImage?,
                          cloudHeight: CGFloat = 0.42, cloudWidth: CGFloat = 0.78) {
        let frame = CGRect(origin: .zero, size: size)
        drawSky(context, window: frame, palette: palette)
        let bank = CGSize(width: size.width * cloudWidth, height: size.height * cloudHeight)
        context.saveGState()
        context.translateBy(x: size.width - bank.width, y: 0)
        drawCloudBank(context, size: bank, palette: palette)
        context.restoreGState()
        if let grain {
            let tile = CGFloat(grain.width) / 2
            context.draw(grain, in: CGRect(x: 0, y: 0, width: tile, height: tile), byTiling: true)
        }
    }

    // MARK: - Grain

    /// Film grain with a few specks of dust, tiled over the sky.
    static func grainTile(pixels: Int = 256, intensity: CGFloat = 0.09, seed: UInt64 = 0x51ee_d0c1_0ad5_9a1d) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: pixels * pixels * 4)
        var random = Random(seed: seed)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            let level = random.next()
            var alpha = pow(level, 3) * intensity * 2.2
            var light = random.next() < 0.55
            // Rare dust: a bright speck.
            if random.next() < 0.0012 {
                alpha = 0.45 + random.next() * 0.25
                light = true
            }
            let a = UInt8(min(255, (alpha * 255).rounded()))
            let channel = light ? a : 0
            bytes[index] = channel
            bytes[index + 1] = channel
            bytes[index + 2] = channel
            bytes[index + 3] = a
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

    private static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    /// SplitMix64, so the clouds and grain never change between launches.
    struct Random {
        private var state: UInt64
        init(seed: UInt64) { state = seed }

        mutating func next() -> CGFloat {
            state &+= 0x9e37_79b9_7f4a_7c15
            var value = state
            value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
            value ^= value >> 31
            return CGFloat(value >> 11) / CGFloat(1 << 53)
        }
    }
}
