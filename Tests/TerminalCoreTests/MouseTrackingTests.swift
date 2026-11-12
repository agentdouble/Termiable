import TerminalCore
import XCTest

final class MouseTrackingTests: XCTestCase {
    func testCodexMouseModesAreNegotiatedIncrementallyAndClearedOnReset() {
        let terminal = Terminal()
        terminal.feed("\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003".utf8)
        XCTAssertEqual(terminal.mouseTrackingMode, .buttonMotion)
        terminal.feed("h\u{1b}[?1006h\u{1b}[?1007h\u{1b}[?1049h".utf8)
        XCTAssertEqual(terminal.mouseTrackingMode, .anyMotion)
        XCTAssertTrue(terminal.sgrMouseReporting)
        XCTAssertTrue(terminal.alternateScroll)
        XCTAssertTrue(terminal.isAlternateScreen)
        terminal.feed("\u{1b}[?1000l".utf8)
        XCTAssertEqual(terminal.mouseTrackingMode, .anyMotion)
        terminal.feed("\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?1007l".utf8)
        XCTAssertEqual(terminal.mouseTrackingMode, .disabled)
        XCTAssertFalse(terminal.sgrMouseReporting)
        XCTAssertFalse(terminal.alternateScroll)
        terminal.feed("\u{1b}[?1000;1006;1007h\u{1b}c".utf8)
        XCTAssertEqual(terminal.mouseTrackingMode, .disabled)
        XCTAssertFalse(terminal.sgrMouseReporting)
        XCTAssertFalse(terminal.alternateScroll)
        XCTAssertFalse(terminal.isAlternateScreen)
    }
}
