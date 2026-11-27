/// RGB color in 8-bit sRGB channels, used for OSC 10/11/12 queries and light/dark detection.
public struct TerminalRGB: Equatable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(hex: UInt32) {
        self.init(
            red: UInt8(truncatingIfNeeded: hex >> 16),
            green: UInt8(truncatingIfNeeded: hex >> 8),
            blue: UInt8(truncatingIfNeeded: hex)
        )
    }

    public var isLight: Bool {
        299 * Int(red) + 587 * Int(green) + 114 * Int(blue) >= 150_000
    }

    /// X11 16-bit per channel representation (`rrrr/gggg/bbbb`).
    public var oscHex: String {
        "\(Self.hex16(red))/\(Self.hex16(green))/\(Self.hex16(blue))"
    }

    private static let digits = Array("0123456789abcdef".utf8)

    private static func hex16(_ byte: UInt8) -> String {
        let hi = digits[Int(byte >> 4)]
        let lo = digits[Int(byte & 0x0f)]
        return String(decoding: [hi, lo, hi, lo], as: UTF8.self)
    }
}

/// Active terminal theme colors used to answer OSC 10/11/12 and Mode 2031 queries.
public struct TerminalThemeRGB: Equatable, Sendable {
    public var foreground: TerminalRGB
    public var background: TerminalRGB
    public var cursor: TerminalRGB

    public init(
        foreground: TerminalRGB = TerminalRGB(hex: 0xedebd5),
        background: TerminalRGB = TerminalRGB(hex: 0x070d20),
        cursor: TerminalRGB = TerminalRGB(hex: 0xf5dc78)
    ) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
    }
}

/// Cursor appearance controlled by DECSCUSR (`CSI Ps SP q`).
public struct TerminalCursorStyle: Equatable, Sendable {
    public enum Shape: UInt8, Equatable, Sendable {
        case block = 0
        case underline = 1
        case bar = 2
    }

    public var shape: Shape
    public var blinking: Bool

    public static let `default` = TerminalCursorStyle(shape: .block, blinking: false)

    public init(shape: Shape, blinking: Bool) {
        self.shape = shape
        self.blinking = blinking
    }

    init?(decscusr parameter: Int) {
        switch parameter {
        case 0: self = .default
        case 1: self = TerminalCursorStyle(shape: .block, blinking: true)
        case 2: self = TerminalCursorStyle(shape: .block, blinking: false)
        case 3: self = TerminalCursorStyle(shape: .underline, blinking: true)
        case 4: self = TerminalCursorStyle(shape: .underline, blinking: false)
        case 5: self = TerminalCursorStyle(shape: .bar, blinking: true)
        case 6: self = TerminalCursorStyle(shape: .bar, blinking: false)
        default: return nil
        }
    }
}

/// Kitty keyboard progressive enhancement flags (`CSI > flags u`, `CSI = flags ; mode u`).
public struct KittyKeyboardFlags: OptionSet, Equatable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue & Self.supportedMask
    }

    public static let disambiguate = KittyKeyboardFlags(rawValue: 1 << 0)
    public static let reportEventTypes = KittyKeyboardFlags(rawValue: 1 << 1)
    public static let reportAlternateKeys = KittyKeyboardFlags(rawValue: 1 << 2)
    public static let reportAllKeys = KittyKeyboardFlags(rawValue: 1 << 3)
    public static let reportAssociatedText = KittyKeyboardFlags(rawValue: 1 << 4)

    static let supportedMask = 0b11111
}

/// Terminfo capability replies for `DCS + q` (XTGETTCAP).
enum XTGetTCap {
    static func reply(for hexNames: [String]) -> [UInt8] {
        var bytes: [UInt8] = []
        for hex in hexNames {
            guard let name = decodeHex(hex), let value = capabilities[name] else {
                bytes.append(contentsOf: "\u{1b}P0+r\(hex)\u{1b}\\".utf8)
                continue
            }
            if value.isEmpty {
                bytes.append(contentsOf: "\u{1b}P1+r\(hex)\u{1b}\\".utf8)
            } else {
                bytes.append(contentsOf: "\u{1b}P1+r\(hex)=\(encodeHex(value))\u{1b}\\".utf8)
            }
        }
        return bytes
    }

    private static let capabilities: [String: String] = [
        "TN": "xterm-256color",
        "name": "xterm-256color",
        "RGB": "8/8/8",
        "colors": "256",
        "Co": "256",
        "Smulx": "\u{1b}[4:%p1%dm",
        "Setrgbf": "\u{1b}[38;2;%p1%d;%p2%d;%p3%dm",
        "setrgbf": "\u{1b}[38;2;%p1%d;%p2%d;%p3%dm",
        "Setrgbb": "\u{1b}[48;2;%p1%d;%p2%d;%p3%dm",
        "setrgbb": "\u{1b}[48;2;%p1%d;%p2%d;%p3%dm",
        "Ms": "\u{1b}]52;%p1%s;%p2%s\u{07}",
        "sync": "",
        "Ss": "\u{1b}[%p1%d q",
        "Se": "\u{1b}[2 q",
    ]

