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
        engine.passwords.agentStarted(ownerID)
        engine.clearPopupGestures(for: ownerID)
        engine.automating.insert(ownerID)
        defer { engine.automating.remove(ownerID) }
        let passwords = engine.passwords
        func metadata(_ value: Any) async throws -> [String: Any] {
            guard passwords.enforced else { return try BrowserTools.text(value) }
            let safe = try await passwords.broker.call("metadata", ["owner": ownerID.uuidString, "result": ["value": value]])
            guard engine.ownerSession?(ownerID) == session else { throw BrowserFailure("This agent terminal is closed.") }
            return try BrowserTools.text((safe["result"] as? [String: Any])?["value"] ?? [:])
        }
        if tool == "browser_accounts" {
            guard passwords.enforced else { throw BrowserFailure("Connecte Password for Agents avec la clé du navigateur Mimpli.") }
            let result = try await passwords.broker.call("accounts", ["owner": ownerID.uuidString])
            guard engine.ownerSession?(ownerID) == session else { throw BrowserFailure("This agent terminal is closed.") }
            return try BrowserTools.text(["accounts": result["accounts"] ?? []])
        }
        if tool == "browser_tabs" { return try await metadata(engine.ownedTabs(ownerID).map(presentation)) }
        if tool == "browser_open" {
            let tab = try engine.create(owner: ownerID, session: session, url: arguments["url"] as! String)
            try await engine.open(tab.id)
            return try await metadata(presentation(engine.tabs[tab.id] ?? tab))
        }
        guard let id = (arguments["tab"] as? String).flatMap(UUID.init(uuidString:)),
              let tab = engine.tabs[id], tab.ownerID == ownerID, tab.sessionID == session else {
            throw BrowserFailure("This tab does not belong to this agent, or it has been closed. Use browser_tabs.")
        }
        if tool == "browser_close" {
            if passwords.enforced { Task { _ = try? await passwords.broker.call("release", ["owner": ownerID.uuidString, "tab": id.uuidString]) } }
            engine.close(id)
            return try BrowserTools.text(["closed": id.uuidString])
        }
        if tool == "browser_login" {
            guard passwords.enforced else { throw BrowserFailure("Connecte Password for Agents avec la clé du navigateur Mimpli.") }
            try await engine.open(id)
            return try await passwords.login(tab, account: arguments["account"] as! String)
        }
        if let dialog = engine.dialogs[id], tool != "browser_dialog" && tool != "browser_close" {
            let notice = try BrowserTools.text(["dialog": dialog, "next": "Use browser_dialog to accept or dismiss this dialog."])
            if passwords.enforced {
                let rev = try await passwords.authorize(tab, tool: "browser_read")
                return try await passwords.sanitize(notice, tab: tab, revision: rev)
            }
            return notice
        }
        var checkedArguments = arguments
        var revision: String?
        var navigationForUser: String?
        if passwords.enforced {
            // Preflight establishes that an active account lease covers this
            // origin, before any page content or target can be inspected.
            let first = try await passwords.broker.call("authorize", passwords.args(tab).merging(["tool": "browser_read", "target": "", "value": ""]) { _, new in new })
            if first["protected"] as? Bool == true && ["browser_click", "browser_fill"].contains(tool) {
                let target = try await BrowserPageAutomation.target(ref: arguments["ref"] as! String) { [engine] method, params in
                    guard engine.ownerSession?(ownerID) == session, engine.tabs[id]?.ownerID == ownerID else { throw BrowserFailure("This session is closed.") }
                    return try await engine.command(id, method, params)
                }
                checkedArguments["expected"] = target["fingerprint"]
                revision = try await passwords.review(tab, tool: tool, target: target["label"] as? String ?? "", value: arguments["value"] as? String ?? "")
            } else { revision = try await passwords.authorize(tab, tool: tool) }
            if first["protected"] as? Bool == true, tool == "browser_navigate",
               ChromiumPasswords.origin(arguments["url"] as! String) != ChromiumPasswords.origin(tab.url) {
                let destination = arguments["url"] as! String
                try BrowserTools.validateURL(destination)
                guard ChromiumPasswords.origin(destination) != nil else { throw BrowserFailure("Ouvre cette destination manuellement dans l’onglet Mimpli.") }
                navigationForUser = destination
            }
        }
        func safe(_ result: [String: Any]) async throws -> [String: Any] {
            var result = result
            if let destination = engine.blockedNavigations[id], let origin = ChromiumPasswords.origin(destination) {
                var content = result["content"] as? [[String: Any]] ?? []
                let notice = try BrowserTools.text(["status": "navigation_approval_required", "origin": origin,
                    "next": "L’utilisateur doit ouvrir cet onglet Mimpli et choisir « Ouvrir ce site ». Ne relance pas la connexion."])
                content += notice["content"] as? [[String: Any]] ?? []
                result["content"] = content
            }
            guard let revision else { return result }
            guard engine.ownerSession?(ownerID) == session, let current = engine.tabs[id], current.ownerID == ownerID, current.sessionID == session else { throw BrowserFailure("This tab is closed.") }
            // Binary screenshots are only admitted on unprotected origins. They
            // cannot pass through a textual redactor, so recheck policy afterwards.
            if tool == "browser_screenshot" { try await passwords.check(current, revision: revision); return result }
            return try await passwords.sanitize(result, tab: current, revision: revision)
        }
        if let destination = navigationForUser {
            engine.setNavigationApproval(destination, for: id)
            return try await safe(["content": []])
        }
        if let dialog = engine.dialogs[id], tool != "browser_dialog" && tool != "browser_close" {
            return try await safe(BrowserTools.text(["dialog": dialog, "next": "Use browser_dialog to accept or dismiss this dialog."]))
        }
        switch tool {
        case "browser_dialog":
            guard engine.dialogs[id] != nil else { throw BrowserFailure("This page has no JavaScript dialog open.") }
            engine.resolveDialog(id, accept: arguments["accept"] as! Bool)
            return try await safe(BrowserTools.text(["handled": true]))
        case "browser_navigate":
            let url = arguments["url"] as! String
            try BrowserTools.validateURL(url)
            if let revision { try await passwords.check(tab, revision: revision) }
            let result = try await engine.command(id, "Page.navigate", ["url": url])
            if let error = result["errorText"] as? String { throw BrowserFailure(error) }
            return try await safe(BrowserTools.text(["navigating": url]))
        default:
            _ = try await engine.command(id, "Emulation.setFocusEmulationEnabled", ["enabled": true])
            let result = try await BrowserPageAutomation.perform(tool, arguments: checkedArguments) { [engine] method, params in
                guard engine.ownerSession?(ownerID) == session, engine.tabs[id]?.ownerID == ownerID else {
                    throw BrowserFailure("This browser session is no longer authorized.")
                }
                if let revision, let current = engine.tabs[id] { try await passwords.check(current, revision: revision) }
                return try await engine.command(id, method, params)
            }
            if let dialog = engine.dialogs[id] {
                return try await safe(BrowserTools.text(["dialog": dialog, "pending_action": tool, "next": "Use browser_dialog to accept or dismiss this dialog."]))
            }
            return try await safe(result)
        }
    }
    private func presentation(_ tab: ChromiumTab) -> [String: Any] {
        ["id": tab.id.uuidString, "tabId": tab.id.uuidString, "session_id": tab.sessionID.uuidString,
         "owner_id": tab.ownerID.uuidString, "url": tab.url, "title": tab.title, "embedded": true]
    }
}
