import AppKit
import TerminalCore
import XCTest
@testable import TerminalModule
import AppUI
import AgentsCore

final class TerminalRenderingTests: XCTestCase {
    func testWheelCanReadEarlierAgentMessagesAndReturnToThePrompt() throws {
        _ = NSApplication.shared
        let terminal = Terminal(columns: 20, rows: 6)
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 180, height: 128))
        terminal.feed("\u{1b}[?25lline 1\r\nline 2\r\nline 3\r\nprompt\r\nstatus".utf8)
        terminal.feed("\u{1b}[1;3r\u{1b}[3;1H\r\nline 4\r\nline 5\r\nline 6\u{1b}[r".utf8)
        let live = try raster(view)
        let up = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                       wheel1: 3, wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: up)))

        let expected = Terminal(columns: 20, rows: 6)
        let expectedView = TerminalView(terminal: expected)
        expectedView.setFrameSize(view.frame.size)
        expected.feed("\u{1b}[?25lline 1\r\nline 2\r\nline 3\r\nline 4\r\nline 5\r\nline 6".utf8)
        XCTAssertEqual(try raster(view), try raster(expectedView))
        XCTAssertNotEqual(try raster(view), live)

        let down = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: -3, wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: down)))
        XCTAssertEqual(try raster(view), live)
    }

    private func raster(_ view: TerminalView) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testDimmedTextIsDistinctAndResetRestoresNormalRendering() throws {
        _ = NSApplication.shared
        for theme in [TerminalTheme.termia, .paper] {
            let terminal = Terminal(columns: 12, rows: 3)
            let view = TerminalView(terminal: terminal,
                                    appearance: TerminalAppearance(style: .init(theme: theme)),
                                    interactive: false)
            view.setFrameSize(NSSize(width: 116, height: 74))
            terminal.feed("H\u{1b}[2mH\u{1b}[22mH\u{1b}[2mH\r\n\u{1b}[22mH\u{1b}[2mH\u{1b}[22mH\r\n\u{1b}[4;48;5;4mH\u{1b}[2mH\u{1b}[22mH".utf8)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)

            // Compare entire cell rasters: text must change, and SGR 22 must restore it.
            for row in 0..<3 {
                let normal = pixels(bitmap, column: 0, row: row)
                let dimmed = pixels(bitmap, column: 1, row: row)
                let reset = pixels(bitmap, column: 2, row: row)
                XCTAssertNotEqual(normal, dimmed, "\(theme), row \(row)")
                XCTAssertEqual(normal, reset, "\(theme), row \(row)")
                // The cell corner is background only, including the explicit blue background.
                XCTAssertEqual(normal.first, dimmed.first)
            }
            XCTAssertEqual(pixels(bitmap, column: 0, row: 0), pixels(bitmap, column: 0, row: 1),
                           "A line ending in dim text must not fade the next line")
        }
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
