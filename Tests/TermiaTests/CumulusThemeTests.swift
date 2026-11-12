import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class CumulusThemeTests: XCTestCase {
    func testSkyIsDeterministicPalesTowardTheSunAndHoldsCloudsBottomRight() throws {
        let size = CGSize(width: 240, height: 140)
        let grain = try XCTUnwrap(CumulusArt.grainTile())
        let first = try render(.day, size: size, grain: grain)
        XCTAssertEqual(try png(first), try png(try render(.day, size: size, grain: grain)))
        XCTAssertNotEqual(try png(first), try png(try render(.night, size: size, grain: grain)))

        let day = NSBitmapImageRep(cgImage: try render(.day, size: size, grain: nil))
        func pixel(_ x: Int, _ y: Int) throws -> NSColor { try XCTUnwrap(day.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)) }
        let deep = try pixel(2, Int(size.height) / 2), sun = try pixel(Int(size.width) - 2, 2)
        let cloud = try pixel(Int(size.width) - 20, Int(size.height) - 8)
        XCTAssertGreaterThan(deep.blueComponent, deep.redComponent + 0.4, "azure sky")
        XCTAssertGreaterThan(sun.brightnessComponent + sun.redComponent, deep.brightnessComponent + deep.redComponent,
                             "paler toward the sun")
        XCTAssertGreaterThan(cloud.redComponent, 0.7, "white cloud in the bottom-right corner")
        XCTAssertLessThan(try pixel(4, Int(size.height) - 4).redComponent, 0.4, "open sky in the bottom-left corner")
    }

    func testGrainIsSparseAndStable() throws {
        let tile = try XCTUnwrap(CumulusArt.grainTile(pixels: 64))
        XCTAssertEqual(try png(tile), try png(try XCTUnwrap(CumulusArt.grainTile(pixels: 64))))
        let rep = NSBitmapImageRep(cgImage: tile)
        let alphas = (0..<64).flatMap { y in (0..<64).map { x in rep.colorAt(x: x, y: y)?.alphaComponent ?? 0 } }
        XCTAssertGreaterThan(alphas.filter { $0 > 0.02 }.count, 64, "visible specks")
        XCTAssertLessThan(alphas.filter { $0 > 0.3 }.count, 64 * 64 / 100, "dust stays rare")
        XCTAssertLessThan(alphas.max() ?? 1, 0.75, "grain never hides the color underneath")
    }

    /// Replaces the painted backdrop's 2 048-pixel cap: the sky allocates no image
    /// that grows with the window, even on a 6K display.
    func testDecorStaysBoundedOnLargeDisplays() throws {
        _ = NSApplication.shared
        let sky = SkyView(frame: NSRect(x: 0, y: 0, width: 3_008, height: 1_692))
        sky.layoutSubtreeIfNeeded()
        sky.updateLayer()
        let layers = try XCTUnwrap(sky.layer?.sublayers)
        XCTAssertEqual(layers.count, 4)
        let images = layers.compactMap { $0.contents }.map { $0 as! CGImage }
        XCTAssertEqual(images.count, 1, "only the cloud bank is a bitmap; sky and haze are gradients")
        let clouds = try XCTUnwrap(images.first)
        XCTAssertLessThanOrEqual(clouds.bytesPerRow * clouds.height, 3 * 1_048_576, "fixed-size cloud bank")
        XCTAssertTrue(clouds === SkyView.cloudImage(night: SkyView.isNight), "shared by every sky")
        XCTAssertEqual(SkyView.cloudFrame(in: sky.bounds).width, SkyView.cloudSize.width, "scaled, never re-rendered")
        // A pattern color would be rasterized over the whole layer (about +28 MiB measured on a 1 040 × 640 window).
        XCTAssertTrue(layers.allSatisfy { $0.backgroundColor?.pattern == nil }, "no pattern-filled layer")
        let rows = try XCTUnwrap(layers.last as? CAReplicatorLayer)
        let row = try XCTUnwrap(rows.sublayers?.first as? CAReplicatorLayer)
        XCTAssertTrue(row.sublayers?.first?.contents.map { ($0 as! CGImage) === SkyView.grain } == true, "one shared grain tile")
        XCTAssertGreaterThanOrEqual(CGFloat(row.instanceCount) * SkyView.grainTileSize, sky.bounds.width)
        XCTAssertGreaterThanOrEqual(CGFloat(rows.instanceCount) * SkyView.grainTileSize, sky.bounds.height)
        let tile = try XCTUnwrap(SkyView.grain)
        XCTAssertLessThanOrEqual(tile.bytesPerRow * tile.height, 256 * 1_024, "one shared grain tile")
        XCTAssertEqual(CumulusVignette().intrinsicContentSize, NSSize(width: 236, height: 136))
    }

    func testTermishThemeUsesASkyCursorWhileOtherThemesKeepTheirs() throws {
        _ = NSApplication.shared
        let termish = TerminalStyle(theme: .termia)
        XCTAssertNotNil(termish.palette(for: .night).cursor)
        XCTAssertNotNil(termish.palette(for: .day).cursor)
        XCTAssertNil(TerminalStyle(theme: .midnight).palette(for: .night).cursor)
        XCTAssertNotEqual(termish.palette(for: .night).color(.indexed(4)),
                          TerminalStyle(theme: .midnight).palette(for: .night).color(.indexed(4)))
        XCTAssertEqual(termish.palette(for: .day).background, TerminalPalette.rgb(TerminalTheme.dayColors.background))

        for (theme, expected) in [(TerminalTheme.termia, 0xffd77a as UInt32), (.midnight, TerminalTheme.midnight.colors.text)] {
            let terminal = Terminal(columns: 4, rows: 2)
            let view = TerminalView(terminal: terminal, appearance: TerminalAppearance(style: .init(theme: theme)),
                                    interactive: false)
            view.setFrameSize(NSSize(width: 52, height: 56))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // The unfocused cursor is outlined at the first cell.
            let scale = bitmap.pixelsWide / 52
            let pixel = try XCTUnwrap(bitmap.colorAt(x: 10 * scale, y: 19 * scale)?.usingColorSpace(.sRGB))
            XCTAssertEqual(Int((pixel.redComponent * 255).rounded()), Int(expected >> 16 & 0xff), accuracy: 3, "\(theme)")
            XCTAssertEqual(Int((pixel.blueComponent * 255).rounded()), Int(expected & 0xff), accuracy: 3, "\(theme)")
        }
    }

    func testPanelKeepsTheTabStripAboveItsTerminalContent() throws {
        _ = NSApplication.shared
        let suite = "Termish.PanelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let detail = WorkspaceDetail(settings: TermiaSettings(defaults: defaults))
        detail.view.setFrameSize(NSSize(width: 600, height: 400))
        let terminals = TerminalSplitView(id: UUID(), terminal: TerminalView(terminal: Terminal(columns: 20, rows: 5)))
        detail.show(terminals: terminals)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(detail.panel.subviews, [detail.panel.body])
        XCTAssertEqual(detail.panel.body.frame, detail.panel.bounds)
        let terminalFrame = terminals.convert(terminals.bounds, to: detail.panel.body)
        let tabsFrame = detail.terminalTabs.convert(detail.terminalTabs.bounds, to: detail.panel.body)
        XCTAssertEqual(terminalFrame.minY, 0)
        XCTAssertEqual(terminalFrame.width, detail.panel.body.bounds.width)
        XCTAssertEqual(terminalFrame.maxY, tabsFrame.minY)
        XCTAssertEqual(tabsFrame.maxY, detail.panel.body.bounds.maxY)
    }

    func testSettingsListEveryShortcutInSectionsAndSwitchPanes() throws {
        _ = NSApplication.shared
        let suite = "Termish.SettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsController(settings: TermiaSettings(defaults: defaults))
        settings.view.setFrameSize(NSSize(width: 700, height: 500))
        settings.select(.shortcuts)
        settings.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let shortcuts = descendants(settings.view).compactMap { $0 as? WorkspaceButton }
            .filter { button in ShortcutAction.allCases.contains { button.accessibilityLabel()?.hasPrefix("\($0.title):") == true } }
        XCTAssertEqual(shortcuts.count, ShortcutAction.allCases.count)
        let headings = descendants(settings.view).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(["SESSIONS", "PANES", "WINDOW", "AGENTS"].allSatisfy(headings.contains))

        settings.select(.personalization)
        settings.view.layoutSubtreeIfNeeded()
        let visible = descendants(settings.view).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(["APPEARANCE", "TERMINAL", "PROJECTS FOLDER"].allSatisfy(visible.contains))
        XCTAssertFalse(visible.contains("SESSIONS"))
        // Controls sharing a row never overlap.
        let theme = try XCTUnwrap(descendants(settings.view).compactMap { $0 as? WorkspaceButton }
            .first { $0.toolTip == "Terminal theme" })
        let apply = try XCTUnwrap(descendants(settings.view).compactMap { $0 as? WorkspaceButton }
            .first { $0.title == "Apply" })
        XCTAssertLessThanOrEqual(theme.convert(theme.bounds, to: nil).maxX, apply.convert(apply.bounds, to: nil).minX)
        XCTAssertGreaterThan(theme.intrinsicContentSize.width, 60)
    }

    private func render(_ palette: CumulusArt.Palette, size: CGSize, grain: CGImage?) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        CumulusArt.drawScene(context, size: size, palette: palette, grain: grain)
        return try XCTUnwrap(context.makeImage())
    }

    private func png(_ image: CGImage) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
