import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class TerminalRenderingTests: XCTestCase {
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
