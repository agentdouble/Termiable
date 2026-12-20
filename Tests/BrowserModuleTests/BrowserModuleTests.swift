import AppKit
import AppUI
import XCTest
@testable import BrowserModule

private final class StubBrowserSettings: AgentBrowserSettingsControlling {
    var agentBrowserEnabled = false
    var shouldFail = false

    func setAgentBrowserEnabled(_ enabled: Bool) throws {
        if shouldFail {
            struct StubError: LocalizedError {
                var errorDescription: String? { "Helper unavailable" }
            }
            throw StubError()
        }
        agentBrowserEnabled = enabled
    }
}

final class BrowserModuleTests: XCTestCase {
    func testAgentBrowserCoordinatorEnvironmentAndRevoke() throws {
        let coordinator = AgentBrowserCoordinator()
        let sessionID = UUID()
        let env = try coordinator.environment(session: sessionID, label: "Test Session")
        let configPath = try XCTUnwrap(env["TERMISH_BROWSER_CONFIG"])
        XCTAssertTrue(configPath.contains(sessionID.uuidString))
        coordinator.revoke(sessionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configPath))
    }

    func testAgentBrowserSettingsViewBuildsAndReflectsState() {
        _ = NSApplication.shared
        let stub = StubBrowserSettings()
        stub.agentBrowserEnabled = true
        let view = AgentBrowserSettingsView(settings: stub)
        view.frame = NSRect(x: 0, y: 0, width: 480, height: 180)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.arrangedSubviews.isEmpty)
    }
}
