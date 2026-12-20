import AppKit

public struct Shortcut: Codable, Equatable {
    public let key: String
    private let flags: UInt

    public var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: flags) }

    public init(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) {
        self.key = key
        flags = modifiers.rawValue
    }

    public init?(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.contains(.command),
              let key = Self.numberKeys[event.keyCode] ?? event.charactersIgnoringModifiers?.lowercased(),
              key.utf8.count == 1, let byte = key.utf8.first,
              (97...122).contains(byte) || (48...57).contains(byte) else { return nil }
        self.init(key, modifiers)
    }

    // The number row produces symbols such as & and é on AZERTY. Keep the
    // digit used by AppKit menu equivalents, without inventing a Shift modifier.
    private static let numberKeys: [UInt16: String] = [
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
        22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
    ]

    public var label: String {
        let symbols: [(NSEvent.ModifierFlags, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
        ]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + key.uppercased()
    }
}
