import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class HalftoneThemeTests: XCTestCase {
    func testScreeningGoesFromInkDotsToCreamDotsThroughCrosses() {
        let palette = HalftoneArt.Palette.night
        let ramp = palette.ramp
        XCTAssertEqual(HalftoneArt.cell(tone: 0, palette: palette, jitter: 0.5),
                       .init(paper: ramp[0], ink: ramp[1], glyph: .dot), "ink paper with a dim dot")
        XCTAssertEqual(HalftoneArt.cell(tone: 1, palette: palette, jitter: 0.5),
                       .init(paper: ramp[5], ink: ramp[4], glyph: .dot), "cream paper with a dark dot")
        XCTAssertEqual(HalftoneArt.cell(tone: 0.5, palette: palette, jitter: 0.5).glyph, .cross, "mid-tones print crosses")
        XCTAssertEqual(HalftoneArt.cell(tone: 1, palette: palette, jitter: 0.5, contrast: 2).ink, ramp[2],
                       "clouds print with more contrast")
        XCTAssertEqual(Set([HalftoneArt.Glyph.dot, .plus, .cross].map { $0.pixels.count }), [1, 5])
        for glyph in [HalftoneArt.Glyph.dot, .plus, .cross] {
            XCTAssertTrue(glyph.pixels.allSatisfy { $0.x < HalftoneArt.pitch - 1 && $0.y < HalftoneArt.pitch - 1 },
                          "a gutter keeps neighbouring glyphs apart")
        }
    }

    func testPrintsAreDeterministicAndCloudsLeaveTheSkyOpen() throws {
        let palette = HalftoneArt.Palette.night
        let field = HalftoneArt.cloudBank(columns: 60, rows: 20, palette: palette, seed: 7)
        let first = try XCTUnwrap(HalftoneArt.image(columns: 60, rows: 20, palette: palette, seed: 7, field: field))
        XCTAssertEqual(try png(first), try png(try XCTUnwrap(
            HalftoneArt.image(columns: 60, rows: 20, palette: palette, seed: 7, field: field))))
        XCTAssertEqual(first.width, 60 * HalftoneArt.pitch)
        XCTAssertNil(field(0, 19), "open sky in the top-left corner")
        XCTAssertNotNil(field(59, 0), "cloud in the bottom-right corner")
        XCTAssertTrue((0..<60).allSatisfy { field($0, 19).map { $0 < palette.sky + 0.1 } ?? true },
                      "the bank fades before its top edge instead of being cut")
        let rep = NSBitmapImageRep(cgImage: first)
        XCTAssertEqual(rep.colorAt(x: 1, y: 1)?.alphaComponent, 0, "the sky tile shows through")
        XCTAssertEqual(rep.colorAt(x: first.width - 2, y: first.height - 2)?.alphaComponent, 1)

        let tile = try XCTUnwrap(HalftoneArt.skyTile(cells: 16, palette: palette))
        XCTAssertEqual(try png(tile), try png(try XCTUnwrap(HalftoneArt.skyTile(cells: 16, palette: palette))))
        XCTAssertNotEqual(try png(tile), try png(try XCTUnwrap(HalftoneArt.skyTile(cells: 16, palette: .day))))
        let sky = NSBitmapImageRep(cgImage: tile)
        let paper = try XCTUnwrap(sky.colorAt(x: 3, y: 3)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(paper.brightnessComponent, 0.15, "an inky night sky")
    }

    /// The sky allocates no image that grows with the window, even on a 6K display.
    func testDecorStaysBoundedOnLargeDisplays() throws {
        _ = NSApplication.shared
        let sky = SkyView(frame: NSRect(x: 0, y: 0, width: 3_008, height: 1_692))
        sky.layoutSubtreeIfNeeded()
        sky.updateLayer()
        let layers = try XCTUnwrap(sky.layer?.sublayers)
        XCTAssertEqual(layers.count, 3)
        let art = try XCTUnwrap(SkyView.art(night: SkyView.isNight))
        let images = [art.sky, art.bank, art.wisp]
        XCTAssertLessThanOrEqual(images.map { $0.bytesPerRow * $0.height }.reduce(0, +), 2 * 1_048_576,
                                 "fixed-size prints")
        XCTAssertTrue(layers[1].contents.map { ($0 as! CGImage) === art.bank } == true, "shared by every sky")
        XCTAssertEqual(layers[1].frame.size, CGSize(width: art.bank.width, height: art.bank.height),
                       "one image pixel per point, never re-rendered")
        XCTAssertEqual(layers[1].magnificationFilter, .nearest, "dots stay crisp on Retina")
        // A pattern color would be rasterized over the whole layer (about +28 MiB measured on a 1 040 × 640 window).
        XCTAssertTrue(layers.allSatisfy { $0.backgroundColor?.pattern == nil }, "no pattern-filled layer")
        let rows = try XCTUnwrap(layers.first as? CAReplicatorLayer)
        let row = try XCTUnwrap(rows.sublayers?.first as? CAReplicatorLayer)
        XCTAssertTrue(row.sublayers?.first?.contents.map { ($0 as! CGImage) === art.sky } == true, "one shared sky tile")
        XCTAssertGreaterThanOrEqual(CGFloat(row.instanceCount) * SkyView.tileSize, sky.bounds.width)
        XCTAssertGreaterThanOrEqual(CGFloat(rows.instanceCount) * SkyView.tileSize, sky.bounds.height)
        XCTAssertEqual(HalftoneVignette().intrinsicContentSize, NSSize(width: 236, height: 136))
    }

    /// The sidebar and the panel area each have their own sky; both print on the window's grid.
    func testSkiesShareTheWindowGrid() {
        let pitch = CGFloat(HalftoneArt.pitch)
        let window = CGRect(x: -271, y: 0, width: 1_040, height: 637)
        let origin = SkyView.tileOrigin(covering: CGRect(x: 0, y: 0, width: 769, height: 637), window: window)
        XCTAssertLessThanOrEqual(origin.x, 0)
        XCTAssertGreaterThan(origin.x, -SkyView.tileSize)
        XCTAssertEqual((origin.x - window.minX).truncatingRemainder(dividingBy: SkyView.tileSize), 0)
        for frame in [SkyView.bankFrame(in: window), SkyView.wispFrame(in: window)] {
            XCTAssertEqual((frame.minX - window.minX).truncatingRemainder(dividingBy: pitch), 0)
            XCTAssertEqual((frame.minY - window.minY).truncatingRemainder(dividingBy: pitch), 0)
            XCTAssertGreaterThanOrEqual(frame.maxX, window.maxX, "no strip left uncovered on the right")
            XCTAssertLessThan(frame.maxX - window.maxX, pitch)
        }
        XCTAssertEqual(SkyView.bankFrame(in: window).minY, window.minY)
        XCTAssertGreaterThanOrEqual(SkyView.wispFrame(in: window).maxY, window.maxY)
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

        for (theme, expected) in [(TerminalTheme.termia, TerminalPalette.inkCursor), (.midnight, TerminalTheme.midnight.colors.text)] {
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
            .filter { button in ShortcutAction.allCases.contains { button.accessibilityLabel()?.hasPrefix("\($0.title) :") == true } }
        XCTAssertEqual(shortcuts.count, ShortcutAction.allCases.count)
        let headings = descendants(settings.view).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(["Sessions", "Panneaux", "Fenêtre", "Agents"].allSatisfy(headings.contains))

        settings.select(.general)
        settings.view.layoutSubtreeIfNeeded()
        let visible = descendants(settings.view).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(["Général", "Dossier des projets", "Archives", "Worktrees archivés"].allSatisfy(visible.contains))
        XCTAssertFalse(visible.contains("Sessions"))
        XCTAssertEqual(settings.navigation.selectedPane, .general)
    }

    func testChoosingATerminalThemeAppliesAtOnceAndKeepsCustomColors() throws {
        _ = NSApplication.shared
        let suite = "Termish.SettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        let controller = SettingsController(settings: settings)
        controller.view.setFrameSize(NSSize(width: 700, height: 600))
        controller.select(.appearance)
        controller.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func tile(_ title: String) throws -> NSButton {
            try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        try tile("Forest").performClick(nil)
        XCTAssertEqual(settings.terminalAppearance.style.theme, .forest)
        try tile("Personnalisé").performClick(nil)
        XCTAssertEqual(settings.terminalAppearance.style.customColors, TerminalTheme.forest.colors,
                       "custom colors start from the theme on screen")
        XCTAssertEqual(TermiaSettings(defaults: defaults).terminalAppearance.style, settings.terminalAppearance.style)
    }

    private func png(_ image: CGImage) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
