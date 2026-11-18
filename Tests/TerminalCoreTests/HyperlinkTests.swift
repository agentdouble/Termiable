import XCTest
@testable import TerminalCore

final class HyperlinkTests: XCTestCase {
    func testOSC8KeepsTargetsOnThePaintedCellsThroughEditingAndScrollback() {
        let terminal = Terminal(columns: 40, rows: 2)
        let target = "https://example.org/a;b"
        for byte in "\u{1b}]8;id=check;\(target)\u{1b}\\a界\u{1b}[mZ\u{1b}]8;;\u{7}!".utf8 {
            terminal.feed(CollectionOfOne(byte))
        }
        XCTAssertEqual(terminal.hyperlinks(at: 0), [0: target, 1: target, 2: target, 3: target])
        terminal.feed("\u{1b}[1;2H\u{1b}[@\u{1b}[1;5H.\u{1b}[1S".utf8)
        XCTAssertEqual(terminal.hyperlinks(at: 0, scrollback: 1), [0: target, 2: target, 3: target])
        terminal.feed("\u{1b}[?1049hother".utf8)
        XCTAssertTrue(terminal.hyperlinks(at: 0, scrollback: 1).isEmpty)
        terminal.feed("\u{1b}[?1049l\u{1b}[3J".utf8)
        XCTAssertTrue(terminal.hyperlinks(at: 0, scrollback: 1).isEmpty)
    }

    func testLongOSC8TargetsAreKeptOrDiscardedWhole() {
        let terminal = Terminal(columns: 40, rows: 2)
        let valid = "https://example.org/" + String(repeating: "a", count: 2_048)
        let oversized = valid + String(repeating: "b", count: 8_192)
        terminal.feed("\u{1b}]8;;\(valid)\u{7}x\u{1b}]8;;\(oversized)\u{7}y".utf8)
        XCTAssertEqual(terminal.hyperlinks(at: 0), [0: valid])
    }

    func testTextLookupJoinsSoftWrapsAcrossHistoryAndPreservesUTF16Offsets() {
        let terminal = Terminal(columns: 12, rows: 2)
        terminal.feed("界 https://example.org/p\r\nSeparate".utf8)
        XCTAssertGreaterThan(terminal.historyCount, 0)
        let wrapped = terminal.linkText(at: 0, column: 2)
        XCTAssertTrue(wrapped?.text.hasPrefix("界 https://example.org/p") ?? false)
        XCTAssertEqual(wrapped?.offset, 13)
        XCTAssertEqual(terminal.linkText(at: 1, column: 0)?.text, "Separate    ")
        XCTAssertEqual(terminal.linkText(at: 0, column: 1, scrollback: 2)?.offset, 0)
    }
}
