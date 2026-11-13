import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class SunThemeTests: XCTestCase {
    /// Sixteen even rays, one pointing straight up, notched at the print's depth.
    func testSunHasTheRaysOfThePrint() {
        let path = SunArt.sunPath(center: .zero, radius: 100)
        var points: [CGPoint] = []
        path.applyWithBlock { element in
            let type = element.pointee.type
            if type == .moveToPoint || type == .addLineToPoint { points.append(element.pointee.points[0]) }
        }
        XCTAssertEqual(points.count, SunArt.rays * 2)
        let distances = points.map { hypot($0.x, $0.y) }
        XCTAssertEqual(distances.max() ?? 0, 100, accuracy: 0.001)
        XCTAssertEqual(distances.min() ?? 0, 100 * SunArt.valley, accuracy: 0.001)
        XCTAssertTrue(points.contains { abs($0.x) < 0.001 && abs($0.y - 100) < 0.001 }, "a ray points straight up")
    }

    func testSunWearsItsFaceInTheGroundColor() throws {
        let size = 200
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                              bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(SunArt.color(SunArt.brown))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        SunArt.drawSun(context, center: CGPoint(x: 100, y: 100), radius: 90, sun: SunArt.color(SunArt.cream),
                       face: SunArt.color(SunArt.brown))
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        func hex(_ x: Int, _ y: Int) throws -> UInt32 {
            // NSBitmapImageRep counts rows from the top.
            var pixel = [Int](repeating: 0, count: 4)
            rep.getPixel(&pixel, atX: x, y: size - 1 - y)
            return UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2])
        }
        XCTAssertEqual(try hex(100, 60), SunArt.cream, "cream cheek")
        XCTAssertEqual(try hex(Int(100 + 0.25 * 90), Int(100 + 0.097 * 90)), SunArt.brown, "an eye")
        XCTAssertEqual(try hex(100, Int(100 - 0.165 * 90)), SunArt.brown, "the mouth")
        XCTAssertEqual(try hex(3, 3), SunArt.brown, "paper around the sun")
    }

    /// The grain is the same at every launch, repeats without a seam and averages out to the paper.
    func testGrainIsDeterministicSeamlessAndBalanced() throws {
        let tile = try XCTUnwrap(SunArt.grainTile(over: SunArt.brown, amount: 0.027, size: 64))
        XCTAssertEqual(try png(tile), try png(try XCTUnwrap(SunArt.grainTile(over: SunArt.brown, amount: 0.027, size: 64))))
        XCTAssertEqual(tile.width, 64)

        // Composite the tile over the brown and measure the change in level.
        let size = 64
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                              bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(SunArt.color(SunArt.brown))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.draw(tile, in: CGRect(x: 0, y: 0, width: size, height: size))
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        var levels: [Double] = []
        for y in 0..<size {
            for x in 0..<size {
                var pixel = [Int](repeating: 0, count: 4)
                rep.getPixel(&pixel, atX: x, y: y)
                levels.append(Double(pixel[0] + pixel[1] + pixel[2]) / 765)
            }
        }
        let base = Double(0x4d + 0x38 + 0x19) / 765
        let mean = levels.reduce(0, +) / Double(levels.count)
        let deviation = (levels.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(levels.count)).squareRoot()
        XCTAssertEqual(mean, base, accuracy: 0.01, "the grain neither lightens nor darkens the paper")
        XCTAssertEqual(deviation, 0.03, accuracy: 0.012, "about the print's grain")
    }

    /// The decor allocates no image that grows with the window, even on a 6K display.
    func testDecorStaysBoundedOnLargeDisplays() throws {
        _ = NSApplication.shared
        let ground = GroundView(frame: NSRect(x: 0, y: 0, width: 3_008, height: 1_692))
        ground.layoutSubtreeIfNeeded()
        ground.updateLayer()
        let layers = try XCTUnwrap(ground.layer?.sublayers)
        XCTAssertEqual(layers.count, 1)
        let tile = try XCTUnwrap(Grain.tile(.ground, night: Grain.isNight))
        XCTAssertLessThanOrEqual(tile.bytesPerRow * tile.height, 256 * 1_024, "one fixed-size tile")
        XCTAssertTrue(ground.grain.tileLayer.contents.map { ($0 as! CGImage) === tile } == true, "shared by every view")
        // A pattern color would be rasterized over the whole layer (about +28 MiB measured on a 1 040 × 640 window).
        XCTAssertNil(ground.layer?.backgroundColor?.pattern, "no pattern-filled layer")
        let rows = try XCTUnwrap(layers.first as? CAReplicatorLayer)
        let row = try XCTUnwrap(rows.sublayers?.first as? CAReplicatorLayer)
        XCTAssertGreaterThanOrEqual(CGFloat(row.instanceCount) * GrainPrint.tileSize, ground.bounds.width)
        XCTAssertGreaterThanOrEqual(CGFloat(rows.instanceCount) * GrainPrint.tileSize, ground.bounds.height)
        XCTAssertEqual(SunView().intrinsicContentSize, NSSize(width: SunView.diameter, height: SunView.diameter))
    }

    /// The sidebar's sun turns on Core Animation alone and stops with the agent.
    func testWorkingSunTurnsWithoutRedrawing() {
        _ = NSApplication.shared
        let spinner = SunSpinner(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
        spinner.layoutSubtreeIfNeeded()
        let shape = spinner.layer?.sublayers?.first
        XCTAssertNil(shape?.animationKeys())
        spinner.startAnimation()
        spinner.startAnimation()
        XCTAssertEqual(shape?.animationKeys(), ["turn"])
        XCTAssertTrue(spinner.isAnimating)
        spinner.stopAnimation()
        XCTAssertNil(shape?.animationKeys())
        XCTAssertEqual(spinner.accessibilityRole(), .progressIndicator)
    }

    func testMimpliThemeUsesASunCursorWhileOtherThemesKeepTheirs() throws {
        _ = NSApplication.shared
        let mimpli = TerminalStyle(theme: .termia)
        XCTAssertNotNil(mimpli.palette(for: .night).cursor)
        XCTAssertNotNil(mimpli.palette(for: .day).cursor)
        XCTAssertNil(TerminalStyle(theme: .midnight).palette(for: .night).cursor)
        XCTAssertNotEqual(mimpli.palette(for: .night).color(.indexed(4)),
                          TerminalStyle(theme: .midnight).palette(for: .night).color(.indexed(4)))
        XCTAssertEqual(mimpli.palette(for: .night).background, TerminalPalette.rgb(SunArt.brown), "the print's brown")
        XCTAssertEqual(mimpli.palette(for: .day).background, TerminalPalette.rgb(TerminalTheme.dayColors.background))

        for (theme, expected) in [(TerminalTheme.termia, TerminalPalette.groundCursor), (.midnight, TerminalTheme.midnight.colors.text)] {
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

    /// Every basic color reads on its paper: at least 4.5:1, or 3:1 for the dim gray.
    func testMimpliColorsStayReadable() {
        func luminance(_ hex: UInt32) -> Double {
            func channel(_ value: UInt32) -> Double {
                let c = Double(value & 0xff) / 255
                return c <= 0.040_45 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(hex >> 16) + 0.7152 * channel(hex >> 8) + 0.0722 * channel(hex)
        }
        func contrast(_ a: UInt32, _ b: UInt32) -> Double {
            let (x, y) = (luminance(a), luminance(b))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        for (background, ansi, text) in [(SunArt.brown, TerminalPalette.groundANSI, TerminalTheme.termia.colors.text),
                                         (TerminalTheme.dayColors.background, TerminalPalette.paperANSI,
                                          TerminalTheme.dayColors.text)] {
            XCTAssertGreaterThanOrEqual(contrast(text, background), 7)
            for index in [1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15] {
                XCTAssertGreaterThanOrEqual(contrast(ansi[index], background), 4.5,
                                            String(format: "color %d on %06x", index, background))
            }
            XCTAssertGreaterThanOrEqual(contrast(ansi[8], background), 3, "dim gray")
        }
    }

    func testPanelKeepsTheTabStripAboveItsTerminalContentUnderTheGrain() throws {
        _ = NSApplication.shared
        let suite = "Termish.PanelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let detail = WorkspaceDetail(settings: TermiaSettings(defaults: defaults))
        detail.view.setFrameSize(NSSize(width: 600, height: 400))
        let terminals = TerminalSplitView(id: UUID(), terminal: TerminalView(terminal: Terminal(columns: 20, rows: 5)))
        detail.show(terminals: terminals)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(detail.panel.subviews, [detail.panel.body, detail.panel.grain], "the grain lies over the content")
        XCTAssertEqual(detail.panel.body.frame, detail.panel.bounds)
        XCTAssertEqual(detail.panel.grain.frame, detail.panel.bounds)
        let center = NSPoint(x: detail.panel.bounds.midX, y: detail.panel.bounds.midY)
        XCTAssertFalse(detail.panel.hitTest(center) is GrainOverlay, "clicks go through the grain")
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

    private func png(_ image: CGImage) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
