import XCTest
import AgentBrowserCore
@testable import ChromiumBrowser

final class ChromiumTabTests: XCTestCase {
    @MainActor func testApprovalsMarkTheTabWithoutRevealingIt() throws {
        let engine = ChromiumEngine()
        let tab = try engine.create(owner: UUID(), session: UUID())
        var attention: [Bool] = []
        engine.onShow = { _ in XCTFail("An approval selected the tab") }
        engine.passwords.prompts[tab.id] = { XCTFail("An approval opened the password panel") }
        engine.onAttentionChanged = { id in
            XCTAssertEqual(id, tab.id)
            attention.append(engine.needsAttention(id))
        }
        engine.setReviewPending(true, for: tab.id)
        engine.receive(page: tab.id.uuidString, event: "navigation_blocked", json: "{\"url\":\"https://example.com/\"}")
        engine.setReviewPending(false, for: tab.id)
        XCTAssertTrue(engine.needsAttention(tab.id))
        XCTAssertEqual(engine.blockedNavigations[tab.id], "https://example.com/")
        engine.setNavigationApproval(nil, for: tab.id)
        XCTAssertEqual(attention, [true, false])
        engine.close(tab.id)
        XCTAssertFalse(engine.needsAttention(tab.id))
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
