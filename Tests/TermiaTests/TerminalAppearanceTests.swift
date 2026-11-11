import Foundation
import XCTest
@testable import Termia

final class TerminalAppearanceTests: XCTestCase {
    func testCustomColorsSurviveSwitchingToAPresetAndReloadingSettings() throws {
        let suite = "TermiaTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        XCTAssertEqual(settings.terminalAppearance.style.theme, .termia)
        let custom = TerminalThemeColors(background: 0x220044, text: 0xfefefe, selection: 0x664488)
        settings.setTerminalStyle(.init(theme: .custom, customColors: custom))
        settings.setTerminalStyle(.init(theme: .paper, customColors: custom))

        let reloaded = TermiaSettings(defaults: defaults)
        XCTAssertEqual(reloaded.terminalAppearance.style.theme, .paper)
        XCTAssertEqual(reloaded.terminalAppearance.style.colors, TerminalTheme.paper.colors)
        var style = reloaded.terminalAppearance.style
        style.theme = .custom
        XCTAssertEqual(style.colors, custom)
    }

    func testLightThemeChangesBasicANSIButKeepsExtendedAndRGBColors() {
        let dark = TerminalPalette(colors: TerminalTheme.termia.colors)
        let light = TerminalPalette(colors: TerminalTheme.paper.colors)
        XCTAssertNotEqual(dark.color(.indexed(1)), light.color(.indexed(1)))
        XCTAssertEqual(light.color(.indexed(16)), TerminalPalette.rgb(0))
        XCTAssertEqual(light.color(.indexed(255)), TerminalPalette.rgb(0xeeeeee))
        XCTAssertEqual(light.color(.rgb(1, 2, 3)), dark.color(.rgb(1, 2, 3)))
    }
}
