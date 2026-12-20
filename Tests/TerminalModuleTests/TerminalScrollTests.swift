import AppKit
import TerminalCore
import XCTest
@testable import TerminalModule
import AppUI
import AgentsCore

final class TerminalScrollTests: XCTestCase {
    func testTrackpadAccumulatesFractionsAndMouseReportsStayBounded() {
        var scroll = TerminalScrollInput()
        for _ in 0..<4 {
            XCTAssertEqual(scroll.steps(delta: 2, precise: true, beginsGesture: false, rowHeight: 18), 0)
        }
        XCTAssertEqual(scroll.steps(delta: 2, precise: true, beginsGesture: false, rowHeight: 18), 1)
        XCTAssertEqual(scroll.steps(delta: -2, precise: true, beginsGesture: true, rowHeight: 18), 0)
        XCTAssertEqual(scroll.steps(delta: .infinity, precise: false, beginsGesture: false, rowHeight: 18), 0)
        let terminal = Terminal()
        terminal.feed("\u{1b}[?1000h\u{1b}[?1006h".utf8)
        let report = TerminalScrollInput.report(steps: 20_000, column: 300, row: 400,
                                                flags: [.control, .option], terminal: terminal)
        XCTAssertEqual(report, Data(String(repeating: "\u{1b}[<88;300;400M", count: 64).utf8))
    }

    func testFullscreenCodexReceivesWheelEventsAtTheCellUnderThePointer() throws {
        _ = NSApplication.shared
        let terminal = Terminal(columns: 20, rows: 6)
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 180, height: 128))
        // These are the modes emitted by Codex 0.167.2's alternate screen.
        terminal.feed("\u{1b}[?1049h\u{1b}[?1007l\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003h\u{1b}[?1006h".utf8)
        var input = Data()
        view.onInput = { input.append($0) }
        view.scrollWheel(with: try wheel(lines: 2, point: CGPoint(x: 38, y: 91)))
        XCTAssertEqual(input, Data(String(repeating: "\u{1b}[<64;4;2M", count: 2).utf8))
        input.removeAll()
        view.scrollWheel(with: try wheel(lines: -1, point: CGPoint(x: 38, y: 91)))
        XCTAssertEqual(input, Data("\u{1b}[<65;4;2M".utf8))

        terminal.feed("\u{1b}[?1003l\u{1b}[?1002l\u{1b}[?1000l\u{1b}[?1006l\u{1b}[?1049l".utf8)
        input.removeAll()
        view.scrollWheel(with: try wheel(lines: 2))
        XCTAssertTrue(input.isEmpty, "The shell must not receive mouse reports after Codex exits")
    }

    func testLegacyMouseAndAlternateScrollKeepTheirProtocols() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 180, height: 128))
        var input = Data()
        view.onInput = { input.append($0) }
        terminal.feed("\u{1b}[?1000h".utf8)
        view.scrollWheel(with: try wheel(lines: 1, point: CGPoint(x: 10, y: 118)))
        XCTAssertEqual(input, Data([0x1b, 0x5b, 0x4d, 96, 33, 33]))
        terminal.feed("\u{1b}[?1000l\u{1b}[?1049h\u{1b}[?1007h\u{1b}[?1h".utf8)
        input.removeAll()
        view.scrollWheel(with: try wheel(lines: -2))
        XCTAssertEqual(input, Data("\u{1b}OB\u{1b}OB".utf8))
    }

    func testShiftKeepsLocalScrollbackEvenWhenAnAppCapturesTheMouse() throws {
        _ = NSApplication.shared
        let terminal = Terminal(columns: 20, rows: 6)
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 180, height: 128))
        terminal.feed("\u{1b}[?25lold\r\n2\r\n3\r\n4\r\n5\r\n6\r\ncurrent\u{1b}[?1000h\u{1b}[?1006h".utf8)
        let before = try raster(view)
        var input = Data()
        view.onInput = { input.append($0) }
        view.scrollWheel(with: try wheel(lines: 1, flags: .maskShift))
        XCTAssertTrue(input.isEmpty)
        XCTAssertNotEqual(try raster(view), before)
    }

    private func wheel(lines: Int32, point: CGPoint = .zero, flags: CGEventFlags = []) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: lines, wheel2: 0, wheel3: 0))
        // CGEvent uses a top-left screen origin; NSEvent uses AppKit coordinates.
        event.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
        event.flags = flags
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    private func raster(_ view: TerminalView) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
