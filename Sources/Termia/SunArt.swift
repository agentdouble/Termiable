import CoreGraphics
import Foundation

/// Mimpli's print: a cream sun with a quiet face on warm brown paper, under a fine
/// grain. Pure Core Graphics and deterministic, shared by the interface and the app icon.
enum SunArt {
    /// The brown paper of the print.
    static let brown: UInt32 = 0x4d3819
    /// The sun's cream.
    static let cream: UInt32 = 0xd9ccbb

    // MARK: - Sun

    /// Sixteen even rays, as on the print; the small spinner uses fewer, deeper ones.
    static let rays = 16
    /// Depth of the notches between rays, as a fraction of the radius.
    static let valley: CGFloat = 0.64

    /// The star outline. The first ray points right, so one ray always points straight up.
    static func sunPath(center: CGPoint, radius: CGFloat, rays: Int = rays, valley: CGFloat = valley,
                        rotation: CGFloat = 0) -> CGPath {
        let path = CGMutablePath()
        for index in 0..<(rays * 2) {
            let angle = rotation + CGFloat(index) * .pi / CGFloat(rays)
            let distance = index.isMultiple(of: 2) ? radius : radius * valley
            let point = CGPoint(x: center.x + distance * cos(angle), y: center.y + distance * sin(angle))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }

    /// Paints the sun inside a circle of `radius`, its tips softened like ink on paper,
    /// with the face cut in `face` when given.
    static func drawSun(_ context: CGContext, center: CGPoint, radius: CGFloat, sun: CGColor, face: CGColor?) {
        // A round stroke softens the tips; the star shrinks by half the stroke to keep its size.
        let soft = radius * 0.035
        let path = sunPath(center: center, radius: radius - soft / 2)
        context.saveGState()
        context.setFillColor(sun)
        context.setStrokeColor(sun)
        context.setLineWidth(soft)
        context.setLineJoin(.round)
        context.addPath(path)
        context.drawPath(using: .fillStroke)
        if let face { drawFace(context, center: center, radius: radius, color: face) }
        context.restoreGState()
    }

    /// Two round eyes, a straight nose and a short mouth, measured on the print.
    static func drawFace(_ context: CGContext, center: CGPoint, radius: CGFloat, color: CGColor) {
        func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            CGRect(x: center.x + (x - width / 2) * radius, y: center.y + (y - height / 2) * radius,
                   width: width * radius, height: height * radius)
        }
        context.setFillColor(color)
        for side: CGFloat in [-1, 1] {
            context.fillEllipse(in: rect(side * 0.25, 0.097, 0.086, 0.086))
        }
        let corner = radius * 0.018
        for feature in [rect(0, 0.037, 0.068, 0.185), rect(0, -0.165, 0.13, 0.052)] {
            context.addPath(CGPath(roundedRect: feature, cornerWidth: corner, cornerHeight: corner, transform: nil))
        }
        context.fillPath()
    }

    // MARK: - Grain

    /// Side of a grain tile, in pixels. One pixel per point: the tile repeats every 256 points.
    static let grainSize = 256

    /// A seamless tile of film grain to lay over `base`: white specks lighten it, black ones
    /// darken it, each with the alpha that moves `base` by the same amount. `amount` is the
    /// standard deviation of that change (the print measures about 0.027 on its brown).
    /// A faint blotchy mottle, as in the print's ink, rides under the grain. `maxAlpha` caps the
    /// specks so content of the opposite tone (cream text on brown, a brown sun on cream) stays clean.
    static func grainTile(over base: UInt32, amount: CGFloat, mottle: CGFloat = 1.6, maxAlpha: CGFloat = 1,
                          size: Int = grainSize, seed: UInt64 = 0x6a41_5e3d) -> CGImage? {
        let level = (CGFloat((base >> 16) & 0xff) + CGFloat((base >> 8) & 0xff) + CGFloat(base & 0xff)) / 765
        let noise = Noise(seed: seed)
        let blots = Noise(seed: seed &+ 0x51)
        let period = 8
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                // Four uniforms make a bell curve (standard deviation 1 after scaling), clipped at 3.
                let sum = noise.hash(x, y) + noise.hash(x &+ 7_919, y) + noise.hash(x, y &+ 7_919)
                    + noise.hash(x &+ 104_729, y &+ 15_485)
                let grain = min(3, max(-3, (sum - 2) / 0.577))
                let blot = blots.periodicFbm(CGFloat(x) * CGFloat(period) / CGFloat(size),
                                              CGFloat(y) * CGFloat(period) / CGFloat(size), period: period,
                                              octaves: 3) - 0.5
                let delta = amount * (grain + blot * mottle)
                let alpha = min(maxAlpha, delta > 0 ? delta / max(1 - level, 0.05) : -delta / max(level, 0.05))
                let value = UInt8((alpha * 255).rounded())
                let index = (y * size + x) * 4
                // Premultiplied: white specks carry their alpha in every channel, black ones only in alpha.
                let white = delta > 0 ? value : 0
                bytes[index] = white
                bytes[index + 1] = white
                bytes[index + 2] = white
                bytes[index + 3] = value
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: - Helpers

    static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    /// Hashed value noise, so the grain never changes between launches.
    struct Noise {
        let seed: UInt64

        /// A stable value in [0, 1) for a lattice point.
        func hash(_ x: Int, _ y: Int) -> CGFloat {
            var value = seed &+ UInt64(bitPattern: Int64(x)) &* 0x9e37_79b9_7f4a_7c15
                &+ UInt64(bitPattern: Int64(y)) &* 0xc2b2_ae3d_27d4_eb4f
            value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
            value ^= value >> 31
            return CGFloat(value >> 11) / CGFloat(1 << 53)
        }

        /// Smooth noise that repeats every `period` lattice cells.
        func value(_ x: CGFloat, _ y: CGFloat, period: Int) -> CGFloat {
            let x0 = Int(floor(x)), y0 = Int(floor(y))
            let fx = x - floor(x), fy = y - floor(y)
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            func at(_ i: Int, _ j: Int) -> CGFloat {
                hash(((i % period) + period) % period, ((j % period) + period) % period)
            }
            let top = at(x0, y0) + (at(x0 + 1, y0) - at(x0, y0)) * sx
            let bottom = at(x0, y0 + 1) + (at(x0 + 1, y0 + 1) - at(x0, y0 + 1)) * sx
            return top + (bottom - top) * sy
        }

        /// Fractal noise that repeats every `period` lattice cells, for seamless tiles.
        func periodicFbm(_ x: CGFloat, _ y: CGFloat, period: Int, octaves: Int) -> CGFloat {
            var sum: CGFloat = 0, amplitude: CGFloat = 0.5, scale = 1, total: CGFloat = 0
            for octave in 0..<octaves {
                sum += amplitude * Noise(seed: seed &+ UInt64(octave) &* 0x2545)
                    .value(x * CGFloat(scale), y * CGFloat(scale), period: period * scale)
                total += amplitude
                amplitude *= 0.5
                scale *= 2
            }
            return sum / total
        }
    }
}
