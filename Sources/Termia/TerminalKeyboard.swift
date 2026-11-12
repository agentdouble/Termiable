import AppKit

/// Encodes native key events using the xterm sequences understood by terminal apps.
enum TerminalKeyboard {
    static func text(for event: NSEvent, applicationCursor: Bool) -> String? {
        let flags = event.modifierFlags
        guard !flags.contains(.command) else { return nil }
        let modifier = 1 + (flags.contains(.shift) ? 1 : 0)
            + (flags.contains(.option) ? 2 : 0) + (flags.contains(.control) ? 4 : 0)

        if let suffix = cursorKeys[event.keyCode] {
            if modifier > 1 { return "\u{1b}[1;\(modifier)\(suffix)" }
            return (applicationCursor ? "\u{1b}O" : "\u{1b}[") + suffix
        }
        if let suffix = functionKeys[event.keyCode] {
            return modifier > 1 ? "\u{1b}[1;\(modifier)\(suffix)" : "\u{1b}O" + suffix
        }
        if let number = tildeKeys[event.keyCode] {
            let parameter = modifier > 1 ? ";\(modifier)" : ""
            return "\u{1b}[\(number)\(parameter)~"
        }
        switch event.keyCode {
        case 51: return "\u{7f}"
        case 36, 76: return "\r"
        case 48: return flags.contains(.shift) ? "\u{1b}[Z" : "\t"
        default: return event.characters
        }
    }

    private static let cursorKeys: [UInt16: String] = [
        123: "D", 124: "C", 125: "B", 126: "A", 115: "H", 119: "F",
    ]

    private static let functionKeys: [UInt16: String] = [
        122: "P", 120: "Q", 99: "R", 118: "S",
    ]

    private static let tildeKeys: [UInt16: Int] = [
        116: 5, 121: 6, 117: 3,
        96: 15, 97: 17, 98: 18, 100: 19, 101: 20, 109: 21, 103: 23, 111: 24,
    ]
}
