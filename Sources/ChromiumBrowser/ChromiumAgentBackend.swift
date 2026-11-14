import Foundation
import AgentBrowserCore

/// Access remains scoped to the pane capability issued by Mimpli's Unix socket service.
@MainActor
public final class ChromiumAgentBackend {
    private let engine: ChromiumEngine
    private var busy = Set<String>()
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    public init(engine: ChromiumEngine) { self.engine = engine }
    private func acquire(_ owner: String) async {
        if busy.insert(owner).inserted { return }
        await withCheckedContinuation { waiters[owner, default: []].append($0) }
    }
    private func release(_ owner: String) {
        if waiters[owner]?.isEmpty != false { busy.remove(owner); waiters.removeValue(forKey: owner) }
        else { waiters[owner]?.removeFirst().resume() }
    }
    public func perform(owner: String, tool: String, arguments: [String: Any]) async throws -> [String: Any] {
        await acquire(owner)
        defer { release(owner) }
        try BrowserTools.validate(tool: tool, arguments: arguments)
        guard let ownerID = UUID(uuidString: owner), let session = engine.ownerSession?(ownerID) else {
            throw BrowserFailure("This agent terminal is closed. Start a new agent session in Mimpli.")
        }
        engine.automating.insert(ownerID)
        defer { engine.automating.remove(ownerID) }
        if tool == "browser_tabs" { return try BrowserTools.text(engine.ownedTabs(ownerID).map(presentation)) }
        if tool == "browser_open" {
            let tab = try engine.create(owner: ownerID, session: session, url: arguments["url"] as! String)
            try await engine.open(tab.id)
            return try BrowserTools.text(presentation(engine.tabs[tab.id] ?? tab))
        }
        guard let id = (arguments["tab"] as? String).flatMap(UUID.init(uuidString:)),
              let tab = engine.tabs[id], tab.ownerID == ownerID, tab.sessionID == session else {
            throw BrowserFailure("This tab does not belong to this agent, or it has been closed. Use browser_tabs.")
        }
        if let dialog = engine.dialogs[id], tool != "browser_dialog" && tool != "browser_close" {
            return try BrowserTools.text(["dialog": dialog, "next": "Use browser_dialog to accept or dismiss this dialog."])
        }
        switch tool {
        case "browser_close": engine.close(id); return try BrowserTools.text(["closed": id.uuidString])
        case "browser_dialog":
            guard engine.dialogs[id] != nil else { throw BrowserFailure("This page has no JavaScript dialog open.") }
            engine.resolveDialog(id, accept: arguments["accept"] as! Bool)
            return try BrowserTools.text(["handled": true])
        case "browser_navigate":
            let url = arguments["url"] as! String
            try BrowserTools.validateURL(url)
            let result = try await engine.command(id, "Page.navigate", ["url": url])
            if let error = result["errorText"] as? String { throw BrowserFailure(error) }
            return try BrowserTools.text(["navigating": url])
        default:
            _ = try await engine.command(id, "Emulation.setFocusEmulationEnabled", ["enabled": true])
            let result = try await BrowserPageAutomation.perform(tool, arguments: arguments) { [engine] method, params in
                guard engine.ownerSession?(ownerID) == session, engine.tabs[id]?.ownerID == ownerID else {
                    throw BrowserFailure("This browser session is no longer authorized.")
                }
                return try await engine.command(id, method, params)
            }
            if let dialog = engine.dialogs[id] {
                return try BrowserTools.text(["dialog": dialog, "pending_action": tool, "next": "Use browser_dialog to accept or dismiss this dialog."])
            }
            return result
        }
    }
    private func presentation(_ tab: ChromiumTab) -> [String: Any] {
        ["id": tab.id.uuidString, "tabId": tab.id.uuidString, "session_id": tab.sessionID.uuidString,
         "owner_id": tab.ownerID.uuidString, "url": tab.url, "title": tab.title, "embedded": true]
    }
}
