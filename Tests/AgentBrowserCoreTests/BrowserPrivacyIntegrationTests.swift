import XCTest
@testable import AgentBrowserCore

final class BrowserPrivacyIntegrationTests: XCTestCase {
    func testFieldsAreNeverSerializedAndSensitiveTargetsCannotBeReused() async throws {
        guard ProcessInfo.processInfo.environment["TERMISH_BROWSER_INTEGRATION_TESTS"] == "1" else { throw XCTSkip("Enable the disposable Chrome fixture") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-privacy-\(UUID())")
        let chrome = try ChromePipe(profile: root, headless: true)
        defer { chrome.stop(); try? FileManager.default.removeItem(at: root) }
        let target = try await chrome.call("Target.createTarget", ["url": "about:blank"])["targetId"] as! String
        let session = try await chrome.call("Target.attachToTarget", ["targetId": target, "flatten": true])["sessionId"] as! String
        _ = try await chrome.call("Runtime.evaluate", ["expression": """
        document.body.innerHTML = '<h1>Public fixture</h1><input id="name" value="fake-typed-username"><input type="password" value="fake-typed-password"><input autocomplete="one-time-code" value="fake-otp"><textarea>fake-typed-note</textarea><button>Apply</button>';true
        """], session: session)
        func perform(_ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            try await BrowserPageAutomation.perform(tool, arguments: args) { try await chrome.call($0, $1, session: session) }
        }
        let result = try await perform("browser_read")
        let text = (result["content"] as! [[String: Any]])[0]["text"] as! String
        for secret in ["fake-typed-username", "fake-typed-password", "fake-otp", "fake-typed-note"] { XCTAssertFalse(text.contains(secret)) }
        let page = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        let elements = page["elements"] as! [[String: Any]]
        XCTAssertEqual(elements.filter { $0["tag"] as? String == "input" }.count, 1)
        let ref = elements.first { $0["tag"] as? String == "input" }!["ref"] as! String
        _ = try await chrome.call("Runtime.evaluate", ["expression": "document.querySelector('#name').type='password';true"], session: session)
        do { _ = try await perform("browser_fill", ["ref": ref, "value": "refused"]); XCTFail("A stale reference to a sensitive field was admitted") }
        catch { XCTAssertFalse(error.localizedDescription.contains("fake-typed")) }
    }
}
