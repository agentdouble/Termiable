#if DEBUG
import AppKit
import Foundation
import Darwin
import AgentBrowserCore
@testable import NativePasswords
@testable import ChromiumBrowser

// Disposable fixture only: not copied to Mimpli.app. The injected broker talks
// only to a MemoryVault test process. Production has no socket override.
try MainActor.assumeIsolated {
let socketPath = CommandLine.arguments[1]
let fixtureURL = CommandLine.arguments[2]
let report = CommandLine.arguments[3]
let app = ChromiumEngine.application()
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 390, height: 844), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
window.title = "Mimpli Passwords Fixture"
let engine = ChromiumEngine()
let broker = PasswordBroker { try FixtureSocket.call(socketPath, $0) }
engine.passwords = ChromiumPasswords(engine: engine, broker: broker)
UserDefaults.standard.set(true, forKey: "pfa.native.enabled.v1")
UserDefaults.standard.set(true, forKey: "pfa.native.required.v1")
let owner = UUID(), other = UUID(), session = UUID()
engine.ownerSession = { $0 == owner || $0 == other ? session : nil }
var selectedTabs: [UUID] = []
engine.onShow = { selectedTabs.append($0) }
engine.attach(to: window.contentView!)
let tab = try engine.create(owner: owner, session: session, url: fixtureURL + "/login")
let page = engine.view(for: tab)
page.frame = window.contentView!.bounds; page.autoresizingMask = [.width, .height]
window.contentView!.addSubview(page)
window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
Task { @MainActor in
    var checks: [String] = []
    func require(_ valid: Bool, _ label: String) throws {
        guard valid else { throw PasswordBrokerError(label) }; checks.append(label)
    }
    func text(_ response: [String: Any]) throws -> String {
        guard let text = (response["content"] as? [[String: Any]])?.first?["text"] as? String else { throw PasswordBrokerError("Missing text") }
        return text
    }
    do {
        _ = try await broker.call("connect")
        try await engine.open(tab.id)
        for _ in 0..<100 {
            if engine.loading[tab.id]?.0 == false { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let backend = ChromiumAgentBackend(engine: engine)
        func perform(_ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            try await backend.perform(owner: owner.uuidString, tool: tool, arguments: args)
        }
        do { _ = try await backend.perform(owner: other.uuidString, tool: "browser_login", arguments: ["tab": tab.id.uuidString, "account": "forged"]); throw PasswordBrokerError("Foreign tab admitted") }
        catch { try require(error.localizedDescription.contains("belong"), "foreign-tab-denied") }
        do { _ = try await perform("browser_read", ["tab": tab.id.uuidString]); throw PasswordBrokerError("Unleased read admitted") }
        catch { try require(error.localizedDescription.contains("browser_login"), "unleased-read-denied") }
        let accounts = try JSONSerialization.jsonObject(with: Data(text(await perform("browser_accounts")).utf8)) as! [String: Any]
        let account = (accounts["accounts"] as! [[String: Any]])[0]["ref"] as! String
        let logged = try await perform("browser_login", ["tab": tab.id.uuidString, "account": account])
        try require(try text(logged).contains("credentials_submitted"), "native-login-submitted")
        var output = ""
        for _ in 0..<50 {
            output = (try? await text(perform("browser_read", ["tab": tab.id.uuidString]))) ?? ""
            if output.contains("Session ouverte") { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try require(output.contains("Session ouverte"), "site-session-confirmed")
        try require(!output.contains("fake-native-user") && !output.contains("fake-native-password"), "echoed-credentials-redacted")
        do { _ = try await perform("browser_screenshot", ["tab": tab.id.uuidString]); throw PasswordBrokerError("Protected screenshot admitted") }
        catch { try require(error.localizedDescription.contains("interface native"), "protected-image-denied") }
        func page(_ response: [String: Any]) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(text(response).utf8)) as! [String: Any]
        }
        @MainActor func approvePending() async throws {
            for _ in 0..<100 {
                let state = try await broker.call("state")
                if let review = state["review"] as? [String: Any] {
                    try require(engine.pendingReviews.contains(tab.id) && engine.needsAttention(tab.id), "review-marked-in-background")
                    try require(selectedTabs.isEmpty, "review-keeps-selection")
                    _ = try await broker.call("ui", ["action": "review", "arguments": ["id": review["id"]!, "allowed": true]])
                    return
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw PasswordBrokerError("Review did not arrive")
        }
        var read = try page(await perform("browser_read", ["tab": tab.id.uuidString]))
        let input = (read["elements"] as! [[String: Any]]).first { $0["tag"] as? String == "input" }!["ref"] as! String
        let filling = Task { try await perform("browser_fill", ["tab": tab.id.uuidString, "ref": input, "value": "Native note"]) }
        try await approvePending(); _ = try await filling.value
        try require(!engine.needsAttention(tab.id), "review-clears-after-decision")
        checks.append("native-fill-approved")
        read = try page(await perform("browser_read", ["tab": tab.id.uuidString]))
        let button = (read["elements"] as! [[String: Any]]).first { $0["tag"] as? String == "button" }!["ref"] as! String
        let staleClick = Task { try await perform("browser_click", ["tab": tab.id.uuidString, "ref": button]) }
        for _ in 0..<100 {
            if try await broker.call("state")["review"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = try await engine.command(tab.id, "Runtime.evaluate", ["expression": "document.querySelector('button').textContent='Changed target';true"])
        try await approvePending()
        do { _ = try await staleClick.value; throw PasswordBrokerError("Changed target admitted") }
        catch { try require(error.localizedDescription.contains("changed"), "changed-target-denied") }
        read = try page(await perform("browser_read", ["tab": tab.id.uuidString]))
        let newButton = (read["elements"] as! [[String: Any]]).first { $0["tag"] as? String == "button" }!["ref"] as! String
        let click = Task { try await perform("browser_click", ["tab": tab.id.uuidString, "ref": newButton]) }
        try await approvePending(); _ = try await click.value
        let applied = try text(await perform("browser_read", ["tab": tab.id.uuidString]))
        try require(applied.contains("Applied: Native note"), "native-click-approved")
        _ = try? await engine.command(tab.id, "Page.navigate", ["url": "https://example.invalid/"])
        try await Task.sleep(nanoseconds: 300_000_000)
        try require(ChromiumPasswords.origin(engine.tabs[tab.id]!.url) == ChromiumPasswords.origin(fixtureURL), "cross-origin-navigation-blocked")
        try require(engine.blockedNavigations[tab.id] == "https://example.invalid/", "blocked-destination-retained-for-human")
        try require(engine.needsAttention(tab.id) && selectedTabs.isEmpty, "blocked-redirect-keeps-selection")
        let blocked = try await perform("browser_read", ["tab": tab.id.uuidString])
        let notices = blocked["content"] as? [[String: Any]] ?? []
        try require(notices.contains { ($0["text"] as? String)?.contains("navigation_approval_required") == true }, "blocked-navigation-explained-to-agent")
        let handoff = try await perform("browser_navigate", ["tab": tab.id.uuidString, "url": "https://example.invalid/account?code=fake-callback-token"])
        let handoffText = try text(handoff)
        try require(handoffText.contains("navigation_approval_required") && !handoffText.contains("fake-callback-token"), "agent-navigation-awaits-human-without-leaking-callback")
        try require(engine.needsAttention(tab.id) && selectedTabs.isEmpty, "agent-navigation-keeps-selection")
        checks += try await PopupChecks.run(engine: engine, backend: backend, parent: tab, origin: fixtureURL)
        // Enable manual capture, then leave an unsaved fake form for the UI check.
        var state = try await broker.call("state")
        _ = try await broker.call("ui", ["action": "site-access", "arguments": ["origin": fixtureURL, "enabled": true, "revision": state["revision"]!]])
        try await engine.navigate(tab.id, to: fixtureURL + "/login")
        for _ in 0..<50 {
            if engine.loading[tab.id]?.0 == false { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        await engine.passwords.installCapture(tab.id)
        _ = try await engine.command(tab.id, "Runtime.evaluate", ["expression": "document.querySelector('input[name=username]').value='fake-new-user';document.querySelector('input[type=password]').value='fake-new-password';true"])
        // Untrusted page script cannot submit a capture even with native intent.
        engine.passwords.gesture(tab.id)
        _ = try await engine.command(tab.id, "Runtime.evaluate", ["expression": "document.querySelector('form').addEventListener('submit',e=>e.preventDefault(),{once:true});document.querySelector('button').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));true"])
        try await Task.sleep(nanoseconds: 200_000_000)
        state = try await broker.call("state")
        try require(state["capture"] == nil, "page-script-capture-denied")
        _ = try await broker.call("ui", ["action": "lock", "arguments": [:]])
        do { _ = try await perform("browser_read", ["tab": tab.id.uuidString]); throw PasswordBrokerError("Locked read admitted") }
        catch { try require(error.localizedDescription.contains("Déverrouille"), "locked-read-denied") }
        _ = try await broker.call("ui", ["action": "unlock", "arguments": [:]])
        if CommandLine.arguments.contains("--navigation-preview") {
            _ = try await engine.command(tab.id, "Page.navigate", ["url": fixtureURL + "/popup-redirect"])
            for _ in 0..<50 {
                if engine.blockedNavigations[tab.id] != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try require(engine.blockedNavigations[tab.id] != nil, "native-navigation-preview-ready")
        }
        // Real AppKit mouse/key intent and capture are exercised by the visible
        // disposable window, never by approving a real account.
        let data = try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks, "tab": tab.id.uuidString], options: .prettyPrinted)
        try data.write(to: URL(fileURLWithPath: report))
    } catch {
        let data = try! JSONSerialization.data(withJSONObject: ["ok": false, "checks": checks, "error": error.localizedDescription], options: .prettyPrinted)
        try? data.write(to: URL(fileURLWithPath: report))
    }
}
app.run()
}

private enum FixtureSocket {
    static func call(_ path: String, _ payload: [String: Any]) throws -> [String: Any] {
        precondition(path.hasPrefix("/tmp/pfa-native-fixture-"))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(fd) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0), one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw PasswordBrokerError("Fixture path") }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { throw PasswordBrokerError("Fixture unavailable") }
        var request = try JSONSerialization.data(withJSONObject: payload); request.append(10)
        try request.withUnsafeBytes { data in
            var offset = 0
            while offset < data.count {
                let count = send(fd, data.baseAddress!.advanced(by: offset), data.count-offset, MSG_NOSIGNAL)
                guard count > 0 else { throw PasswordBrokerError("Fixture send") }; offset += count
            }
        }
        var response = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while response.count < 131072 {
            let count = read(fd, &buffer, min(8192, 131072-response.count))
            guard count > 0 else { throw PasswordBrokerError("Fixture timeout") }
            response.append(contentsOf: buffer.prefix(count))
            if let end = response.firstIndex(of: 10) { return try JSONSerialization.jsonObject(with: response[..<end]) as! [String: Any] }
        }
        throw PasswordBrokerError("Fixture size")
    }
}
#else
fatalError("The MemoryVault integration fixture is debug-only and is never bundled.")
#endif
