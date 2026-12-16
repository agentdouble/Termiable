import XCTest
import TerminalCore

final class ProtocolCompatibilityTests: XCTestCase {
    func testModernCapabilityQueriesReplyWithAccurateLiveState() {
        let terminal = Terminal(columns: 100, rows: 30)
        terminal.cellPixelWidth = 8
        terminal.cellPixelHeight = 18
        terminal.themeColors = TerminalThemeRGB(
            foreground: TerminalRGB(hex: 0xedebd5),
            background: TerminalRGB(hex: 0x070d20),
            cursor: TerminalRGB(hex: 0xf5dc78)
        )

        // XTVERSION, DA1, DA2
        XCTAssertEqual(reply("\u{1b}[>q", from: terminal), "\u{1b}P>|Mimpli(1.0)\u{1b}\\")
        XCTAssertEqual(reply("\u{1b}[c", from: terminal), "\u{1b}[?1;2c")
        XCTAssertEqual(reply("\u{1b}[>c", from: terminal), "\u{1b}[>1;10;0c")

        // DECRQM private & ANSI modes before and after enabling
        XCTAssertEqual(reply("\u{1b}[?2026$p\u{1b}[?2027$p\u{1b}[?1004$p\u{1b}[?9999$p", from: terminal),
                       "\u{1b}[?2026;2$y\u{1b}[?2027;2$y\u{1b}[?1004;2$y\u{1b}[?9999;0$y")
        terminal.feed("\u{1b}[?2026h\u{1b}[?2027h\u{1b}[?1004h\u{1b}[4h".utf8)
        XCTAssertEqual(reply("\u{1b}[?2026$p\u{1b}[?2027$p\u{1b}[?1004$p\u{1b}[4$p\u{1b}[99$p", from: terminal),
                       "\u{1b}[?2026;1$y\u{1b}[?2027;1$y\u{1b}[?1004;1$y\u{1b}[4;1$y\u{1b}[99;0$y")

        // OSC 10/11/12 color queries (BEL and ST terminators)
        XCTAssertEqual(reply("\u{1b}]10;?\u{7}", from: terminal), "\u{1b}]10;rgb:eded/ebeb/d5d5\u{7}")
        XCTAssertEqual(reply("\u{1b}]11;?\u{7}", from: terminal), "\u{1b}]11;rgb:0707/0d0d/2020\u{7}")
        XCTAssertEqual(reply("\u{1b}]12;?\u{1b}\\", from: terminal), "\u{1b}]12;rgb:f5f5/dcdc/7878\u{1b}\\")

        // Color scheme DSR (?996n) and Mode 2031 notifications
        XCTAssertEqual(reply("\u{1b}[?996n", from: terminal), "\u{1b}[?997;1n")
        XCTAssertTrue(terminal.colorSchemeNotification().isEmpty)
        terminal.feed("\u{1b}[?2031h".utf8)
        terminal.themeColors.background = TerminalRGB(hex: 0xf6f3e4)
        XCTAssertEqual(reply("\u{1b}[?996n", from: terminal), "\u{1b}[?997;2n")
        XCTAssertEqual(String(decoding: terminal.colorSchemeNotification(), as: UTF8.self), "\u{1b}[?997;2n")

        // XTWINOPS size queries
        XCTAssertEqual(reply("\u{1b}[18t", from: terminal), "\u{1b}[8;30;100t")
        XCTAssertEqual(reply("\u{1b}[16t", from: terminal), "\u{1b}[6;18;8t")
        XCTAssertEqual(reply("\u{1b}[14t", from: terminal), "\u{1b}[4;540;800t")

        // XTGETTCAP (`TN` = 544E, `RGB` = 524742, `sync` = 73796E63, unknown `ZZ` = 5A5A)
        let tcap = reply("\u{1b}P+q544e;524742;73796e63;5a5a\u{1b}\\", from: terminal)
        XCTAssertTrue(tcap.contains("\u{1b}P1+r544e=787465726D2D323536636F6C6F72\u{1b}\\"), tcap)
        XCTAssertTrue(tcap.contains("\u{1b}P1+r524742=382F382F38\u{1b}\\"), tcap)
        XCTAssertTrue(tcap.contains("\u{1b}P1+r73796e63\u{1b}\\"), tcap)
        XCTAssertTrue(tcap.contains("\u{1b}P0+r5a5a\u{1b}\\"), tcap)
    }

