import CoreGraphics
import Foundation

/// Procedural brushwork for Termish's night scene: a swirling sky around a lone
/// street lamp, a crescent moon and a ground of radiating strokes.
/// Pure Core Graphics, deterministic, rendered once per size and cached by the caller.
struct NocturnePainting {
    struct Palette {
        var sky: UInt32
        var deepSky: UInt32
        var stroke: UInt32
        var ink: UInt32
        var glow: UInt32
        var moon: UInt32
        var strokeAlpha: CGFloat = 1
        /// Opacity of the pool of light on the ground around the lamp.
        var pool: CGFloat = 0.5

        static let night = Palette(sky: 0x2337b4, deepSky: 0x0d1546, stroke: 0xf0e2bf, ink: 0x07091c,
                                   glow: 0xffefc4, moon: 0xfaf3df)
        static let day = Palette(sky: 0xf8f1de, deepSky: 0xeadfc2, stroke: 0x2a3cb0, ink: 0x10153f,
                                 glow: 0xffe39a, moon: 0x2a3cb0, strokeAlpha: 0.5, pool: 0)
    }

    /// Proportions of the scene. The stage sits behind interface content; the icon is bolder.
    struct Composition {
        var groundRatio: CGFloat = 0.34
        var lampRatio: CGFloat = 0.36
        var lampMaximum: CGFloat = 280
        /// Larger brushes paint fewer, bolder strokes.
        var brush: CGFloat = 1
        /// Widens the lamp's silhouette without making it taller.
        var lampWeight: CGFloat = 1
        var moonScale: CGFloat = 1

        static let stage = Composition()
        static let icon = Composition(groundRatio: 0.2, lampRatio: 0.5, lampMaximum: .greatestFiniteMagnitude,
                                      brush: 5, lampWeight: 1.8, moonScale: 4)
    }

    /// Scene geometry in points, derived from the canvas so the caller can place content under the lamp.
    struct Layout {
        let size: CGSize
        var composition = Composition.stage
        var lampBase: CGPoint { CGPoint(x: size.width / 2, y: (size.height * composition.groundRatio).rounded()) }
        var lampHeight: CGFloat { min(size.height * composition.lampRatio, composition.lampMaximum) }
        var lantern: CGPoint { CGPoint(x: lampBase.x, y: lampBase.y + lampHeight) }
        var vortex: CGPoint { CGPoint(x: lantern.x, y: lantern.y + lampHeight * 0.06) }
        var vortexRadius: CGFloat { max(size.width * 0.42, lampHeight * 1.7) }
        var moon: CGPoint {
            CGPoint(x: min(size.width - 56, size.width / 2 + max(size.width * 0.34, 140)),
                    y: size.height - max(46, size.height * 0.11))
        }

        /// Distance from the bottom edge to the lamp's foot on the stage.
        static func groundHeight(for height: CGFloat) -> CGFloat {
            Layout(size: CGSize(width: 0, height: height)).lampBase.y
        }
    }

    var palette: Palette
    var composition = Composition.stage
    var seed: UInt64 = 0x7e4d_15b0_a11c_e5ed
    private var brush: CGFloat { composition.brush }

    func render(size: CGSize, scale: CGFloat) -> CGImage? {
        let width = Int((size.width * scale).rounded(.up))
        let height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        draw(in: context, size: size)
        return context.makeImage()
    }

    func draw(in context: CGContext, size: CGSize) {
        let layout = Layout(size: size, composition: composition)
        var random = SplitMix(seed: seed)
        drawSky(context, layout)
        drawStars(context, layout, &random)
        drawVortex(context, layout, &random)
        drawGround(context, layout, &random)
        drawMoon(context, layout)
        drawLamp(context, layout)
    }

    // MARK: - Layers