    private static func decodeHex(_ hex: String) -> String? {
        let utf8 = Array(hex.utf8)
        guard !utf8.isEmpty, utf8.count % 2 == 0 else { return nil }
        var decoded: [UInt8] = []
        decoded.reserveCapacity(utf8.count / 2)
        for index in stride(from: 0, to: utf8.count, by: 2) {
            guard let hi = nibble(utf8[index]), let lo = nibble(utf8[index + 1]) else { return nil }
            decoded.append((hi << 4) | lo)
        }
        return UTF8Validator.decode(decoded)
    }

    private static func encodeHex(_ text: String) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count * 2)
        for byte in text.utf8 {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}

/// Unicode cell width and grapheme-cluster joining rules (including Mode 2027).
enum UnicodeCellWidth {
    static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        if scalar.value < 0x7f { return 1 }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format, .control: return 0
        default: break
        }
        if scalar.properties.isEmojiPresentation { return 2 }
        switch scalar.value {
        case 0x1100...0x115f, 0x2329...0x232a, 0x2e80...0x303e, 0x3040...0xa4cf,
             0xa960...0xa97c, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19,
             0xfe30...0xfe6f, 0xff01...0xff60, 0xffe0...0xffe6, 0x16fe0...0x18dff,
             0x1aff0...0x1b2ff, 0x1f004, 0x1f0cf, 0x1f18e, 0x1f191...0x1f19a,
             0x1f200...0x1f202, 0x1f210...0x1f23b, 0x1f240...0x1f248, 0x1f250...0x1f251,
             0x1f260...0x1f265, 0x20000...0x3fffd:
            return 2
        default: return 1
        }
    }

    static func isRegionalIndicator(_ scalar: Unicode.Scalar) -> Bool {
        (0x1f1e6...0x1f1ff).contains(scalar.value)
    }

    static func isSkinToneModifier(_ scalar: Unicode.Scalar) -> Bool {
        (0x1f3fb...0x1f3ff).contains(scalar.value)
    }

    static func isKeycapBase(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 0x23 || scalar.value == 0x2a || (0x30...0x39).contains(scalar.value)
    }

    /// True if `scalar` should join onto `previous` as part of the same grapheme cluster under Mode 2027.
    static func shouldJoin(_ scalar: Unicode.Scalar, onto previous: String) -> (join: Bool, widenToTwo: Bool) {
        guard !previous.isEmpty, let last = previous.unicodeScalars.last else { return (false, false) }
        // ZWJ sequence: emoji after U+200D joins onto the preceding grapheme.
        if last.value == 0x200d, (scalar.properties.isEmoji || scalar.properties.isEmojiPresentation) {
            return (true, true)
        }
        // Emoji skin tone modifier after an emoji modifier base.
        if isSkinToneModifier(scalar), let first = previous.unicodeScalars.first,
           first.properties.isEmojiModifierBase || last.properties.isEmojiModifierBase {
            return (true, true)
        }
        // Regional indicator flag pair (exactly 1 preceding RI scalar -> 2-column flag).
        if isRegionalIndicator(scalar), previous.unicodeScalars.count == 1, isRegionalIndicator(last) {
            return (true, true)
        }
        return (false, false)
    }

    /// True if appending a zero-width scalar (VS16 or enclosing keycap) widens a 1-column base cell to 2 columns.
    static func widensPreviousCell(appending scalar: Unicode.Scalar, to previous: String) -> Bool {
        guard let first = previous.unicodeScalars.first else { return false }
        if scalar.value == 0xfe0f {
            return first.properties.isEmoji && !isKeycapBase(first)
        }
        if scalar.value == 0x20e3 {
            return isKeycapBase(first)
        }
        return false
    }
}

/// Minimal RFC 4648 base64 decoder for OSC 52 clipboard payloads (cross-platform without Foundation).
enum Base64Codec {
    static func decodeUTF8(_ input: String) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity((input.utf8.count / 4) * 3)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in input.utf8 {
            if byte == 0x3d { break } // '=' padding
            if byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d { continue }
            guard let value = decodeByte(byte) else { return nil }
            buffer = (buffer << 6) | UInt32(value)
            bits += 6
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(truncatingIfNeeded: buffer >> bits))
            }
        }
        return UTF8Validator.decode(bytes)
    }

    private static func decodeByte(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x41...0x5a: return byte - 0x41
        case 0x61...0x7a: return byte - 0x61 + 26
        case 0x30...0x39: return byte - 0x30 + 52
        case 0x2b: return 62
        case 0x2f: return 63
        default: return nil
        }
    }
}

enum UTF8Validator {
    static func decode(_ bytes: [UInt8]) -> String? {
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .emptyInput: return String(scalars)
            case .error: return nil
            }
        }
    }
}
