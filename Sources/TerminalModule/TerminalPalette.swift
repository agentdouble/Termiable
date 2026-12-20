import AppUI
import AgentsCore
import CoreGraphics
import TerminalCore

public struct TerminalPalette {
    public let background: CGColor
    public let foreground: CGColor
    public let selection: CGColor
    /// Solid cursor color; `nil` inverts the cell under the cursor.
    public let cursor: CGColor?
    public let themeRGB: TerminalThemeRGB
    private let base: [CGColor]

    public init(colors: TerminalThemeColors, ansi: [UInt32]? = nil, cursor: UInt32? = nil) {
        background = Self.rgb(colors.background)
        foreground = Self.rgb(colors.text)
        selection = Self.rgb(colors.selection)
        self.cursor = cursor.map(Self.rgb)
        themeRGB = TerminalThemeRGB(
            foreground: TerminalRGB(hex: colors.text),
            background: TerminalRGB(hex: colors.background),
            cursor: TerminalRGB(hex: cursor ?? colors.text)
        )
        base = ansi.map { $0.map(Self.rgb) } ?? (colors.hasLightBackground ? Self.lightANSI : Self.darkANSI)
    }

    /// Basic colors on carbon obsidian: crisp contrast with warm Mistral amber & flame accents.
    public static let inkANSI: [UInt32] = [
        0x27272b, 0xff6542, 0x5fd38d, 0xffaf01, 0x55b3fb, 0xc99cf4, 0x56d3c8, 0xe4e4e7,
        0x71717a, 0xff825c, 0x86e3ab, 0xffca4b, 0x82c8ff, 0xddb9ff, 0x80e5dc, 0xfafaf4,
    ]

    /// Basic colors on alabaster paper, crisp carbon inks with solar orange/amber tones.
    public static let paperInkANSI: [UInt32] = [
        0x18181b, 0xd93018, 0x1d7a42, 0xb86200, 0x0066c4, 0x7a3eb1, 0x0f717a, 0x6d6d78,
        0x52525b, 0xfa500f, 0x249250, 0xd47700, 0x0082e6, 0x9152cc, 0x148a94, 0x8c8c96,
    ]

    /// Mistral solar orange cursor in both Night and Day modes.
    public static let inkCursor: UInt32 = 0xff8204
    public static let paperCursor: UInt32 = 0xfa500f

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

    public func color(_ value: TerminalColor) -> CGColor {
        switch value {
        case .indexed(let index):
            return index < 16 ? base[Int(index)] : Self.extended[Int(index) - 16]
        case .rgb(let r, let g, let b): return Self.rgb(r, g, b)
        }
    }

    public static func rgb(_ hex: UInt32) -> CGColor {
        rgb(UInt8(truncatingIfNeeded: hex >> 16), UInt8(truncatingIfNeeded: hex >> 8), UInt8(truncatingIfNeeded: hex))
    }

    private static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> CGColor {
        CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