    private func drawSky(_ context: CGContext, _ layout: Layout) {
        let colors = [color(palette.sky), color(palette.deepSky)] as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors,
                                        locations: [0, 1]) else { return }
        context.setFillColor(color(palette.deepSky))
        context.fill(CGRect(origin: .zero, size: layout.size))
        let reach = hypot(layout.size.width, layout.size.height) * 0.62
        context.drawRadialGradient(gradient, startCenter: layout.vortex, startRadius: 0,
                                   endCenter: layout.vortex, endRadius: reach, options: [.drawsAfterEndLocation])
    }

    private func drawStars(_ context: CGContext, _ layout: Layout, _ random: inout SplitMix) {
        let count = Int(layout.size.width * layout.size.height / (2600 * brush * brush))
        for _ in 0..<count {
            let point = CGPoint(x: random.next() * layout.size.width,
                                y: layout.lampBase.y + random.next() * (layout.size.height - layout.lampBase.y))
            let radius = (0.4 + random.next() * 0.9) * brush
            context.setFillColor(color(palette.stroke, alpha: (0.15 + random.next() * 0.35) * palette.strokeAlpha))
            context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        }
    }

    /// Strokes follow a logarithmic spiral flow; density peaks on the arms near the lantern.
    private func drawVortex(_ context: CGContext, _ layout: Layout, _ random: inout SplitMix) {
        let center = layout.vortex
        let radius = layout.vortexRadius
        let pitch = 0.32
        let squash: CGFloat = 0.62
        context.setLineCap(.round)
        let attempts = Int(layout.size.width * layout.size.height / (19 * brush * brush))
        for _ in 0..<attempts {
            let r = radius * pow(random.next(), 0.8) * 1.15
            let theta = random.next() * 2 * .pi
            let normalized = r / radius
            let arm = 0.5 + 0.5 * cos(2 * (theta - log(max(normalized, 0.02)) / tan(pitch)))
            let falloff = exp(-pow(normalized * 1.25, 2))
            let core = exp(-pow(normalized * 4.2, 2))
            let probability = 0.015 + falloff * (0.2 + 0.8 * pow(arm, 1.8)) + core
            guard random.next() < probability else { continue }

            var point = CGPoint(x: center.x + r * cos(theta), y: center.y + r * sin(theta) * squash)
            guard point.y > layout.lampBase.y - 4, point.x > -20, point.x < layout.size.width + 20,
                  point.y < layout.size.height + 20 else { continue }
            let length = (6 + normalized * 30 + random.next() * 10) * brush
            let steps = 5
            let path = CGMutablePath()
            path.move(to: point)
            for _ in 0..<steps {
                let dx = (point.x - center.x)
                let dy = (point.y - center.y) / squash
                let distance = max(hypot(dx, dy), 1)
                // Tangent rotated inward by the pitch angle: clockwise inflow.
                let tx = -dy / distance, ty = dx / distance
                let rx = -dx / distance, ry = -dy / distance
                let stepX = (tx * cos(pitch) + rx * sin(pitch)) * length / CGFloat(steps)
                let stepY = (ty * cos(pitch) + ry * sin(pitch)) * squash * length / CGFloat(steps)
                point = CGPoint(x: point.x + stepX, y: point.y + stepY)
                path.addLine(to: point)
            }
            let strength = min(1, 0.35 + falloff * 0.65 + core)
            context.setStrokeColor(color(palette.stroke, alpha: (0.12 + 0.75 * strength * random.next() + 0.1 * strength)
                                         * palette.strokeAlpha))
            context.setLineWidth((0.7 + random.next() * (1.2 + falloff * 1.4)) * brush)
            context.addPath(path)
            context.strokePath()
        }
    }

    /// Ground strokes radiate from the lamp's foot in perspective, thinning toward the edges.
    private func drawGround(_ context: CGContext, _ layout: Layout, _ random: inout SplitMix) {
        let base = layout.lampBase
        let spanX = max(layout.size.width * 0.5, 1)
        let spanY = max(base.y, 1)

        // Lit ground: a soft pool of light around the foot of the lamp.
        if let pool = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                 colors: [color(palette.stroke, alpha: palette.pool),
                                          color(palette.stroke, alpha: 0)] as CFArray, locations: [0, 1]) {
            context.saveGState()
            context.translateBy(x: base.x, y: base.y - spanY * 0.08)
            context.scaleBy(x: 1, y: 0.4)
            context.drawRadialGradient(pool, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                       endRadius: spanX * 0.9, options: [])
            context.restoreGState()
        }

        context.setLineCap(.round)
        let count = Int(layout.size.width * spanY / (13 * brush * brush))
        for _ in 0..<count {
            let start = CGPoint(x: random.next() * layout.size.width, y: random.next() * spanY)
            let dx = start.x - base.x, dy = start.y - base.y
            let distance = max(hypot(dx, dy), 1)
            let spread = hypot(dx / spanX, dy / spanY)
            let near = exp(-pow(spread * 1.25, 2))
            // The horizon dissolves away from the lamp instead of ending on a hard line.
            let depth = min(1, -dy / (spanY * 0.35))
            let horizon = max(exp(-pow(dx / spanX * 3, 2)), depth * depth)
            guard random.next() < (0.05 + 0.95 * near) * horizon else { continue }
            let length = (4 + spread * 26 * (0.6 + random.next())) * brush
            let end = CGPoint(x: start.x + dx / distance * length, y: start.y + dy / distance * length)
            context.setStrokeColor(color(palette.stroke, alpha: (0.18 + 0.62 * near + random.next() * 0.2)
                                         * palette.strokeAlpha))
            context.setLineWidth((0.7 + spread * 2 * random.next() + near * 0.8) * brush)
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }
        // The lamp's long shadow toward the lower left.
        context.setStrokeColor(color(palette.ink, alpha: 0.55))
        context.setLineWidth(2 * composition.lampWeight)
        context.move(to: CGPoint(x: base.x - 2, y: base.y))
        context.addLine(to: CGPoint(x: base.x - layout.lampHeight * 0.28, y: base.y - layout.lampHeight * 0.05))
        context.strokePath()
    }

    private func drawMoon(_ context: CGContext, _ layout: Layout) {
        let radius = max(9, min(16, layout.size.height * 0.024)) * composition.moonScale
        let center = layout.moon
        let bite = radius * 0.86
        context.saveGState()
        if palette.pool > 0 {
            context.setShadow(offset: .zero, blur: radius * 1.4, color: color(palette.glow, alpha: 0.55))
        }
        // The bite is erased inside a layer, so no hairline of the full disc survives.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(color(palette.moon))
        context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.setBlendMode(.destinationOut)
        context.fillEllipse(in: CGRect(x: center.x - radius * 0.38 - bite, y: center.y + radius * 0.22 - bite,
                                       width: bite * 2, height: bite * 2))
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func drawLamp(_ context: CGContext, _ layout: Layout) {
        let base = layout.lampBase
        let height = layout.lampHeight
        let unit = height / 100
        // Horizontal unit: the icon widens the silhouette so it survives small sizes.
        let wide = unit * composition.lampWeight
        let lantern = layout.lantern

        if let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                 colors: [color(palette.glow, alpha: 0.85), color(palette.glow, alpha: 0)] as CFArray,
                                 locations: [0, 1]) {
            context.drawRadialGradient(glow, startCenter: lantern, startRadius: 0, endCenter: lantern,
                                       endRadius: unit * 16 * max(1, composition.lampWeight * 0.8), options: [])
        }

        context.setFillColor(color(palette.ink))
        // Foot, pole and collar.
        context.fill(CGRect(x: base.x - wide * 2.2, y: base.y, width: wide * 4.4, height: unit * 3))
        context.fill(CGRect(x: base.x - wide * 1.5, y: base.y + unit * 3, width: wide * 3, height: unit * 5))
        let pole = CGMutablePath()
        pole.move(to: CGPoint(x: base.x - wide * 1.05, y: base.y + unit * 8))
        pole.addLine(to: CGPoint(x: base.x - wide * 0.6, y: lantern.y - unit * 7))
        pole.addLine(to: CGPoint(x: base.x + wide * 0.6, y: lantern.y - unit * 7))
        pole.addLine(to: CGPoint(x: base.x + wide * 1.05, y: base.y + unit * 8))
        pole.closeSubpath()
        context.addPath(pole)
        context.fillPath()
        context.fill(CGRect(x: base.x - wide * 1.8, y: lantern.y - unit * 7.5, width: wide * 3.6, height: unit * 1.4))

        // Lantern: glass trapezoid between a bracket and a pointed cap.
        let bottom = lantern.y - unit * 6
        let top = lantern.y + unit * 3.5
        let glass = CGMutablePath()
        glass.move(to: CGPoint(x: lantern.x - wide * 2.2, y: bottom))
        glass.addLine(to: CGPoint(x: lantern.x - wide * 3.4, y: top))
        glass.addLine(to: CGPoint(x: lantern.x + wide * 3.4, y: top))
        glass.addLine(to: CGPoint(x: lantern.x + wide * 2.2, y: bottom))
        glass.closeSubpath()
        context.setFillColor(color(palette.glow))
        context.addPath(glass)
        context.fillPath()
        context.setStrokeColor(color(palette.ink))
        context.setLineWidth(max(1, wide * 0.7))
        context.addPath(glass)
        context.strokePath()
        context.move(to: CGPoint(x: lantern.x, y: bottom))
        context.addLine(to: CGPoint(x: lantern.x, y: top))
        context.strokePath()

        context.setFillColor(color(palette.ink))
        context.fill(CGRect(x: lantern.x - wide * 2.6, y: bottom - unit * 1.2, width: wide * 5.2, height: unit * 1.3))
        let cap = CGMutablePath()
        cap.move(to: CGPoint(x: lantern.x - wide * 4.4, y: top))
        cap.addLine(to: CGPoint(x: lantern.x, y: top + unit * 3.6))
        cap.addLine(to: CGPoint(x: lantern.x + wide * 4.4, y: top))
        cap.closeSubpath()
        context.addPath(cap)
        context.fillPath()
        context.fill(CGRect(x: lantern.x - wide * 0.45, y: top + unit * 3.2, width: wide * 0.9, height: unit * 2.4))
    }

    // MARK: - Helpers

    private func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: max(0, min(1, alpha)))
    }
}

/// Small deterministic generator so the painting never changes between launches.
struct SplitMix {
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
