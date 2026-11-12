import AppKit
import XCTest
@testable import Termia

final class InterfaceAppearanceTests: XCTestCase {
    func testDayModePersistsAndUpdatesTheDefaultTerminalWithoutLosingCustomColors() throws {
        let suite = "Termish.AppearanceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        XCTAssertEqual(settings.interfaceAppearance, .night)
        var applied: InterfaceAppearance?
        settings.onInterfaceAppearanceChanged = { applied = $0 }
        settings.setInterfaceAppearance(.day)
        XCTAssertEqual(applied, .day)
        XCTAssertEqual(settings.terminalAppearance.palette.background, TerminalPalette.rgb(TerminalTheme.paper.colors.background))
        let restored = TermiaSettings(defaults: defaults)
        XCTAssertEqual(restored.interfaceAppearance, .day)
        XCTAssertEqual(restored.terminalAppearance.palette.background, settings.terminalAppearance.palette.background)

        let custom = TerminalThemeColors(background: 0x123456, text: 0xffffff, selection: 0x654321)
        restored.setTerminalStyle(.init(theme: .custom, customColors: custom))
        restored.setInterfaceAppearance(.night)
        restored.setInterfaceAppearance(.day)
        XCTAssertEqual(restored.terminalAppearance.style.customColors, custom)
        XCTAssertEqual(restored.terminalAppearance.palette.background, TerminalPalette.rgb(custom.background))
    }

    func testDayAndNightRefreshExistingBackgroundsAndBorders() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous; WorkspaceTheme.refresh() }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        WorkspaceTheme.fill(view, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(view, color: WorkspaceTheme.border)
        InterfaceAppearance.apply(.night)
        let night = try XCTUnwrap(view.layer?.backgroundColor)
        let nightBorder = try XCTUnwrap(view.layer?.borderColor)
        InterfaceAppearance.apply(.day)
        XCTAssertNotEqual(view.layer?.backgroundColor, night)
        XCTAssertNotEqual(view.layer?.borderColor, nightBorder)
        InterfaceAppearance.apply(.night)
        XCTAssertEqual(view.layer?.backgroundColor, night)
        XCTAssertEqual(view.layer?.borderColor, nightBorder)
    }
}