    func testKittyKeyboardStackAndModifyOtherKeysAreScopedAndReset() {
        let terminal = Terminal()
        XCTAssertEqual(terminal.kittyKeyboardFlags, [])
        XCTAssertEqual(reply("\u{1b}[?u", from: terminal), "\u{1b}[?0u")

        // Push flags on primary screen, then enter alt screen with its own stack.
        terminal.feed("\u{1b}[>5u".utf8)
        XCTAssertEqual(terminal.kittyKeyboardFlags, [.disambiguate, .reportAlternateKeys])
        XCTAssertEqual(reply("\u{1b}[?u", from: terminal), "\u{1b}[?5u")

        terminal.feed("\u{1b}[?1049h".utf8)
        XCTAssertEqual(terminal.kittyKeyboardFlags, [])
        terminal.feed("\u{1b}[>1u\u{1b}[=2;2u".utf8) // push 1, OR with 2 -> 3
        XCTAssertEqual(reply("\u{1b}[?u", from: terminal), "\u{1b}[?3u")
        terminal.feed("\u{1b}[=1;3u".utf8) // AND-NOT 1 -> 2
        XCTAssertEqual(reply("\u{1b}[?u", from: terminal), "\u{1b}[?2u")
        terminal.feed("\u{1b}[?1049l".utf8)
        XCTAssertEqual(terminal.kittyKeyboardFlags, [.disambiguate, .reportAlternateKeys])

        terminal.feed("\u{1b}[<1u".utf8)
        XCTAssertEqual(terminal.kittyKeyboardFlags, [])

        // modifyOtherKeys set, query, reset
        terminal.feed("\u{1b}[>4;2m".utf8)
        XCTAssertEqual(terminal.modifyOtherKeys, 2)
        XCTAssertEqual(reply("\u{1b}[?4m", from: terminal), "\u{1b}[>4;2m")
        terminal.feed("\u{1b}[>4m".utf8)
        XCTAssertEqual(terminal.modifyOtherKeys, 0)

        // DECSTR resets Kitty stack and modifyOtherKeys
        terminal.feed("\u{1b}[>5u\u{1b}[>4;2m\u{1b}[!p".utf8)
        XCTAssertEqual(terminal.kittyKeyboardFlags, [])
        XCTAssertEqual(terminal.modifyOtherKeys, 0)
    }

    func testExtendedSGRColonSubparametersAndDecorationAttributes() {
        let terminal = Terminal(columns: 40, rows: 2)
        terminal.feed(
            "\u{1b}[3;9;8;53;4:3;38:2::10:20:30;48:5:200;58:2::255:0:0mA"
            .appending("\u{1b}[23;29;28;55;24;59;38:2:40:50:60;21mB")
            .appending("\u{1b}[58;2;1;2;3;1mC\u{1b}[0mD").utf8
        )

        let line = terminal.line(at: 0)
        XCTAssertTrue(line[0].style.italic)
        XCTAssertTrue(line[0].style.strikethrough)
        XCTAssertTrue(line[0].style.hidden)
        XCTAssertTrue(line[0].style.overline)
        XCTAssertEqual(line[0].style.underlineStyle, .curly)
        XCTAssertTrue(line[0].style.underline)
        XCTAssertEqual(line[0].style.foreground, .rgb(10, 20, 30))
        XCTAssertEqual(line[0].style.background, .indexed(200))

        XCTAssertFalse(line[1].style.italic)
        XCTAssertFalse(line[1].style.strikethrough)
        XCTAssertFalse(line[1].style.hidden)
        XCTAssertFalse(line[1].style.overline)
        XCTAssertEqual(line[1].style.underlineStyle, .double)
        XCTAssertEqual(line[1].style.foreground, .rgb(40, 50, 60))

        // Semicolon SGR 58;2;1;2;3 must be consumed without triggering SGR 1/2/3 from its args.
        XCTAssertTrue(line[2].style.bold)
        XCTAssertFalse(line[2].style.dim)
        XCTAssertFalse(line[2].style.italic)
        XCTAssertEqual(line[3].style, line[10].style)
        XCTAssertEqual(MemoryLayout<Cell>.stride, 24)
    }

