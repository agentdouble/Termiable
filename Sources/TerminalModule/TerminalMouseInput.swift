import AppUI
import AgentsCore
import AppKit
import TerminalCore

/// Encodes pointer press, release, drag and motion events when mouse tracking is active.
public enum TerminalMouseInput {
    public enum Action {
        case press(button: Int)
        case release(button: Int)
        case drag(button: Int)
        case move
    }

    public static func report(_ action: Action, column: Int, row: Int,
                       flags: NSEvent.ModifierFlags, terminal: Terminal) -> Data? {
        let mode = terminal.mouseTrackingMode
        guard mode != .disabled else { return nil }
        let modifiers = (flags.contains(.shift) ? 4 : 0)
            + (flags.contains(.option) ? 8 : 0)
            + (flags.contains(.control) ? 16 : 0)

        let code: Int
        let isRelease: Bool
        switch action {
        case .press(let button):
            code = button + modifiers
            isRelease = false
        case .release(let button):
            code = (terminal.sgrMouseReporting ? button : 3) + modifiers
            isRelease = true
        case .drag(let button):
            guard mode == .buttonMotion || mode == .anyMotion else { return nil }
            code = button + 32 + modifiers
            isRelease = false
        case .move:
            guard mode == .anyMotion else { return nil }
            code = 35 + modifiers
            isRelease = false
        }

        if terminal.sgrMouseReporting {
            let final = isRelease ? "m" : "M"
            return Data("\u{1b}[<\(code);\(column);\(row)\(final)".utf8)
        }
        guard column <= 223, row <= 223 else { return nil }
        return Data([0x1b, 0x5b, 0x4d, UInt8(code + 32), UInt8(column + 32), UInt8(row + 32)])
    }
}
