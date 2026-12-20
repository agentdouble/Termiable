import CoreGraphics
import Foundation

/// Mimpli's sky as a halftone print: clouds screened into a grid of dots and
/// crosses, from navy ink to cream. Every cell of the grid holds one small
/// glyph whose colors and shape follow the tone underneath. Pure Core Graphics
/// and deterministic, shared by the interface and the app icon.
public enum HalftoneArt {
    /// A cell is `pitch` × `pitch` pixels: a 3 × 3 glyph in its top-left corner and a 1-pixel gutter.
    public static let pitch = 4

    public enum Glyph {
        case dot, plus, cross

        /// Lit pixels within the 3 × 3 glyph, from the cell's top-left corner.
        public var pixels: [(x: Int, y: Int)] {
            switch self {
            case .dot: return [(1, 1)]
            case .plus: return [(1, 0), (0, 1), (1, 1), (2, 1), (1, 2)]
            case .cross: return [(0, 0), (2, 0), (1, 1), (0, 2), (2, 2)]
            }
        }
    }

    public struct Cell: Equatable {
        public var paper: UInt32
        public var ink: UInt32
        public var glyph: Glyph

        public init(paper: UInt32, ink: UInt32, glyph: Glyph) {
            self.paper = paper
            self.ink = ink
            self.glyph = glyph
        }
    }

    public struct Palette {
        /// From the darkest ink to the lightest cream.
        public var ramp: [UInt32]
        /// Tone of the open sky, from 0 (ink) to 1 (cream).
        public var sky: CGFloat
        /// Cloud tones: shaded undersides and lit crowns.
        public var shade: CGFloat
        public var light: CGFloat
        /// A few sky cells print a brighter dot, like the twinkle of the screen.
        public var sparkle: UInt32
        public var sparkleRate: CGFloat
        /// Extra ramp steps between a cell's paper and its ink: the sky stays calm
        /// under the sidebar's text, clouds print with the contrast of the screen.
        public var skyContrast: Int
        public var cloudContrast: Int

        public init(
            ramp: [UInt32],
            sky: CGFloat,
            shade: CGFloat,
            light: CGFloat,
            sparkle: UInt32,
            sparkleRate: CGFloat,
            skyContrast: Int = 0,
            cloudContrast: Int = 1
        ) {
            self.ramp = ramp
            self.sky = sky
            self.shade = shade
            self.light = light
            self.sparkle = sparkle
            self.sparkleRate = sparkleRate
            self.skyContrast = skyContrast
            self.cloudContrast = cloudContrast
        }

        public static let ink: [UInt32] = [0x050a1c, 0x13243d, 0x35505d, 0x6c878b, 0xb1beb2, 0xf1eed2]

        /// Moonlit: an inky sky with dim teal dots, slate clouds lit in cream.
        public static let night = Palette(ramp: ink, sky: 0.035, shade: 0.4, light: 0.9, sparkle: 0x6c878b,
                                   sparkleRate: 0.02, skyContrast: 1)
        /// Overcast day: a slate sky under cream clouds. The sidebar keeps light text on it.
        public static let day = Palette(ramp: ink, sky: 0.43, shade: 0.62, light: 1, sparkle: 0xb1beb2, sparkleRate: 0.012)
    }

    // MARK: - Screening

    /// The cell printing `tone`. Between two neighbouring ramp colors the darker one is
    /// the paper and the lighter one prints a dot, then a cross; past the middle they
    /// swap and the darker one prints a cross, then a dot, on the lighter paper.
    /// `jitter` shifts the thresholds a little per cell so tone edges mottle like a print.
    public static func cell(tone: CGFloat, palette: Palette, jitter: CGFloat = 0, contrast: Int = 0) -> Cell {
        let ramp = palette.ramp, steps = ramp.count - 1
        let t = min(max(tone, 0), 1) * CGFloat(steps)
        let low = min(Int(t), steps - 1)
        let f = t - CGFloat(low) + (jitter - 0.5) * 0.22
        let dark = ramp[low], light = ramp[low + 1]
        let lighter = ramp[min(steps, low + 1 + contrast)], darker = ramp[max(0, low - contrast)]
        switch f {
        case ..<0.34: return Cell(paper: dark, ink: lighter, glyph: .dot)
        case ..<0.5: return Cell(paper: dark, ink: lighter, glyph: .plus)
        case ..<0.66: return Cell(paper: light, ink: darker, glyph: .cross)
        default: return Cell(paper: light, ink: darker, glyph: .dot)
        }
    }

    /// A sky cell: the sky tone, nudged by `variation`, with an occasional sparkle.
    public static func skyCell(palette: Palette, variation: CGFloat, jitter: CGFloat, spark: CGFloat) -> Cell {
        var cell = self.cell(tone: palette.sky + (variation - 0.5) * 0.05, palette: palette, jitter: jitter,
                             contrast: palette.skyContrast)
        if spark < palette.sparkleRate { cell.ink = palette.sparkle; cell.glyph = .dot }
        return cell
    }

