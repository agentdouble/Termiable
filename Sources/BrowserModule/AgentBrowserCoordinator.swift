import AppUI
import AppKit
import AgentBrowserCore
import ChromiumBrowser

/// App-owned lifecycle. The native broker and Chrome are started only when needed;
/// profiles are private to each installed channel, never the user's normal Chrome.
public final class AgentBrowserCoordinator {
    public static let shared = AgentBrowserCoordinator()
    public static let changed = Notification.Name("MimpliAgentBrowserChanged")
    private let root: URL
    private var service: BrowserService?
    private var sessions: [UUID: String] = [:]
    private var embeddedPanes = Set<UUID>()

    public init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.agentdouble.termish.dev")
            .appendingPathComponent("AgentBrowser")
    }

    public static var helper: URL? {
        guard let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("MimpliBrowser"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    private func configuration(_ id: UUID) -> URL { root.appendingPathComponent("Sessions/\(id.uuidString).json") }
    private func agyWorkspace(_ id: UUID) -> URL { BrowserAgentLaunch.agyWorkspaceDirectory(for: configuration(id).path) }
    private func piExtension(_ id: UUID) -> URL { BrowserAgentLaunch.piExtensionFile(for: configuration(id).path) }

    public func configure(enabled: Bool) throws {
        if !enabled {
            service?.stop(); service = nil
            for id in sessions.keys {
                try? FileManager.default.removeItem(at: configuration(id))
                try? FileManager.default.removeItem(at: agyWorkspace(id))
                try? FileManager.default.removeItem(at: piExtension(id))
            }
        } else if service == nil {
            guard Self.helper != nil else { throw BrowserFailure("The browser helper is missing. Reinstall Mimpli.") }
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Sessions"), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            let created: BrowserService
            if ChromiumEngine.available {
                let backend = MainActor.assumeIsolated { ChromiumAgentBackend(engine: .shared) }
                created = try BrowserService(profile: root.appendingPathComponent("Chrome"), handler: { [weak self] owner, _, tool, arguments in
                    let route = await MainActor.run { [weak self] in
                        guard let self, let id = UUID(uuidString: owner) else { return (false, false) }
                        return (sessions[id] != nil, embeddedPanes.contains(id))
                    }
                    guard route.0 else { throw BrowserFailure("This browser session is no longer authorized.") }
                    guard route.1 else { return nil }
                    return try await backend.perform(owner: owner, tool: tool, arguments: arguments)
                })
            } else {
                guard BrowserController.chromeInstalled else { throw BrowserFailure("Installez Google Chrome pour utiliser le navigateur de l’agent.") }
                created = try BrowserService(profile: root.appendingPathComponent("Chrome"))
            }
            do {
                for (id, label) in sessions { try created.register(session: id.uuidString, label: label).write(to: configuration(id)) }
                service = created
            } catch { created.stop(); throw error }
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    public func environment(session id: UUID, label: String, workspace: UUID? = nil) throws -> [String: String] {
        if workspace != nil { embeddedPanes.insert(id) }
        sessions[id] = label
        if let service { try service.register(session: id.uuidString, label: label).write(to: configuration(id)) }
        return ["TERMISH_BROWSER_CONFIG": configuration(id).path]
    }

    public func revoke(_ id: UUID) {
        embeddedPanes.remove(id)
        sessions.removeValue(forKey: id); service?.revoke(session: id.uuidString)
        try? FileManager.default.removeItem(at: configuration(id))
        try? FileManager.default.removeItem(at: agyWorkspace(id))
        try? FileManager.default.removeItem(at: piExtension(id))
    }

    public func show(_ id: UUID, in window: NSWindow?) {
        guard let service else { return }
        let label = sessions[id] ?? "Agent"
        Task {
            do { try await service.controller.show(session: id.uuidString, label: label) }
            catch {
                await MainActor.run {
                    let alert = NSAlert(); alert.messageText = "Le navigateur de l’agent n’a pas pu être ouvert"
                    alert.informativeText = error.localizedDescription
                    if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
                }
            }
        }
    }

    public func stop() { service?.stop(); service = nil }
}

extension ChromiumPageView: DockFocusablePane {}
