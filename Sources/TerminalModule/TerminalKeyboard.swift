import AppUI
import AgentsCore
import AppKit
import TerminalCore

/// Encodes native macOS key events using Kitty keyboard protocol, xterm modifyOtherKeys,
/// and legacy xterm sequences while preserving macOS text composition and Option symbols.
public enum TerminalKeyboard {
    public static func text(for event: NSEvent, applicationCursor: Bool) -> String? {
        if let sequence = specialSequence(for: event, applicationCursor: applicationCursor,
                                          kittyFlags: [], modifyOtherKeys: 0) {
            return sequence
        }
        guard !event.modifierFlags.contains(.command) else { return nil }
        return event.characters
    }

    public static func specialSequence(for event: NSEvent, terminal: Terminal, isKeyUp: Bool = false) -> String? {
        specialSequence(
            for: event,
            applicationCursor: terminal.applicationCursor,
            kittyFlags: terminal.kittyKeyboardFlags,
            modifyOtherKeys: terminal.modifyOtherKeys,
            isKeyUp: isKeyUp
        )
    }

    public static func specialSequence(for event: NSEvent,
                                applicationCursor: Bool,
                                kittyFlags: KittyKeyboardFlags,
                                modifyOtherKeys: Int,
                                isKeyUp: Bool = false) -> String? {
        let flags = event.modifierFlags
        guard !flags.contains(.command) else { return nil }
        if isKeyUp && !kittyFlags.contains(.reportEventTypes) { return nil }

        let shift = flags.contains(.shift)
        let option = flags.contains(.option)
        let control = flags.contains(.control)
        let modifier = 1 + (shift ? 1 : 0) + (option ? 2 : 0) + (control ? 4 : 0)
        let eventSuffix = kittyEventSuffix(isKeyUp: isKeyUp, isRepeat: event.isARepeat, flags: kittyFlags)

        if let suffix = cursorKeys[event.keyCode] {
            if modifier > 1 || !eventSuffix.isEmpty {
                return "\u{1b}[1;\(modifier)\(eventSuffix)\(suffix)"
            }
            return (applicationCursor ? "\u{1b}O" : "\u{1b}[") + suffix
        }
        if let suffix = functionKeys[event.keyCode] {
            if modifier > 1 || !eventSuffix.isEmpty {
                return "\u{1b}[1;\(modifier)\(eventSuffix)\(suffix)"
            }
            return "\u{1b}O" + suffix
        }
        if let number = tildeKeys[event.keyCode] {
            if modifier > 1 || !eventSuffix.isEmpty {
                return "\u{1b}[\(number);\(modifier)\(eventSuffix)~"
            }
            return "\u{1b}[\(number)~"
        }

        switch event.keyCode {
        case 53: // Escape
            if kittyFlags.contains(.disambiguate) || kittyFlags.contains(.reportAllKeys) {
                return csiU(codepoint: 27, modifier: modifier, eventSuffix: eventSuffix)
            }
            if isKeyUp { return nil }
            if modifyOtherKeys >= 1 && modifier > 1 { return "\u{1b}[27;\(modifier);27~" }
            return option ? "\u{1b}\u{1b}" : "\u{1b}"

        case 51: // Backspace / Delete
            if !kittyFlags.isEmpty && (modifier > 1 || kittyFlags.contains(.reportAllKeys)) {
                return csiU(codepoint: 127, modifier: modifier, eventSuffix: eventSuffix)
            }
            if isKeyUp { return nil }
            if modifyOtherKeys >= 2 && modifier > 1 { return "\u{1b}[27;\(modifier);127~" }
            if option { return "\u{1b}\u{7f}" }
            if control { return "\u{08}" }
            return "\u{7f}"

        case 36, 76: // Return / Keypad Enter
            if !kittyFlags.isEmpty && (modifier > 1 || kittyFlags.contains(.reportAllKeys)) {
                return csiU(codepoint: 13, modifier: modifier, eventSuffix: eventSuffix)
            }
            if isKeyUp { return nil }
            if modifyOtherKeys >= 1 && modifier > 1 { return "\u{1b}[27;\(modifier);13~" }
            if option { return "\u{1b}\r" }
            return "\r"

        case 48: // Tab
            if !kittyFlags.isEmpty && (modifier > 1 || kittyFlags.contains(.reportAllKeys)) {
                return csiU(codepoint: 9, modifier: modifier, eventSuffix: eventSuffix)
            }
            if isKeyUp { return nil }
            if shift && !control && !option { return "\u{1b}[Z" }
            if modifyOtherKeys >= 1 && modifier > 1 { return "\u{1b}[27;\(modifier);9~" }
            return "\t"

        default:
            break
        }

        if control {
            return encodeControlKey(event, modifier: modifier, shift: shift,
                                    kittyFlags: kittyFlags, modifyOtherKeys: modifyOtherKeys,
                                    eventSuffix: eventSuffix, isKeyUp: isKeyUp)
        }

        // Report all keys (and their release events) only when reportAllKeys is explicitly enabled.
        if kittyFlags.contains(.reportAllKeys) {
            // Preserve macOS dead keys and IME composition (empty characters on keyDown without Ctrl/Option).
            if !isKeyUp && !option && (event.characters?.isEmpty ?? false) {
                return nil
            }
            guard let (unshifted, shifted) = printableScalars(for: event, shift: shift) else { return nil }
            let base = baseLayoutKey[event.keyCode]
            let keyField = kittyKeyField(
                unshifted: unshifted,
                shifted: shift ? shifted : nil,
                base: base,
                includeAlternates: kittyFlags.contains(.reportAlternateKeys)
            )
            let associated = kittyFlags.contains(.reportAssociatedText) && !isKeyUp ? event.characters : nil
            return csiU(keyField: keyField, modifier: modifier, eventSuffix: eventSuffix, associatedText: associated)
        }

        // Normal typing, Shift+characters, dead keys and macOS Option-composed characters
        // (such as `{ } [ ] | \ ~` on French AZERTY) flow through AppKit's NSTextInputClient.
        return nil
    }