    func testTabStopsRepeatCharacterCursorStyleTitleStackAndSoftReset() {
        let terminal = Terminal(columns: 40, rows: 6)

        // Custom tab stops: clear all, set at column 5, advance, reset with DECST8C (?5W)
        terminal.feed("\u{1b}[3g\u{1b}[6G\u{1b}H\u{1b}[1G\tX".utf8)
        XCTAssertEqual(terminal.line(at: 0)[5].text, "X")
        terminal.feed("\u{1b}[?5W\u{1b}[1G\tY\u{1b}[Z".utf8)
        XCTAssertEqual(terminal.line(at: 0)[8].text, "Y")
        XCTAssertEqual(terminal.cursorColumn, 8) // CBT from col 9 -> col 8

        // REP (CSI b) repeats last graphic character
        terminal.feed("\u{1b}[2;1H─\u{1b}[4b".utf8)
        XCTAssertEqual(terminal.line(at: 1).prefix(5).map(\.text).joined(), "─────")

        // DECSCUSR cursor styles
        terminal.feed("\u{1b}[5 q".utf8)
        XCTAssertEqual(terminal.cursorStyle, TerminalCursorStyle(shape: .bar, blinking: true))
        terminal.feed("\u{1b}[4 q".utf8)
        XCTAssertEqual(terminal.cursorStyle, TerminalCursorStyle(shape: .underline, blinking: false))
        terminal.feed("\u{1b}[0 q".utf8)
        XCTAssertEqual(terminal.cursorStyle, .default)

        // Title push/pop (XTWINOPS 22/23)
        terminal.feed("\u{1b}]2;Shell\u{7}\u{1b}[22;2t\u{1b}]2;AGY\u{7}".utf8)
        XCTAssertEqual(terminal.title, "AGY")
        terminal.feed("\u{1b}[23;2t".utf8)
        XCTAssertEqual(terminal.title, "Shell")

        // CUU/CUD stay inside scroll region when starting inside it
        terminal.feed("\u{1b}[2;4r\u{1b}[3;1H\u{1b}[10A".utf8)
        XCTAssertEqual(terminal.cursorRow, 1)
        terminal.feed("\u{1b}[10B".utf8)
        XCTAssertEqual(terminal.cursorRow, 3)

        // DECSTR restores margins and cursor style without erasing screen text
        terminal.feed("\u{1b}[6 q\u{1b}[!p".utf8)
        XCTAssertEqual(terminal.cursorStyle, .default)
        XCTAssertEqual(terminal.line(at: 1).prefix(5).map(\.text).joined(), "─────")
    }

    func testMode2027GraphemeClustersKeepColumnWidthsAligned() {
        let terminal = Terminal(columns: 20, rows: 3)
        terminal.feed("\u{1b}[?2027h".utf8)
        XCTAssertTrue(terminal.graphemeClustering)

        // ZWJ emoji (2 cols) + skin tone (2 cols) + flag (2 cols) + VS16 warning (2 cols) + keycap (2 cols) + '!'
        terminal.feed("👨‍💻👍🏽🇫🇷⚠️1️⃣!".utf8)
        let line = terminal.line(at: 0)
        XCTAssertEqual(line[0].text, "👨‍💻")
        XCTAssertEqual(line[0].width, 2)
        XCTAssertEqual(line[1].width, 0)
        XCTAssertEqual(line[2].text, "👍🏽")
        XCTAssertEqual(line[2].width, 2)
        XCTAssertEqual(line[4].text, "🇫🇷")
        XCTAssertEqual(line[4].width, 2)
        XCTAssertEqual(line[6].text, "⚠️")
        XCTAssertEqual(line[6].width, 2)
        XCTAssertEqual(line[8].text, "1️⃣")
        XCTAssertEqual(line[8].width, 2)
        XCTAssertEqual(line[10].text, "!")
        XCTAssertEqual(terminal.cursorColumn, 11)

        // With Mode 2027 disabled, VS16 does not widen a 1-column scalar.
        terminal.feed("\u{1b}[?2027l\r\n⚠️!".utf8)
        let legacy = terminal.line(at: 1)
        XCTAssertEqual(legacy[0].width, 1)
        XCTAssertEqual(legacy[1].text, "!")
    }

