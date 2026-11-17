import XCTest
import AgentBrowserCore
@testable import ChromiumBrowser

final class ChromiumTabTests: XCTestCase {
    @MainActor func testApprovalRevealsTheOwnedTabBeforePresentingItsPanel() throws {
        let engine = ChromiumEngine()
        let tab = try engine.create(owner: UUID(), session: UUID())
        var events: [String] = []
        engine.onShow = { id in
            XCTAssertEqual(id, tab.id)
            events.append("shown")
            engine.passwords.prompts[id] = { events.append("prompted") }
        }
        engine.passwords.presentApproval(tab.id)
        XCTAssertEqual(events, ["shown", "prompted"])
        engine.close(tab.id)
        engine.passwords.presentApproval(tab.id)
        XCTAssertEqual(events, ["shown", "prompted"])
    }

    func testSavedTabRetainsWorkspaceAndAgentOwnership() throws {
        let tab = ChromiumTab(sessionID: UUID(), ownerID: UUID(), url: "https://example.com")
        XCTAssertEqual(try JSONDecoder().decode(ChromiumTab.self, from: JSONEncoder().encode(tab)), tab)
    }

    func testAddressBarHandlesLocalDevelopmentWebsitesAndSearches() throws {
        XCTAssertEqual(try ChromiumNavigation.url(for: " localhost:8080/settings "), "http://localhost:8080/settings")
        XCTAssertEqual(try ChromiumNavigation.url(for: "example.com/path"), "https://example.com/path")
        XCTAssertEqual(try ChromiumNavigation.url(for: ""), "about:blank")
        XCTAssertEqual(try ChromiumNavigation.url(for: "https://example.com"), "https://example.com")
        let search = try XCTUnwrap(URLComponents(string: ChromiumNavigation.url(for: "test & café")))
        XCTAssertEqual(search.queryItems?.first?.value, "test & café")
        XCTAssertThrowsError(try ChromiumNavigation.url(for: "https://user:password@example.com"))
    }

    @MainActor func testAgentListsAndActionsRejectForeignTabsAndRevokedOwnersWithoutStartingChromium() async throws {
        let engine = ChromiumEngine()
        let first = UUID(), second = UUID(), group = UUID()
        var owners = [first: group, second: group]
        engine.ownerSession = { owners[$0] }
        let firstTab = try engine.create(owner: first, session: group)
        let secondTab = try engine.create(owner: second, session: group)
        let backend = ChromiumAgentBackend(engine: engine)
        let result = try await backend.perform(owner: first.uuidString, tool: "browser_tabs", arguments: [:])
        let contents = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(contents.first?["text"] as? String)
        let listed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        XCTAssertEqual(listed.map { $0["id"] as? String }, [firstTab.id.uuidString])
        for tool in ["browser_read", "browser_close", "browser_screenshot", "browser_login"] {
            do {
                var args: [String: Any] = ["tab": secondTab.id.uuidString]
                if tool == "browser_login" { args["account"] = "foreign-ref" }
                _ = try await backend.perform(owner: first.uuidString, tool: tool, arguments: args)
                XCTFail("Foreign page accepted: \(tool)")
            } catch { XCTAssertTrue(error.localizedDescription.contains("belong")) }
        }
        owners.removeValue(forKey: first)
        do {
            _ = try await backend.perform(owner: first.uuidString, tool: "browser_tabs", arguments: [:])
            XCTFail("Revoked owner accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("closed")) }
        XCTAssertEqual(engine.tabs.count, 2)
    }
}
