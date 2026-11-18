import XCTest
@testable import TerminalCore

final class HistoryTests: XCTestCase {
    func testTextSnapshotMatchesScreenAndHistoryRowsByteForByte() {
        let terminal = Terminal(columns: 40, rows: 4, historyLimit: 5)
        let lines = ["  leading  ", "café  界 👩 e\u{301}\u{a0}\u{3000}", "", "X\u{200b}\u{2003}", "a\u{301}  ", "end"]
        terminal.feed((lines.joined(separator: "\r\n") + "\r\n").utf8)
        func assertSnapshot() {
            let history = terminal.historyCount
            let rows = (0..<(history + terminal.rows)).map { index in
                let cells = index < history ? terminal.line(at: 0, scrollback: history - index) : terminal.line(at: index - history)
                return cells.filter { $0.width != 0 }.map { $0.text.isEmpty ? " " : $0.text }.joined()
                    .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            }
            for limit in [0, 1, 3, 6, 500] {
                XCTAssertEqual(Array(terminal.text(lastLines: limit).utf8), Array(rows.suffix(limit).joined(separator: "\n").utf8))
            }
        }
        assertSnapshot()
        terminal.resize(columns: 60, rows: 3)
        assertSnapshot()
        terminal.feed("\u{1b}[?1049hother screen\r\n\u{1b}[2S界  \u{a0}".utf8)
        assertSnapshot()
        terminal.feed("\u{1b}[?1049l".utf8)
        assertSnapshot()
    }

    func testPaddingKeepsExactTextStylesAndWidths() {
        let terminal = Terminal(columns: 80, rows: 4)
        terminal.feed("\u{1b}[1;2;4;7;38;2;12;34;56;48;5;240m\u{1b}[2J界e\u{301}  ".utf8)
        let styled = terminal.line(at: 0)
        let blank = terminal.line(at: 1)
        let full = Array(repeating: styled[0], count: 80)
        for line in [styled, blank, full, [], Array(styled.prefix(8))] {
            let restored = HistoryLine(ScreenLine(line)).expanded()
            XCTAssertEqual(restored, line)
            // Spaces and empty cells, including their original UTF-8, must stay distinct.
            XCTAssertEqual(restored.map { Array($0.text.utf8) }, line.map { Array($0.text.utf8) })
        }
    }

    func testStoredRowsAndReturnedSnapshotsAreIndependent() {
        let terminal = Terminal(columns: 80, rows: 2)
        terminal.feed("original".utf8)
        var source = terminal.line(at: 0)
        let original = source
        let stored = HistoryLine(ScreenLine(source))
        source[0] = Cell(text: "changed")
        var restored = stored.expanded()
        restored[79] = Cell(text: "changed tail")
        XCTAssertEqual(stored.expanded(), original)
        XCTAssertNotEqual(restored, original)
        XCTAssertNotEqual(source, original)
    }

    func testHistoryRingResizeAndAlternateScreenPreserveWholeRows() {
        let terminal = Terminal(columns: 40, rows: 3, historyLimit: 3)
        var expected: [[Cell]] = []
        for index in 0..<8 {
            terminal.feed("\u{1b}[H\u{1b}[\(index % 2 == 0 ? "44" : "49")m\u{1b}[2Krow \(index)界e\u{301}  ".utf8)
            expected.append(terminal.line(at: 0))
            terminal.feed("\u{1b}[S".utf8)
        }
        XCTAssertEqual(terminal.historyCount, 3)
        for row in 0..<3 { XCTAssertEqual(terminal.line(at: row, scrollback: 3), expected[row + 5]) }
        terminal.resize(columns: 60, rows: 3)
        for row in 0..<3 {
            XCTAssertEqual(terminal.line(at: row, scrollback: 3), expected[row + 5], "Keep original row widths")
        }
        terminal.feed("\u{1b}[?1049hother screen\r\n\u{1b}[2S\u{1b}[?1049l".utf8)
        XCTAssertEqual(terminal.historyCount, 3)
        for row in 0..<3 { XCTAssertEqual(terminal.line(at: row, scrollback: 3), expected[row + 5]) }
        terminal.feed("\u{1b}[3J".utf8)
        XCTAssertEqual(terminal.historyCount, 0)
    }

    func testBlankRowsTrackStyleAndDimensions() {
        let terminal = Terminal(columns: 40, rows: 3)
        terminal.feed("\u{1b}[44m\u{1b}[2S".utf8)
        let blue = terminal.line(at: 2)
        terminal.feed("\u{1b}[48;2;10;20;30m\u{1b}[S".utf8)
        XCTAssertTrue(terminal.line(at: 2).allSatisfy { $0.style.background == .rgb(10, 20, 30) })
        terminal.feed("\u{1b}[0m\u{1b}[S".utf8)
        XCTAssertTrue(terminal.line(at: 2).allSatisfy { $0.style == CellStyle() })
        XCTAssertTrue(blue.allSatisfy { $0.style.background == .indexed(4) })
        terminal.resize(columns: 60, rows: 3)
        terminal.feed("\u{1b}[2Jnew\u{1b}[S".utf8)
        XCTAssertEqual(terminal.line(at: 2).count, 60)
        XCTAssertTrue(terminal.line(at: 2).allSatisfy { $0.text.isEmpty && $0.style == CellStyle() })
    }
}
