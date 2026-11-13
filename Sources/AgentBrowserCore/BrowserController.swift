import Foundation

/// A single dedicated Chrome, with page ownership enforced before each action.
/// Group names are presentation only; the private extension's owner map is authoritative.
public actor BrowserController {
    private let profile: URL
    private let headless: Bool
    private var chrome: ChromePipe?
    private var worker: String?
    private var startup: Task<Void, Error>?
    private var pageSessions: [String: String] = [:]
    private var pageOwners: [String: (session: String, label: String)] = [:]
    private var terminated = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    public init(profile: URL, headless: Bool = false) { self.profile = profile; self.headless = headless }
    public static var chromeInstalled: Bool { ChromePipe.chromeExecutable() != nil }

    public func stop() {
        terminated = true
        reset()
    }

    public func revoke(session: String) {
        pageOwners = pageOwners.filter { $0.value.session != session }
    }

    private func reset() {
        startup?.cancel(); startup = nil
        chrome?.stop(); chrome = nil; worker = nil; pageSessions.removeAll(); pageOwners.removeAll()
    }

    private func start() async throws {
        guard !terminated else { throw BrowserFailure("Agent Browser is disabled.") }
        if chrome?.isRunning == false { reset() }
        if let startup { try await startup.value; return }
        let task = Task { try await boot() }
        startup = task
        do { try await task.value }
        catch { reset(); throw error }
    }

    private func boot() async throws {
        let pipe = try ChromePipe(profile: profile, headless: headless)
        chrome = pipe
        pipe.onEvent { [weak self] event in Task { await self?.handlePopup(event) } }
        _ = try await pipe.call("Browser.getVersion")
        let loaded: [String: Any]
        do { loaded = try await pipe.call("Extensions.loadUnpacked", ["path": BrowserResources.extensionDirectory.path]) }
        catch { throw BrowserFailure("Chrome could not load the Termish extension. Update Google Chrome and try again. \(error.localizedDescription)") }
        guard let id = loaded["id"] as? String else { throw BrowserFailure("Chrome did not return the Termish extension id.") }
        for _ in 0..<40 {
            try Task.checkCancellation()
            let result = try await pipe.call("Target.getTargets")
            if let target = (result["targetInfos"] as? [[String: Any]])?.first(where: {
                ($0["url"] as? String)?.hasPrefix("chrome-extension://\(id)/") == true && $0["type"] as? String == "service_worker"
            }), let targetID = target["targetId"] as? String {
                let attached = try await pipe.call("Target.attachToTarget", ["targetId": targetID, "flatten": true])
                worker = attached["sessionId"] as? String
                if let worker, (try? await evaluate("typeof globalThis.termish", session: worker)) as? String == "object" { return }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BrowserFailure("The Termish Chrome extension did not start.")
    }

    private func extensionCall(_ method: String, _ args: [Any]) async throws -> Any {
        try await start()
        guard let worker else { throw BrowserFailure("Chrome extension disconnected.") }
        return try await evaluate("globalThis.termish[\(try BrowserJSON.string(method))](...\(try BrowserJSON.string(args)))", session: worker)
    }

    private func tabs(_ session: String) async throws -> [[String: Any]] {
        guard chrome != nil else { return [] }
        return try await extensionCall("list", [session]) as? [[String: Any]] ?? []
    }

    private func ownedPage(_ tab: String, session: String, label: String) async throws -> String {
        guard try await tabs(session).contains(where: { $0["id"] as? String == tab }) else {
            throw BrowserFailure("This tab does not belong to this agent, or it has been closed. Use browser_tabs.")
        }
        if let cached = pageSessions[tab] { pageOwners[cached] = (session, label); return cached }
        guard let chrome else { throw BrowserFailure("Agent Chrome is not running.") }
        let result = try await chrome.call("Target.attachToTarget", ["targetId": tab, "flatten": true])
        guard let id = result["sessionId"] as? String else { throw BrowserFailure("Could not attach this tab.") }
        _ = try await chrome.call("Page.enable", session: id)
        _ = try await chrome.call("Emulation.setFocusEmulationEnabled", ["enabled": true], session: id)
        _ = try await chrome.call("Page.setInterceptFileChooserDialog", ["enabled": true], session: id)
        _ = try await chrome.call("Runtime.addBinding", ["name": "__termishOpen"], session: id)
        _ = try await chrome.call("Page.addScriptToEvaluateOnNewDocument", ["source": BrowserResources.popupScript], session: id)
        _ = try await evaluate(BrowserResources.popupScript, session: id)
        pageSessions[tab] = id
        pageOwners[id] = (session, label)
        return id
    }

    private func handlePopup(_ event: [String: Any]) async {
        guard let page = event["sessionId"] as? String, let owner = pageOwners[page],
              let params = event["params"] as? [String: Any], params["name"] as? String == "__termishOpen",
              let payload = params["payload"] as? String,
              let object = try? BrowserJSON.object(Data(payload.utf8)), let url = object["url"] as? String,
              (try? BrowserTools.validateURL(url)) != nil else { return }
        await acquire()
        defer { release() }
        guard !terminated, pageOwners[page]?.session == owner.session else { return }
        _ = try? await extensionCall("open", [owner.session, owner.label, url])
    }

    private func evaluate(_ script: String, session: String, context: Int? = nil) async throws -> Any {
        guard let chrome else { throw BrowserFailure("Agent Chrome is not running.") }
        var params: [String: Any] = ["expression": script, "awaitPromise": true, "returnByValue": true]
        if let context { params["contextId"] = context }
        let response = try await chrome.call("Runtime.evaluate", params, session: session)
        if let exception = response["exceptionDetails"] as? [String: Any] {
            let detail = exception["exception"] as? [String: Any]
            throw BrowserFailure(detail?["description"] as? String ?? "The page changed. Read it again.")
        }
        return (response["result"] as? [String: Any])?["value"] ?? NSNull()
    }

    private func pageContext(_ page: String) async throws -> Int {
        guard let chrome else { throw BrowserFailure("Agent Chrome is not running.") }
        let tree = try await chrome.call("Page.getFrameTree", session: page)
        guard let frameTree = tree["frameTree"] as? [String: Any], let frame = frameTree["frame"] as? [String: Any],
              let frameID = frame["id"] as? String else { throw BrowserFailure("Page frame is unavailable.") }
        let result = try await chrome.call("Page.createIsolatedWorld", ["frameId": frameID, "worldName": "Termish"], session: page)
        guard let context = result["executionContextId"] as? Int else { throw BrowserFailure("Page context is unavailable.") }
        _ = try await evaluate(BrowserResources.pageScript, session: page, context: context)
        return context
    }

    public func perform(session: String, label: String, tool: String, arguments: [String: Any]) async throws -> [String: Any] {
        await acquire()
        defer { release() }
        guard !terminated else { throw BrowserFailure("Agent Browser is disabled.") }
        try BrowserTools.validate(tool: tool, arguments: arguments)
        if tool == "browser_tabs" { return try BrowserTools.text(await tabs(session)) }
        if tool == "browser_open" {
            let url = arguments["url"] as! String
            try BrowserTools.validateURL(url)
            let tabID = try await extensionCall("open", [session, label, url])
            // Chrome may create the tab before its debuggable target appears.
            for _ in 0..<30 {
                let pages = try await tabs(session)
                if let page = pages.first(where: { ($0["tabId"] as? Int) == (tabID as? Int) }) { return try BrowserTools.text(page) }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw BrowserFailure("Tab opened but is not ready. Use browser_tabs.")
        }
        let tab = arguments["tab"] as! String
        let page = try await ownedPage(tab, session: session, label: label)
        if ["browser_click", "browser_fill", "browser_key"].contains(tool) {
            _ = try await extensionCall("activate", [session, tab])
            _ = try await evaluate("globalThis.__termishManualBrowsing = false", session: page)
        }
        guard let chrome else { throw BrowserFailure("Agent Chrome disconnected.") }
        switch tool {
        case "browser_close":
            _ = try await chrome.call("Target.closeTarget", ["targetId": tab])
            pageSessions.removeValue(forKey: tab)
            return try BrowserTools.text(["closed": tab])
        case "browser_navigate":
            let url = arguments["url"] as! String
            try BrowserTools.validateURL(url)
            let result = try await chrome.call("Page.navigate", ["url": url], session: page)
            if let error = result["errorText"] as? String { throw BrowserFailure(error) }
            return try BrowserTools.text(["navigating": url])
        case "browser_screenshot":
            let result = try await chrome.call("Page.captureScreenshot", ["format": "png", "captureBeyondViewport": false], session: page)
            guard let data = result["data"] as? String else { throw BrowserFailure("No screenshot returned.") }
            return ["content": [["type": "image", "mimeType": "image/png", "data": data]]]
        case "browser_key":
            let key = arguments["key"] as! String
            let codes = ["Enter": 13, "Tab": 9, "Escape": 27, "Backspace": 8, "ArrowUp": 38, "ArrowDown": 40,
                         "ArrowLeft": 37, "ArrowRight": 39, "Home": 36, "End": 35, "PageUp": 33, "PageDown": 34]
            var params: [String: Any] = ["type": "keyDown", "key": key, "code": key, "windowsVirtualKeyCode": codes[key]!]
            if key == "Enter" { params["text"] = "\r" }
            _ = try await chrome.call("Input.dispatchKeyEvent", params, session: page)
            params["type"] = "keyUp"; params.removeValue(forKey: "text")
            _ = try await chrome.call("Input.dispatchKeyEvent", params, session: page)
            return try BrowserTools.text(["pressed": key])
        case "browser_dialog":
            _ = try await chrome.call("Page.handleJavaScriptDialog", ["accept": arguments["accept"] as! Bool], session: page)
            return try BrowserTools.text(["handled": true])
        default: break
        }
        let context = try await pageContext(page)
        switch tool {
        case "browser_read": return try BrowserTools.text(await evaluate("__termishPage.read()", session: page, context: context))
        case "browser_fill":
            let args = try BrowserJSON.string([arguments["ref"] as! String, arguments["value"] as! String])
            return try BrowserTools.text(await evaluate("__termishPage.fill(...\(args))", session: page, context: context))
        case "browser_click":
            let ref = try BrowserJSON.string(arguments["ref"] as! String)
            let point = try await evaluate("__termishPage.point(\(ref))", session: page, context: context) as? [String: Any]
            guard let x = point?["x"], let y = point?["y"] else { throw BrowserFailure("Element has no clickable position.") }
            for type in ["mouseMoved", "mousePressed", "mouseReleased"] {
                var params: [String: Any] = ["type": type, "x": x, "y": y]
                if type != "mouseMoved" { params["button"] = "left"; params["clickCount"] = 1 }
                _ = try await chrome.call("Input.dispatchMouseEvent", params, session: page)
            }
            return try BrowserTools.text(["clicked": arguments["ref"] as! String])
        case "browser_scroll":
            let direction = arguments["direction"] as! String
            let x = direction == "left" ? -600 : direction == "right" ? 600 : 0
            let y = direction == "up" ? -600 : direction == "down" ? 600 : 0
            _ = try await evaluate("scrollBy({left:\(x),top:\(y),behavior:'instant'});true", session: page, context: context)
            return try BrowserTools.text(["scrolled": direction])
        default: throw BrowserFailure("Unknown browser tool.")
        }
    }

    /// The only operation allowed to activate Chrome is a direct click in Termish.
    public func show(session: String, label: String) async throws {
        await acquire()
        defer { release() }
        if try await tabs(session).isEmpty { _ = try await extensionCall("open", [session, label, "about:blank"]) }
        for tab in try await tabs(session) {
            if let target = tab["id"] as? String {
                let page = try await ownedPage(target, session: session, label: label)
                _ = try await evaluate("globalThis.__termishManualBrowsing = true", session: page)
            }
        }
        _ = try await extensionCall("show", [session])
    }
}
