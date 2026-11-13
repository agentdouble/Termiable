import XCTest
@testable import AgentBrowserCore

final class BrowserProtocolTests: XCTestCase {
    func testURLsAndToolArgumentsRejectUnscopedInput() throws {
        for url in ["http://localhost:3000", "https://example.com/path", "about:blank"] { try BrowserTools.validateURL(url) }
        for url in ["javascript:alert(1)", "file:///etc/passwd", "chrome://settings", "https://user:secret@example.com", "data:text/html,x"] {
            XCTAssertThrowsError(try BrowserTools.validateURL(url))
        }
        XCTAssertThrowsError(try BrowserTools.validate(tool: "browser_click", arguments: ["tab": "a", "ref": "r1", "session": "other"]))
        XCTAssertThrowsError(try BrowserTools.validate(tool: "browser_key", arguments: ["tab": "a", "key": "Meta+Q"]))
        XCTAssertThrowsError(try BrowserTools.validate(tool: "browser_read", arguments: [:]))
    }

    func testMCPHandshakeAndFailuresAreProtocolResults() {
        let result = BrowserMCP.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], configuration: "/missing")
        XCTAssertEqual((result?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNil(BrowserMCP.handle(["method": "notifications/initialized"], configuration: "/missing"))
        let failed = BrowserMCP.handle(["id": 2, "method": "tools/call", "params": ["name": "browser_tabs"]], configuration: "/missing")
        XCTAssertEqual((failed?["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testLaunchOverridesAreLocalAndPreserveArguments() throws {
        let original = ["resume", "thread id"]
        let args = try BrowserAgentLaunch.arguments(provider: "codex", helper: "/App With Spaces/helper", configuration: "/private/session.json",
                                                     original: original, codexConfig: "[mcp_servers.devtools]\ncommand='npx'\n[mcp_servers.other]\ncommand='keep'")
        XCTAssertEqual(Array(args.suffix(2)), original)
        XCTAssertTrue(args.contains("mcp_servers.devtools.enabled=false"))
        XCTAssertFalse(args.joined().contains("other.enabled"))
        let claude = try BrowserAgentLaunch.arguments(provider: "claude", helper: "/helper", configuration: "/session.json", original: ["--continue"],
                                                       claudeConfig: ["chrome-devtools": ["args": ["chrome-devtools-mcp@latest"]], "other": ["command": "keep"]])
        let json = try XCTUnwrap(claude.firstIndex(of: "--mcp-config")).advanced(by: 1)
        let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(claude[json].utf8)) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertNotNil(servers["chrome-devtools"])
        XCTAssertNil(servers["other"])
        XCTAssertEqual(claude.last, "--continue")
    }

    func testSocketRequiresCurrentSessionCapability() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = try BrowserService(profile: root)
        defer { service.stop() }
        let first = service.register(session: "a", label: "Agent A")
        let second = service.register(session: "b", label: "Agent B")
        XCTAssertNil(try BrowserClient.call(access: first, tool: "browser_tabs", arguments: [:])["isError"])
        let forged = BrowserAccess(session: second.session, token: first.token, label: first.label, socket: first.socket)
        XCTAssertEqual(try BrowserClient.call(access: forged, tool: "browser_tabs", arguments: [:])["isError"] as? Bool, true)
        service.revoke(session: first.session)
        XCTAssertEqual(try BrowserClient.call(access: first, tool: "browser_tabs", arguments: [:])["isError"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Listing empty sessions must not launch Chrome or create its profile.")
    }
}
