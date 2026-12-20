import AppKit
import TerminalCore
import TerminalSession
import XCTest
@testable import TerminalModule
import AppUI
import AgentsCore

final class TerminalCompatibilityTests: XCTestCase {
    func testKittyKeyboardProtocolEncodesShiftEnterShiftTabEscapeCtrlAndAZERTYAlternates() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        terminal.feed("\u{1b}[>5u".utf8) // disambiguate + report alternate keys (what agy requests)
        let view = TerminalView(terminal: terminal)
        var input = Data()
        view.onInput = { input.append($0) }

        let cases: [(UInt16, NSEvent.ModifierFlags, String, String, String)] = [
            (36, .shift, "\r", "\r", "\u{1b}[13;2u"),                 // Shift+Enter
            (36, .control, "\r", "\r", "\u{1b}[13;5u"),               // Ctrl+Enter
            (36, .option, "\r", "\r", "\u{1b}[13;3u"),                // Option+Enter
            (36, [], "\r", "\r", "\r"),                               // Plain Enter
            (48, .shift, "\t", "\t", "\u{1b}[9;2u"),                  // Shift+Tab
            (48, [], "\t", "\t", "\t"),                               // Plain Tab
            (53, [], "\u{1b}", "\u{1b}", "\u{1b}[27u"),               // Plain Escape
            (51, .option, "\u{7f}", "\u{7f}", "\u{1b}[127;3u"),       // Option+Backspace
            (51, [], "\u{7f}", "\u{7f}", "\u{7f}"),                   // Plain Backspace
            (8, .control, "\u{03}", "c", "\u{1b}[99;5u"),             // Ctrl+C
            (8, [.control, .shift], "\u{03}", "C", "\u{1b}[99:67;6u"),// Ctrl+Shift+C (shifted alternate)
            (12, .control, "\u{01}", "a", "\u{1b}[97::113;5u"),       // AZERTY Ctrl+A on physical Q key
            (49, .control, " ", " ", "\u{1b}[32;5u"),                 // Ctrl+Space
        ]
        for (code, flags, chars, ignoring, expected) in cases {
            input.removeAll()
            view.keyDown(with: try keyEvent(code, flags: flags, characters: chars, ignoring: ignoring))
            XCTAssertEqual(String(decoding: input, as: UTF8.self), expected, "keyCode \(code), flags \(flags)")
        }

