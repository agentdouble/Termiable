import XCTest
import TerminalCore

final class TerminalTests: XCTestCase {
    func testContiguousBytesMatchSequenceInputAcrossFragmentedProtocols() {
        let reference = Terminal(columns: 40, rows: 6, historyLimit: 12)
        let contiguous = Terminal(columns: 40, rows: 6, historyLimit: 12)
        let bytes = Array((String(repeating: "é界e\u{301}\r\n", count: 24)
            + "\u{1b}[1;2;4;7;38;2;0;120;255;48;5;240mstyled\u{1b}[0m"
            + "\u{1b}[?1049h\u{1b}[2Jalternate\u{1b}[?1049l\u{1b}[6n\u{1b}[?1;2004h"
            + "\u{1b}]7501;?\u{7}\u{1b}]2;Conversation\u{1b}\\"
            + "\u{1b}]7501;state=working:app=codex\u{7}").utf8)
            + [0xf4, 0x90, 0x80, 0x80, 0xe2, 0x82, 0x41]
        for size in [1, 7, 4_096] {
            for start in stride(from: 0, to: bytes.count, by: size) {
                let chunk = Array(bytes[start..<min(start + size, bytes.count)])
                let replies = chunk.withUnsafeBufferPointer { contiguous.feed($0) }
                XCTAssertEqual(replies, reference.feed(chunk))
                XCTAssertEqual(contiguous.consumeDamage(), reference.consumeDamage())
                XCTAssertEqual(contiguous.title, reference.title)
                XCTAssertEqual(contiguous.programStatus, reference.programStatus)
                XCTAssertEqual(contiguous.cursorRow, reference.cursorRow)
                XCTAssertEqual(contiguous.cursorColumn, reference.cursorColumn)
                XCTAssertEqual(contiguous.historyCount, reference.historyCount)
                XCTAssertEqual(contiguous.applicationCursor, reference.applicationCursor)
                XCTAssertEqual(contiguous.bracketedPaste, reference.bracketedPaste)
                for offset in [0, reference.historyCount] {
                    for row in 0..<reference.rows {
                        XCTAssertEqual(contiguous.line(at: row, scrollback: offset), reference.line(at: row, scrollback: offset))
                    }
                }
            }
        }
        let empty: [UInt8] = []
        XCTAssertEqual(empty.withUnsafeBufferPointer { contiguous.feed($0) }, [])
    }

    func testDimmedToolOutputResetsWithoutLeakingIntoTheAnswer() {
        let terminal = Terminal(columns: 40, rows: 4)
        feed("\u{1b}[1mRan\u{1b}[22m\r\n\u{1b}[", to: terminal)
        feed("2;38;2;120;180;240moutput\u{1b}[22m answer\r\n", to: terminal)
        feed("\u{1b}[1;2mB\u{1b}[22mN\u{1b}[2mD\u{1b}[0mR", to: terminal)

        XCTAssertTrue(terminal.line(at: 0)[0].style.bold)
        let output = terminal.line(at: 1)
        XCTAssertTrue(output.prefix(6).allSatisfy { $0.style.dim })
        XCTAssertTrue(output[6...12].allSatisfy { !$0.style.dim })
        XCTAssertEqual(output[7].style.foreground, .rgb(120, 180, 240))
        let intensity = terminal.line(at: 2)
        XCTAssertTrue(intensity[0].style.bold && intensity[0].style.dim)
        XCTAssertFalse(intensity[1].style.bold || intensity[1].style.dim)
        XCTAssertTrue(intensity[2].style.dim)
        XCTAssertFalse(intensity[3].style.dim)
        XCTAssertNil(intensity[3].style.foreground)
        XCTAssertEqual(MemoryLayout<Cell>.stride, 24)
    }

    func testSplitUTF8AndEscapeSequences() {
        let terminal = Terminal(columns: 12, rows: 3)
        feed("\u{1b}[38;2;10;20", to: terminal)
        feed(";30mA", to: terminal)
        let bytes = Array("界".utf8)
        terminal.feed(bytes.prefix(2))
        terminal.feed(bytes.suffix(1))
        feed("e\u{301}", to: terminal)

        let line = terminal.line(at: 0)
        XCTAssertEqual(line[0].style.foreground, .rgb(10, 20, 30))
        XCTAssertEqual(line[1].text, "界")
        XCTAssertEqual(line[1].width, 2)
        XCTAssertEqual(line[2].width, 0)
        XCTAssertEqual(line[3].text, "é")
        XCTAssertEqual(terminal.cursorColumn, 4)
    }

