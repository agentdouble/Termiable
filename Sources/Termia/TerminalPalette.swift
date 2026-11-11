import CoreGraphics
import TerminalCore

struct TerminalPalette {
    let background: CGColor
    let foreground: CGColor
    let selection: CGColor
    private let base: [CGColor]

    init(colors: TerminalThemeColors) {
        background = Self.rgb(colors.background)
        foreground = Self.rgb(colors.text)
        selection = Self.rgb(colors.selection)
        base = colors.hasLightBackground ? Self.lightANSI : Self.darkANSI
    }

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
