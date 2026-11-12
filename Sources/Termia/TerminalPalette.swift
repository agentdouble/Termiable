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

    /// Basic colors for the blue hour: periwinkle blues and sunlit yellows stay readable on deep navy.
    static let blueHourANSI: [UInt32] = [
        0x1a2c4f, 0xff7b7b, 0x7ed69a, 0xffd77a, 0x7fb0ff, 0xc9a6ff, 0x6fd8e6, 0xd5ddec,
        0x6e82a8, 0xff9a9a, 0xa0e8b4, 0xffe6a0, 0xa6c8ff, 0xdcc2ff, 0x9ce8f2, 0xf6f9ff,
    ]

    /// Basic colors for cloud white, inked around the azure sky.
    static let skyInkANSI: [UInt32] = [
        0x15284d, 0xc0362c, 0x1f7a45, 0x8a5a00, 0x1f5fcf, 0x7a3db8, 0x0f7285, 0x5a6478,
        0x5f6f8f, 0xd64a3e, 0x2a8a52, 0x9c6a00, 0x3a78e0, 0x8c52c8, 0x178499, 0x7a8499,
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
