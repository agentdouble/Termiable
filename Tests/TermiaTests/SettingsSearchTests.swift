import AppKit
import XCTest
@testable import Termia

final class SettingsSearchTests: XCTestCase {
    func testSearchIgnoresCaseAndAccentsAndMatchesPageNames() {
        XCTAssertEqual(SettingsSearchEntry.matching("theme").map(\.label), ["Thème et couleurs du terminal"])
        XCTAssertEqual(SettingsSearchEntry.matching("ARCHIVES").map(\.pane), [.general, .general])
        XCTAssertEqual(SettingsSearchEntry.matching("raccourcis").count, ShortcutAction.allCases.count + CTOVoiceShortcutKind.allCases.count + 1)
        XCTAssertEqual(SettingsSearchEntry.matching("bascule").map(\.pane), [.shortcuts])
        XCTAssertEqual(SettingsSearchEntry.matching("goal").map(\.label), [CTOVoiceShortcutKind.goal.title])
        XCTAssertEqual(SettingsSearchEntry.matching("goal").map(\.pane), [.shortcuts])
        XCTAssertEqual(SettingsSearchEntry.matching("mcp").map(\.pane), [.mcp, .mcp])
        XCTAssertEqual(SettingsSearchEntry.matching("workers").map(\.pane), [.mcp])
        XCTAssertTrue(SettingsSearchEntry.matching("  ").isEmpty)
        XCTAssertTrue(SettingsSearchEntry.matching("introuvable").isEmpty)
    }

    func testResultsReplaceThePageAndOpenTheirSetting() throws {
        _ = NSApplication.shared
        let suite = "Termish.SettingsSearchTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = SettingsController(settings: TermiaSettings(defaults: defaults))
        controller.view.setFrameSize(NSSize(width: 700, height: 500))
        controller.select(.general)
        controller.navigation.searchField.stringValue = "quotas"
        controller.navigation.onSearch?("quotas")
        XCTAssertNil(controller.navigation.selectedPane)
        XCTAssertEqual(controller.searchResults.map(\.pane), [.sidebar])
        controller.navigation.onSubmitSearch?()
        XCTAssertEqual(controller.pane, .sidebar)
        XCTAssertEqual(controller.navigation.searchField.stringValue, "")
        controller.navigation.onSearch?("rien de tel")
        controller.navigation.onSearch?("")
        XCTAssertEqual(controller.navigation.selectedPane, .sidebar, "clearing the search returns to the page")
    }

    func testSidebarChoicesAreSavedAsSoonAsTheyChange() throws {
        let suite = "Termish.SettingsSearchTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        var received: [SidebarPreferences] = []
        settings.onSidebarPreferencesChanged = { received.append($0) }
        settings.sidebarPreferences.isCompact = true
        settings.sidebarPreferences.showsUsage = false
        settings.sidebarPreferences.showsUsage = false
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(TermiaSettings(defaults: defaults).sidebarPreferences, received.last)
    }
}
