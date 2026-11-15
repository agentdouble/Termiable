import AppKit
import XCTest
@testable import AgentBrowserCore

final class BrowserCursorIntegrationTests: XCTestCase {
    func testClickMarkerDoesNotInterceptInputPolluteReadingOrMoveMacFocus() async throws {
        guard ProcessInfo.processInfo.environment["TERMISH_BROWSER_INTEGRATION_TESTS"] == "1" else {
            throw XCTSkip("Enable TERMISH_BROWSER_INTEGRATION_TESTS=1 for the disposable Chrome fixture")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-cursor-\(UUID())")
        let chrome = try ChromePipe(profile: root, headless: true)
        defer { chrome.stop(); try? FileManager.default.removeItem(at: root) }
        let focus = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let created = try await chrome.call("Target.createTarget", ["url": "about:blank"])
        let target = try XCTUnwrap(created["targetId"] as? String)
        let attached = try await chrome.call("Target.attachToTarget", ["targetId": target, "flatten": true])
        let session = try XCTUnwrap(attached["sessionId"] as? String)
        _ = try await chrome.call("Emulation.setDeviceMetricsOverride", ["width": 390, "height": 844, "deviceScaleFactor": 1, "mobile": false], session: session)
        _ = try await chrome.call("Emulation.setFocusEmulationEnabled", ["enabled": true], session: session)
        func evaluate(_ expression: String) async throws -> Any? {
            let result = try await chrome.call("Runtime.evaluate", ["expression": expression, "returnByValue": true], session: session)
            return (result["result"] as? [String: Any])?["value"]
        }
        let fixture = """
        document.body.innerHTML = '<h1>Cursor fixture</h1><button id="target" style="position:absolute;left:140.25px;top:120.5px;width:160.5px;height:50px">Apply</button>';
        globalThis.received = [];
        document.querySelector('button').onclick = event => received.push({trusted:event.isTrusted,x:event.clientX,y:event.clientY});
        true
        """
        _ = try await evaluate(fixture)
        func perform(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
            try await BrowserPageAutomation.perform(tool, arguments: arguments) { method, params in
                try await chrome.call(method, params, session: session)
            }
        }
        let read = try await perform("browser_read")
        let items = try XCTUnwrap(read["content"] as? [[String: Any]])
        let text = try XCTUnwrap(items.first?["text"] as? String)
        let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let button = try XCTUnwrap((page["elements"] as? [[String: Any]])?.first { $0["tag"] as? String == "button" }?["ref"] as? String)
        let width = try await evaluate("document.documentElement.scrollWidth") as? Int
        _ = try await perform("browser_click", ["ref": button])
        let marker = try await evaluate("getComputedStyle(document.querySelector('mimpli-agent-pointer')).opacity") as? String
        XCTAssertEqual(marker, "1", "The agent's own trusted CDP events must not hide the marker")
        let received = try await evaluate("received") as? [[String: Any]]
        XCTAssertEqual(received?.count, 1); XCTAssertEqual(received?.first?["trusted"] as? Bool, true)
        XCTAssertEqual(received?.first?["x"] as? Double ?? -1, 220.5, accuracy: 1)
        XCTAssertEqual(received?.first?["y"] as? Double ?? -1, 145.5, accuracy: 1)
        let hit = try await evaluate("document.elementFromPoint(220,145).id") as? String
        XCTAssertEqual(hit, "target")
        let afterWidth = try await evaluate("document.documentElement.scrollWidth") as? Int
        XCTAssertEqual(afterWidth, width, "The overlay must not change page layout")
        let nextRead = try await perform("browser_read")
        XCTAssertEqual((nextRead["content"] as? [[String: Any]])?.count, 1)
        let noExtraControls = try await evaluate("document.querySelectorAll('button,input,a').length") as? Int
        XCTAssertEqual(noExtraControls, 1)
        let png = try await perform("browser_screenshot")
        let image = try XCTUnwrap((png["content"] as? [[String: Any]])?.first?["data"] as? String)
        try XCTUnwrap(Data(base64Encoded: image)).write(to: URL(fileURLWithPath: "/tmp/mimpli-agent-cursor.png"))
        _ = try await chrome.call("Input.dispatchMouseEvent", ["type": "mouseMoved", "x": 350, "y": 300], session: session)
        let hidden = try await evaluate("getComputedStyle(document.querySelector('mimpli-agent-pointer')).opacity") as? String
        XCTAssertEqual(hidden, "0", "Human movement after the action clears the marker")
        _ = try await chrome.call("Emulation.setEmulatedMedia", ["features": [["name": "prefers-reduced-motion", "value": "reduce"]]], session: session)
        let reread = try await perform("browser_read")
        let rereadText = try XCTUnwrap((reread["content"] as? [[String: Any]])?.first?["text"] as? String)
        let rereadPage = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rereadText.utf8)) as? [String: Any])
        let current = try XCTUnwrap((rereadPage["elements"] as? [[String: Any]])?.first { $0["tag"] as? String == "button" }?["ref"] as? String)
        _ = try await perform("browser_click", ["ref": current])
        let animations = try await evaluate("document.querySelector('mimpli-agent-pointer').getAnimations({subtree:true}).length") as? Int
        XCTAssertEqual(animations, 0)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let expired = try await evaluate("getComputedStyle(document.querySelector('mimpli-agent-pointer')).opacity") as? String
        XCTAssertEqual(expired, "0")
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, focus)
    }
}