    // MARK: - Cloud fields

    /// A tone per cell (`nil` where the sky shows through). `column` grows to the right and
    /// `row` grows upward, both counted from the bottom-left cell.
    public typealias Field = (_ column: Int, _ row: Int) -> CGFloat?

    /// A bank of cumulus heaped up on the right and thinning to nothing on the left,
    /// lit from above with blue-grey undersides.
    public static func cloudBank(columns: Int, rows: Int, palette: Palette, seed: UInt64) -> Field {
        let noise = Noise(seed: seed)
        let detail = Noise(seed: seed &+ 0x9e37)
        return { column, row in
            let u = CGFloat(column) / CGFloat(max(columns - 1, 1))
            let v = CGFloat(row) / CGFloat(max(rows - 1, 1))
            // Thins to nothing on the left and stays below the top edge, so no side is cut straight.
            let crest = -0.15 + 0.98 * smoothstep(0.12, 0.95, u)
            let billows = noise.fbm(CGFloat(column) / 30, CGFloat(row) / 15, octaves: 4) - 0.5
            let edge = crest * (0.74 + billows * 0.85) - v - smoothstep(0.7, 1, v) * 0.35
            let density = smoothstep(-0.02, 0.1, edge)
            guard density > 0.02 else { return nil }
            // Lit crowns near the edge, shade underneath and in the hollows.
            let depth = min(1, max(0, edge / max(crest, 0.05)))
            let relief = detail.fbm(CGFloat(column) / 9, CGFloat(row) / 7, octaves: 3)
            let lit = smoothstep(0.15, 0.85, (1 - depth) * 0.75 + relief * 0.55 + v * 0.25 - 0.1)
            let tone = palette.shade + (palette.light - palette.shade) * lit
            return palette.sky + (tone - palette.sky) * density
        }
    }

    /// A thin cloud hanging from the top-right corner.
    public static func cloudWisp(columns: Int, rows: Int, palette: Palette, seed: UInt64) -> Field {
        let bank = cloudBank(columns: columns, rows: rows, palette: palette, seed: seed)
        return { column, row in bank(column, rows - 1 - row) }
    }

    /// The reference scene for small vignettes and the icon: open sky in the top-right
    /// corner between banks of cloud, as on an old screen print.
    public static func scene(columns: Int, rows: Int, palette: Palette, seed: UInt64) -> Field {
        let noise = Noise(seed: seed)
        let detail = Noise(seed: seed &+ 0x51)
        let scale = CGFloat(max(columns, rows))
        return { column, row in
            let x = CGFloat(column) / scale, y = CGFloat(row) / scale
            let width = CGFloat(columns) / scale, height = CGFloat(rows) / scale
            // Distance from a gap of sky running from the top-right corner toward the middle.
            let gapX = width * 0.82 - (height - y) * 0.55
            let gap = abs(x - gapX) / (width * 0.42) + (height - y) * 0.15 / height
            let billows = noise.fbm(x * 5.5, y * 5.5, octaves: 4) - 0.5
            let edge = gap - 0.38 + billows * 0.7
            let density = smoothstep(-0.05, 0.12, edge)
            guard density > 0.02 else { return nil }
            let relief = detail.fbm(x * 9, y * 9, octaves: 3)
            let lit = smoothstep(0.2, 0.8, relief * 0.7 + min(edge, 0.5) * 0.9 - 0.05)
            let tone = palette.shade + (palette.light - palette.shade) * lit
            return palette.sky + (tone - palette.sky) * density
        }
    }

    // MARK: - Rendering

    /// Screens `field` into an image of `columns` × `rows` cells, one pixel per point.
    /// Cells without a tone stay transparent unless `fillSky` paints the sky there.
    public static func image(columns: Int, rows: Int, palette: Palette, seed: UInt64, fillSky: Bool = false,
                      field: Field) -> CGImage? {
        let width = columns * pitch, height = rows * pitch
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        forEachCell(columns: columns, rows: rows, palette: palette, seed: seed, fillSky: fillSky, field: field) {
            column, row, cell in
            let top = (rows - 1 - row) * pitch, left = column * pitch
            for y in 0..<pitch {
                for x in 0..<pitch { put(cell.paper, &bytes, (top + y) * width + left + x) }
            }
            for pixel in cell.glyph.pixels { put(cell.ink, &bytes, (top + pixel.y) * width + left + pixel.x) }
        }
        return makeImage(bytes, width: width, height: height)
    }

    /// The open sky as a seamless tile of `cells` × `cells`: every cell varies on its own,
    /// so copies meet without a seam.
    public static func skyTile(cells: Int = 64, palette: Palette, seed: UInt64 = 0x5c7e_d07e) -> CGImage? {
        image(columns: cells, rows: cells, palette: palette, seed: seed, fillSky: true) { _, _ in nil }
    }

