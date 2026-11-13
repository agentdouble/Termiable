import AppKit
import XCTest
@testable import Termia

final class ShortcutTests: XCTestCase {
    func testNumberRowAcceptsFrenchSymbolsAndKeepsExplicitModifiers() throws {
        let keys: [(UInt16, String)] = [(18, "&"), (19, "é"), (20, "\""), (21, "'"), (23, "("),
                                       (22, "§"), (26, "è"), (28, "!"), (25, "ç"), (29, "à")]
        for (index, entry) in keys.enumerated() {
            let number = String((index + 1) % 10)
            XCTAssertEqual(Shortcut(event: try event(entry.0, entry.1)), Shortcut(number))
            XCTAssertEqual(Shortcut(event: try event(entry.0, number, [.command, .shift])),
                           Shortcut(number, [.command, .shift]))
        }
        XCTAssertEqual(Shortcut(event: try event(18, "!", [.command, .shift])),
                       Shortcut("1", [.command, .shift]), "QWERTY shifted digits work too")
    }

    func testLettersFollowTheLayoutAndKeypadDigitsIgnoreDeviceFlags() throws {
        XCTAssertEqual(Shortcut(event: try event(0, "Q")), Shortcut("q"), "AZERTY Q remains Q")
        XCTAssertEqual(Shortcut(event: try event(12, "a", [.command, .control, .option])),
                       Shortcut("a", [.command, .control, .option]))
        XCTAssertEqual(Shortcut(event: try event(83, "1", [.command, .numericPad])), Shortcut("1"))
        XCTAssertNil(Shortcut(event: try event(18, "1", [])))
        XCTAssertNil(Shortcut(event: try event(123, "\u{f702}")))
        XCTAssertNil(Shortcut(event: try event(43, ",")))
    }

    private func event(_ code: UInt16, _ text: String,
                       _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      characters: text, charactersIgnoringModifiers: text,
                                      isARepeat: false, keyCode: code))
    }
}
