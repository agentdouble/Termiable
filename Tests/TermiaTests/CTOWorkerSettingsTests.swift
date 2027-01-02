import AgentsCore
import AppKit
import AppUI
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
    private func snapshot(_ agent: SessionAgent, _ models: [ChatableModelOption], known: Bool = true) -> ChatableAgentConfigSnapshot {
        ChatableAgentConfigSnapshot(
            agent: agent, configuredModel: nil, configuredEffort: nil, availableModels: models,
            availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: agent), hasModelCatalog: known
        )
    }

    private var fullCatalog: [SessionAgent: ChatableAgentConfigSnapshot] {
        Dictionary(uniqueKeysWithValues: SessionAgent.allCases.map { agent in
            // Two levels can share a model: a real catalog lists it once.
            var seen = Set<String>()
            let models = CTOWorkerProfile.preferred(for: agent).compactMap(\.model).filter { seen.insert($0).inserted }
            return (agent, snapshot(agent, models.map { ChatableModelOption(id: $0, label: $0) }))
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
        view.inspectAgentAvailability = { _ in [] }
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
                    settings.resolve(requestedAgent: nil, requestedModel: profile.model, requestedEffort: profile.effort?.uppercased(), orchestrator: .agy),
                    CTOWorkerLaunch(agent: agent, model: profile.model, effort: profile.effort)
                )
            }
            let standard = CTOWorkerProfile.preferred(for: agent)[1]
            XCTAssertEqual(
                settings.resolve(requestedAgent: nil, requestedModel: " ", requestedEffort: nil, orchestrator: .agy, snapshots: fullCatalog),
                CTOWorkerLaunch(agent: agent, model: standard.model, effort: standard.effort), "Nothing asked for: the Standard level applies"
            )
        }
    }

    func testDynamicModeFallsBackToTheAgentDefaultForUnusableValues() {
        let settings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        func resolve(_ agent: SessionAgent?, _ model: String?, _ effort: String?) -> CTOWorkerLaunch {
            settings.resolve(requestedAgent: agent, requestedModel: model, requestedEffort: effort, orchestrator: .claude, snapshots: fullCatalog)
        }
        let mixedUp = resolve(.codex, "haiku", "énorme")
        XCTAssertEqual([mixedUp.agent.rawValue, mixedUp.model, mixedUp.effort], ["codex", nil, nil])
        XCTAssertEqual(mixedUp.notice, "Le modèle haiku n’est pas disponible chez Codex : modèle par défaut appliqué. L’effort énorme n’est pas accepté.")
        XCTAssertEqual(resolve(.claude, "opus", "high"), CTOWorkerLaunch(agent: .claude, model: "opus", effort: "high"),
                       "An agent the user asked for in the conversation still applies")
        XCTAssertEqual(resolve(.claude, "claude-opus-5-6", "max"), CTOWorkerLaunch(agent: .claude, model: "claude-opus-5-6", effort: "max"),
                       "Claude takes full identifiers beyond its listed aliases")
        XCTAssertNotNil(resolve(nil, "gpt-7-nouveau", "low").notice)
        XCTAssertEqual(settings.resolve(requestedAgent: nil, requestedModel: "gpt-7-nouveau", requestedEffort: "low", orchestrator: .agy).model,
                       "gpt-7-nouveau", "Nothing is refused before the list is known")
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
            XCTAssertTrue(profiles.allSatisfy { ChatableAgentConfigResolver.defaultEfforts(for: agent).contains($0.effort!) })
            XCTAssertEqual(CTOWorkerSettings(agent: agent).profiles(orchestrator: .agy, snapshots: fullCatalog), profiles)
        }
        let partial = CTOWorkerSettings().profiles(orchestrator: .codex, snapshots: [.codex: snapshot(.codex, [.init(id: "gpt-6-luna", label: "Luna")])])
        XCTAssertEqual(partial.map(\.model), ["gpt-6-luna", nil, nil, nil])
        XCTAssertEqual(partial.map(\.effort), ["low", "medium", "high", "max"])
        XCTAssertEqual(partial.map(\.unavailableModel), [nil, "gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.3-astra"])
    }

    func testCodexCatalogListsOnlySelectableModels() throws {
        let cache = Data(#"{"models":[{"slug":"gpt-a","display_name":"GPT A","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"ultra"}]},{"slug":"gpt-b","visibility":"hide"}]}"#.utf8)
        XCTAssertEqual(ChatableAgentConfigResolver.parseCodexModelsCache(cache), [ChatableModelOption(id: "gpt-a", label: "GPT A", efforts: ["low", "ultra"])])
        XCTAssertEqual(ChatableAgentConfigResolver.parseCodexModelsCache(nil), [])

        let home = try makeRoot()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try cache.write(to: home.appendingPathComponent(".codex/models_cache.json"))
        try "model = \"gpt-c\"\n".write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ChatableAgentConfigResolver.loadLocal(for: .codex, home: home).availableModels.map(\.id), ["gpt-a"], "A configured model the account no longer offers cannot be chosen")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".codex/models_cache.json"))
        let fallbackSnapshot = ChatableAgentConfigResolver.loadLocal(for: .codex, home: home)
        XCTAssertFalse(fallbackSnapshot.hasModelCatalog)
        XCTAssertEqual(fallbackSnapshot.availableModels.first?.id, "gpt-c")
        XCTAssertTrue(fallbackSnapshot.availableModels.contains { $0.id == "gpt-6.1-terra" && $0.label == "GPT-6.1 Terra" })
        XCTAssertEqual(
            fallbackSnapshot.option("gpt-6.1-terra")?.efforts,
            ["low", "medium", "high", "xhigh", "max", "ultra"]
        )
    }

    // MARK: Orchestrator prompt

    func testDynamicDirectiveGivesAgentModelAndEffortForEachLevel() throws {
        var settings = CTOWorkerSettings(agent: .claude, isDynamic: true)
        settings.setProfile(agent: .agy, model: "gemini-4-neon-low", effort: nil, for: .simple, orchestrator: .codex, snapshots: fullCatalog)
        let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(settings, orchestrator: .codex, snapshots: fullCatalog))
        XCTAssertTrue(text.contains("mode dynamique actif"))
        let lines = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(lines.map { String($0.split(separator: ":", maxSplits: 1)[1]) }, [
            #" `"agent":"agy"`, `"model":"gemini-4-neon-low"`, `"effort":"low"`"#,
            #" `"agent":"claude"`, `"model":"sonnet"`, `"effort":"medium"`"#,
            #" `"agent":"claude"`, `"model":"opus"`, `"effort":"high"`"#,
            #" `"agent":"claude"`, `"model":"opus"`, `"effort":"max"`"#,
        ])
        XCTAssertFalse(text.contains("ne passe `agent` que si"))
        XCTAssertTrue(text.contains("sa demande passe avant cette grille"))

        let unknown = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(.init(isDynamic: true), orchestrator: .agy, snapshots: [:]))
        XCTAssertEqual(unknown.components(separatedBy: #""agent":"agy""#).count, 5, "One line per level")
        XCTAssertFalse(unknown.contains("\"model\":"), "No model is suggested before the agent's list is known")
    }

    func testFixedDirectiveStatesTheSettingAndDefaultSettingsStaySilent() throws {
        XCTAssertNil(CTOPromptBuilder.workerSettingsDirective(.init(), orchestrator: .agy, snapshots: fullCatalog))
        let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(
            .init(agent: .claude, models: ["claude": "sonnet"]), orchestrator: .agy, snapshots: fullCatalog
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
        controller.newTerminal()
        controller.newChatableTab(directory: root.path, mode: .cto)
        let tabID = try XCTUnwrap(controller.document.sessions.first?.chatableTabs?.first?.id)
        let view = try XCTUnwrap(controller.chatableViews[tabID])
        let client = RecordingAgentClient()
        view.agentClient = client

        func spawn(_ extra: [String: Any]) async throws -> [String: Any] {
            try await controller.performControl("mimpli_cto_worker_spawn", arguments: extra.merging(
                ["tab_id": tabID.uuidString, "path": "app", "prompt": "Fais"], uniquingKeysWith: { a, _ in a }
            ))
        }

        view.inspectAgentAvailability = { _ in [] }
        for snapshot in fullCatalog.values { view.applyConfigSnapshot(snapshot) }
        view.setCTOWorkerSettings(.init(agent: .codex, models: ["codex": "gpt-6.2-sol"], efforts: ["codex": "medium"]))
        let fixed = try await spawn(["agent": "claude", "model": "opus", "effort": "max"])
        XCTAssertEqual([fixed["agent"], fixed["model"], fixed["effort"]] as? [String], ["codex", "gpt-6.2-sol", "medium"])

        view.setCTOWorkerSettings(.init(agent: .claude, isDynamic: true))
        let simple = try await spawn(["model": "haiku", "effort": "low"])
        XCTAssertEqual([simple["agent"], simple["model"], simple["effort"]] as? [String], ["claude", "haiku", "low"])
        let bare = try await spawn([:])
        XCTAssertEqual([bare["agent"], bare["model"], bare["effort"]] as? [String], ["claude", "sonnet", "medium"])
        let deduced = try await spawn(["model": "gpt-6-luna", "effort": "low"])
        XCTAssertEqual([deduced["agent"], deduced["model"], deduced["effort"]] as? [String], ["codex", "gpt-6-luna", "low"])
        XCTAssertNil(deduced["notice"])
        let mismatch = try await spawn(["agent": "claude", "model": "gpt-6-luna"])
        XCTAssertEqual(mismatch["notice"] as? String, "Le modèle gpt-6-luna n’est pas disponible chez Claude : modèle par défaut appliqué.")
        XCTAssertEqual(client.requests.map(\.agent), [.codex, .claude, .claude, .codex, .claude])
        XCTAssertEqual(client.requests.map(\.model), ["gpt-6.2-sol", "haiku", "sonnet", "gpt-6-luna", nil])

        let reloaded = try store.load()
        XCTAssertEqual(reloaded.sessions.first?.chatableTabs?.first?.ctoWorkerSettings, .init(agent: .claude, isDynamic: true))
    }

    // MARK: Interface

    @MainActor func testWorkerSectionShowsFixedChoicesOrTheDynamicGrid() throws {
        _ = NSApplication.shared
        let controller = CTOWorkerSettingsController(settings: .init(), orchestrator: .agy, snapshots: fullCatalog)
        var changes: [CTOWorkerSettings] = []
        controller.onChange = { changes.append($0) }
        _ = controller.view
        XCTAssertEqual(controller.agentPopup.itemTitles, ["Au choix de CTO", "AGY", "Claude", "Codex", "OpenCode", "Pi"])
        XCTAssertTrue(controller.modelPopup.isHiddenOrHasHiddenAncestor)

        try choose("claude", in: controller.agentPopup)
        XCTAssertFalse(controller.modelPopup.isHiddenOrHasHiddenAncestor)
        try choose("sonnet", in: controller.modelPopup)
        try choose("high", in: controller.effortPopup)
        XCTAssertEqual(changes.last, .init(agent: .claude, models: ["claude": "sonnet"], efforts: ["claude": "high"]))

        controller.dynamicSwitch.state = .on
        controller.dynamicSwitch.sendAction(controller.dynamicSwitch.action, to: controller.dynamicSwitch.target)
        XCTAssertEqual(changes.last?.isDynamic, true)
        XCTAssertEqual(changes.last?.model(for: .claude), "sonnet", "The fixed choice returns when dynamic mode is turned off")
        XCTAssertTrue(controller.modelPopup.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(controller.agentPopup.isHiddenOrHasHiddenAncestor, "The models of the grid say which agent runs")
        XCTAssertEqual(rows(controller).map { $0.modelPopup.selectedItem?.title }, ["haiku", "sonnet", "opus", "opus"], "The grid starts from the chosen agent")

        controller.dynamicSwitch.state = .off
        controller.dynamicSwitch.sendAction(controller.dynamicSwitch.action, to: controller.dynamicSwitch.target)
        try choose("codex", in: controller.agentPopup)
        controller.dynamicSwitch.state = .on
        controller.dynamicSwitch.sendAction(controller.dynamicSwitch.action, to: controller.dynamicSwitch.target)
        XCTAssertEqual(rows(controller).map { $0.modelPopup.selectedItem?.title }, ["haiku", "sonnet", "opus", "opus"], "The fixed agent no longer moves the grid")
    }

    @MainActor func testEveryLevelOffersTheModelsOfAllUsableAgentsByAgent() throws {
        _ = NSApplication.shared
        var snapshots = fullCatalog
        let controller = CTOWorkerSettingsController(settings: .init(agent: .claude, isDynamic: true), orchestrator: .claude, snapshots: snapshots)
        _ = controller.view
        let items = try XCTUnwrap(rows(controller).first).modelPopup.itemArray
        XCTAssertEqual(items.filter { $0.representedObject == nil }.map(\.title), ["AGY", "Claude", "Codex"])
        XCTAssertEqual(items.count, 14, "Claude also offers to type an identifier")

        try choose("agy/gemini-4-neon-low", in: rows(controller)[0].modelPopup)
        try choose("codex/gpt-6.3-astra", in: rows(controller)[1].modelPopup)
        XCTAssertEqual(controller.settings.profiles(orchestrator: .claude, snapshots: snapshots).map(\.agent), [.agy, .codex, .claude, .claude])
        XCTAssertEqual(rows(controller)[1].effortPopup.selectedItem?.title, "Medium", "A compatible effort is kept")

        snapshots[.agy]?.isAvailable = false
        controller.update(snapshots: snapshots, orchestrator: .claude)
        XCTAssertEqual(rows(controller)[0].notice.stringValue, "AGY n’est pas disponible.")
        XCTAssertEqual(rows(controller)[0].modelPopup.selectedItem?.representedObject as? String, "claude/haiku")
        XCTAssertFalse(rows(controller)[0].modelPopup.itemTitles.contains("AGY"))
        XCTAssertEqual(controller.settings.grid?["simple"]?.agent, .agy, "The choice returns with its agent")
    }

    // MARK: Custom grid

    private var agyCatalog: ChatableAgentConfigSnapshot {
        snapshot(.agy, ChatableAgentConfigResolver.parseAgyModelsOutput(
            "gemini-4-neon-low\tNeon (Low)\ngemini-4-neon-medium\tNeon (Medium)\ngemini-4-neon-high\tNeon (High)\ngemini-4-neon-xhigh\tNeon (XHigh)\norchestrator\tOrchestrator\n"
        ))
    }

    private var codexCatalog: ChatableAgentConfigSnapshot {
        snapshot(.codex, [
            .init(id: "gpt-6-luna", label: "Luna", efforts: ["low", "medium", "high"]),
            .init(id: "gpt-6-astra", label: "Astra", efforts: ["low", "high", "ultra"]),
        ])
    }

    @MainActor private func rows(_ controller: CTOWorkerSettingsController) -> [CTOWorkerProfileRow] {
        controller.profileGrid.arrangedSubviews.compactMap { $0 as? CTOWorkerProfileRow }
    }

    @MainActor private func choose(_ value: String, in popup: NSPopUpButton) throws {
        popup.selectItem(at: try XCTUnwrap(popup.itemArray.firstIndex { $0.representedObject as? String == value }))
        popup.sendAction(popup.action, to: popup.target)
    }

    private var mixedCatalog: [SessionAgent: ChatableAgentConfigSnapshot] {
        [.agy: agyCatalog, .codex: codexCatalog, .claude: fullCatalog[.claude]!]
    }

    private func decode(_ json: String) throws -> CTOWorkerSettings {
        try JSONDecoder().decode(CTOWorkerSettings.self, from: Data(json.utf8))
    }

    func testMixedGridPersists() throws {
        var settings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        settings.setProfile(agent: .agy, model: "orchestrator", effort: "low", for: .simple, orchestrator: .claude, snapshots: mixedCatalog)
        settings.setProfile(agent: .claude, model: "opus", effort: "max", for: .complex, orchestrator: .claude, snapshots: mixedCatalog)
        let restored = try JSONDecoder().decode(CTOWorkerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)
        XCTAssertEqual(restored.grid, [
            "simple": .init(agent: .agy, model: "orchestrator", effort: nil), "complex": .init(agent: .claude, model: "opus", effort: "max"),
        ])
        XCTAssertEqual(restored.profiles(orchestrator: .claude, snapshots: fullCatalog)[1], CTOWorkerProfile.preferred(for: .codex)[1])
    }

    func testTheSingleGridStartsAsTheOneOfTheSelectedAgent() throws {
        // Written before the grid could be changed.
        let earlier = try decode(#"{"agent":"claude","isDynamic":true,"models":{"claude":"sonnet"},"efforts":{"claude":"high"}}"#)
        XCTAssertEqual(earlier.model(for: .claude), "sonnet")
        XCTAssertEqual(earlier.profiles(orchestrator: .agy, snapshots: fullCatalog), CTOWorkerProfile.preferred(for: .claude))

        // Written when each agent had its own grid.
        let former = #""profiles":{"codex":{"complex":{"model":"gpt-6-astra","effort":"ultra"}},"claude":{"simple":{"model":"sonnet","effort":"low"}}}"#
        var codex = try decode(#"{"agent":"codex","isDynamic":true,\#(former)}"#)
        let started = codex.profiles(orchestrator: .claude, snapshots: mixedCatalog)
        XCTAssertEqual(started.map(\.agent), [.codex, .codex, .codex, .codex])
        XCTAssertEqual([started[2].model, started[2].effort], ["gpt-6-astra", "ultra"])
        XCTAssertEqual([started[3].model, started[3].effort], ["gpt-6-astra", "ultra"], "Maximal is never weaker than Complex")
        XCTAssertEqual(codex.gridAgent, .codex)

        // Changing one level keeps the others, and the former grids stay in the file.
        codex.setProfile(agent: .agy, model: "gemini-4-neon-low", effort: nil, for: .simple, orchestrator: .claude, snapshots: mixedCatalog)
        let saved = try JSONDecoder().decode(CTOWorkerSettings.self, from: JSONEncoder().encode(codex))
        let changed = saved.profiles(orchestrator: .claude, snapshots: mixedCatalog)
        XCTAssertEqual(changed.map(\.agent), [.agy, .codex, .codex, .codex])
        XCTAssertEqual(changed[2], started[2])
        XCTAssertEqual(saved.profiles["claude"], ["simple": .init(model: "sonnet", effort: "low")])

        // « Au choix de CTO »: the orchestrator's agent, the one used when none was passed.
        let free = try decode(#"{"isDynamic":true,\#(former)}"#)
        XCTAssertEqual(free.profiles(orchestrator: .claude, snapshots: fullCatalog)[0], .init(complexity: .simple, agent: .claude, model: "sonnet", effort: "low"))
        XCTAssertEqual(free.profiles(orchestrator: .codex, snapshots: mixedCatalog)[2].model, "gpt-6-astra")
    }

    func testAGridSavedWithThreeLevelsGetsACoherentMaximalLevel() throws {
        func maximal(_ json: String, _ snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) throws -> CTOWorkerProfile {
            let profiles = try decode(json).profiles(orchestrator: .agy, snapshots: snapshots)
            XCTAssertEqual(profiles.map(\.complexity), [.simple, .standard, .complex, .maximal])
            return try XCTUnwrap(profiles.last)
        }
        // Nothing changed: the strongest default of the grid's agent.
        for agent in SessionAgent.allCases {
            let untouched = try maximal(#"{"agent":"\#(agent.rawValue)","isDynamic":true,"gridAgent":"\#(agent.rawValue)","grid":{}}"#, fullCatalog)
            XCTAssertEqual(untouched, CTOWorkerProfile.preferred(for: agent, .maximal))
        }
        // Complex changed: same agent and model, at least at the Maximal effort.
        let raised = try maximal(#"{"isDynamic":true,"gridAgent":"claude","grid":{"complex":{"agent":"claude","model":"sonnet","effort":"high"}}}"#, fullCatalog)
        XCTAssertEqual(raised, .init(complexity: .maximal, agent: .claude, model: "sonnet", effort: "max"))
        let other = try maximal(#"{"isDynamic":true,"gridAgent":"claude","grid":{"complex":{"agent":"codex","model":"gpt-6-astra","effort":"ultra"}}}"#, mixedCatalog)
        XCTAssertEqual(other, .init(complexity: .maximal, agent: .codex, model: "gpt-6-astra", effort: "ultra"))
        // A model without the Maximal effort takes the strongest one it offers.
        let strongest = try maximal(#"{"isDynamic":true,"gridAgent":"claude","grid":{"complex":{"agent":"codex","model":"gpt-6-astra","effort":"high"}}}"#, mixedCatalog)
        XCTAssertEqual(strongest.effort, "ultra")
        // AGY carries the effort in the model name.
        let agy = try maximal(#"{"isDynamic":true,"gridAgent":"claude","grid":{"complex":{"agent":"agy","model":"gemini-4-neon-xhigh","effort":"xhigh"}}}"#, mixedCatalog)
        XCTAssertEqual(agy, .init(complexity: .maximal, agent: .agy, model: "gemini-4-neon-xhigh", effort: "xhigh"))
    }

    func testTheMaximalLevelCanBeSetApartFromTheComplexOne() throws {
        var settings = CTOWorkerSettings(agent: .claude, isDynamic: true)
        func set(_ model: String, _ effort: String, _ level: CTOTaskComplexity) {
            settings.setProfile(agent: .claude, model: model, effort: effort, for: level, orchestrator: .claude, snapshots: fullCatalog)
        }
        func maximal() -> [String?] {
            let profile = settings.profiles(orchestrator: .claude, snapshots: fullCatalog)[3]
            return [profile.model, profile.effort]
        }
        set("sonnet", "high", .complex)
        XCTAssertEqual(maximal(), ["sonnet", "max"])

        // The usual default stays available while Complex was changed.
        set("opus", "max", .maximal)
        XCTAssertEqual(maximal(), ["opus", "max"])
        let restored = try JSONDecoder().decode(CTOWorkerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)

        // Choosing what it would be anyway records nothing: it follows Complex again.
        set("sonnet", "max", .maximal)
        XCTAssertNil(settings.grid?["maximal"])
        set("haiku", "low", .complex)
        XCTAssertEqual(maximal(), ["haiku", "max"])
    }

    func testDirectiveLaunchAndResumeKnowTheMaximalLevel() throws {
        let settings = CTOWorkerSettings(agent: .agy, isDynamic: true)
        let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(settings, orchestrator: .agy, snapshots: fullCatalog))
        let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("- Maximal (réservé aux tâches critiques") })
        XCTAssertTrue(line.contains(#""agent":"agy"`, `"model":"gemini-4-neon-xhigh"`, `"effort":"xhigh""#))

        XCTAssertEqual(
            settings.resolve(requestedAgent: nil, requestedModel: "gemini-4-neon-xhigh", requestedEffort: nil, orchestrator: .claude, snapshots: fullCatalog),
            CTOWorkerLaunch(agent: .agy, model: "gemini-4-neon-xhigh", effort: "xhigh")
        )
        XCTAssertEqual(
            settings.resolveResume(
                currentAgent: .agy, currentModel: "gemini-4-neon-xhigh", currentEffort: "xhigh", isResumable: true,
                requestedAgent: nil, requestedModel: nil, requestedEffort: nil, orchestrator: .agy, snapshots: fullCatalog
            ),
            CTOWorkerLaunch(agent: .agy, model: "gemini-4-neon-xhigh", effort: "xhigh"), "The Maximal model is part of the grid"
        )
    }

    func testEffortAlwaysMatchesTheModel() {
        var settings = CTOWorkerSettings(isDynamic: true)
        func set(_ agent: SessionAgent, _ model: String, _ effort: String, _ level: CTOTaskComplexity) {
            settings.setProfile(agent: agent, model: model, effort: effort, for: level, orchestrator: .agy, snapshots: mixedCatalog)
        }
        set(.agy, "gemini-4-neon-xhigh", "low", .simple)
        set(.codex, "gpt-6-astra", "medium", .standard)
        set(.agy, "orchestrator", "high", .complex)
        XCTAssertEqual(settings.profiles(orchestrator: .agy, snapshots: mixedCatalog).map(\.effort), ["xhigh", "ultra", nil, nil],
                       "Astra accepts neither the asked nor the default effort")

        func launch(_ model: String, _ effort: String, _ agent: SessionAgent) -> CTOWorkerLaunch {
            settings.resolve(requestedAgent: agent, requestedModel: model, requestedEffort: effort, orchestrator: .agy, snapshots: mixedCatalog)
        }
        XCTAssertEqual(launch("gpt-6-astra", "low", .codex).effort, "low")
        XCTAssertNil(launch("gpt-6-luna", "ultra", .codex).effort)
        XCTAssertEqual(launch("gpt-6-luna", "ultra", .codex).notice, "L’effort ultra n’est pas accepté par gpt-6-luna.")
        XCTAssertEqual(launch("gemini-4-neon-low", "xhigh", .agy), .init(agent: .agy, model: "gemini-4-neon-low", effort: nil), "The model already carries its effort")
        XCTAssertNil(launch("orchestrator", "low", .agy).effort)
    }

    func testTheAgentLeftOutIsTheOneOfferingTheModel() {
        var settings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        var catalog = mixedCatalog
        func launch(_ model: String, _ effort: String? = nil, _ orchestrator: SessionAgent = .codex) -> CTOWorkerLaunch {
            settings.resolve(requestedAgent: nil, requestedModel: model, requestedEffort: effort, orchestrator: orchestrator, snapshots: catalog)
        }
        XCTAssertEqual(launch("OPUS", "high"), .init(agent: .claude, model: "opus", effort: "high"))
        XCTAssertEqual(launch("gemini-4-neon-high").agent, .agy)
        XCTAssertEqual(launch("claude-opus-5-6").agent, .claude, "Recognised by its name")

        // The same identifier at two agents.
        let shared = ChatableModelOption(id: "partage", label: "Partagé")
        catalog[.agy] = snapshot(.agy, [shared])
        catalog[.claude] = snapshot(.claude, [shared])
        let ambiguous = launch("partage")
        XCTAssertEqual(ambiguous.agent, .codex)
        XCTAssertEqual(ambiguous.notice?.contains("plusieurs agents"), true)
        settings.setProfile(agent: .claude, model: "partage", effort: "low", for: .simple, orchestrator: .codex, snapshots: catalog)
        XCTAssertEqual(launch("partage"), .init(agent: .claude, model: "partage", effort: "low"), "The grid settles it, with its effort")

        // Without dynamic mode, « Au choix de CTO » gets the same help.
        settings = CTOWorkerSettings()
        XCTAssertEqual(launch("partage", nil, .agy).agent, .agy, "The default agent wins when it has the model")
        XCTAssertEqual(launch("gpt-6-luna", "low", .claude), .init(agent: .codex, model: "gpt-6-luna", effort: "low"))
    }

    func testAnUnavailableAgentIsReplacedVisibly() {
        var catalog = mixedCatalog
        catalog[.codex]?.isAvailable = false
        let dynamic = CTOWorkerSettings(agent: .codex, isDynamic: true)
        let levels = dynamic.profiles(orchestrator: .claude, snapshots: catalog)
        XCTAssertEqual(levels.map(\.agent), [.claude, .claude, .claude, .claude])
        XCTAssertEqual(levels.map(\.notice), Array(repeating: "Codex n’est pas disponible.", count: 4))
        let asked = dynamic.resolve(requestedAgent: .codex, requestedModel: "gpt-6-luna", requestedEffort: "low", orchestrator: .claude, snapshots: catalog)
        XCTAssertEqual(asked, .init(agent: .claude, model: "sonnet", effort: "medium", notice: "Codex n’est pas disponible : Claude le remplace."))
        let fixed = CTOWorkerSettings(agent: .codex, models: ["codex": "gpt-6-luna"])
            .resolve(requestedAgent: nil, requestedModel: nil, requestedEffort: nil, orchestrator: .agy, snapshots: catalog)
        XCTAssertEqual(fixed, .init(agent: .agy, model: nil, effort: nil, notice: "Codex n’est pas disponible : AGY le remplace."))
    }

    func testSignedOutOrMissingAgentsAreRecognised() {
        let output = Data(#"{"claude":[1,"{\n  \"loggedIn\": false\n}"],"codex":null,"agy":[1,"network unreachable"]}"#.utf8)
        XCTAssertEqual(ChatableAgentAvailability.parseRemote(output), [.claude, .codex])
        XCTAssertEqual(ChatableAgentAvailability.parseRemote(Data()), [], "In doubt, an agent stays usable")
        XCTAssertTrue(ChatableAgentAvailability.saysSignedOut(.codex, output: "Not logged in", status: 1))
        XCTAssertFalse(ChatableAgentAvailability.saysSignedOut(.codex, output: "Logged in using ChatGPT", status: 0))
        XCTAssertFalse(ChatableAgentAvailability.saysSignedOut(.claude, output: #"{"loggedIn": true}"#, status: 0))
        XCTAssertTrue(ChatableAgentAvailability.saysSignedOut(.agy, output: "Please sign in first", status: 1))
    }

    func testDefaultValuesLeaveNothingRecordedAndResetRestoresTheStartingGrid() {
        var settings = CTOWorkerSettings(agent: .claude, isDynamic: true)
        settings.setProfile(agent: .codex, model: "gpt-6-luna", effort: "low", for: .simple, orchestrator: .agy, snapshots: fullCatalog)
        XCTAssertTrue(settings.hasCustomGrid(orchestrator: .agy))
        settings.setProfile(agent: .claude, model: "haiku", effort: "low", for: .simple, orchestrator: .agy, snapshots: fullCatalog)
        XCTAssertFalse(settings.hasCustomGrid(orchestrator: .agy))
        settings.setProfile(agent: .codex, model: "gpt-6-luna", effort: "low", for: .simple, orchestrator: .agy, snapshots: fullCatalog)
        settings.resetGrid(orchestrator: .agy)
        XCTAssertEqual(settings.profiles(orchestrator: .agy, snapshots: fullCatalog), CTOWorkerProfile.preferred(for: .claude))
    }

    func testUnavailableModelFallsBackToTheDefaultAndReturnsLater() {
        let settings = CTOWorkerSettings(agent: .claude, isDynamic: true, profiles: ["claude": ["simple": .init(model: "ancien", effort: "max")]])
        func first(_ snapshot: ChatableAgentConfigSnapshot?) -> CTOWorkerProfile {
            settings.profiles(orchestrator: .agy, snapshots: snapshot.map { [.claude: $0] } ?? [:])[0]
        }
        XCTAssertEqual(first(fullCatalog[.claude]), .init(complexity: .simple, agent: .claude, model: "haiku", effort: "low", unavailableModel: "ancien"))
        let trusted = CTOWorkerProfile(complexity: .simple, agent: .claude, model: "ancien", effort: "max")
        XCTAssertEqual(first(nil), trusted, "Nothing is declared missing before the list is known")
        XCTAssertEqual(first(snapshot(.claude, [], known: false)), trusted)
        XCTAssertEqual(first(snapshot(.claude, [.init(id: "ancien", label: "Ancien")])), trusted)
    }

    func testAConfiguredModelThatIsGoneIsNotUsedAsDefault() {
        let codex = ChatableAgentConfigSnapshot(
            agent: .codex, configuredModel: "gpt-6.1-terra", configuredEffort: nil, availableModels: codexCatalog.availableModels, availableEfforts: ["low"]
        )
        let levels = CTOWorkerSettings(agent: .codex, isDynamic: true).profiles(orchestrator: .agy, snapshots: [.codex: codex])
        XCTAssertEqual(levels.map(\.model), ["gpt-6-luna", "gpt-6-luna", "gpt-6-luna", "gpt-6-luna"])
        XCTAssertEqual(levels.map(\.unavailableModel), [nil, "gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.3-astra"])
    }

    func testModelListsAreOnlyAuthoritativeOnceDiscovered() throws {
        let home = try makeRoot()
        XCTAssertFalse(ChatableAgentConfigResolver.loadLocal(for: .agy, home: home, includeCLIDiscovery: false).hasModelCatalog)
        XCTAssertFalse(ChatableAgentConfigResolver.loadLocal(for: .codex, home: home).hasModelCatalog)
        XCTAssertTrue(ChatableAgentConfigResolver.loadLocal(for: .claude, home: home).hasModelCatalog)
        XCTAssertEqual(agyCatalog.availableModels.map(\.efforts), [["low"], ["medium"], ["high"], ["xhigh"], []])
        XCTAssertEqual(ChatableAgentConfigResolver.agyEfforts(forModel: "Gemini Neon (High)"), [], "AGY refuses an effort beside a display name")
    }

    @MainActor func testChangingTheGridReachesTheVeryNextMessage() async throws {
        let (view, client) = try makeView(.init(agent: .claude, isDynamic: true))
        mixedCatalog.values.forEach(view.applyConfigSnapshot)
        view.submit(prompt: "Salut")
        XCTAssertTrue(client.requests[0].prompt.contains(#""model":"haiku""#))
        client.complete(0, text: "OK")
        try await Task.sleep(nanoseconds: 80_000_000)

        var saved: ChatableTabState?
        view.onStateChanged = { saved = $0 }
        let section = view.makeCTOSettingsController().workers
        _ = section.view
        try choose("agy/gemini-4-neon-low", in: rows(section)[0].modelPopup)
        XCTAssertEqual(saved?.ctoWorkerSettings.grid, ["simple": .init(agent: .agy, model: "gemini-4-neon-low", effort: "low")])
        view.submit(prompt: "Continue")
        XCTAssertFalse(client.requests[1].prompt.contains(#""model":"haiku""#))
        XCTAssertTrue(client.requests[1].prompt.contains(#""agent":"agy"`, `"model":"gemini-4-neon-low"`, `"effort":"low""#))
    }

    @MainActor func testGridRowsOfferCompatibleEffortsSignalMissingModelsAndReset() throws {
        _ = NSApplication.shared
        let controller = CTOWorkerSettingsController(settings: .init(agent: .codex, isDynamic: true), orchestrator: .agy, snapshots: mixedCatalog)
        _ = controller.view
        XCTAssertEqual(rows(controller).map(\.notice.stringValue), ["", "Le modèle gpt-6.2-sol n’est pas disponible.", "Le modèle gpt-6.3-astra n’est pas disponible.", "Le modèle gpt-6.3-astra n’est pas disponible."])
        XCTAssertEqual(rows(controller)[2].modelPopup.selectedItem?.title, "Modèle par défaut")
        XCTAssertEqual(controller.profileGrid.arrangedSubviews.count, 4, "Nothing to reset yet")

        try choose("codex/gpt-6-astra", in: rows(controller)[2].modelPopup)
        XCTAssertEqual(rows(controller)[2].effortPopup.itemTitles, ["Low", "High", "Ultra"])
        XCTAssertEqual(rows(controller)[2].notice.stringValue, "")
        try choose("ultra", in: rows(controller)[2].effortPopup)
        XCTAssertEqual(rows(controller)[3].effortPopup.selectedItem?.title, "Ultra", "The untouched Maximal row follows Complex")
        XCTAssertEqual(controller.settings.grid, ["complex": .init(agent: .codex, model: "gpt-6-astra", effort: "ultra")])

        let reset = try XCTUnwrap(controller.profileGrid.arrangedSubviews.last?.subviews.compactMap { $0 as? WorkspaceButton }.first)
        XCTAssertEqual(reset.title, "Rétablir les valeurs par défaut")
        reset.performClick(nil)
        XCTAssertEqual(controller.settings.grid, [:])
        XCTAssertEqual(controller.profileGrid.arrangedSubviews.count, 4)

        try choose("agy/gemini-4-neon-low", in: rows(controller)[0].modelPopup)
        XCTAssertTrue(rows(controller)[0].effortPopup.isHidden, "The effort is part of each AGY model")
    }

    // MARK: Resume in dynamic mode (`cto_worker_send`)

    private var heliumNeonAgyCatalog: ChatableAgentConfigSnapshot {
        snapshot(.agy, ChatableAgentConfigResolver.parseAgyModelsOutput(
            """
            gemini-4-helium-xhigh\tHelium (XHigh)
            gemini-4-neon-medium\tNeon (Medium)
            gemini-4-neon-xhigh\tNeon (XHigh)
            gemini-4-carbon-high\tCarbon (High)
            """
        ))
    }

    private func makeHeliumNeonDynamicSettings(snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) -> CTOWorkerSettings {
        var settings = CTOWorkerSettings(agent: .agy, isDynamic: true)
        settings.setProfile(agent: .agy, model: "gemini-4-helium-xhigh", effort: "xhigh", for: .simple, orchestrator: .agy, snapshots: snapshots)
        settings.setProfile(agent: .agy, model: "gemini-4-neon-medium", effort: "medium", for: .standard, orchestrator: .agy, snapshots: snapshots)
        settings.setProfile(agent: .agy, model: "gemini-4-neon-xhigh", effort: "xhigh", for: .complex, orchestrator: .agy, snapshots: snapshots)
        return settings
    }

    func testDynamicDirectiveDocumentsDynamicResumeRule() throws {
        let snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [.agy: heliumNeonAgyCatalog]
        let settings = makeHeliumNeonDynamicSettings(snapshots: snapshots)
        let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(settings, orchestrator: .agy, snapshots: snapshots))
        XCTAssertFalse(text.contains("garde son agent et son modèle"))
        XCTAssertTrue(text.contains("les reprises (`cto_worker_send` / `send`) suivent aussi la grille active"))
        XCTAssertTrue(text.contains("`cto_worker_send` accepte `model` et `effort`"))
        XCTAssertTrue(text.contains("réaligne automatiquement tout modèle hors grille"))
    }

    func testResolveResumeRealignsOffGridModelAndPreservesExplicitModel() {
        let snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [
            .agy: heliumNeonAgyCatalog,
            .claude: fullCatalog[.claude]!,
        ]
        let settings = makeHeliumNeonDynamicSettings(snapshots: snapshots)

        // (a) Explicit override with a grid model
        let overridden = settings.resolveResume(
            currentAgent: .agy,
            currentModel: "gemini-4-carbon-high",
            currentEffort: "high",
            isResumable: true,
            requestedAgent: nil,
            requestedModel: "gemini-4-neon-xhigh",
            requestedEffort: "xhigh",
            orchestrator: .agy,
            snapshots: snapshots
        )
        XCTAssertEqual(overridden, CTOWorkerLaunch(agent: .agy, model: "gemini-4-neon-xhigh", effort: "xhigh", notice: nil))

        // (b) Off-grid historical model without explicit model/effort -> auto-realign to Standard with notice
        let realigned = settings.resolveResume(
            currentAgent: .agy,
            currentModel: "gemini-4-carbon-high",
            currentEffort: "high",
            isResumable: true,
            requestedAgent: nil,
            requestedModel: nil,
            requestedEffort: nil,
            orchestrator: .agy,
            snapshots: snapshots
        )
        XCTAssertEqual(realigned.agent, .agy)
        XCTAssertEqual(realigned.model, "gemini-4-neon-medium")
        XCTAssertEqual(realigned.effort, "medium")
        XCTAssertNotNil(realigned.notice)
        XCTAssertTrue(realigned.notice?.contains("gemini-4-carbon-high") == true)
        XCTAssertTrue(realigned.notice?.contains("gemini-4-neon-medium") == true)

        // Already on-grid model without explicit model/effort -> kept without notice
        let keptOnGrid = settings.resolveResume(
            currentAgent: .agy,
            currentModel: "gemini-4-helium-xhigh",
            currentEffort: "xhigh",
            isResumable: true,
            requestedAgent: nil,
            requestedModel: nil,
            requestedEffort: nil,
            orchestrator: .agy,
            snapshots: snapshots
        )
        XCTAssertEqual(keptOnGrid, CTOWorkerLaunch(agent: .agy, model: "gemini-4-helium-xhigh", effort: "xhigh", notice: nil))

        // (c) Explicit off-grid model requested by user/CTO -> preserved without notice
        let keptExplicit = settings.resolveResume(
            currentAgent: .agy,
            currentModel: "gemini-4-neon-medium",
            currentEffort: "medium",
            isResumable: true,
            requestedAgent: nil,
            requestedModel: "gemini-4-carbon-high",
            requestedEffort: "high",
            orchestrator: .agy,
            snapshots: snapshots
        )
        XCTAssertEqual(keptExplicit, CTOWorkerLaunch(agent: .agy, model: "gemini-4-carbon-high", effort: "high", notice: nil))

        // Non-resumable worker on a different agent -> realigns cleanly to Standard agent/model/effort
        let freshRealigned = settings.resolveResume(
            currentAgent: .claude,
            currentModel: "sonnet",
            currentEffort: "medium",
            isResumable: false,
            requestedAgent: nil,
            requestedModel: nil,
            requestedEffort: nil,
            orchestrator: .agy,
            snapshots: snapshots
        )
        XCTAssertEqual(freshRealigned.agent, .agy)
        XCTAssertEqual(freshRealigned.model, "gemini-4-neon-medium")
        XCTAssertEqual(freshRealigned.effort, "medium")
        XCTAssertNotNil(freshRealigned.notice)

        // Resumable worker asked to switch agent -> keeps current agent with notice
        let refusedAgentSwitch = settings.resolveResume(
            currentAgent: .agy,
            currentModel: "gemini-4-neon-medium",
            currentEffort: "medium",
            isResumable: true,
            requestedAgent: .claude,
            requestedModel: nil,
            requestedEffort: nil,
            orchestrator: .agy,
            snapshots: snapshots
        )
        XCTAssertEqual(refusedAgentSwitch.agent, .agy)
        XCTAssertTrue(refusedAgentSwitch.notice?.contains("Impossible de changer d’agent") == true)
    }

    @MainActor func testSendToolSupportsOverrideAutoRealignAndExplicitPreservation() async throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let suite = "Mimpli.CTOWorkerSettingsTests.Send.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let termiaSettings = TermiaSettings(defaults: defaults)
        try termiaSettings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: termiaSettings, store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }
        controller.newTerminal()
        controller.newChatableTab(directory: root.path, mode: .cto)
        let tabID = try XCTUnwrap(controller.document.sessions.first?.chatableTabs?.first?.id)
        let view = try XCTUnwrap(controller.chatableViews[tabID])
        let client = RecordingAgentClient()
        view.agentClient = client
        view.inspectAgentAvailability = { _ in [] }

        let snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [
            .agy: heliumNeonAgyCatalog,
            .claude: fullCatalog[.claude]!,
        ]
        snapshots.values.forEach(view.applyConfigSnapshot)

        // Spawn an historical worker on Carbon High before switching the grid to Helium/Neon.
        let spawned = try await controller.performControl("mimpli_cto_worker_spawn", arguments: [
            "tab_id": tabID.uuidString,
            "path": "app",
            "agent": "agy",
            "model": "gemini-4-carbon-high",
            "effort": "high",
            "prompt": "Tâche initiale",
        ])
        let workerIDString = try XCTUnwrap(spawned["worker_id"] as? String)
        let workerID = try XCTUnwrap(UUID(uuidString: workerIDString))
        client.complete(0, text: "Terminé")
        try await Task.sleep(nanoseconds: 80_000_000)

        // Activate dynamic mode with Simple=Helium XHigh, Standard=Neon Medium, Complex=Neon XHigh.
        view.setCTOWorkerSettings(makeHeliumNeonDynamicSettings(snapshots: snapshots))

        // (b) Resume without model/effort -> auto-realigns Carbon High to Standard (Neon Medium) with notice.
        let realigned = try await controller.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": tabID.uuidString,
            "worker_id": workerIDString,
            "prompt": "Suite sans modèle explicite",
        ])
        XCTAssertEqual(realigned["agent"] as? String, "agy")
        XCTAssertEqual(realigned["model"] as? String, "gemini-4-neon-medium")
        XCTAssertEqual(realigned["effort"] as? String, "medium")
        XCTAssertNotNil(realigned["notice"] as? String)
        XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == workerID })?.modelDisplay, "Gemini 4 Neon · Medium")
        let realignedArgs = ChatableCLIClient.localArguments(for: client.requests[1]).arguments
        XCTAssertTrue(realignedArgs.contains("--conversation"))
        XCTAssertTrue(realignedArgs.contains("c-0"))
        XCTAssertTrue(realignedArgs.contains("--model"))
        XCTAssertTrue(realignedArgs.contains("gemini-4-neon-medium"))
        XCTAssertTrue(realignedArgs.contains("--effort"))
        XCTAssertTrue(realignedArgs.contains("medium"))
        client.complete(1, text: "OK 1")
        try await Task.sleep(nanoseconds: 80_000_000)

        // (a) Resume with explicit override (Complex = Neon XHigh) -> applies override & updates card.
        let overridden = try await controller.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": tabID.uuidString,
            "worker_id": workerIDString,
            "model": "gemini-4-neon-xhigh",
            "effort": "xhigh",
            "prompt": "Partie complexe",
        ])
        XCTAssertEqual(overridden["model"] as? String, "gemini-4-neon-xhigh")
        XCTAssertEqual(overridden["effort"] as? String, "xhigh")
        XCTAssertNil(overridden["notice"])
        XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == workerID })?.modelDisplay, "Gemini 4 Neon · XHigh")
        let overrideArgs = ChatableCLIClient.localArguments(for: client.requests[2]).arguments
        XCTAssertTrue(overrideArgs.contains("gemini-4-neon-xhigh"))
        XCTAssertTrue(overrideArgs.contains("xhigh"))
        client.complete(2, text: "OK 2")
        try await Task.sleep(nanoseconds: 80_000_000)

        // (c) Resume with explicit off-grid model requested by user/CTO -> preserved without notice.
        let explicitOffGrid = try await controller.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": tabID.uuidString,
            "worker_id": workerIDString,
            "model": "gemini-4-carbon-high",
            "effort": "high",
            "prompt": "Reviens sur Carbon comme demandé",
        ])
        XCTAssertEqual(explicitOffGrid["model"] as? String, "gemini-4-carbon-high")
        XCTAssertEqual(explicitOffGrid["effort"] as? String, "high")
        XCTAssertNil(explicitOffGrid["notice"])
        XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == workerID })?.modelDisplay, "Gemini 4 Carbon · High")
        let explicitArgs = ChatableCLIClient.localArguments(for: client.requests[3]).arguments
        XCTAssertTrue(explicitArgs.contains("gemini-4-carbon-high"))
        XCTAssertTrue(explicitArgs.contains("high"))
    }

    func testCTOActionBlockParserParsesSendModelAndEffort() {
        let workerID = UUID()
        let markdown = """
        ```cto-action
        {"action":"send","worker_id":"\(workerID.uuidString)","model":"gemini-4-neon-xhigh","effort":"xhigh","prompt":"Continue"}
        ```
        """
        XCTAssertEqual(
            CTOActionBlockParser.parse(from: markdown),
            [.send(workerID: workerID, prompt: "Continue", agent: nil, model: "gemini-4-neon-xhigh", effort: "xhigh")]
        )
    }
}