    /// Paints `field` with filled rectangles, `cellSize` units per cell, so the print stays
    /// crisp at any scale. The origin is the bottom-left corner of the first cell.
    public static func draw(_ context: CGContext, columns: Int, rows: Int, cellSize: CGFloat, palette: Palette,
                     seed: UInt64, field: Field) {
        let unit = cellSize / CGFloat(pitch)
        var colors: [UInt32: CGColor] = [:]
        func fill(_ hex: UInt32) {
            if colors[hex] == nil { colors[hex] = color(hex) }
            context.setFillColor(colors[hex]!)
        }
        forEachCell(columns: columns, rows: rows, palette: palette, seed: seed, fillSky: true, field: field) {
            column, row, cell in
            let x = CGFloat(column) * cellSize, y = CGFloat(row) * cellSize
            fill(cell.paper)
            context.fill(CGRect(x: x, y: y, width: cellSize, height: cellSize))
            fill(cell.ink)
            for pixel in cell.glyph.pixels {
                context.fill(CGRect(x: x + CGFloat(pixel.x) * unit, y: y + CGFloat(pitch - 1 - pixel.y) * unit,
                                    width: unit, height: unit))
            }
        }
    }

    private static func forEachCell(columns: Int, rows: Int, palette: Palette, seed: UInt64, fillSky: Bool,
                                    field: Field, _ body: (Int, Int, Cell) -> Void) {
        let hash = Noise(seed: seed &+ 0x7a11)
        for row in 0..<rows {
            for column in 0..<columns {
                let jitter = hash.hash(column, row)
                if let tone = field(column, row) {
                    // Near the sky's tone a cell keeps the sky's calm contrast, so the clouds' edges blend in.
                    let contrast = abs(tone - palette.sky) < 0.06 ? palette.skyContrast : palette.cloudContrast
                    body(column, row, cell(tone: tone, palette: palette, jitter: jitter, contrast: contrast))
                } else if fillSky {
                    body(column, row, skyCell(palette: palette, variation: hash.hash(column, row &+ 7_919),
                                              jitter: jitter, spark: hash.hash(column &+ 104_729, row)))
                }
            }
        }
    }

    private static func put(_ hex: UInt32, _ bytes: inout [UInt8], _ pixel: Int) {
        let index = pixel * 4
        bytes[index] = UInt8((hex >> 16) & 0xff)
        bytes[index + 1] = UInt8((hex >> 8) & 0xff)
        bytes[index + 2] = UInt8(hex & 0xff)
        bytes[index + 3] = 255
    }

    private static func makeImage(_ bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: - Helpers

    public static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    public static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    /// Hashed value noise, so the clouds never change between launches.
    public struct Noise {
        public let seed: UInt64

        /// A stable value in [0, 1) for a lattice point.
        public func hash(_ x: Int, _ y: Int) -> CGFloat {
            var value = seed &+ UInt64(bitPattern: Int64(x)) &* 0x9e37_79b9_7f4a_7c15
                &+ UInt64(bitPattern: Int64(y)) &* 0xc2b2_ae3d_27d4_eb4f
            value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
            value ^= value >> 31
            return CGFloat(value >> 11) / CGFloat(1 << 53)
        }

        public func value(_ x: CGFloat, _ y: CGFloat, period: Int? = nil) -> CGFloat {
            let x0 = Int(floor(x)), y0 = Int(floor(y))
            let fx = x - floor(x), fy = y - floor(y)
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            func at(_ i: Int, _ j: Int) -> CGFloat {
                guard let period else { return hash(i, j) }
                return hash(((i % period) + period) % period, ((j % period) + period) % period)
            }
            let top = at(x0, y0) + (at(x0 + 1, y0) - at(x0, y0)) * sx
            let bottom = at(x0, y0 + 1) + (at(x0 + 1, y0 + 1) - at(x0, y0 + 1)) * sx
            return top + (bottom - top) * sy
        }

        public func fbm(_ x: CGFloat, _ y: CGFloat, octaves: Int) -> CGFloat {
            var sum: CGFloat = 0, amplitude: CGFloat = 0.5, frequency: CGFloat = 1, total: CGFloat = 0
            for octave in 0..<octaves {
                sum += amplitude * Noise(seed: seed &+ UInt64(octave) &* 0x2545).value(x * frequency, y * frequency)
                total += amplitude
                amplitude *= 0.5
                frequency *= 2
            }
            return sum / total
        }

        /// Fractal noise that repeats every `period` lattice cells, for seamless tiles.
        public func periodicFbm(_ x: CGFloat, _ y: CGFloat, period: Int, octaves: Int) -> CGFloat {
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
