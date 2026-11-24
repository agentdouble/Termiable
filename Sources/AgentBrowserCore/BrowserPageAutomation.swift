import Foundation

/// Identical page tools for standalone Chrome and the embedded Chromium view.
public enum BrowserPageAutomation {
    public typealias Call = (String, [String: Any]) async throws -> [String: Any]

    public static func target(ref: String, call: Call) async throws -> [String: Any] {
        let result = try await perform("browser_target", arguments: ["ref": ref], call: call)
        guard let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String,
              let target = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { throw BrowserFailure("Target unavailable. Read the page again.") }
        return target
    }

    public static func perform(_ tool: String, arguments: [String: Any], call: Call) async throws -> [String: Any] {
        switch tool {
        case "browser_screenshot":
            let result = try await call("Page.captureScreenshot", ["format": "png", "captureBeyondViewport": false])
            guard let data = result["data"] as? String else { throw BrowserFailure("No screenshot returned.") }
            return ["content": [["type": "image", "mimeType": "image/png", "data": data]]]
        case "browser_key":
            let key = arguments["key"] as! String
            let codes = ["Enter": 13, "Tab": 9, "Escape": 27, "Backspace": 8, "ArrowUp": 38, "ArrowDown": 40,
                         "ArrowLeft": 37, "ArrowRight": 39, "Home": 36, "End": 35, "PageUp": 33, "PageDown": 34]
            var params: [String: Any] = ["type": "keyDown", "key": key, "code": key, "windowsVirtualKeyCode": codes[key]!]
            if key == "Enter" { params["text"] = "\r" }
            _ = try await call("Input.dispatchKeyEvent", params)
            params["type"] = "keyUp"; params.removeValue(forKey: "text")
            _ = try await call("Input.dispatchKeyEvent", params)
            return try BrowserTools.text(["pressed": key, "next": "Read the page to verify the effect. Use element refs or report the blocker if the keyboard sequence makes no progress."])
        case "browser_dialog":
            _ = try await call("Page.handleJavaScriptDialog", ["accept": arguments["accept"] as! Bool])
            return try BrowserTools.text(["handled": true])
        default: break
        }
        let tree = try await call("Page.getFrameTree", [:])
        guard let frameTree = tree["frameTree"] as? [String: Any], let frame = frameTree["frame"] as? [String: Any],
              let frameID = frame["id"] as? String else { throw BrowserFailure("Page frame is unavailable.") }
        let result = try await call("Page.createIsolatedWorld", ["frameId": frameID, "worldName": "Mimpli"])
        guard let context = result["executionContextId"] as? Int else { throw BrowserFailure("Page context is unavailable.") }
        func evaluate(_ script: String) async throws -> Any {
            let response = try await call("Runtime.evaluate", ["expression": script, "awaitPromise": true,
                                                              "returnByValue": true, "contextId": context])
            if response["exceptionDetails"] != nil {
                throw BrowserFailure("The page or element changed, or this field requires the user. Read the page again.")
            }
            return (response["result"] as? [String: Any])?["value"] ?? NSNull()
        }
        _ = try await evaluate(BrowserResources.pageScript)
        switch tool {
        case "browser_target":
            return try BrowserTools.text(await evaluate("__termishPage.target(\(try BrowserJSON.string(arguments["ref"] as! String)))"))
        case "browser_read": return try BrowserTools.text(await evaluate("__termishPage.read()"))
        case "browser_fill":
            let args = try BrowserJSON.string([arguments["ref"] as! String, arguments["value"] as! String, arguments["expected"] ?? NSNull()])
            return try BrowserTools.text(await evaluate("__termishPage.fill(...\(args))"))
        case "browser_click":
            let ref = try BrowserJSON.string(arguments["ref"] as! String)
            let point = try await evaluate("__termishPage.point(\(ref), \(try BrowserJSON.string(arguments["expected"] ?? NSNull())))") as? [String: Any]
            guard let x = point?["x"], let y = point?["y"] else { throw BrowserFailure("Element has no clickable position.") }
            // Decoration is best-effort and stays inside this owned page. It
            // never moves the Mac pointer or turns a successful click into an error.
            _ = try? await evaluate(BrowserResources.cursorScript)
            let coordinates = try BrowserJSON.string([x, y])
            if (try? await evaluate("__mimpliAgentPointer.show(...\(coordinates))")) as? Bool == true {
                try await Task.sleep(nanoseconds: 110_000_000)
            }
            if let expected = arguments["expected"] {
                let verification = try BrowserJSON.string([arguments["ref"]!, expected, x, y])
                guard try await evaluate("__termishPage.verifyPoint(...\(verification))") as? Bool == true else {
                    throw BrowserFailure("The approved target moved or changed. Read the page again.")
                }
            }
            for type in ["mouseMoved", "mousePressed", "mouseReleased"] {
                var params: [String: Any] = ["type": type, "x": x, "y": y]
                if type != "mouseMoved" { params["button"] = "left"; params["clickCount"] = 1 }
                _ = try await call("Input.dispatchMouseEvent", params)
            }
            // No post-click JavaScript: navigation may destroy this context,
            // and a modal dialog must be returned before any further evaluation.
            return try BrowserTools.text(["clicked": arguments["ref"] as! String])
        case "browser_scroll":
            let direction = arguments["direction"] as! String
            let x = direction == "left" ? -600 : direction == "right" ? 600 : 0
            let y = direction == "up" ? -600 : direction == "down" ? 600 : 0
            _ = try await evaluate("scrollBy({left:\(x),top:\(y),behavior:'instant'});true")
            return try BrowserTools.text(["scrolled": direction])
        default: throw BrowserFailure("Unknown browser tool.")
        }
    }
}
