import AppKit
import XCTest
@testable import AgentBrowserCore

final class BrowserIntegrationTests: XCTestCase {
    func testConcurrentAgentsOwnTheirTabsAndDoNotTakeFocus() async throws {
        guard ProcessInfo.processInfo.environment["TERMISH_BROWSER_INTEGRATION_TESTS"] == "1" else {
            throw XCTSkip("Set TERMISH_BROWSER_INTEGRATION_TESTS=1 to test a dedicated local Chrome profile.")
        }
        let fixture = try BrowserFixture()
        defer { fixture.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("termish-browser-test-\(UUID().uuidString)")
        let service = try BrowserService(profile: root, headless: ProcessInfo.processInfo.environment["TERMISH_BROWSER_TEST_HEADLESS"] == "1")
        defer { service.stop() }
        let first = service.register(session: UUID().uuidString, label: "Test Agent A")
        let second = service.register(session: UUID().uuidString, label: "Test Agent B")
        let focus = NSWorkspace.shared.frontmostApplication?.processIdentifier
        async let a = call(first, "browser_open", ["url": fixture.url + "/a"])
        async let b = call(second, "browser_open", ["url": fixture.url + "/b"])
        let opened = try await [a, b]
        print("Agent Chrome focus preserved after opening:", NSWorkspace.shared.frontmostApplication?.processIdentifier == focus)
        let aPage = try XCTUnwrap(try text(opened[0]) as? [String: Any])
        let bPage = try XCTUnwrap(try text(opened[1]) as? [String: Any])
        let aID = try XCTUnwrap(aPage["id"] as? String), bID = try XCTUnwrap(bPage["id"] as? String)
        XCTAssertNotEqual(aID, bID)
        XCTAssertEqual(aPage["url"] as? String, fixture.url + "/a")
        XCTAssertEqual(bPage["url"] as? String, fixture.url + "/b")
        XCTAssertEqual(aPage["windowId"] as? Int, bPage["windowId"] as? Int)
        let firstTabs = try text(await call(first, "browser_tabs")) as? [Any]
        let secondTabs = try text(await call(second, "browser_tabs")) as? [Any]
        XCTAssertEqual(firstTabs?.count, 1)
        XCTAssertEqual(secondTabs?.count, 1)
        for tool in ["browser_read", "browser_screenshot", "browser_close", "browser_navigate", "browser_fill"] {
            var args: [String: Any] = ["tab": bID]
            if tool == "browser_navigate" { args["url"] = fixture.url + "/forbidden" }
            if tool == "browser_fill" { args["ref"] = "r1_1"; args["value"] = "wrong agent" }
            let refused = try await call(first, tool, args)
            XCTAssertEqual(refused["isError"] as? Bool, true, tool)
        }
        let snapshotResult = try text(await call(first, "browser_read", ["tab": aID]))
        let snapshot = try XCTUnwrap(snapshotResult as? [String: Any])
        let elements = try XCTUnwrap(snapshot["elements"] as? [[String: Any]])
        let input = try XCTUnwrap(elements.first { $0["tag"] as? String == "input" }?["ref"] as? String)
        let button = try XCTUnwrap(elements.first { $0["tag"] as? String == "button" }?["ref"] as? String)
        _ = try await call(first, "browser_fill", ["tab": aID, "ref": input, "value": "Alice"])
        _ = try await call(first, "browser_click", ["tab": aID, "ref": button])
        var read: [String: Any]?
        for _ in 0..<30 {
            read = try text(await call(first, "browser_read", ["tab": aID])) as? [String: Any]
            if (read?["text"] as? String)?.contains("Saved: Alice") == true { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        print("Agent Chrome focus preserved after filling and clicking:", NSWorkspace.shared.frontmostApplication?.processIdentifier == focus)
        XCTAssertTrue((read?["text"] as? String)?.contains("Saved: Alice") == true)
        let other = try text(await call(second, "browser_read", ["tab": bID])) as? [String: Any]
        XCTAssertFalse((other?["text"] as? String)?.contains("Saved: Alice") == true)
        let png = try await call(first, "browser_screenshot", ["tab": aID])
        let content = try XCTUnwrap(png["content"] as? [[String: Any]])
        let data = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(content.first?["data"] as? String)))
        XCTAssertEqual(Array(data.prefix(4)), [137, 80, 78, 71])
        try data.write(to: URL(fileURLWithPath: "/tmp/termish-browser-integration.png"))
        let popupRef = try XCTUnwrap((read?["elements"] as? [[String: Any]])?.first { $0["tag"] as? String == "a" }?["ref"] as? String)
        _ = try await call(first, "browser_click", ["tab": aID, "ref": popupRef])
        var owned: [[String: Any]] = []
        for _ in 0..<30 {
            owned = try text(await call(first, "browser_tabs")) as? [[String: Any]] ?? []
            if owned.count == 2 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(owned.count, 2, "Popups stay with their opener's agent.")
        let scriptPopupRead = try text(await call(first, "browser_read", ["tab": aID])) as? [String: Any]
        let scriptPopup = try XCTUnwrap((scriptPopupRead?["elements"] as? [[String: Any]])?.first { $0["name"] as? String == "Script popup" }?["ref"] as? String)
        _ = try await call(first, "browser_click", ["tab": aID, "ref": scriptPopup])
        for _ in 0..<30 {
            owned = try text(await call(first, "browser_tabs")) as? [[String: Any]] ?? []
            if owned.count == 3 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(owned.count, 3, "window.open stays with the same agent without activating Chrome.")
        XCTAssertTrue(owned.allSatisfy { $0["windowId"] as? Int == aPage["windowId"] as? Int })
        print("Agent Chrome focus preserved after popup:", NSWorkspace.shared.frontmostApplication?.processIdentifier == focus)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, focus, "Browser tools must not activate Chrome.")
        service.revoke(session: first.session)
        let revoked = try await call(first, "browser_tabs")
        XCTAssertEqual(revoked["isError"] as? Bool, true)
        let remaining = try text(await call(second, "browser_tabs")) as? [Any]
        XCTAssertEqual(remaining?.count, 1)
        await service.controller.stop()
    }

    private func call(_ access: BrowserAccess, _ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do { continuation.resume(returning: try BrowserClient.call(access: access, tool: tool, arguments: args)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func text(_ result: [String: Any]) throws -> Any {
        if result["isError"] as? Bool == true { throw BrowserFailure(String(describing: result["content"])) }
        let contents = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(contents.first?["text"] as? String)
        return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }
}

private final class BrowserFixture {
    let process = Process()
    let url: String
    init() throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", """
        from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                page = b'''<!doctype html><html><head><title>Termish browser test</title></head><body><h1>Agent fixture</h1><label>Name <input id="name"></label><button onclick="document.querySelector('output').textContent='Saved: '+document.querySelector('input').value">Save</button><output></output><p><a href="/popup" target="_blank">Open child</a></p><button onclick="window.open('/script-popup')">Script popup</button></body></html>'''
                self.send_response(200); self.send_header('Content-Type','text/html'); self.send_header('Content-Length',str(len(page))); self.end_headers(); self.wfile.write(page)
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        let output = Pipe(); process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        var port = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte[0] != 10 { port.append(byte) }
        guard let number = Int(String(decoding: port, as: UTF8.self)) else { process.terminate(); throw BrowserFailure("Fixture failed to start.") }
        url = "http://127.0.0.1:\(number)"
    }
    func stop() { if process.isRunning { process.terminate(); process.waitUntilExit() } }
}