    private static func encodeControlKey(_ event: NSEvent, modifier: Int, shift: Bool,
                                         kittyFlags: KittyKeyboardFlags, modifyOtherKeys: Int,
                                         eventSuffix: String, isKeyUp: Bool) -> String? {
        let scalars = printableScalars(for: event, shift: shift)
        let base = baseLayoutKey[event.keyCode]
        guard let unshifted = scalars?.unshifted ?? base else { return isKeyUp ? nil : event.characters }
        let shifted = shift ? scalars?.shifted : nil

        if kittyFlags.contains(.disambiguate) || kittyFlags.contains(.reportAllKeys) {
            let keyField = kittyKeyField(
                unshifted: unshifted,
                shifted: shifted,
                base: base,
                includeAlternates: kittyFlags.contains(.reportAlternateKeys)
            )
            return csiU(keyField: keyField, modifier: modifier, eventSuffix: eventSuffix)
        }
        if isKeyUp { return nil }

        let target = shifted ?? unshifted
        if modifyOtherKeys >= 2, shift || legacyControlByte(for: unshifted) == nil {
            return "\u{1b}[27;\(modifier);\(target.value)~"
        }

        if let byte = legacyControlByte(for: unshifted) {
            let text = String(Unicode.Scalar(byte))
            return event.modifierFlags.contains(.option) ? "\u{1b}" + text : text
        }
        return event.characters
    }

    private static func legacyControlByte(for scalar: Unicode.Scalar) -> UInt8? {
        switch scalar.value {
        case 0x61...0x7a: return UInt8(scalar.value - 0x60) // a-z -> 0x01..0x1a
        case 0x41...0x5a: return UInt8(scalar.value - 0x40) // A-Z -> 0x01..0x1a
        case 0x20, 0x40, 0x32: return 0x00                  // Space, @, 2 -> NUL
        case 0x5b, 0x33: return 0x1b                        // [, 3 -> ESC
        case 0x5c, 0x34: return 0x1c                        // \, 4 -> FS
        case 0x5d, 0x35: return 0x1d                        // ], 5 -> GS
        case 0x5e, 0x36: return 0x1e                        // ^, 6 -> RS
        case 0x5f, 0x2f, 0x2d, 0x37: return 0x1f            // _, /, -, 7 -> US
        case 0x3f, 0x38: return 0x7f                        // ?, 8 -> DEL
        default: return nil
        }
    }

