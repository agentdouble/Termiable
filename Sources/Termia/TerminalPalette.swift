import CoreGraphics
import TerminalCore

struct TerminalPalette {
    let background: CGColor
    let foreground: CGColor
    let selection: CGColor
    /// Solid cursor color; `nil` inverts the cell under the cursor.
    let cursor: CGColor?
    private let base: [CGColor]

    init(colors: TerminalThemeColors, ansi: [UInt32]? = nil, cursor: UInt32? = nil) {
        background = Self.rgb(colors.background)
        foreground = Self.rgb(colors.text)
        selection = Self.rgb(colors.selection)
        self.cursor = cursor.map(Self.rgb)
        base = ansi.map { $0.map(Self.rgb) } ?? (colors.hasLightBackground ? Self.lightANSI : Self.darkANSI)
    }

    /// Basic colors for the teal evening: meteor reds and golds, dinosaur greens.
    static let meteorANSI: [UInt32] = [
        0x1b3a50, 0xf07a5a, 0x7fd26f, 0xf2c35b, 0x84b6ff, 0xcfa2f7, 0x6fd6cf, 0xd8d2bf,
        0x6f8ea3, 0xff9877, 0xa2e58f, 0xffdc8a, 0xa8ccff, 0xe2c2ff, 0x9ae8e2, 0xfaf6ea,
    ]

    /// Basic colors for cloud-white paper, inked around the periwinkle sky and the meadow.
    static let meadowANSI: [UInt32] = [
        0x23234f, 0xb2401f, 0x2a7a2f, 0x8a6000, 0x3d3db8, 0x7a3d9c, 0x15707a, 0x5f5b52,
        0x5d5d8a, 0xc84a26, 0x33893a, 0x9a6d05, 0x4f4fcc, 0x8c4fae, 0x1c7f8a, 0x7d786c,
    ]

    private static let darkANSI = [
        0x20252d, 0xe27079, 0x90c78e, 0xe0ba7a, 0x7da9e4, 0xc697dd, 0x79c8ca, 0xc5cdd8,
        0x6b7481, 0xff8992, 0xa3df9d, 0xf8d28f, 0x96bbff, 0xdcb1f3, 0x94dfe0, 0xf1f4f8,
    ].map { rgb(UInt32($0)) }

    private static let lightANSI = [
        0x282621, 0xa12739, 0x2d693d, 0x775309, 0x305e9e, 0x774694, 0x1b6670, 0x62615a,
        0x59554d, 0xb93543, 0x337a3f, 0x855c07, 0x3465a7, 0x884d9c, 0x1e7380, 0x817c72,
    ].map { rgb(UInt32($0)) }

    private static let extended: [CGColor] = {
        var colors: [CGColor] = []
        let steps: [UInt8] = [0, 95, 135, 175, 215, 255]
        for red in steps {
            for green in steps {
                for blue in steps { colors.append(rgb(red, green, blue)) }
            }
        }
        for gray in stride(from: 8, to: 248, by: 10) {
            let value = UInt8(gray)
            colors.append(rgb(value, value, value))
        }
        return colors
    }()

    func color(_ value: TerminalColor) -> CGColor {
        switch value {
        case .indexed(let index):
            return index < 16 ? base[Int(index)] : Self.extended[Int(index) - 16]
        case .rgb(let r, let g, let b): return Self.rgb(r, g, b)
        }
    }

    static func rgb(_ hex: UInt32) -> CGColor {
        rgb(UInt8(truncatingIfNeeded: hex >> 16), UInt8(truncatingIfNeeded: hex >> 8), UInt8(truncatingIfNeeded: hex))
    }

    private static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> CGColor {
        CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
