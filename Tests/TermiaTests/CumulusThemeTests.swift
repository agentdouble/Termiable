import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class CumulusThemeTests: XCTestCase {
    func testSceneIsDeterministicWithSkyAboveMeadowAndAMeteorOnlyWhenAsked() throws {
        let size = CGSize(width: 240, height: 140)
        let grain = try XCTUnwrap(CumulusArt.grainTile())
        let night = CumulusArt.Scene(palette: .night, showsMeteor: true, showsMountains: true)
        let first = try render(night, size: size, grain: grain)
        XCTAssertEqual(try png(first), try png(try render(night, size: size, grain: grain)))
        var calm = night
        calm.showsMeteor = false
        XCTAssertNotEqual(try png(first), try png(try render(calm, size: size, grain: grain)))

        let day = NSBitmapImageRep(cgImage: try render(.init(palette: .day), size: size, grain: nil))
        let sky = try XCTUnwrap(day.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        let meadow = try XCTUnwrap(day.colorAt(x: 4, y: Int(size.height) - 4)?.usingColorSpace(.sRGB))
        let cloud = try XCTUnwrap(day.colorAt(x: Int(size.width / 2), y: Int(size.height * 0.35))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(sky.blueComponent, sky.greenComponent, "periwinkle sky")
        XCTAssertGreaterThan(meadow.greenComponent, meadow.blueComponent, "green meadow")
        XCTAssertGreaterThan(cloud.brightnessComponent, 0.8, "cream cloud")
    }

    func testGrainIsSparseAndStable() throws {
        let tile = try XCTUnwrap(CumulusArt.grainTile(pixels: 64))
        XCTAssertEqual(try png(tile), try png(try XCTUnwrap(CumulusArt.grainTile(pixels: 64))))
        let rep = NSBitmapImageRep(cgImage: tile)
        let alphas = (0..<64).flatMap { y in (0..<64).map { x in rep.colorAt(x: x, y: y)?.alphaComponent ?? 0 } }
        XCTAssertGreaterThan(alphas.filter { $0 > 0.02 }.count, 64, "visible specks")
        XCTAssertLessThan(alphas.max() ?? 1, 0.2, "grain never hides the color underneath")
    }

    /// Replaces the painted backdrop's 2 048-pixel cap: the sky allocates no image
    /// that grows with the window, even on a 6K display.
    func testDecorStaysBoundedOnLargeDisplays() throws {
        _ = NSApplication.shared
        let sky = SkyView(frame: NSRect(x: 0, y: 0, width: 3_008, height: 1_692))
        sky.shadowSpan = 40...2_900
        sky.layoutSubtreeIfNeeded()
        sky.displayIfNeeded()
        let layers = try XCTUnwrap(sky.layer?.sublayers)
        XCTAssertEqual(layers.count, 4)
        XCTAssertTrue(layers.allSatisfy { $0.contents == nil }, "gradients, shadow path and tiled grain only")
        let tile = try XCTUnwrap(SkyView.grain)
        XCTAssertLessThanOrEqual(tile.bytesPerRow * tile.height, 256 * 1_024, "one shared grain tile")
        XCTAssertEqual(CumulusVignette().intrinsicContentSize, NSSize(width: 236, height: 136))
    }

    func testTermishThemeUsesAMeteorCursorWhileOtherThemesKeepTheirs() throws {
        _ = NSApplication.shared
        let termish = TerminalStyle(theme: .termia)
        XCTAssertNotNil(termish.palette(for: .night).cursor)
        XCTAssertNotNil(termish.palette(for: .day).cursor)
        XCTAssertNil(TerminalStyle(theme: .midnight).palette(for: .night).cursor)
        XCTAssertNotEqual(termish.palette(for: .night).color(.indexed(4)),
                          TerminalStyle(theme: .midnight).palette(for: .night).color(.indexed(4)))
        XCTAssertEqual(termish.palette(for: .day).background, TerminalPalette.rgb(TerminalTheme.dayColors.background))

        for (theme, expected) in [(TerminalTheme.termia, 0xf2c35b as UInt32), (.midnight, TerminalTheme.midnight.colors.text)] {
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

    func testPanelBarNamesTheTabsAndTheSelection() throws {
        _ = NSApplication.shared
        let suite = "Termish.PanelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let detail = WorkspaceDetail(settings: TermiaSettings(defaults: defaults))
        detail.setPanelTitle("brefgo")
        XCTAssertEqual(detail.panel.title, "brefgo")
        detail.showTab(.settings)
        XCTAssertEqual(detail.panel.title, "Settings")
        detail.hideTab(.settings)
        detail.showTab(.agents)
        XCTAssertEqual(detail.panel.title, "Agents")
        detail.hideTab(.agents)
        detail.compose(title: "~/Projects", prompt: "New project", placeholder: "Project name", fieldLabel: "Project name",
                       button: "Create Project", submit: { _ in }, cancel: {})
        XCTAssertEqual(detail.panel.title, "New project")

        // Terminals stay inside the body: they never cover the bar's title.
        let terminals = TerminalSplitView(id: UUID(), terminal: TerminalView(terminal: Terminal(columns: 20, rows: 5)))
        detail.view.setFrameSize(NSSize(width: 600, height: 400))
        detail.show(terminals: terminals)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(terminals.frame, detail.panel.body.bounds)
        XCTAssertGreaterThan(detail.panel.body.frame.height, 0)
        XCTAssertLessThanOrEqual(detail.panel.body.frame.maxY, detail.panel.bounds.height - FloatingPanel.barHeight)
    }

    private func render(_ scene: CumulusArt.Scene, size: CGSize, grain: CGImage?) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        CumulusArt.draw(scene, in: context, size: size, grain: grain)
        return try XCTUnwrap(context.makeImage())
    }

    private func png(_ image: CGImage) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
