import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class NocturneThemeTests: XCTestCase {
    func testPaintingIsDeterministicAndLightsTheLantern() throws {
        let size = CGSize(width: 600, height: 450)
        let first = try XCTUnwrap(NocturnePainting(palette: .night).render(size: size, scale: 1))
        let second = try XCTUnwrap(NocturnePainting(palette: .night).render(size: size, scale: 1))
        XCTAssertEqual(try png(first), try png(second))
        XCTAssertNotEqual(try png(first), try png(try XCTUnwrap(NocturnePainting(palette: .day).render(size: size, scale: 1))))

        let layout = NocturnePainting.Layout(size: size)
        XCTAssertEqual(layout.lampBase.y, NocturnePainting.Layout.groundHeight(for: size.height))
        XCTAssertGreaterThan(layout.lantern.y, layout.lampBase.y)
        let rep = NSBitmapImageRep(cgImage: first)
        // Lantern glass (beside its central mullion) is lit; the top corner stays night sky.
        let glass = CGPoint(x: layout.lantern.x + layout.lampHeight * 0.02, y: layout.lantern.y)
        let lantern = try XCTUnwrap(rep.colorAt(x: Int(glass.x), y: Int(size.height - glass.y)))
        let corner = try XCTUnwrap(rep.colorAt(x: 0, y: 0))
        XCTAssertGreaterThan(lantern.brightnessComponent, 0.85)
        XCTAssertLessThan(corner.brightnessComponent, lantern.brightnessComponent)
        XCTAssertGreaterThan(corner.blueComponent, corner.redComponent)
    }

    func testBackdropPaintsWhileVisibleAndReleasesItsBitmapWhenHidden() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let backdrop = NocturneBackdrop(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        window.contentView = backdrop
        XCTAssertTrue(waitForPainting(backdrop, expected: true))
        backdrop.isHidden = true
        XCTAssertFalse(backdrop.hasPainting)
        backdrop.isHidden = false
        XCTAssertTrue(waitForPainting(backdrop, expected: true))
        window.contentView = NSView()
        XCTAssertFalse(backdrop.hasPainting)
    }

    func testTermishThemeUsesLamplightCursorWhileOtherThemesKeepTheirs() throws {
        _ = NSApplication.shared
        let termish = TerminalStyle(theme: .termia)
        XCTAssertNotNil(termish.palette(for: .night).cursor)
        XCTAssertNotNil(termish.palette(for: .day).cursor)
        XCTAssertNotEqual(termish.palette(for: .night).color(.indexed(4)),
                          TerminalStyle(theme: .midnight).palette(for: .night).color(.indexed(4)))
        XCTAssertNil(TerminalStyle(theme: .midnight).palette(for: .night).cursor)
        XCTAssertEqual(termish.palette(for: .day).background, TerminalPalette.rgb(TerminalTheme.dayColors.background))

        for (theme, expected) in [(TerminalTheme.termia, 0xf5d98e as UInt32), (.midnight, TerminalTheme.midnight.colors.text)] {
            let terminal = Terminal(columns: 4, rows: 2)
            let view = TerminalView(terminal: terminal, appearance: TerminalAppearance(style: .init(theme: theme)),
                                    interactive: false)
            view.setFrameSize(NSSize(width: 52, height: 56))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // The unfocused cursor is outlined at the first cell.
            let scale = bitmap.pixelsWide / 52
            let pixel = try XCTUnwrap(bitmap.colorAt(x: 10 * scale, y: 19 * scale)?.usingColorSpace(.sRGB))
            let red = Int((pixel.redComponent * 255).rounded()), blue = Int((pixel.blueComponent * 255).rounded())
            XCTAssertEqual(red, Int(expected >> 16 & 0xff), accuracy: 3, "\(theme)")
            XCTAssertEqual(blue, Int(expected & 0xff), accuracy: 3, "\(theme)")
        }
    }

    private func waitForPainting(_ backdrop: NocturneBackdrop, expected: Bool) -> Bool {
        backdrop.needsDisplay = true
        backdrop.displayIfNeeded()
        let deadline = Date().addingTimeInterval(3)
        while backdrop.hasPainting != expected, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return backdrop.hasPainting == expected
    }

    private func png(_ image: CGImage) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
