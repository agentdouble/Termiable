import AppKit
import XCTest
@testable import AppUI

@MainActor
final class WorkspaceButtonTests: XCTestCase {
    func testIconsAreCenteredInTheirHoverBackground() throws {
        _ = NSApplication.shared
        for symbol in ["ellipsis", "plus", "xmark", "chevron.down"] {
            for size in [NSSize(width: 26, height: 24), NSSize(width: 24, height: 24), NSSize(width: 22, height: 22)] {
                let button = WorkspaceButton(symbol: symbol, help: symbol)
                button.frame = NSRect(origin: .zero, size: size)
                let ink = try inkBounds(of: button)
                XCTAssertEqual(ink.midX, size.width / 2, accuracy: 0.8, "\(symbol) in \(size)")
                XCTAssertEqual(ink.midY, size.height / 2, accuracy: 1.3, "\(symbol) in \(size)")
            }
        }
    }

    /// Bounds, in points, of what the button draws at rest: the icon without its background.
    private func inkBounds(of button: NSButton) throws -> NSRect {
        let scale = 4
        let width = Int(button.bounds.width) * scale, height = Int(button.bounds.height) * scale
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = button.bounds.size
        button.cacheDisplay(in: button.bounds, to: bitmap)
        var ink = NSRect.null
        for x in 0..<width {
            for y in 0..<height where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 {
                ink = ink.union(NSRect(x: x, y: y, width: 1, height: 1))
            }
        }
        XCTAssertFalse(ink.isNull)
        return NSRect(x: ink.minX / CGFloat(scale), y: ink.minY / CGFloat(scale),
                      width: ink.width / CGFloat(scale), height: ink.height / CGFloat(scale))
    }
}
