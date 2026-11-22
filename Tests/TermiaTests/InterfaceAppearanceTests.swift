import AppKit
import XCTest
@testable import Termia

final class InterfaceAppearanceTests: XCTestCase {
    func testDayModePersistsAndUpdatesTheDefaultTerminalWithoutLosingCustomColors() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer {
            NSApp.appearance = previous
            WorkspaceTheme.refresh()
        }
        let suite = "Termish.AppearanceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        let controller = InterfaceAppearanceController(settings: settings)
        defer { withExtendedLifetime(controller) {} }

        XCTAssertEqual(settings.interfaceAppearance, .system)
        XCTAssertNil(NSApp.appearance)
        settings.setInterfaceAppearance(.day)
        XCTAssertEqual(NSApp.appearance?.name, .aqua)
        XCTAssertEqual(settings.terminalAppearance.palette.background, TerminalPalette.rgb(TerminalTheme.dayColors.background))
        let restored = TermiaSettings(defaults: defaults)
        XCTAssertEqual(restored.interfaceAppearance, .day)
        XCTAssertEqual(restored.terminalAppearance.palette.background, settings.terminalAppearance.palette.background)

        let custom = TerminalThemeColors(background: 0x123456, text: 0xffffff, selection: 0x654321)
        settings.setTerminalStyle(.init(theme: .custom, customColors: custom))
        settings.setInterfaceAppearance(.night)
        XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        XCTAssertEqual(TermiaSettings(defaults: defaults).interfaceAppearance, .night)
        settings.setInterfaceAppearance(.system)
        XCTAssertNil(NSApp.appearance)
        XCTAssertEqual(TermiaSettings(defaults: defaults).interfaceAppearance, .system)
        XCTAssertEqual(settings.terminalAppearance.style.customColors, custom)
        XCTAssertEqual(settings.terminalAppearance.palette.background, TerminalPalette.rgb(custom.background))
    }

    func testEffectiveAppearanceRefreshesExistingLayersAndTerminalPalette() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer {
            NSApp.appearance = previous
            WorkspaceTheme.refresh()
        }
        let suite = "Termish.AppearanceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        let controller = InterfaceAppearanceController(settings: settings)
        defer { withExtendedLifetime(controller) {} }

        let initialScheme = InterfaceColorScheme(appearance: NSApp.effectiveAppearance)
        XCTAssertEqual(settings.terminalAppearance.palette.background, TerminalStyle().palette(for: initialScheme).background)

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        WorkspaceTheme.fill(view, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(view, color: WorkspaceTheme.border)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let night = try XCTUnwrap(view.layer?.backgroundColor)
        let nightBorder = try XCTUnwrap(view.layer?.borderColor)
        XCTAssertEqual(settings.terminalAppearance.palette.background, TerminalPalette.rgb(TerminalTheme.termia.colors.background))
        NSApp.appearance = NSAppearance(named: .aqua)
        XCTAssertNotEqual(view.layer?.backgroundColor, night)
        XCTAssertNotEqual(view.layer?.borderColor, nightBorder)
        XCTAssertEqual(settings.terminalAppearance.palette.background, TerminalPalette.rgb(TerminalTheme.dayColors.background))
        NSApp.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(view.layer?.backgroundColor, night)
        XCTAssertEqual(view.layer?.borderColor, nightBorder)
        XCTAssertEqual(settings.interfaceAppearance, .system)
        XCTAssertNil(defaults.string(forKey: "interfaceAppearance"))
    }
}
