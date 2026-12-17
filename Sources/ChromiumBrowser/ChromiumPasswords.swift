import AppKit
import NativePasswords
import AgentBrowserCore
import NativeChromium

@MainActor
final class ChromiumPasswords {
    private unowned let engine: ChromiumEngine
    let broker: PasswordBroker
    let panel: PasswordPanelModel
    var prompts: [UUID: () -> Void] = [:]
    private var humanIntent: [UUID: (Date, String)] = [:]
    private var contexts: [UUID: Set<Int>] = [:]
    private var scripts: [UUID: String] = [:]
    private var protectedOrigins: [UUID: String] = [:]
    private var installing = Set<UUID>()
    var enabled: Bool { panel.enabled }
    var enforced: Bool { UserDefaults.standard.bool(forKey: "pfa.native.required.v1") }

    init(engine: ChromiumEngine, broker: PasswordBroker = PasswordBroker()) {
        self.engine = engine
        self.broker = broker; panel = PasswordPanelModel(broker: broker)
        panel.changed = { [weak self] in
            guard let self else { return }
            for id in engine.tabs.keys where engine.hasLiveBrowser(id) || scripts[id] != nil {
                Task { await self.installCapture(id) }
            }
        }
    }
    func gesture(_ id: UUID) {
        guard enabled, let tab = engine.tabs[id], !engine.automating.contains(tab.ownerID), let origin = Self.origin(tab.url) else { return }
        humanIntent[id] = (Date(), origin)
    }
    func agentStarted(_ owner: UUID) {
        for tab in engine.ownedTabs(owner) { humanIntent.removeValue(forKey: tab.id) }
    }
    static func origin(_ text: String) -> String? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host else { return nil }
        let normalizedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let port = url.port.flatMap { ($0 == 443 && scheme == "https") || ($0 == 80 && scheme == "http") ? nil : ":\($0)" } ?? ""
        return scheme + "://" + normalizedHost.lowercased() + port
    }
    private func removeCaptureScript(_ id: UUID) async {
        guard let previous = scripts.removeValue(forKey: id) else { return }
        if engine.hasLiveBrowser(id) {
            _ = try? await engine.command(id, "Page.removeScriptToEvaluateOnNewDocument", ["identifier": previous])
        }
    }

    func installCapture(_ id: UUID) async {
        guard installing.insert(id).inserted else { return }
        defer { installing.remove(id) }
        guard enabled else {
            await removeCaptureScript(id)
            return
        }
        guard let origin = engine.tabs[id].flatMap({ Self.origin($0.url) }) else {
            await removeCaptureScript(id)
            return
        }
        guard engine.hasLiveBrowser(id) else { return }
        do {
            let bootstrap = try await broker.call("bootstrap", ["origin": origin])
            guard enabled, engine.tabs[id].flatMap({ Self.origin($0.url) }) == origin else {
                await removeCaptureScript(id)
                return
            }
            await removeCaptureScript(id)
            guard bootstrap["enabled"] as? Bool == true, let script = bootstrap["script"] as? String else { return }
            _ = try await engine.command(id, "Runtime.enable")
            _ = try await engine.command(id, "Runtime.addBinding", ["name": "__pfaCaptureV1", "executionContextName": "MimpliPFA"])
            let result = try await engine.command(id, "Page.addScriptToEvaluateOnNewDocument", ["source": script, "worldName": "MimpliPFA", "runImmediately": true])
            scripts[id] = result["identifier"] as? String
        } catch {
            await removeCaptureScript(id)
            /* Capture failure never exports page data or credential errors. */
        }
    }
    func event(_ id: UUID, _ message: [String: Any]) {
        let method = message["method"] as? String
        let args = message["params"] as? [String: Any] ?? [:]
        if method == "Runtime.executionContextsCleared" { contexts[id] = []; return }
        if method == "Runtime.executionContextCreated", let context = args["context"] as? [String: Any],
           context["name"] as? String == "MimpliPFA", let number = context["id"] as? Int,
           (context["auxData"] as? [String: Any])?["isDefault"] as? Bool == false { contexts[id, default: []].insert(number); return }
        if method == "Runtime.executionContextDestroyed", let number = args["executionContextId"] as? Int { contexts[id]?.remove(number); return }
        guard method == "Runtime.bindingCalled", args["name"] as? String == "__pfaCaptureV1", enabled,
              let context = args["executionContextId"] as? Int, contexts[id]?.contains(context) == true,
              let tab = engine.tabs[id], !engine.automating.contains(tab.ownerID),
              let intent = humanIntent.removeValue(forKey: id), Date().timeIntervalSince(intent.0) < 1.5,
              let payload = args["payload"] as? String, payload.utf8.count <= 16384,
              let capture = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
              capture["origin"] as? String == intent.1 else { return }
        Task { @MainActor in
            do { _ = try await broker.call("capture", ["capture": capture]); prompts[id]?() }
            catch { /* Pending credentials are never logged, persisted or returned to tools. */ }
        }
    }
    func humanNavigation(_ id: UUID) async {
        if enforced, let tab = engine.tabs[id] {
            _ = try? await broker.call("release", ["owner": tab.ownerID.uuidString, "tab": id.uuidString])
        }
        humanIntent.removeValue(forKey: id)
        protectedOrigins.removeValue(forKey: id)
        engine.setNavigationApproval(nil, for: id)
        mc_restrict_origin(id.uuidString, "")
    }
    func inheritProtection(from parent: UUID, to child: UUID) {
        // An about:blank popup can contain its opener's authenticated content.
        // Carry policy, never the account lease, into every generation of popup.
        protectedOrigins[child] = protectedOrigins[parent]
    }
    func closed(_ id: UUID) {
        humanIntent.removeValue(forKey: id); contexts.removeValue(forKey: id)
        scripts.removeValue(forKey: id); prompts.removeValue(forKey: id)
        protectedOrigins.removeValue(forKey: id)
    }
    private func live(_ tab: ChromiumTab) throws -> ChromiumTab {
        guard engine.ownerSession?(tab.ownerID) == tab.sessionID, let current = engine.tabs[tab.id],
              current.ownerID == tab.ownerID, current.sessionID == tab.sessionID else { throw PasswordBrokerError("Cet onglet n’appartient plus à cette session.") }
        if let origin = protectedOrigins[tab.id], Self.origin(current.url) != origin {
            throw PasswordBrokerError("Cette fenêtre est protégée. Ouvre le site du compte autorisé dans un onglet, puis utilise browser_login.")
        }
        return current
    }
    func args(_ tab: ChromiumTab) throws -> [String: Any] {
        let current = try live(tab)
        return ["owner": current.ownerID.uuidString, "tab": current.id.uuidString, "url": current.url]
    }
    func authorize(_ tab: ChromiumTab, tool: String, target: String = "", value: String = "") async throws -> String {
        let current = try live(tab)
        var args = try args(current); args["tool"] = tool; args["target"] = target; args["value"] = value
        let response = try await broker.call("authorize", args)
        guard Self.origin(try live(tab).url) == Self.origin(current.url) else { throw PasswordBrokerError("La page a changé pendant la validation.") }
        guard let revision = response["revision"] as? String else { throw PasswordBrokerError("Réponse du coffre invalide.") }
        return revision
    }
    func review(_ tab: ChromiumTab, tool: String, target: String, value: String) async throws -> String {
        engine.setReviewPending(true, for: tab.id)
        defer { engine.setReviewPending(false, for: tab.id) }
        return try await authorize(tab, tool: tool, target: target, value: value)
    }
    func check(_ tab: ChromiumTab, revision: String) async throws {
        let current = try live(tab)
        var args = try args(current); args["revision"] = revision
        _ = try await broker.call("check", args)
        guard Self.origin(try live(tab).url) == Self.origin(current.url) else { throw PasswordBrokerError("La page a changé pendant la validation.") }
    }
    func sanitize(_ result: [String: Any], tab: ChromiumTab, revision: String) async throws -> [String: Any] {
        let current = try live(tab)
        var args = try args(current); args["revision"] = revision; args["result"] = result
        let response = try await broker.call("sanitize", args)
        _ = try live(tab)
        guard let result = response["result"] as? [String: Any] else { throw PasswordBrokerError("Réponse du coffre invalide.") }
        return result
    }
    func login(_ tab: ChromiumTab, account: String) async throws -> [String: Any] {
        var args = try args(tab); args["account"] = account
        let response = try await broker.call("login", args)
        guard let script = response["script"] as? String, let origin = response["origin"] as? String,
              let revision = response["revision"] as? String else { throw PasswordBrokerError("Connexion native indisponible.") }
        try await check(tab, revision: revision)
        protectedOrigins[tab.id] = origin
        mc_restrict_origin(tab.id.uuidString, origin)
        do {
            func command(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
                try await check(tab, revision: revision)
                _ = try live(tab)
                return try await engine.command(tab.id, method, params)
            }
            let tree = try await command("Page.getFrameTree")
            guard let frame = ((tree["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String else { throw PasswordBrokerError("Page indisponible.") }
            let context = try await command("Page.createIsolatedWorld", ["frameId": frame, "worldName": "MimpliPFA"])
            guard let number = context["executionContextId"] as? Int else { throw PasswordBrokerError("Page indisponible.") }
            try await check(tab, revision: revision)
            let result = try await command("Runtime.evaluate", ["expression": script, "contextId": number, "returnByValue": true])
            guard (result["result"] as? [String: Any])?["value"] as? String == "credentials_submitted" else { throw PasswordBrokerError("Ce formulaire nécessite une connexion manuelle dans Mimpli.") }
            // No post-submit JS: a modal or navigation may already be pending.
            guard let current = engine.tabs[tab.id], current.ownerID == tab.ownerID, current.sessionID == tab.sessionID else { throw PasswordBrokerError("L’onglet a été fermé.") }
            try await check(current, revision: revision)
            return try BrowserTools.text(["status": "credentials_submitted", "note": "Formulaire envoyé. Relis la page pour vérifier la connexion."])
        } catch {
            // CDP/JS errors can contain source code. Never forward them when a
            // credential script has been evaluated.
            throw PasswordBrokerError("Connexion non confirmée. Vérifie le site dans Mimpli et réessaie.")
        }
    }
}
