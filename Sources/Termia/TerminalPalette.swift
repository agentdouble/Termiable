import CoreGraphics
import TerminalCore

enum TerminalPalette {
    static let background = rgb(16, 21, 22)
    static let foreground = rgb(222, 229, 238)
    static let selection = rgb(47, 66, 87)

    private static let palette: [CGColor] = {
        let base: [UInt32] = [
            0x20252d, 0xe27079, 0x90c78e, 0xe0ba7a, 0x7da9e4, 0xc697dd, 0x79c8ca, 0xc5cdd8,
            0x6b7481, 0xff8992, 0xa3df9d, 0xf8d28f, 0x96bbff, 0xdcb1f3, 0x94dfe0, 0xf1f4f8,
        ]
        var colors = base.map { rgb(UInt8($0 >> 16), UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)) }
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

    static func color(_ value: TerminalColor?) -> CGColor? {
        switch value {
        case .indexed(let index): return palette[Int(index)]
        case .rgb(let r, let g, let b): return rgb(r, g, b)
        case nil: return nil
        }
    }

    private static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> CGColor {
        CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
