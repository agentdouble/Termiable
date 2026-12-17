import AppKit
import SwiftUI

@MainActor
public final class PasswordPanelModel: ObservableObject {
    public let broker: PasswordBroker
    @Published public private(set) var state: [String: Any] = [:]
    @Published public private(set) var error: String?
    @Published public private(set) var busy = false
    private var generation: UInt64 = 0
    public var changed: (() -> Void)?
    public var enabled: Bool { UserDefaults.standard.bool(forKey: "pfa.native.enabled.v1") }
    public init(broker: PasswordBroker) { self.broker = broker }
    public func refresh() async {
        guard enabled, !busy else { return }
        let token = generation
        do {
            let latest = try await broker.call("state")
            guard token == generation, enabled, !busy else { return }
            state = latest
            error = nil
        } catch {
            guard token == generation, enabled, !busy else { return }
            self.error = error.localizedDescription
        }
    }
    public func connect() async {
        guard !busy else { return }
        generation &+= 1
        busy = true; error = nil
        defer { busy = false }
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.agentdouble.passwordforagents") {
            let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        do {
            state = try await broker.call("connect")
            UserDefaults.standard.set(true, forKey: "pfa.native.enabled.v1")
            UserDefaults.standard.set(true, forKey: "pfa.native.required.v1")
            changed?()
        } catch { self.error = error.localizedDescription }
    }
    public func action(_ action: String, _ arguments: [String: Any] = [:], revision: Bool = true) async {
        guard !busy else { return }
        generation &+= 1
        busy = true; error = nil
        defer { busy = false }
        var args = arguments
        if revision { args["revision"] = state["revision"] }
        do {
            let response = try await broker.call("ui", ["action": action, "arguments": args])
            if response["disconnected"] as? Bool == true {
                UserDefaults.standard.set(false, forKey: "pfa.native.enabled.v1"); state = [:]
            } else { state = response }
            changed?()
        } catch { self.error = error.localizedDescription }
    }
}

public struct PasswordPanel: View {
    @ObservedObject var model: PasswordPanelModel
    let origin: String?
    public init(model: PasswordPanelModel, origin: String?) { self.model = model; self.origin = origin }
    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Password for Agents", systemImage: "key.fill").font(.headline)
                Spacer()
                if model.enabled && !model.state.isEmpty {
                    Button { Task { await model.action("lock", revision: false) } } label: { Image(systemName: "lock") }.help("Verrouiller le coffre")
                }
            }
            if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if !model.enabled || model.state.isEmpty {
                Button("Connecter Password for Agents") { Task { await model.connect() } }.buttonStyle(.borderedProminent)
            } else if model.state["locked"] as? Bool == true {
                Button("Déverrouiller le coffre") { Task { await model.action("unlock", revision: false) } }.buttonStyle(.borderedProminent)
            } else {
                if let review = model.state["review"] as? [String: Any], let id = review["id"] as? String {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Action de l’agent").font(.headline)
                        Text(review["origin"] as? String ?? "").font(.caption).foregroundStyle(.secondary)
                        Text(review["label"] as? String ?? "").lineLimit(4)
                        if let value = review["value"] as? String { Text(value).lineLimit(4) }
                        HStack {
                            Button("Autoriser une fois") { Task { await model.action("review", ["id": id, "allowed": true], revision: false) } }
                            Button("Refuser") { Task { await model.action("review", ["id": id, "allowed": false], revision: false) } }
                        }
                    }
                    Divider()
                }
                if let capture = model.state["capture"] as? [String: Any], let id = capture["id"] as? String {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(capture["isUpdate"] as? Bool == true ? "Mettre à jour ce compte ?" : "Retenir ce compte ?").font(.headline)
                        Text(capture["origin"] as? String ?? "").lineLimit(1)
                        Text(capture["identifier"] as? String ?? "").foregroundStyle(.secondary)
                        HStack {
                            Button("Enregistrer") { Task { await model.action("save-capture", ["id": id]) } }.buttonStyle(.borderedProminent)
                            Button("Ignorer") { Task { await model.action("dismiss-capture", ["id": id]) } }
                        }
                    }
                    Divider()
                }
                let accounts = model.state["accounts"] as? [[String: Any]] ?? []
                if accounts.isEmpty { Text("Connecte-toi à un site pour ajouter un compte.").foregroundStyle(.secondary) }
                else {
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(accounts.indices, id: \.self) { index in
                                let account = accounts[index]
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(account["name"] as? String ?? "").fontWeight(.medium).lineLimit(1)
                                        Text(account["identifier"] as? String ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Toggle("Agents", isOn: Binding(get: { account["allowed"] as? Bool ?? false }, set: { enabled in
                                        Task { await model.action("agent-access", ["id": account["id"] as? String ?? "", "enabled": enabled]) }
                                    })).toggleStyle(.checkbox)
                                    Menu {
                                        Button("Supprimer le compte", role: .destructive) { Task { await model.action("remove-account", ["id": account["id"] as? String ?? ""]) } }
                                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).frame(width: 20)
                                }
                            }
                        }
                    }.frame(height: min(CGFloat(accounts.count) * 48, 220))
                }
                if let origin {
                    Divider()
                    Text(origin).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Toggle("Retenir mes connexions sur ce site", isOn: Binding(get: {
                        (model.state["captureOrigins"] as? [String] ?? []).contains(origin)
                    }, set: { enabled in
                        Task { await model.action("site-access", ["origin": origin, "enabled": enabled]) }
                    })).toggleStyle(.checkbox)
                }
                Button("Déconnecter Mimpli") { Task { await model.action("disconnect") } }.font(.caption)
            }
            if model.busy { ProgressView().controlSize(.small) }
        }
        .padding(16).frame(width: 320).fixedSize(horizontal: false, vertical: true).disabled(model.busy)
        .task {
            await model.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 750_000_000)
                if !Task.isCancelled { await model.refresh() }
            }
        }
    }
}