    func testASCIIRecoversFromAnIncompleteUTF8Sequence() {
        let terminal = Terminal(columns: 12, rows: 3)
        terminal.feed([0xe2, 0x82])
        feed("A\u{1b}[31mB", to: terminal)
        XCTAssertEqual(text(terminal, row: 0), "�AB")
        XCTAssertEqual(terminal.line(at: 0)[2].style.foreground, .indexed(1))
    }

    func testCompletedInvalidUTF8KeepsReplacementScalarsAcrossChunks() {
        let terminal = Terminal(columns: 16, rows: 1)
        let malformed: [[UInt8]] = [[0xe0, 0x80, 0x80], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80]]
        for sequence in malformed {
            terminal.feed(sequence.prefix(2))
            terminal.feed(sequence.dropFirst(2))
        }
        feed("A", to: terminal)
        let expected = malformed.map { String(decoding: $0, as: UTF8.self) }.joined() + "A"
        XCTAssertEqual(text(terminal, row: 0), expected)
    }

    func testAlternateScreenPreservesPrimaryAndCursor() {
        let terminal = Terminal(columns: 10, rows: 3)
        feed("prompt\u{1b}[?1049h\u{1b}[2;3Halternate", to: terminal)
        XCTAssertTrue(terminal.line(at: 0).allSatisfy { $0.text.isEmpty })
        feed("\u{1b}[?1049l", to: terminal)
        XCTAssertEqual(text(terminal, row: 0), "prompt")
        XCTAssertEqual(terminal.cursorColumn, 6)
    }

    func testHistoryIsBoundedAndFollowsTheScreen() {
        let terminal = Terminal(columns: 5, rows: 2, historyLimit: 2)
        feed("1\r\n2\r\n3\r\n4\r\n5", to: terminal)
        XCTAssertEqual(terminal.historyCount, 2)
        XCTAssertEqual(text(terminal, row: 0, history: 2), "2")
        XCTAssertEqual(text(terminal, row: 1), "5")
    }

    func testInlineAgentHistorySurvivesScrollingAboveThePrompt() {
        let terminal = Terminal(columns: 20, rows: 6)
        feed("line 1\r\nline 2\r\nline 3\r\nprompt\r\nstatus", to: terminal)
        // Codex inserts finalized messages above its composer using DECSTBM and CRLF.
        feed("\u{1b}[1;3r\u{1b}[3;1H\r\nline 4\r\nline 5\r\nline 6\u{1b}[r", to: terminal)
        XCTAssertEqual(terminal.historyCount, 3)
        XCTAssertEqual((0..<3).map { text(terminal, row: $0, history: 3) }, ["line 1", "line 2", "line 3"])
        XCTAssertEqual((0..<5).map { text(terminal, row: $0) }, ["line 4", "line 5", "line 6", "prompt", "status"])

        feed("\u{1b}[1;3r\u{1b}[2S\u{1b}[r", to: terminal)
        XCTAssertEqual(terminal.historyCount, 5)
        XCTAssertEqual(text(terminal, row: 0, history: 2), "line 4")
        XCTAssertEqual(text(terminal, row: 3), "prompt")

        feed("\u{1b}[?1049h\u{1b}[1;3r\u{1b}[3;1Halt\r\nnext\u{1b}[?1049l", to: terminal)
        XCTAssertEqual(terminal.historyCount, 5, "Alternate-screen apps must not add primary history")
    }

    func testASCIIRunsRespectWideCellsWrappingAndInsertMode() {
        let terminal = Terminal(columns: 5, rows: 2)
        feed("a界d\u{1b}[1G123456\u{1b}[31m7", to: terminal)
        XCTAssertEqual(text(terminal, row: 0), "12345")
        XCTAssertEqual(text(terminal, row: 1), "67")
        XCTAssertEqual(terminal.line(at: 0).map(\.width), [1, 1, 1, 1, 1])
        XCTAssertEqual(terminal.line(at: 1)[1].style.foreground, .indexed(1))

        feed("\u{1b}[4h\u{1b}[1Gx", to: terminal)
        XCTAssertEqual(text(terminal, row: 1), "x67")
        feed("\u{1b}[4l\u{1b}[?7l\u{1b}[4Gyzw", to: terminal)
        XCTAssertEqual(text(terminal, row: 1), "x67yw")
    }

    func testScreenEraseKeepsBackgroundAndRowsIndependent() {
        let terminal = Terminal(columns: 5, rows: 3)
        feed("top\r\nmid\r\nend\u{1b}[44m\u{1b}[2J\u{1b}[0m\u{1b}[2;1Hnew", to: terminal)
        XCTAssertEqual(text(terminal, row: 0), "")
        XCTAssertEqual(text(terminal, row: 1), "new")
        XCTAssertEqual(text(terminal, row: 2), "")
        XCTAssertTrue(terminal.line(at: 0).allSatisfy { $0.style.background == .indexed(4) })
        XCTAssertTrue(terminal.line(at: 2).allSatisfy { $0.style.background == .indexed(4) })
        XCTAssertNil(terminal.line(at: 1)[0].style.background)
        XCTAssertEqual(terminal.line(at: 1)[3].style.background, .indexed(4))
    }

    func testEraseClearsBothHalvesOfWideCharacter() {
        let terminal = Terminal(columns: 5, rows: 2)
        feed("界x\u{1b}[2G\u{1b}[X", to: terminal)
        XCTAssertEqual(terminal.line(at: 0).map(\.width), [1, 1, 1, 1, 1])
        XCTAssertEqual(text(terminal, row: 0), "x")
    }

    func testScrollingMarginsAndDECLineDrawing() {
        let terminal = Terminal(columns: 8, rows: 4)
        feed("header\u{1b}[2;3r\u{1b}[3;1H\u{1b}(0lqk\u{1b}(B\r\nnew", to: terminal)
        XCTAssertEqual(text(terminal, row: 0), "header")
        XCTAssertEqual(text(terminal, row: 1), "┌─┐")
        XCTAssertEqual(text(terminal, row: 2), "new")
        XCTAssertEqual(terminal.historyCount, 0)
    }

    func testBulkScrollKeepsHistoryOrderAndRowsOutsideMargins() {
        let terminal = Terminal(columns: 5, rows: 6, historyLimit: 2)
        feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix", to: terminal)
        feed("\u{1b}[3S", to: terminal)
        XCTAssertEqual(terminal.historyCount, 2)
        XCTAssertEqual(text(terminal, row: 0, history: 2), "two")
        XCTAssertEqual(text(terminal, row: 1, history: 2), "three")
        XCTAssertEqual((0..<6).map { text(terminal, row: $0) }, ["four", "five", "six", "", "", ""])

        feed("\u{1b}[2;5r\u{1b}[44m\u{1b}[2T", to: terminal)
        XCTAssertEqual((0..<6).map { text(terminal, row: $0) }, ["four", "", "", "five", "six", ""])
        XCTAssertEqual(terminal.line(at: 1)[0].style.background, .indexed(4))
        XCTAssertEqual(terminal.historyCount, 2)

        feed("\u{1b}[99S", to: terminal)
        XCTAssertEqual((0..<6).map { text(terminal, row: $0) }, ["four", "", "", "", "", ""])
        XCTAssertEqual(terminal.historyCount, 2)
    }

    func testRepliesAndModes() {
        let terminal = Terminal(columns: 12, rows: 4)
        feed("\u{1b}[?1;2004h\u{1b}[3;7H", to: terminal)
        XCTAssertTrue(terminal.applicationCursor)
        XCTAssertTrue(terminal.bracketedPaste)
        XCTAssertEqual(String(decoding: terminal.feed("\u{1b}[6n".utf8), as: UTF8.self), "\u{1b}[3;7R")
    }

    func testCSIParametersPreserveDefaultsAndIgnoreUnsupportedSyntax() {
        let terminal = Terminal(columns: 12, rows: 4)
        feed("\u{1b}[;5H", to: terminal)
        XCTAssertEqual(terminal.cursorRow, 0)
        XCTAssertEqual(terminal.cursorColumn, 4)

        feed("\u{1b}[3:2H", to: terminal)
        XCTAssertEqual(terminal.cursorRow, 0)
        XCTAssertEqual(terminal.cursorColumn, 4)

        feed("\u{1b}[3;999999999999999999999999H", to: terminal)
        XCTAssertEqual(terminal.cursorRow, 2)
        XCTAssertEqual(terminal.cursorColumn, 0)

        feed("\u{1b}[0004096G\u{1b}[?1;;2004h", to: terminal)
        XCTAssertEqual(terminal.cursorColumn, 11)
        XCTAssertTrue(terminal.applicationCursor)
        XCTAssertTrue(terminal.bracketedPaste)
    }

    func testCellAttributesPreserveColorsFlagsAndWideCharacterWidth() {
        let terminal = Terminal(columns: 8, rows: 2)
        feed("\u{1b}[1;4;7;38;2;0;0;0;48;5;255m界", to: terminal)
        feed("\u{1b}[22;24;27;39;49mX\u{1b}[38;5;0;48;2;255;255;255mY\u{1b}[mZ", to: terminal)
        let line = terminal.line(at: 0)
        let style = line[0].style
        XCTAssertEqual(line.prefix(5).map(\.width), [2, 0, 1, 1, 1])
        XCTAssertEqual(line[1].style, style)
        XCTAssertEqual(style.foreground, .rgb(0, 0, 0))
        XCTAssertEqual(style.background, .indexed(255))
        XCTAssertTrue(style.bold)
        XCTAssertTrue(style.underline)
        XCTAssertTrue(style.inverse)
        XCTAssertEqual(line[2].style, line[5].style)
        XCTAssertEqual(line[3].style.foreground, .indexed(0))
        XCTAssertEqual(line[3].style.background, .rgb(255, 255, 255))
        XCTAssertEqual(line[4].style, line[5].style)
    }

    func testControlStringsAreConsumedAcrossChunks() {
        let terminal = Terminal(columns: 12, rows: 3)
        feed("\u{1b}]2;Hello\u{1b}", to: terminal)
        feed("\\a\u{1b}Ppayload\u{1b}\\b\u{1b}]52;c;?\u{07}c", to: terminal)
        XCTAssertEqual(terminal.title, "Hello")
        XCTAssertEqual(text(terminal, row: 0), "abc")
    }

    func testProgramStatusIsIncrementalAndScopedToItsTerminal() {
        let terminal = Terminal()
        let other = Terminal()
        feed("a\u{1b}]7501;state=work", to: terminal)
        XCTAssertNil(terminal.programStatus)
        feed("ing:app=codex\u{1b}", to: terminal)
        XCTAssertNil(terminal.programStatus)
        feed("\\b", to: terminal)
        XCTAssertEqual(terminal.programStatus?.application, "codex")
        XCTAssertEqual(terminal.programStatus?.state, .working)
        XCTAssertEqual(text(terminal, row: 0), "ab")
        XCTAssertNil(other.programStatus)

        feed("\u{1b}]7501;state=blocked:app=codex:kind=permission\u{07}", to: terminal)
        XCTAssertEqual(terminal.programStatus?.state, .blocked)
        feed("\u{1b}]7501;state=clear:app=other\u{1b}\\", to: terminal)
        XCTAssertEqual(terminal.programStatus?.state, .blocked)
        feed("\u{1b}]7501;state=done:app=codex\u{1b}\\", to: terminal)
        XCTAssertEqual(terminal.programStatus?.state, .done)
        feed("\u{1b}]7501;state=clear\u{1b}\\", to: terminal)
        XCTAssertNil(terminal.programStatus)
    }

    func testProgramStatusProbeRepliesBeforeDeviceAttributes() {
        let terminal = Terminal()
        let capabilities = "\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth"
        XCTAssertEqual(terminal.feed("\u{1b}]7501;".utf8), [])
        let reply = terminal.feed("?\u{7}\u{1b}[c".utf8)
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), capabilities + "\u{7}\u{1b}[?1;2c")
        let stReply = terminal.feed("\u{1b}]7501;?\u{1b}\\".utf8)
        XCTAssertEqual(String(decoding: stReply, as: UTF8.self), capabilities + "\u{1b}\\")
        XCTAssertNil(terminal.programStatus)
    }

    func testClaudeHookStatusUsesNamespacedOSC777() {
        let terminal = Terminal()
        feed("\u{1b}]777;notify;Claude Code;Finished\u{07}", to: terminal)
        XCTAssertNil(terminal.programStatus)

        feed("\u{1b}]0;✳ Revoir le projet\u{07}\u{1b}]777;termia;state=working:app=claude\u{07}", to: terminal)
        XCTAssertEqual(terminal.title, "✳ Revoir le projet")
        XCTAssertEqual(terminal.programStatus?.application, "claude")
        XCTAssertEqual(terminal.programStatus?.state, .working)
        feed("\u{1b}]777;termia;state=blocked:app=claude\u{07}", to: terminal)
        XCTAssertEqual(terminal.programStatus?.state, .blocked)
        feed("\u{1b}]777;termia;state=done:app=claude\u{07}", to: terminal)
        XCTAssertEqual(terminal.programStatus?.state, .done)
        feed("\u{1b}]7501;state=clear:app=claude\u{07}", to: terminal)
        XCTAssertNil(terminal.programStatus)
    }

    func testResizeTruncatesWideCellAtBoundary() {
        let terminal = Terminal(columns: 5, rows: 4)
        feed("ab界", to: terminal)
        terminal.resize(columns: 3, rows: 2)
        XCTAssertEqual(terminal.line(at: 0).map(\.width), [1, 1, 1])
        XCTAssertEqual(text(terminal, row: 0), "ab")
        XCTAssertEqual(terminal.cursorColumn, 2)
    }

    private func feed(_ text: String, to terminal: Terminal) { terminal.feed(text.utf8) }

    private func text(_ terminal: Terminal, row: Int, history: Int = 0) -> String {
        terminal.line(at: row, scrollback: history).map(\.text).joined()
    }
}