        // Option+printable symbol (e.g., French AZERTY Option+( -> '{') must NOT be hijacked.
        XCTAssertNil(TerminalKeyboard.specialSequence(
            for: try keyEvent(23, flags: .option, characters: "{", ignoring: "("),
            terminal: terminal
        ))
    }

    func testModifyOtherKeysAndLegacyShortcutsEncodeCorrectly() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        var input = Data()
        view.onInput = { input.append($0) }

        // Legacy mode (no Kitty, no modifyOtherKeys)
        view.keyDown(with: try keyEvent(51, flags: .option))
        XCTAssertEqual(input, Data("\u{1b}\u{7f}".utf8))
        input.removeAll()
        view.keyDown(with: try keyEvent(36, flags: .option))
        XCTAssertEqual(input, Data("\u{1b}\r".utf8))
        input.removeAll()
        view.keyDown(with: try keyEvent(49, flags: .control, characters: " ", ignoring: " "))
        XCTAssertEqual(input, Data([0x00]))
        input.removeAll()
        view.keyDown(with: try keyEvent(44, flags: .control, characters: "/", ignoring: "/"))
        XCTAssertEqual(input, Data([0x1f]))

        // modifyOtherKeys level 2
        terminal.feed("\u{1b}[>4;2m".utf8)
        input.removeAll()
        view.keyDown(with: try keyEvent(36, flags: .shift))
        XCTAssertEqual(input, Data("\u{1b}[27;2;13~".utf8))
        input.removeAll()
        view.keyDown(with: try keyEvent(36, flags: .control))
        XCTAssertEqual(input, Data("\u{1b}[27;5;13~".utf8))
        input.removeAll()
        view.keyDown(with: try keyEvent(48, flags: .shift))
        XCTAssertEqual(input, Data("\u{1b}[Z".utf8))
    }

    func testMouseClickDragReleaseMotionAndShiftBypass() throws {
        _ = NSApplication.shared
        let terminal = Terminal(columns: 20, rows: 6)
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 180, height: 128))
        terminal.feed("\u{1b}[?1003h\u{1b}[?1006h".utf8)

        var reports = Data()
        view.onInput = { reports.append($0) }

        view.mouseDown(with: try mouse(.leftMouseDown, view, row: 1, column: 2))
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, row: 1, column: 2)) // same cell deduplicated
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, row: 2, column: 4))
        view.mouseUp(with: try mouse(.leftMouseUp, view, row: 2, column: 4))
        view.mouseMoved(with: try mouse(.mouseMoved, view, row: 3, column: 5))
        XCTAssertEqual(String(decoding: reports, as: UTF8.self),
                       "\u{1b}[<0;3;2M\u{1b}[<32;5;3M\u{1b}[<0;5;3m\u{1b}[<35;6;4M")

        // Right click goes to the app instead of opening the context menu unless Shift is held.
        XCTAssertNil(view.menu(for: try mouse(.rightMouseDown, view, row: 1, column: 1)))
        view.onOpenInFinder = {}
        XCTAssertNotNil(view.menu(for: try mouse(.rightMouseDown, view, row: 1, column: 1, flags: .shift)))

        // Shift+click bypasses mouse capture so local selection remains available.
        reports.removeAll()
        view.mouseDown(with: try mouse(.leftMouseDown, view, row: 0, column: 0, flags: .shift))
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, row: 0, column: 3, flags: .shift))
        view.mouseUp(with: try mouse(.leftMouseUp, view, row: 0, column: 3, flags: .shift))
        XCTAssertTrue(reports.isEmpty)
    }

    func testFocusReportingAndThemeColorSync() {
        _ = NSApplication.shared
        let appearance = TerminalAppearance(style: .init(theme: .termia), interfaceAppearance: .night)
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal, appearance: appearance)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view

        // Initial night theme answers OSC 11 with dark obsidian Termiable background.
        XCTAssertEqual(String(decoding: terminal.feed("\u{1b}]11;?\u{7}".utf8), as: UTF8.self),
                       "\u{1b}]11;rgb:1010/1010/1313\u{7}")

        // Switching to Day appearance updates OSC 11 to light alabaster paper background and emits Mode 2031 update.
        terminal.feed("\u{1b}[?2031h".utf8)
        var paletteUpdates = 0
        view.onPaletteChanged = { _ in paletteUpdates += 1 }
        appearance.setInterfaceAppearance(.day)
        XCTAssertEqual(paletteUpdates, 1)
        XCTAssertEqual(String(decoding: terminal.feed("\u{1b}]11;?\u{7}".utf8), as: UTF8.self),
                       "\u{1b}]11;rgb:fbfb/fbfb/f8f8\u{7}")
        XCTAssertEqual(String(decoding: terminal.colorSchemeNotification(), as: UTF8.self), "\u{1b}[?997;2n")

        // Focus reporting (?1004h) emits CSI O when resigning focus.
        terminal.feed("\u{1b}[?1004h".utf8)
        var reports = Data()
        view.onTerminalEvent = { reports.append($0) }
        _ = view.resignFirstResponder()
        XCTAssertTrue(reports.isEmpty, "Unfocused view must not emit redundant focus-out")
    }

    func testMarkedTextAndDeadKeyCompositionSendFinalUnicode() {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        var input = Data()
        view.onInput = { input.append($0) }

        view.setMarkedText("^", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertTrue(input.isEmpty)

        view.insertText("ê", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(String(decoding: input, as: UTF8.self), "ê")

        input.removeAll()
        view.setMarkedText("¨", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertTrue(input.isEmpty)
    }

    func testExtendedRenderingCoversItalicStrikethroughHiddenCursorShapesAndSeamlessBlocks() throws {
        _ = NSApplication.shared
        let terminal = Terminal(columns: 12, rows: 3)
        let view = TerminalView(terminal: terminal,
                                appearance: TerminalAppearance(style: .init(theme: .termia)),
                                interactive: false)
        view.setFrameSize(NSSize(width: 116, height: 74))
        terminal.feed("H\u{1b}[3mH\u{1b}[23;9mH\u{1b}[29;8mH\u{1b}[0m\r\n\u{1b}[38;2;255;0;0m█▀▄".utf8)

        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)

        let normal = pixels(bitmap, column: 0, row: 0)
        let italic = pixels(bitmap, column: 1, row: 0)
        let struck = pixels(bitmap, column: 2, row: 0)
        let hidden = pixels(bitmap, column: 3, row: 0)
        let empty = pixels(bitmap, column: 5, row: 0)
        XCTAssertNotEqual(normal, italic)
        XCTAssertNotEqual(normal, struck)
        XCTAssertEqual(hidden, empty)

        // Full block `█` must fill the ENTIRE cell (top pixel == bottom pixel == solid red) with zero row seam.
        let fullBlock = pixels(bitmap, column: 0, row: 1)
        XCTAssertEqual(Set(fullBlock).count, 1, "Full block must fill every pixel in the cell seamlessly")
        XCTAssertNotEqual(fullBlock.first, empty.first)

        // Upper half `▀` and lower half `▄` must complement each other cleanly.
        let upper = pixels(bitmap, column: 1, row: 1)
        let lower = pixels(bitmap, column: 2, row: 1)
        XCTAssertEqual(upper.first, fullBlock.first)
        XCTAssertEqual(upper.last, empty.first)
        XCTAssertEqual(lower.first, empty.first)
        XCTAssertEqual(lower.last, fullBlock.first)

        // DECSCUSR bar cursor differs visually from hidden cursor without obscuring text.
        terminal.feed("\u{1b}[1;1H\u{1b}[?25l".utf8)
        let noCursor = try raster(view)
        terminal.feed("\u{1b}[?25h\u{1b}[6 q".utf8)
        let barCursor = try raster(view)
        XCTAssertNotEqual(noCursor, barCursor)
    }

    func testSoftWrappedCopyJoinsWrappedRowsWithoutSpuriousNewlines() throws {
        _ = NSApplication.shared
        let terminal = Terminal(columns: 6, rows: 3)
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 68, height: 74))
        terminal.feed("abcdefghij\r\nnext".utf8)
        view.selectAll(nil)
        view.copy(nil)
        let copied = NSPasteboard.general.string(forType: .string)
        XCTAssertEqual(copied, "abcdefghij\nnext")
    }

    func testRealAGYNegotiatesModernTerminalProtocolsAndHandlesKittyShiftTab() throws {
        let agyPath = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/agy")
        guard FileManager.default.isExecutableFile(atPath: agyPath) else {
            throw XCTSkip("agy CLI is not installed at \(agyPath)")
        }

        let terminal = Terminal(columns: 100, rows: 30)
        let session = try PTYSession(shell: agyPath, directory: FileManager.default.currentDirectoryPath,
                                     columns: 100, rows: 30, arguments: [])
        defer { session.stop() }

        let negotiated = expectation(description: "agy negotiated modern protocols")
        let switchedMode = expectation(description: "agy responded to Kitty Shift+Tab")
        var didNegotiate = false
        var didSwitch = false

        session.onOutput = { chunk in
            let replies = terminal.feed(chunk)
            if !replies.isEmpty { _ = session.send(Data(replies)) }
            let screenText = terminal.text(lastLines: 30)
            if !didNegotiate,
               terminal.graphemeClustering,
               terminal.kittyKeyboardFlags.contains(.disambiguate),
               terminal.modifyOtherKeys == 2,
               screenText.contains("Antigravity CLI"),
               screenText.contains("shift+tab") {
                didNegotiate = true
                negotiated.fulfill()
                _ = session.send(Data("\u{1b}[9;2u".utf8))
            } else if didNegotiate, !didSwitch {
                if screenText.contains("Plan mode") || screenText.contains("Ask mode") {
                    didSwitch = true
                    switchedMode.fulfill()
                }
            }
        }

        wait(for: [negotiated, switchedMode], timeout: 10)
        session.onOutput = nil
    }

    func testKittyKeyUpDoesNotEmitSpuriousPlainReleasesAndDeadKeysBypassReportAllKeys() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        // Flags 3 = disambiguate (1) + reportEventTypes (2), WITHOUT reportAllKeys (8)
        terminal.feed("\u{1b}[>3u".utf8)
        let plainKeyUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "a", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0
        ))
        XCTAssertNil(TerminalKeyboard.specialSequence(for: plainKeyUp, terminal: terminal, isKeyUp: true))

        let plainEnterUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        XCTAssertNil(TerminalKeyboard.specialSequence(for: plainEnterUp, terminal: terminal, isKeyUp: true))

        // Dead key under reportAllKeys (flag 8) returns nil so AppKit NSTextInputClient composes it.
        terminal.feed("\u{1b}[>8u".utf8)
        let deadKeyDown = try keyEvent(33, flags: [], characters: "", ignoring: "^")
        XCTAssertNil(TerminalKeyboard.specialSequence(for: deadKeyDown, terminal: terminal))
    }

    func testPaletteChangeCallbackObservesPreviousThemeBeforeMutationForMode2031() {
        _ = NSApplication.shared
        let appearance = TerminalAppearance(style: .init(theme: .termia), interfaceAppearance: .night)
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal, appearance: appearance)
        var observedPriorLight: Bool?
        view.onPaletteChanged = { _ in
            observedPriorLight = terminal.themeColors.background.isLight
        }
        appearance.setInterfaceAppearance(.day)
        XCTAssertEqual(observedPriorLight, false)
        XCTAssertTrue(terminal.themeColors.background.isLight)
    }

    private func keyEvent(_ code: UInt16, flags: NSEvent.ModifierFlags = [],
                          characters: String = "", ignoring: String = "") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: ignoring,
                                      isARepeat: false, keyCode: code))
    }

    private func mouse(_ type: NSEvent.EventType, _ view: TerminalView, row: Int, column: Int,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let point = CGPoint(x: 14 + 8 * column, y: Int(view.bounds.maxY) - 19 - 18 * row)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func raster(_ view: TerminalView) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func pixels(_ bitmap: NSBitmapImageRep, column: Int, row: Int) -> [UInt32] {
        let scale = bitmap.pixelsWide / 116
        return (0..<(18 * scale)).flatMap { y in
            (0..<(8 * scale)).map { x in
                let color = bitmap.colorAt(x: (10 + column * 8) * scale + x,
                                           y: (10 + row * 18) * scale + y)!.usingColorSpace(.deviceRGB)!
                return UInt32((color.redComponent * 255).rounded()) << 16
                    | UInt32((color.greenComponent * 255).rounded()) << 8
                    | UInt32((color.blueComponent * 255).rounded())
            }
        }
    }
}
