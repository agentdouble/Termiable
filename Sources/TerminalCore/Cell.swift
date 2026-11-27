public enum TerminalColor: Equatable, Sendable {
    case indexed(UInt8)
    case rgb(UInt8, UInt8, UInt8)

    fileprivate static let rgbFlag: UInt64 = 1 << 24
    fileprivate static let mask = (rgbFlag << 1) - 1

    fileprivate var packed: UInt64 {
        switch self {
        case .indexed(let index):
            return UInt64(index) + 1
        case .rgb(let red, let green, let blue):
            return Self.rgbFlag | (UInt64(red) << 16) | (UInt64(green) << 8) | UInt64(blue)
        }
    }

    fileprivate init?(packed: UInt64) {
        guard packed != 0 else { return nil }
        if packed & Self.rgbFlag == 0 {
            self = .indexed(UInt8(truncatingIfNeeded: packed - 1))
        } else {
            self = .rgb(UInt8(truncatingIfNeeded: packed >> 16),
                        UInt8(truncatingIfNeeded: packed >> 8),
                        UInt8(truncatingIfNeeded: packed))
        }
    }
}

public enum UnderlineStyle: UInt8, Equatable, Sendable {
    case none = 0
    case single = 1
    case double = 2
    case curly = 3
    case dotted = 4
    case dashed = 5
}

public struct CellStyle: Equatable, Sendable {
    // Colors and flags fit beside the 2-bit cell width in one 64-bit word (Cell stays 24 bytes).
    fileprivate var packed: UInt64 = 0
    private static let backgroundShift = 25
    private static let boldFlag: UInt64 = 1 << 50
    private static let inverseFlag: UInt64 = 1 << 51
    private static let dimFlag: UInt64 = 1 << 52
    private static let italicFlag: UInt64 = 1 << 53
    private static let strikethroughFlag: UInt64 = 1 << 54
    private static let hiddenFlag: UInt64 = 1 << 55
    private static let overlineFlag: UInt64 = 1 << 56
    private static let underlineShift = 57
    private static let underlineMask: UInt64 = 0b111 << underlineShift

    public internal(set) var foreground: TerminalColor? {
        get { TerminalColor(packed: packed & TerminalColor.mask) }
        set { packed = (packed & ~TerminalColor.mask) | (newValue?.packed ?? 0) }
    }

    public internal(set) var background: TerminalColor? {
        get { TerminalColor(packed: (packed >> Self.backgroundShift) & TerminalColor.mask) }
        set {
            packed = (packed & ~(TerminalColor.mask << Self.backgroundShift))
                | ((newValue?.packed ?? 0) << Self.backgroundShift)
        }
    }

    public internal(set) var bold: Bool {
        get { packed & Self.boldFlag != 0 }
        set { set(Self.boldFlag, enabled: newValue) }
    }

    public internal(set) var dim: Bool {
        get { packed & Self.dimFlag != 0 }
        set { set(Self.dimFlag, enabled: newValue) }
    }

    public internal(set) var italic: Bool {
        get { packed & Self.italicFlag != 0 }
        set { set(Self.italicFlag, enabled: newValue) }
    }

    public internal(set) var inverse: Bool {
        get { packed & Self.inverseFlag != 0 }
        set { set(Self.inverseFlag, enabled: newValue) }
    }

    public internal(set) var strikethrough: Bool {
        get { packed & Self.strikethroughFlag != 0 }
        set { set(Self.strikethroughFlag, enabled: newValue) }
    }

    public internal(set) var hidden: Bool {
        get { packed & Self.hiddenFlag != 0 }
        set { set(Self.hiddenFlag, enabled: newValue) }
    }

    public internal(set) var overline: Bool {
        get { packed & Self.overlineFlag != 0 }
        set { set(Self.overlineFlag, enabled: newValue) }
    }

    public internal(set) var underlineStyle: UnderlineStyle {
        get { UnderlineStyle(rawValue: UInt8((packed >> Self.underlineShift) & 0b111)) ?? .none }
        set { packed = (packed & ~Self.underlineMask) | (UInt64(newValue.rawValue) << Self.underlineShift) }
    }

    public internal(set) var underline: Bool {
        get { underlineStyle != .none }
        set { underlineStyle = newValue ? .single : .none }
    }

    private mutating func set(_ flag: UInt64, enabled: Bool) {
        if enabled { packed |= flag }
        else { packed &= ~flag }
    }
}

public struct Cell: Equatable, Sendable {
    public internal(set) var text: String
    private var attributes: UInt64
    private static let widthShift = 62
    private static let styleMask = (UInt64(1) << widthShift) - 1

    public internal(set) var style: CellStyle {
        get { CellStyle(packed: attributes & Self.styleMask) }
        set { attributes = (attributes & ~Self.styleMask) | newValue.packed }
    }

    public var width: Int { Int(attributes >> Self.widthShift) }

    mutating func setWidth(_ width: UInt8) {
        attributes = (attributes & Self.styleMask) | (UInt64(width) << Self.widthShift)
    }

    /// Empty padding has no Unicode comparison or color decoding to perform.
    func isEmpty(matching other: Cell) -> Bool {
        attributes == other.attributes && text.isEmpty
    }

    init(text: String = "", style: CellStyle = CellStyle(), width: UInt8 = 1) {
        self.text = text
        attributes = style.packed | (UInt64(width) << Self.widthShift)
    }
}
