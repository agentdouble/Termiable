import AppUI
import AgentsCore
import AppKit
import TerminalCore

/// Keeps trackpad fractions and encodes wheel input only when the application requests it.
public struct TerminalScrollInput {
    private var remainder: CGFloat = 0

    public mutating func steps(delta: CGFloat, precise: Bool, beginsGesture: Bool, rowHeight: CGFloat) -> Int {
        guard delta.isFinite else { return 0 }
        if beginsGesture { remainder = 0 }
        let lines = min(20_000, max(-20_000, delta / (precise ? rowHeight / 2 : 1)))
        if !precise {
            remainder = 0
            return lines > 0 ? max(1, Int(lines)) : (lines < 0 ? min(-1, Int(lines)) : 0)
        }
        remainder += lines
        let steps = Int(remainder)
        remainder -= CGFloat(steps)
        return steps
    }

    public static func report(steps: Int, column: Int, row: Int, flags: NSEvent.ModifierFlags,
                       terminal: Terminal) -> Data? {
        // Shift keeps the terminal's own scrollback available when an app captures input.
        guard !flags.contains(.shift) else { return nil }
        let count = min(abs(steps), 64)
        if terminal.mouseTrackingMode != .disabled {
            let button = (steps > 0 ? 64 : 65) + (flags.contains(.option) ? 8 : 0)
                + (flags.contains(.control) ? 16 : 0)
            if terminal.sgrMouseReporting {
                return Data(String(repeating: "\u{1b}[<\(button);\(column);\(row)M", count: count).utf8)
            }
            // Legacy mouse packets encode one-based cells in a single byte plus 32.
            guard column <= 223, row <= 223 else { return Data() }
            let packet: [UInt8] = [0x1b, 0x5b, 0x4d, UInt8(button + 32), UInt8(column + 32), UInt8(row + 32)]
            var data = Data()
            data.reserveCapacity(packet.count * count)
            for _ in 0..<count { data.append(contentsOf: packet) }
            return data
        }
        if terminal.isAlternateScreen && terminal.alternateScroll {
            let prefix = terminal.applicationCursor ? "\u{1b}O" : "\u{1b}["
            return Data(String(repeating: prefix + (steps > 0 ? "A" : "B"), count: count).utf8)
        }
        return nil
    }
}
