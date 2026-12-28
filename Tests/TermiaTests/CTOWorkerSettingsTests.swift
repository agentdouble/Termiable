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
            (agent, snapshot(agent, CTOWorkerProfile.preferred(for: agent).compactMap(\.model).map { ChatableModelOption(id: $0, label: $0) }))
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
                    settings.resolve(requestedAgent: nil, requestedModel: profile.model, requestedEffort: profile.effort?.uppercased(), orchestrator: .agy),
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
            XCTAssertTrue(profiles.allSatisfy { ChatableAgentConfigResolver.defaultEfforts(for: agent).contains($0.effort!) })
            XCTAssertEqual(CTOWorkerSettings().profiles(for: agent, snapshot: fullCatalog[agent]), profiles)
        }
        let partial = CTOWorkerSettings().profiles(for: .codex, snapshot: snapshot(.codex, [.init(id: "gpt-6-luna", label: "Luna")]))
        XCTAssertEqual(partial.map(\.model), ["gpt-6-luna", nil, nil])
        XCTAssertEqual(partial.map(\.effort), ["low", "medium", "high"])
        XCTAssertEqual(partial.map(\.unavailableModel), [nil, "gpt-6.2-sol", "gpt-6.3-astra"])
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
        XCTAssertEqual(ChatableAgentConfigResolver.loadLocal(for: .codex, home: home).availableModels.map(\.id), ["gpt-c"])
    }

    // MARK: Orchestrator prompt

    func testDynamicDirectiveGivesTheGridOfTheChosenAgentOnly() throws {
        for agent in SessionAgent.allCases {
            let text = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(
                CTOWorkerSettings(agent: agent, isDynamic: true), orchestrator: .agy, snapshots: fullCatalog
            ))
            XCTAssertTrue(text.contains("mode dynamique actif"))
            XCTAssertTrue(text.contains("Agent worker sélectionné : `\(agent.rawValue)`"))
            for candidate in SessionAgent.allCases {
                XCTAssertEqual(text.contains("Grille `\(candidate.rawValue)`"), candidate == agent)
            }
            for profile in CTOWorkerProfile.preferred(for: agent) {
                let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("- \(profile.complexity.title) ") })
                XCTAssertTrue(line.contains("\"model\":\"\(profile.model!)\""))
                XCTAssertTrue(line.contains("\"effort\":\"\(profile.effort!)\""))
            }
        }
        let free = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(.init(isDynamic: true), orchestrator: .agy, snapshots: [:]))
        XCTAssertTrue(SessionAgent.allCases.allSatisfy { free.contains("Grille `\($0.rawValue)`") })
        XCTAssertFalse(free.contains("\"model\":"), "No model is suggested before the agent's list is known")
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

    @MainActor func testWorkerSectionShowsFixedChoicesOrTheDynamicGrid() throws {
        _ = NSApplication.shared
        let controller = CTOWorkerSettingsController(settings: .init(), snapshots: fullCatalog)
        var changes: [CTOWorkerSettings] = []
        controller.onChange = { changes.append($0) }
        _ = controller.view
        XCTAssertEqual(controller.agentPopup.itemTitles, ["Au choix de CTO", "AGY", "Claude", "Codex"])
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
        XCTAssertEqual(controller.profileGrid.arrangedSubviews.count, 3)
        try choose("", in: controller.agentPopup)
        let tabs = try XCTUnwrap(controller.profileGrid.arrangedSubviews.first?.subviews.compactMap { $0 as? SegmentedPill }.first)
        XCTAssertEqual(tabs.buttons.map(\.title), ["AGY", "Claude", "Codex"], "Every agent keeps a grid when CTO chooses")
        tabs.buttons[2].performClick(nil)
        XCTAssertEqual(rows(controller).map { $0.modelPopup.selectedItem?.title }, ["gpt-6-luna", "gpt-6.2-sol", "gpt-6.3-astra"])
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

    func testCustomGridPersistsAndEarlierSettingsKeepTheDefaults() throws {
        var settings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        settings.setProfile(model: "gpt-6-astra", effort: "ultra", for: .complex, agent: .codex, snapshot: codexCatalog)
        settings.setProfile(model: "orchestrator", effort: "low", for: .simple, agent: .agy, snapshot: agyCatalog)
        let restored = try JSONDecoder().decode(CTOWorkerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)
        XCTAssertEqual(restored.profiles["codex"], ["complex": .init(model: "gpt-6-astra", effort: "ultra")])
        XCTAssertEqual(restored.profiles["agy"], ["simple": .init(model: "orchestrator", effort: nil)])

        // Written before the grid could be changed.
        let earlier = try JSONDecoder().decode(CTOWorkerSettings.self, from: Data(
            #"{"agent":"claude","isDynamic":true,"models":{"claude":"sonnet"},"efforts":{"claude":"high"}}"#.utf8
        ))
        XCTAssertEqual(earlier, .init(agent: .claude, isDynamic: true, models: ["claude": "sonnet"], efforts: ["claude": "high"]))
        XCTAssertEqual(earlier.profiles(for: .claude, snapshot: fullCatalog[.claude]), CTOWorkerProfile.preferred(for: .claude))
    }

    func testEffortAlwaysMatchesTheModel() {
        var settings = CTOWorkerSettings(isDynamic: true)
        settings.setProfile(model: "gemini-4-neon-xhigh", effort: "low", for: .simple, agent: .agy, snapshot: agyCatalog)
        settings.setProfile(model: "orchestrator", effort: "high", for: .complex, agent: .agy, snapshot: agyCatalog)
        XCTAssertEqual(settings.profiles(for: .agy, snapshot: agyCatalog).map(\.effort), ["xhigh", "medium", nil])
        settings.setProfile(model: "gpt-6-astra", effort: "medium", for: .standard, agent: .codex, snapshot: codexCatalog)
        XCTAssertEqual(settings.profiles["codex"]?["standard"]?.effort, "ultra", "Neither the asked nor the default effort exists for this model")

        func effort(_ model: String, _ effort: String, _ agent: SessionAgent) -> String? {
            settings.resolve(requestedAgent: agent, requestedModel: model, requestedEffort: effort, orchestrator: .agy,
                             snapshots: [.agy: agyCatalog, .codex: codexCatalog]).effort
        }
        XCTAssertEqual(effort("gpt-6-astra", "ultra", .codex), "ultra")
        XCTAssertNil(effort("gpt-6-luna", "ultra", .codex))
        XCTAssertNil(effort("gemini-4-neon-low", "xhigh", .agy))
        XCTAssertNil(effort("orchestrator", "low", .agy))
    }

    func testAModelKnownOnlyToAnotherAgentIsDropped() {
        let launch = CTOWorkerSettings(isDynamic: true).resolve(
            requestedAgent: .claude, requestedModel: "gpt-6-astra", requestedEffort: "high", orchestrator: .agy, snapshots: [.codex: codexCatalog]
        )
        XCTAssertEqual(launch, CTOWorkerLaunch(agent: .claude, model: nil, effort: "high"))
    }

    func testDefaultValuesLeaveNothingRecordedAndResetTouchesOneAgent() {
        var settings = CTOWorkerSettings(isDynamic: true)
        settings.setProfile(model: "opus", effort: "max", for: .simple, agent: .claude, snapshot: fullCatalog[.claude])
        settings.setProfile(model: "gpt-6-luna", effort: "high", for: .simple, agent: .codex, snapshot: codexCatalog)
        settings.setProfile(model: "haiku", effort: "low", for: .simple, agent: .claude, snapshot: fullCatalog[.claude])
        XCTAssertFalse(settings.hasCustomProfiles(for: .claude))
        settings.resetProfiles(for: .claude)
        XCTAssertTrue(settings.hasCustomProfiles(for: .codex))
        settings.resetProfiles(for: .codex)
        XCTAssertEqual(settings, .init(isDynamic: true))
    }

    func testUnavailableModelFallsBackToTheDefaultAndReturnsLater() {
        let settings = CTOWorkerSettings(isDynamic: true, profiles: ["claude": ["simple": .init(model: "ancien", effort: "max")]])
        func first(_ snapshot: ChatableAgentConfigSnapshot?) -> CTOWorkerProfile { settings.profiles(for: .claude, snapshot: snapshot)[0] }
        XCTAssertEqual(first(fullCatalog[.claude]), .init(complexity: .simple, model: "haiku", effort: "low", unavailableModel: "ancien"))
        let trusted = CTOWorkerProfile(complexity: .simple, model: "ancien", effort: "max")
        XCTAssertEqual(first(nil), trusted, "Nothing is declared missing before the list is known")
        XCTAssertEqual(first(snapshot(.claude, [], known: false)), trusted)
        XCTAssertEqual(first(snapshot(.claude, [.init(id: "ancien", label: "Ancien")])), trusted)
    }

    func testModelListsAreOnlyAuthoritativeOnceDiscovered() throws {
        let home = try makeRoot()
        XCTAssertFalse(ChatableAgentConfigResolver.loadLocal(for: .agy, home: home, includeCLIDiscovery: false).hasModelCatalog)
        XCTAssertFalse(ChatableAgentConfigResolver.loadLocal(for: .codex, home: home).hasModelCatalog)
        XCTAssertTrue(ChatableAgentConfigResolver.loadLocal(for: .claude, home: home).hasModelCatalog)
        XCTAssertEqual(agyCatalog.availableModels.map(\.efforts), [["low"], ["medium"], ["high"], ["xhigh"], []])
        XCTAssertEqual(ChatableAgentConfigResolver.agyEfforts(forModel: "Gemini Neon (High)"), [], "AGY refuses an effort beside a display name")
    }

    func testPromptGridFollowsTheCustomValues() throws {
        var settings = CTOWorkerSettings(agent: .agy, isDynamic: true)
        settings.setProfile(model: "gemini-4-neon-xhigh", effort: nil, for: .complex, agent: .agy, snapshot: agyCatalog)
        settings.setProfile(model: "orchestrator", effort: nil, for: .simple, agent: .agy, snapshot: agyCatalog)
        let lines = try XCTUnwrap(CTOPromptBuilder.workerSettingsDirective(settings, orchestrator: .claude, snapshots: [.agy: agyCatalog]))
            .components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasSuffix(#": `"model":"orchestrator"`, sans `effort`"#))
        XCTAssertTrue(lines[1].hasSuffix(#": `"model":"gemini-4-neon-medium"`, `"effort":"medium"`"#))
        XCTAssertTrue(lines[2].hasSuffix(#": `"model":"gemini-4-neon-xhigh"`, `"effort":"xhigh"`"#))
    }

    @MainActor func testChangingTheGridReachesTheVeryNextMessage() async throws {
        let (view, client) = try makeView(.init(agent: .claude, isDynamic: true))
        view.applyConfigSnapshot(fullCatalog[.claude]!)
        view.submit(prompt: "Salut")
        XCTAssertTrue(client.requests[0].prompt.contains(#""model":"haiku""#))
        client.complete(0, text: "OK")
        try await Task.sleep(nanoseconds: 80_000_000)

        var saved: ChatableTabState?
        view.onStateChanged = { saved = $0 }
        let section = view.makeCTOSettingsController().workers
        _ = section.view
        try choose("sonnet", in: rows(section)[0].modelPopup)
        XCTAssertEqual(saved?.ctoWorkerSettings.profiles, ["claude": ["simple": .init(model: "sonnet", effort: "low")]])
        view.submit(prompt: "Continue")
        XCTAssertFalse(client.requests[1].prompt.contains(#""model":"haiku""#))
        XCTAssertTrue(client.requests[1].prompt.contains(#""model":"sonnet"`, `"effort":"low""#))
    }

    @MainActor func testGridRowsOfferCompatibleEffortsSignalMissingModelsAndReset() throws {
        _ = NSApplication.shared
        let controller = CTOWorkerSettingsController(settings: .init(agent: .codex, isDynamic: true), snapshots: [.codex: codexCatalog, .agy: agyCatalog])
        _ = controller.view
        XCTAssertEqual(rows(controller).map(\.notice.stringValue), ["", "Le modèle gpt-6.2-sol n’est pas disponible.", "Le modèle gpt-6.3-astra n’est pas disponible."])
        XCTAssertEqual(rows(controller)[2].modelPopup.selectedItem?.title, "Modèle par défaut")
        XCTAssertEqual(controller.profileGrid.arrangedSubviews.count, 3, "Nothing to reset yet")

        try choose("gpt-6-astra", in: rows(controller)[2].modelPopup)
        XCTAssertEqual(rows(controller)[2].effortPopup.itemTitles, ["Low", "High", "Ultra"])
        XCTAssertEqual(rows(controller)[2].notice.stringValue, "")
        try choose("ultra", in: rows(controller)[2].effortPopup)
        XCTAssertEqual(controller.settings.profiles["codex"], ["complex": .init(model: "gpt-6-astra", effort: "ultra")])

        let reset = try XCTUnwrap(controller.profileGrid.arrangedSubviews.last?.subviews.compactMap { $0 as? WorkspaceButton }.first)
        XCTAssertEqual(reset.title, "Rétablir les valeurs par défaut")
        reset.performClick(nil)
        XCTAssertEqual(controller.settings.profiles, [:])
        XCTAssertEqual(controller.profileGrid.arrangedSubviews.count, 3)

        try choose("agy", in: controller.agentPopup)
        XCTAssertTrue(rows(controller).allSatisfy(\.effortPopup.isHidden), "The effort is part of each AGY model")
    }
}