    func testOSC52ClipboardWriteDecodesUTF8AndIgnoresReadQueries() {
        let terminal = Terminal()
        var copied: [String] = []
        terminal.onClipboardCopy = { copied.append($0) }

        let readReply = terminal.feed("\u{1b}]52;c;?\u{7}".utf8)
        XCTAssertTrue(readReply.isEmpty)
        XCTAssertTrue(copied.isEmpty)

        // "Bonjour 🚀" in base64 = "Qm9uam91ciDwn5qA"
        terminal.feed("\u{1b}]52;c;Qm9uam91ciDwn5qA\u{1b}\\".utf8)
        XCTAssertEqual(copied, ["Bonjour 🚀"])
    }

    func testSynchronizedOutputTracksMode2026AcrossFragmentedChunks() {
        let terminal = Terminal(columns: 20, rows: 3)
        XCTAssertFalse(terminal.synchronizedOutput)
        for byte in "\u{1b}[?2026hFrame".utf8 {
            terminal.feed(CollectionOfOne(byte))
        }
        XCTAssertTrue(terminal.synchronizedOutput)
        terminal.feed("\u{1b}[?2026l".utf8)
        XCTAssertFalse(terminal.synchronizedOutput)
        XCTAssertEqual(terminal.line(at: 0).prefix(5).map(\.text).joined(), "Frame")
    }

    func testOSC7503AcceptsLargeChatablePayloadsAbove1024Bytes() {
        let terminal = Terminal()
        var received: [String] = []
        terminal.onChatableOpen = { received.append($0) }
        let longPrompt = String(repeating: "a", count: 1_200)
        let json = #"{"cwd":"/tmp","prompt":"\#(longPrompt)"}"#
        let b64 = Data(json.utf8).base64EncodedString()
        XCTAssertGreaterThan(b64.utf8.count, 1_024)
        terminal.feed("\u{1b}]7503;\(b64)\u{07}".utf8)
        XCTAssertEqual(received, [json])
    }

    func testDECOMSaveRestoreAndAltScreenNeverProduceNegativeCPR() {
        let terminal = Terminal(columns: 80, rows: 24)
        XCTAssertEqual(reply("\u{1b}7\u{1b}[5;20r\u{1b}[?6h\u{1b}8\u{1b}[6n", from: terminal), "\u{1b}[1;1R")
        XCTAssertEqual(reply("\u{1b}[5;20r\u{1b}[1;1H\u{1b}[?1049h\u{1b}[?6h\u{1b}[?1049l\u{1b}[6n", from: terminal), "\u{1b}[1;1R")
    }

    func testWideningTerminalAndOverwritingClearsStaleWrappedAtForLinks() {
        let terminal = Terminal(columns: 40, rows: 5)
        terminal.feed(String(repeating: "x", count: 50).utf8)
        XCTAssertTrue(terminal.isWrapped(at: 0))
        terminal.resize(columns: 80, rows: 5)
        let rewritten = String(repeating: "a", count: 45) + "https://example.com"
        terminal.feed(("\u{1b}[1;1H" + rewritten).utf8)
        let lookup = terminal.linkText(at: 0, column: 50)
        XCTAssertNotNil(lookup)
        XCTAssertTrue(lookup?.text.contains("https://example.com") ?? false)
    }

    func testWideningCellClearsStaleHyperlinkOnSecondCell() {
        let terminal = Terminal(columns: 10, rows: 2)
        terminal.feed("\u{1b}[?2027h".utf8)
        terminal.feed(" \u{1b}]8;;https://old.example\u{07}X\u{1b}]8;;\u{07}".utf8)
        XCTAssertEqual(terminal.hyperlinks(at: 0)[1], "https://old.example")
        terminal.feed("\u{1b}[1;1H\u{2764}\u{fe0f}".utf8)
        XCTAssertNil(terminal.hyperlinks(at: 0)[0])
        XCTAssertNil(terminal.hyperlinks(at: 0)[1])
    }

    private func reply(_ sequence: String, from terminal: Terminal) -> String {
        String(decoding: terminal.feed(sequence.utf8), as: UTF8.self)
    }
}