    private static func printableScalars(for event: NSEvent, shift: Bool) -> (unshifted: Unicode.Scalar, shifted: Unicode.Scalar?)? {
        let ignoring = event.charactersIgnoringModifiers ?? ""
        guard let raw = ignoring.unicodeScalars.first, raw.value >= 0x20 else {
            if let base = baseLayoutKey[event.keyCode] { return (base, nil) }
            return nil
        }
        if shift,
           let unshiftedText = event.characters(byApplyingModifiers: []),
           let unshiftedScalar = unshiftedText.unicodeScalars.first,
           unshiftedScalar.value >= 0x20 {
            let lower = String(unshiftedScalar).lowercased().unicodeScalars.first ?? unshiftedScalar
            if raw != lower {
                return (lower, raw)
            }
            return (lower, nil)
        }
        let lower = String(raw).lowercased().unicodeScalars.first ?? raw
        if shift && raw != lower {
            return (lower, raw)
        }
        return (lower, nil)
    }

    private static func kittyEventSuffix(isKeyUp: Bool, isRepeat: Bool, flags: KittyKeyboardFlags) -> String {
        guard flags.contains(.reportEventTypes) else { return "" }
        if isKeyUp { return ":3" }
        if isRepeat { return ":2" }
        return ""
    }

    private static func kittyKeyField(unshifted: Unicode.Scalar, shifted: Unicode.Scalar?,
                                      base: Unicode.Scalar?, includeAlternates: Bool) -> String {
        guard includeAlternates else { return "\(unshifted.value)" }
        let shiftedValue = shifted.flatMap { $0 != unshifted ? $0.value : nil }
        let baseValue = base.flatMap { $0 != unshifted ? $0.value : nil }
        if let baseValue {
            if let shiftedValue { return "\(unshifted.value):\(shiftedValue):\(baseValue)" }
            return "\(unshifted.value)::\(baseValue)"
        }
        if let shiftedValue {
            return "\(unshifted.value):\(shiftedValue)"
        }
        return "\(unshifted.value)"
    }

    private static func csiU(codepoint: UInt32, modifier: Int, eventSuffix: String) -> String {
        csiU(keyField: "\(codepoint)", modifier: modifier, eventSuffix: eventSuffix)
    }

    private static func csiU(keyField: String, modifier: Int, eventSuffix: String,
                             associatedText: String? = nil) -> String {
        var result = "\u{1b}[\(keyField)"
        let textField: String?
        if let associatedText, !associatedText.isEmpty {
            let scalars = associatedText.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }
            textField = scalars.isEmpty ? nil : scalars.map { "\($0.value)" }.joined(separator: ":")
        } else {
            textField = nil
        }
        if modifier > 1 || !eventSuffix.isEmpty || textField != nil {
            result.append(";\(modifier)\(eventSuffix)")
        }
        if let textField {
            result.append(";\(textField)")
        }
        result.append("u")
        return result
    }

    private static let cursorKeys: [UInt16: String] = [
        123: "D", 124: "C", 125: "B", 126: "A", 115: "H", 119: "F",
    ]

    private static let functionKeys: [UInt16: String] = [
        122: "P", 120: "Q", 99: "R", 118: "S",
    ]

    private static let tildeKeys: [UInt16: Int] = [
        114: 2, 116: 5, 121: 6, 117: 3,
        96: 15, 97: 17, 98: 18, 100: 19, 101: 20, 109: 21, 103: 23, 111: 24,
    ]

    /// Physical macOS ANSI keyCode -> US QWERTY unshifted Unicode scalar (for Kitty base-layout reporting).
    private static let baseLayoutKey: [UInt16: Unicode.Scalar] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
        11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p",
        37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "n",
        46: "m", 47: ".", 49: " ", 50: "`",
    ]
}
