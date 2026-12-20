import AppKit
import TerminalCore
import XCTest
@testable import TerminalModule
import AppUI
import AgentsCore

final class TerminalKeyboardTests: XCTestCase {
    func testShiftLeftReachesTheShellAsAModifiedArrowInBothCursorModes() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        var input = Data()
        view.onInput = { input.append($0) }
        for applicationCursor in [false, true] {
            terminal.feed((applicationCursor ? "\u{1b}[?1h" : "\u{1b}[?1l").utf8)
            input.removeAll()
            view.keyDown(with: try event(123, flags: [.shift, .function, .numericPad]))
            XCTAssertEqual(input, Data("\u{1b}[1;2D".utf8))
        }
    }

    func testModifiedNavigationAndFunctionKeysUseXtermParameters() throws {
        _ = NSApplication.shared
        let view = TerminalView(terminal: Terminal())
        for (code, flags, expected) in [
            (124, NSEvent.ModifierFlags.control, "\u{1b}[1;5C"),
            (126, .option, "\u{1b}[1;3A"),
            (125, [.shift, .option, .control], "\u{1b}[1;8B"),
            (115, .shift, "\u{1b}[1;2H"),
            (119, [.shift, .control], "\u{1b}[1;6F"),
            (116, .shift, "\u{1b}[5;2~"),
            (121, .control, "\u{1b}[6;5~"),
            (117, .option, "\u{1b}[3;3~"),
            (122, .shift, "\u{1b}[1;2P"),
            (96, .control, "\u{1b}[15;5~"),
        ] as [(UInt16, NSEvent.ModifierFlags, String)] {
            var input = Data()
            view.onInput = { input.append($0) }
            view.keyDown(with: try event(code, flags: flags))
            XCTAssertEqual(input, Data(expected.utf8), "key \(code), flags \(flags)")
        }
    }

    func testPlainArrowsApplicationModeAndShiftTabKeepTheirSequences() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        var input = Data()
        view.onInput = { input.append($0) }
        view.keyDown(with: try event(123))
        terminal.feed("\u{1b}[?1h".utf8)
        view.keyDown(with: try event(123))
        view.keyDown(with: try event(48, flags: .shift))
        view.keyDown(with: try event(36))
        XCTAssertEqual(input, Data("\u{1b}[D\u{1b}OD\u{1b}[Z\r".utf8))
        input.removeAll()
        view.keyDown(with: try event(123, flags: [.command, .shift]))
        XCTAssertTrue(input.isEmpty, "Command shortcuts belong to AppKit")
    }

    private func event(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      characters: "", charactersIgnoringModifiers: "",
                                      isARepeat: false, keyCode: code))
    }
}
