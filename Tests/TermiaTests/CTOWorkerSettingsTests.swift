import AgentsCore
import AppKit
import MimpliControlCore
import SpacesModule
import XCTest
@testable import ChatableModule
@testable import Termia

private final class RecordingAgentClient: ChatableAgentRunning, @unchecked Sendable {
    private final class Handle: ChatableTurnHandle, @unchecked Sendable { func cancel() {} }
    private let lock = NSLock()
    private var recorded: [(request: ChatableTurnRequest, onComplete: @Sendable (ChatableTurnOutcome) -> Void)] = []

    var requests: [ChatableTurnRequest] { lock.withLock { recorded.map(\.request) } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        lock.withLock { recorded.append((request, onComplete)) }
        return Handle()
    }

    func complete(_ index: Int, text: String) {
        lock.withLock { recorded[index].onComplete }(.success(ChatableTurnResult(conversationID: "c-\(index)", responseText: text)))
    }
}

final class CTOWorkerSettingsTests: XCTestCase {
    private func options(_ ids: String...) -> [ChatableModelOption] { ids.map { ChatableModelOption(id: $0, label: $0) } }

    private var fullCatalog: [SessionAgent: [ChatableModelOption]] {
        Dictionary(uniqueKeysWithValues: SessionAgent.allCases.map { agent in
            (agent, CTOWorkerProfile.preferred(for: agent).compactMap(\.model).map { ChatableModelOption(id: $0, label: $0) })
        })
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cto-workers-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor private func makeView(_ settings: CTOWorkerSettings = .init(), agent: SessionAgent = .claude) throws -> (ChatableView, RecordingAgentClient) {
        _ = NSApplication.shared
        let root = try makeRoot()
        let client = RecordingAgentClient()
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: agent, mode: .cto, ctoWorkerSettings: settings),
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json")),
            agentClient: client
        )
        return (view, client)
    }

    // MARK: Persistence

    func testSettingsPersistWithTheTabAndOlderTabsKeepTheirBehaviour() throws {
        var settings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        settings.setModel(" gpt-6-luna ", for: .codex)
        settings.setEffort("low", for: .codex)
        settings.setModel("opus", for: .claude)
        settings.setModel("", for: .claude)
        let tab = ChatableTabState(directory: "/tmp/p", agent: .agy, mode: .cto, ctoWorkerSettings: settings)
        let restored = try JSONDecoder().decode(ChatableTabState.self, from: JSONEncoder().encode(tab))
        XCTAssertEqual(restored, tab)
        XCTAssertEqual(restored.ctoWorkerSettings.model(for: .codex), "gpt-6-luna")
        XCTAssertNil(restored.ctoWorkerSettings.model(for: .claude))

        let old = try JSONDecoder().decode(
            ChatableTabState.self,
            from: Data(#"{"id":"\#(UUID().uuidString)","directory":"/tmp/p","agent":"agy","mode":"cto"}"#.utf8)
        )
        XCTAssertEqual(old.ctoWorkerSettings, CTOWorkerSettings())
    }

    // MARK: Resolution

    func testFixedModeAlwaysAppliesTheConfiguredAgentModelAndEffort() {
        for (agent, model, effort) in [(SessionAgent.claude, "sonnet", "high"), (.agy, "gemini-4-neon-high", "medium"), (.codex, "gpt-6.2-sol", "xhigh")] {
            var settings = CTOWorkerSettings(agent: agent)
            func resolve() -> CTOWorkerLaunch {
                settings.resolve(requestedAgent: agent == .claude ? .codex : .claude, requestedModel: "autre", requestedEffort: "low", orchestrator: .agy)
            }
            XCTAssertEqual(resolve(), CTOWorkerLaunch(agent: agent, model: nil, effort: nil), "Unset values mean the agent's default")
            settings.setModel(model, for: agent)
            settings.setEffort(effort, for: agent)
            XCTAssertEqual(resolve(), CTOWorkerLaunch(agent: agent, model: model, effort: effort))
        }
    }

    func testDynamicModeAppliesTheOrchestratorChoicesForEveryAgent() {
        for agent in SessionAgent.allCases {
            var settings = CTOWorkerSettings(agent: agent, isDynamic: true)
            settings.setModel("fixe", for: agent)
            settings.setEffort("max", for: agent)
            for profile in CTOWorkerProfile.preferred(for: agent) {
                XCTAssertEqual(
                    settings.resolve(requestedAgent: nil, requestedModel: profile.model, requestedEffort: profile.effort.uppercased(), orchestrator: .agy),
                    CTOWorkerLaunch(agent: agent, model: profile.model, effort: profile.effort)
                )
            }
            XCTAssertEqual(
                settings.resolve(requestedAgent: nil, requestedModel: " ", requestedEffort: nil, orchestrator: .agy),
                CTOWorkerLaunch(agent: agent, model: nil, effort: nil)
            )
        }
    }

    func testDynamicModeFallsBackToTheAgentDefaultForUnusableValues() {
        let settings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        XCTAssertEqual(
            settings.resolve(requestedAgent: nil, requestedModel: "haiku", requestedEffort: "énorme", orchestrator: .claude),
            CTOWorkerLaunch(agent: .codex, model: nil, effort: nil)
        )
        XCTAssertEqual(
            settings.resolve(requestedAgent: .claude, requestedModel: "opus", requestedEffort: "high", orchestrator: .agy),
            CTOWorkerLaunch(agent: .claude, model: "opus", effort: "high"),
            "An agent the user asked for in the conversation still applies"
        )
        XCTAssertEqual(
            settings.resolve(requestedAgent: nil, requestedModel: "gpt-7-nouveau", requestedEffort: "low", orchestrator: .agy).model,
            "gpt-7-nouveau"
        )
    }

    func testWithoutAChosenAgentTheOrchestratorStaysFree() {
        let settings = CTOWorkerSettings()
        XCTAssertEqual(
            settings.resolve(requestedAgent: .codex, requestedModel: "m", requestedEffort: "low", orchestrator: .agy),
            CTOWorkerLaunch(agent: .codex, model: "m", effort: "low")
        )
        XCTAssertEqual(
            settings.resolve(requestedAgent: nil, requestedModel: nil, requestedEffort: nil, orchestrator: .agy),
            CTOWorkerLaunch(agent: .agy, model: nil, effort: nil)
        )
    }

    // MARK: Profiles

    func testProfilesUseKnownEffortsAndOnlyModelsTheAgentOffers() {
        for agent in SessionAgent.allCases {
            let profiles = CTOWorkerProfile.preferred(for: agent)
            XCTAssertEqual(profiles.map(\.complexity), CTOTaskComplexity.allCases)
            XCTAssertTrue(profiles.allSatisfy { ChatableAgentConfigResolver.defaultEfforts(for: agent).contains($0.effort) })
            XCTAssertEqual(CTOWorkerProfile.available(for: agent, models: fullCatalog[agent]!), profiles)
        }
        let partial = CTOWorkerProfile.available(for: .codex, models: options("gpt-6-luna"))
        XCTAssertEqual(partial.map(\.model), ["gpt-6-luna", nil, nil])
        XCTAssertEqual(partial.map(\.effort), ["low", "medium", "high"])
    }

    func testCodexCatalogListsOnlySelectableModels() throws {
        let cache = Data(#"{"models":[{"slug":"gpt-a","display_name":"GPT A","visibility":"list"},{"slug":"gpt-b","visibility":"hide"}]}"#.utf8)
        XCTAssertEqual(ChatableAgentConfigResolver.parseCodexModelsCache(cache), [ChatableModelOption(id: "gpt-a", label: "GPT A")])
        XCTAssertEqual(ChatableAgentConfigResolver.parseCodexModelsCache(nil), [])

        let home = try makeRoot()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try cache.write(to: home.appendingPathComponent(".codex/models_cache.json"))
        try "model = \"gpt-c\"\n".write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ChatableAgentConfigResolver.loadLocal(for: .codex, home: home).availableModels.map(\.id), ["gpt-c", "gpt-a"])
    }

    // MARK: Orchestrator prompt

    func testDynamicDirectiveGivesTheGridOfTheChosenAgentOnly() throws {
        for agent in SessionAgent.allCases {
            let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(
                CTOWorkerSettings(agent: agent, isDynamic: true), orchestrator: .agy, models: fullCatalog
            ))
            XCTAssertTrue(text.contains("mode dynamique actif"))
            XCTAssertTrue(text.contains("Agent worker sélectionné : `\(agent.rawValue)`"))
            for candidate in SessionAgent.allCases {
                XCTAssertEqual(text.contains("Grille `\(candidate.rawValue)`"), candidate == agent)
            }
            for profile in CTOWorkerProfile.preferred(for: agent) {
                let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("- \(profile.complexity.title) ") })
                XCTAssertTrue(line.contains("\"model\":\"\(profile.model!)\""))
                XCTAssertTrue(line.contains("\"effort\":\"\(profile.effort)\""))
            }
        }
        let free = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(.init(isDynamic: true), orchestrator: .agy, models: [:]))
        XCTAssertTrue(SessionAgent.allCases.allSatisfy { free.contains("Grille `\($0.rawValue)`") })
        XCTAssertFalse(free.contains("\"model\":"), "No model is suggested before the agent's list is known")
    }

    func testFixedDirectiveStatesTheSettingAndDefaultSettingsStaySilent() throws {
        XCTAssertNil(CTOPromptBuilder.workerSettingsDirective(.init(), orchestrator: .agy, models: fullCatalog))
        let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(
            .init(agent: .claude, models: ["claude": "sonnet"]), orchestrator: .agy, models: fullCatalog
        ))
        XCTAssertTrue(text.contains("réglage fixe"))
        XCTAssertTrue(text.contains("Agent : `claude` · modèle : `sonnet` · effort : défaut de l’agent"))
        XCTAssertFalse(text.contains("Grille"))
    }

    func testInstructionsNameNoOtherAgentOnceOneIsChosen() {
        for remote in [false, true] {
            func prompt(_ directive: String?) -> String {
                CTOPromptBuilder.systemInstructions(tabID: UUID(), rootDirectory: "/tmp", projects: [], workers: [], isRemoteSSH: remote, workerDirective: directive)
            }
            XCTAssertTrue(prompt(nil).contains(#""agent":"claude","#))
            XCTAssertFalse(prompt("[Workers]").contains(#""agent":"claude","#))
            XCTAssertTrue(prompt("[Workers]").contains("[Workers]"))
        }
    }

    @MainActor func testChangingSettingsReachesTheOrchestratorOnTheNextTurn() async throws {
        let (view, client) = try makeView()
        view.submit(prompt: "Salut")
        XCTAssertFalse(client.requests[0].prompt.contains("[Workers"))
        client.complete(0, text: "OK")
        try await Task.sleep(nanoseconds: 80_000_000)

        var saved: ChatableTabState?
        view.onStateChanged = { saved = $0 }
        view.setCTOWorkerSettings(.init(agent: .claude, isDynamic: true))
        XCTAssertEqual(saved?.ctoWorkerSettings, .init(agent: .claude, isDynamic: true))
        view.submit(prompt: "Continue")
        XCTAssertTrue(client.requests[1].prompt.contains("[Contexte CTO"))
        XCTAssertTrue(client.requests[1].prompt.contains(#""model":"haiku""#))
        client.complete(1, text: "OK")
        try await Task.sleep(nanoseconds: 80_000_000)

        view.submit(prompt: "Encore")
        XCTAssertFalse(client.requests[2].prompt.contains("[Contexte CTO"))
        XCTAssertTrue(client.requests[2].prompt.contains("mode dynamique actif"))
    }

    // MARK: Spawning

    @MainActor func testSSHActionBlocksFollowTheSettings() async throws {
        let (view, client) = try makeView(.init(agent: .claude, models: ["claude": "sonnet"], efforts: ["claude": "high"]), agent: .agy)
        view.submit(prompt: "Go")
        client.complete(0, text: "```cto-action\n{\"action\":\"spawn\",\"path\":\"app\",\"prompt\":\"Fais\",\"agent\":\"codex\",\"model\":\"x\"}\n```")
        try await Task.sleep(nanoseconds: 80_000_000)
        let worker = try XCTUnwrap(view.ctoListWorkers().first)
        XCTAssertEqual([worker.agent.rawValue, worker.model, worker.effort], ["claude", "sonnet", "high"])
    }

    @MainActor func testSpawnToolFollowsFixedThenDynamicSettings() async throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let suite = "Mimpli.CTOWorkerSettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }
        controller.rail.ctoButton.performClick(nil)
        let tabID = try XCTUnwrap(controller.document.sessions.first?.chatableTabs?.first?.id)
        let view = try XCTUnwrap(controller.chatableViews[tabID])
        let client = RecordingAgentClient()
        view.agentClient = client

        func spawn(_ extra: [String: Any]) async throws -> [String: Any] {
            try await controller.performControl("mimpli_cto_worker_spawn", arguments: extra.merging(
                ["tab_id": tabID.uuidString, "path": "app", "prompt": "Fais"], uniquingKeysWith: { a, _ in a }
            ))
        }

        view.setCTOWorkerSettings(.init(agent: .codex, models: ["codex": "gpt-6.2-sol"], efforts: ["codex": "medium"]))
        let fixed = try await spawn(["agent": "claude", "model": "opus", "effort": "max"])
        XCTAssertEqual([fixed["agent"], fixed["model"], fixed["effort"]] as? [String], ["codex", "gpt-6.2-sol", "medium"])

        view.setCTOWorkerSettings(.init(agent: .claude, isDynamic: true))
        let simple = try await spawn(["model": "haiku", "effort": "low"])
        XCTAssertEqual([simple["agent"], simple["model"], simple["effort"]] as? [String], ["claude", "haiku", "low"])
        let bare = try await spawn([:])
        XCTAssertEqual(bare["agent"] as? String, "claude")
        XCTAssertNil(bare["model"])
        XCTAssertNil(bare["effort"])
        XCTAssertEqual(client.requests.map(\.model), ["gpt-6.2-sol", "haiku", nil])

        let reloaded = try store.load()
        XCTAssertEqual(reloaded.sessions.first?.chatableTabs?.first?.ctoWorkerSettings, .init(agent: .claude, isDynamic: true))
    }

    // MARK: Interface

    @MainActor func testPopoverShowsFixedChoicesOrTheDynamicGrid() throws {
        _ = NSApplication.shared
        let snapshots = Dictionary(uniqueKeysWithValues: SessionAgent.allCases.map { agent in
            (agent, ChatableAgentConfigSnapshot(
                agent: agent, configuredModel: nil, configuredEffort: nil,
                availableModels: fullCatalog[agent]!, availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: agent)
            ))
        })
        let controller = CTOWorkerSettingsPopoverController(settings: .init(), snapshots: snapshots)
        var changes: [CTOWorkerSettings] = []
        controller.onChange = { changes.append($0) }
        _ = controller.view
        func choose(_ value: String, in popup: NSPopUpButton) throws {
            popup.selectItem(at: try XCTUnwrap(popup.itemArray.firstIndex { $0.representedObject as? String == value }))
            popup.sendAction(popup.action, to: popup.target)
        }

        XCTAssertEqual(controller.agentPopup.itemTitles, ["Au choix de CTO", "AGY", "Claude", "Codex"])
        XCTAssertTrue(controller.modelPopup.isHiddenOrHasHiddenAncestor)

        try choose("claude", in: controller.agentPopup)
        XCTAssertFalse(controller.modelPopup.isHiddenOrHasHiddenAncestor)
        try choose("sonnet", in: controller.modelPopup)
        try choose("high", in: controller.effortPopup)
        XCTAssertEqual(changes.last, .init(agent: .claude, models: ["claude": "sonnet"], efforts: ["claude": "high"]))
        try snapshot(controller.view, "fixe")

        controller.dynamicSwitch.state = .on
        controller.dynamicSwitch.sendAction(controller.dynamicSwitch.action, to: controller.dynamicSwitch.target)
        XCTAssertEqual(changes.last?.isDynamic, true)
        XCTAssertEqual(changes.last?.model(for: .claude), "sonnet", "The fixed choice returns when dynamic mode is turned off")
        XCTAssertTrue(controller.modelPopup.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(controller.profileGrid.arrangedSubviews.count, 3)
        try snapshot(controller.view, "dynamique")
        try choose("", in: controller.agentPopup)
        try snapshot(controller.view, "dynamique-libre")
    }

    @MainActor func testWorkersButtonOnlyAppearsInCTOTabs() throws {
        let (view, _) = try makeView()
        XCTAssertFalse(view.workerSettingsButton.isHidden)
        let root = try makeRoot()
        let direct = ChatableView(
            state: ChatableTabState(directory: root.path), connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("t.json")), agentClient: RecordingAgentClient()
        )
        XCTAssertTrue(direct.workerSettingsButton.isHidden)
    }

    /// Writes a PNG when `CTO_SNAPSHOT_DIR` is set, for a visual check without launching the app.
    @MainActor private func snapshot(_ view: NSView, _ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else { return }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        window.contentView = nil
    }
}
