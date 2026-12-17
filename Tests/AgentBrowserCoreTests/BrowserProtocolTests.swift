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

    func testAgyLaunchGeneratesPerSessionMCPWorkspaceAndPreservesSubcommands() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionConfig = root.appendingPathComponent("Sessions/11111111-1111-4111-8111-111111111111.json").path

        let launched = try BrowserAgentLaunch.arguments(
            provider: "agy",
            helper: "/Applications/Termiable.app/Contents/MacOS/MimpliBrowser",
            configuration: sessionConfig,
            original: ["--resume", "abc"],
            agyConfig: [
                "chrome-devtools": ["command": "npx", "args": ["-y", "chrome-devtools-mcp@latest"]],
                "supabase": ["url": "https://mcp.supabase.com/mcp"],
            ]
        )
        XCTAssertEqual(launched.prefix(1), ["--add-dir"])
        XCTAssertEqual(Array(launched.suffix(2)), ["--resume", "abc"])
        let workspaceDir = URL(fileURLWithPath: launched[1])
        XCTAssertEqual(workspaceDir.deletingLastPathComponent().lastPathComponent, "Agy")
        let mcpConfigURL = workspaceDir.appendingPathComponent(".agents/mcp_config.json")
        let data = try Data(contentsOf: mcpConfigURL)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(parsed["mcpServers"] as? [String: Any])
        let mimpli = try XCTUnwrap(servers["mimpli_browser"] as? [String: Any])
        XCTAssertEqual(mimpli["command"] as? String, "/Applications/Termiable.app/Contents/MacOS/MimpliBrowser")
        XCTAssertEqual(mimpli["args"] as? [String], ["mcp", "--config", sessionConfig])
        let disabledChrome = try XCTUnwrap(servers["chrome-devtools"] as? [String: Any])
        XCTAssertEqual(disabledChrome["disabled"] as? Bool, true)
        XCTAssertNil(servers["supabase"])

        // Subcommands and help flags pass through without injecting --add-dir.
        for passthrough in [["models"], ["usage", "--json"], ["mcp", "list"], ["--help"], ["-h"]] {
            let result = try BrowserAgentLaunch.arguments(
                provider: "agy",
                helper: "/helper",
                configuration: sessionConfig,
                original: passthrough
            )
            XCTAssertEqual(result, passthrough)
        }
    }

    func testPiLaunchGeneratesPerSessionMCPExtensionAndPreservesSubcommands() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionConfig = root.appendingPathComponent("Sessions/22222222-2222-4222-8222-222222222222.json").path

        let launched = try BrowserAgentLaunch.arguments(
            provider: "pi",
            helper: "/Applications/Termiable.app/Contents/MacOS/MimpliBrowser",
            configuration: sessionConfig,
            original: ["--continue"]
        )
        XCTAssertEqual(launched.prefix(1), ["-e"])
        XCTAssertEqual(launched.last, "--continue")

        let extensionFile = URL(fileURLWithPath: launched[1])
        XCTAssertEqual(extensionFile.deletingLastPathComponent().lastPathComponent, "Pi")
        XCTAssertEqual(extensionFile.pathExtension, "mjs")
        let source = try String(contentsOf: extensionFile, encoding: .utf8)
        XCTAssertTrue(source.contains(#"pi.registerMcpServer("mimpli_browser""#))
        XCTAssertTrue(source.contains("/Applications/Termiable.app/Contents/MacOS/MimpliBrowser"))
        XCTAssertTrue(source.contains(sessionConfig))
        XCTAssertTrue(source.contains(#""exposure":"direct""#))

        for passthrough in [["mcp", "list"], ["install", "foo"], ["update"], ["auth", "login"], ["--help"], ["-h"], ["--version"], ["--no-mcp"], ["--list-models"]] {
            let result = try BrowserAgentLaunch.arguments(
                provider: "pi",
                helper: "/helper",
                configuration: sessionConfig,
                original: passthrough
            )
            XCTAssertEqual(result, passthrough)
        }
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

    func testBrowserServiceInitCleansUpDirectoryWhenSocketFails() throws {
        let tmp = URL(fileURLWithPath: "/tmp")
        let prefix = "termish-browser-\(getuid())-"
        let before = Set((try FileManager.default.contentsOfDirectory(atPath: tmp.path)).filter { $0.hasPrefix(prefix) })

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try BrowserService(profile: root, socketFactory: { -1 })) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }

        let after = Set((try FileManager.default.contentsOfDirectory(atPath: tmp.path)).filter { $0.hasPrefix(prefix) })
        XCTAssertEqual(after.subtracting(before), [], "Temporary directory must be removed when socket() fails.")
    }

    func testBrowserServiceBoundsConcurrentConnectionsAndRecoversSlots() throws {
        actor HandlerGate {
            private var entered = 0
            private var released = false
            private var continuations: [CheckedContinuation<Void, Never>] = []
            private let targetCount: Int
            private let onTargetReached: @Sendable () -> Void

            init(targetCount: Int, onTargetReached: @escaping @Sendable () -> Void) {
                self.targetCount = targetCount
                self.onTargetReached = onTargetReached
            }

            func enterAndWait() async {
                entered += 1
                if entered == targetCount {
                    onTargetReached()
                }
                if released { return }
                await withCheckedContinuation { continuation in
                    continuations.append(continuation)
                }
            }

            func releaseAll() {
                released = true
                let pending = continuations
                continuations.removeAll()
                for continuation in pending {
                    continuation.resume()
                }
            }
        }

        let twoInFlight = expectation(description: "Two concurrent handlers entered")
        let gate = HandlerGate(targetCount: 2) {
            twoInFlight.fulfill()
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = try BrowserService(profile: root, maxConcurrentConnections: 2) { _, _, tool, _ in
            if tool == "browser_tabs" {
                await gate.enterAndWait()
                return try BrowserTools.text("ok")
            }
            if tool == "browser_fail" {
                throw BrowserFailure("boom")
            }
            return try BrowserTools.text("done")
        }
        defer { service.stop() }
        let access = service.register(session: "s1", label: "Agent 1")

        let resultsLock = NSLock()
        var inFlightResults: [[String: Any]] = []
        let group = DispatchGroup()
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if let response = try? BrowserClient.call(access: access, tool: "browser_tabs", arguments: [:]) {
                    resultsLock.lock()
                    inFlightResults.append(response)
                    resultsLock.unlock()
                }
            }
        }

        wait(for: [twoInFlight], timeout: 5.0)
        XCTAssertEqual(service.activeConnectionCount, 2)

        let rejected = try BrowserClient.call(access: access, tool: "browser_tabs", arguments: [:])
        XCTAssertEqual(rejected["isError"] as? Bool, true)
        let rejectedText = ((rejected["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(rejectedText.contains("Too many concurrent browser connections."))

        Task { await gate.releaseAll() }
        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success)
        XCTAssertEqual(inFlightResults.count, 2)
        for response in inFlightResults {
            XCTAssertNil(response["isError"])
        }

        let deadline = Date().addingTimeInterval(2.0)
        while service.activeConnectionCount > 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(service.activeConnectionCount, 0)

        let failed = try BrowserClient.call(access: access, tool: "browser_fail", arguments: [:])
        XCTAssertEqual(failed["isError"] as? Bool, true)

        let recovered = try BrowserClient.call(access: access, tool: "browser_ping", arguments: [:])
        XCTAssertNil(recovered["isError"])
    }

    func testBrowserResourcesCachesScriptsAndHandlesMissingDirectorySafely() throws {
        let page1 = BrowserResources.pageScript
        let page2 = BrowserResources.pageScript
        let cursor1 = BrowserResources.cursorScript
        let cursor2 = BrowserResources.cursorScript
        let popup1 = BrowserResources.popupScript
        let popup2 = BrowserResources.popupScript

        XCTAssertFalse(page1.isEmpty)
        XCTAssertFalse(cursor1.isEmpty)
        XCTAssertFalse(popup1.isEmpty)
        XCTAssertEqual(page1, page2)
        XCTAssertEqual(cursor1, cursor2)
        XCTAssertEqual(popup1, popup2)
        XCTAssertEqual(BrowserResources.cache.loadCount(for: "page.js"), 1)
        XCTAssertEqual(BrowserResources.cache.loadCount(for: "cursor.js"), 1)
        XCTAssertEqual(BrowserResources.cache.loadCount(for: "popups.js"), 1)
        XCTAssertEqual(BrowserResources.extensionDirectory.lastPathComponent, "ChromeExtension")

        var readCount = 0
        let countingCache = BrowserResourceCache(
            directoryProvider: { URL(fileURLWithPath: "/tmp/fake-resources") },
            reader: { url in
                readCount += 1
                return "loaded:\(url.lastPathComponent):\(readCount)"
            }
        )
        XCTAssertEqual(countingCache.script(named: "page.js"), "loaded:page.js:1")
        XCTAssertEqual(countingCache.script(named: "page.js"), "loaded:page.js:1")
        XCTAssertEqual(countingCache.script(named: "page.js"), "loaded:page.js:1")
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(countingCache.loadCount(for: "page.js"), 1)

        var nilReadCount = 0
        let nilCache = BrowserResourceCache(
            directoryProvider: { nil },
            reader: { _ in
                nilReadCount += 1
                return "unexpected"
            }
        )
        XCTAssertEqual(nilCache.script(named: "page.js"), "")
        XCTAssertEqual(nilCache.script(named: "cursor.js"), "")
        XCTAssertEqual(nilCache.script(named: "popups.js"), "")
        XCTAssertEqual(nilReadCount, 0)
        XCTAssertEqual(nilCache.extensionDirectory.lastPathComponent, "ChromeExtension")

        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let missingFileCache = BrowserResourceCache(directoryProvider: { emptyDir })
        XCTAssertEqual(missingFileCache.script(named: "missing.js"), "")
        XCTAssertEqual(missingFileCache.script(named: "missing.js"), "")
        XCTAssertEqual(missingFileCache.loadCount(for: "missing.js"), 1)
    }

    func testStandaloneBrowserControllerRejectsPasswordToolsWithoutCrashing() async throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-browser-ctrl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: profile) }
        let controller = BrowserController(profile: profile, headless: true)

        do {
            _ = try await controller.perform(session: "s1", label: "S1", tool: "browser_accounts", arguments: [:])
            XCTFail("browser_accounts should fail cleanly on standalone Chrome backend")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Password for Agents"))
        }

        do {
            _ = try await controller.perform(session: "s1", label: "S1", tool: "browser_login", arguments: ["tab": "t1", "account": "a1"])
            XCTFail("browser_login should fail cleanly on standalone Chrome backend")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Password for Agents"))
        }

        // Verify page.js includes hidden-tab frame fallback and shadow DOM piercing, and popups.js uses bubble phase.
        XCTAssertTrue(BrowserResources.pageScript.contains("document.hidden"))
        XCTAssertTrue(BrowserResources.pageScript.contains("deepElementFromPoint"))
        XCTAssertTrue(BrowserResources.popupScript.contains("}, false);"))
    }
}
