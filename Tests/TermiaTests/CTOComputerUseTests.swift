import AgentsCore
import AppKit
import MimpliControlCore
import RemoteSSH
import SpacesModule
import XCTest
@testable import ChatableModule
@testable import Termia

private final class ComputerUseStubAgentClient: ChatableAgentRunning, @unchecked Sendable {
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

    func complete(_ index: Int, text: String, conversationID: String? = nil) {
        let cb = lock.withLock { recorded[index].onComplete }
        cb(.success(ChatableTurnResult(conversationID: conversationID ?? "cu-\(index)", responseText: text)))
    }
}

final class CTOComputerUseTests: XCTestCase {
    private func snapshot(
        _ agent: SessionAgent,
        _ models: [ChatableModelOption],
        known: Bool = true,
        available: Bool = true
    ) -> ChatableAgentConfigSnapshot {
        var snap = ChatableAgentConfigSnapshot(
            agent: agent,
            configuredModel: nil,
            configuredEffort: nil,
            availableModels: models,
            availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: agent),
            hasModelCatalog: known
        )
        snap.isAvailable = available
        return snap
    }

    private var mixedCatalog: [SessionAgent: ChatableAgentConfigSnapshot] {
        [
            .agy: snapshot(.agy, ChatableAgentConfigResolver.parseAgyModelsOutput(
                """
                gemini-4-neon-high\tGemini Neon (High)
                gemini-4-neon-medium\tGemini Neon (Medium)
                gemini-4-neon-low\tGemini Neon (Low)
                gemini-pro-orchestrator\tOrchestrator
                """
            )),
            .claude: snapshot(.claude, [
                .init(id: "opus", label: "Opus"),
                .init(id: "sonnet", label: "Sonnet"),
                .init(id: "haiku", label: "Haiku"),
            ]),
            .codex: snapshot(.codex, [
                .init(id: "gpt-6.3-astra", label: "GPT-6.3-Astra", efforts: ["low", "medium", "high"]),
                .init(id: "gpt-6-luna", label: "GPT-6-Luna", efforts: ["low", "medium", "high"]),
            ]),
        ]
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-computer-use-\(UUID())", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    // MARK: - Persistence (backwards-compatible)

    func testComputerUseSettingsPersistAndDecodeBackwardsCompatibly() throws {
        var settings = CTOComputerUseSettings(strategy: .custom, agent: .claude)
        settings.setModel(" haiku ", for: .claude)
        settings.setEffort(" low ", for: .claude)
        settings.setModel("gpt-6-luna", for: .codex)
        settings.setModel("   ", for: .agy)

        let tab = ChatableTabState(
            directory: "/tmp/cto",
            agent: .agy,
            mode: .cto,
            screenAccessMode: .control,
            ctoComputerUseSettings: settings
        )
        let restoredTab = try JSONDecoder().decode(ChatableTabState.self, from: JSONEncoder().encode(tab))
        XCTAssertEqual(restoredTab, tab)
        XCTAssertEqual(restoredTab.ctoComputerUseSettings.strategy, .custom)
        XCTAssertEqual(restoredTab.ctoComputerUseSettings.agent, .claude)
        XCTAssertEqual(restoredTab.ctoComputerUseSettings.model(for: .claude), "haiku")
        XCTAssertEqual(restoredTab.ctoComputerUseSettings.effort(for: .claude), "low")
        XCTAssertEqual(restoredTab.ctoComputerUseSettings.model(for: .codex), "gpt-6-luna")
        XCTAssertNil(restoredTab.ctoComputerUseSettings.model(for: .agy))

        // Legacy ChatableTabState JSON without ctoComputerUseSettings decodes cleanly to fastDefault.
        let legacyTabJSON = #"{"id":"\#(UUID().uuidString)","directory":"/tmp/cto","agent":"claude","mode":"cto","screenAccessMode":"viewOnly"}"#
        let legacyTab = try JSONDecoder().decode(ChatableTabState.self, from: Data(legacyTabJSON.utf8))
        XCTAssertEqual(legacyTab.ctoComputerUseSettings, CTOComputerUseSettings())
        XCTAssertEqual(legacyTab.ctoComputerUseSettings.strategy, .fastDefault)
        XCTAssertEqual(legacyTab.screenAccessMode, .viewOnly)

        // Legacy CTOPersistedState (cto.json) round-trip preserves ctoComputerUseSettings.
        let root = try makeRoot()
        let ctoStore = CTOStateStore(url: root.appendingPathComponent("cto.json"))
        var workspace = CTOWorkspace(directory: root.path)
        workspace.conversation.screenAccessMode = .control
        workspace.conversation.ctoComputerUseSettings = settings
        try ctoStore.save(CTOPersistedState(workspace: workspace))
        let loaded = try XCTUnwrap(try ctoStore.load())
        XCTAssertEqual(loaded.workspace.conversation.ctoComputerUseSettings, settings)

        // Legacy CTOWorkerRecord JSON without isComputerUse decodes to false.
        let legacyWorkerJSON = """
        {"id":"\(UUID().uuidString)","name":"Audit","agent":"claude","relativePath":"app","directory":"/tmp/app","status":"done","turns":[],"createdAt":0,"updatedAt":0}
        """
        let legacyWorker = try JSONDecoder().decode(CTOWorkerRecord.self, from: Data(legacyWorkerJSON.utf8))
        XCTAssertFalse(legacyWorker.isComputerUse)

        // Invalid custom strategy without agent normalizes to fastDefault.
        let normalized = try JSONDecoder().decode(CTOComputerUseSettings.self, from: Data(#"{"strategy":"custom"}"#.utf8))
        XCTAssertEqual(normalized.strategy, .fastDefault)
    }

    // MARK: - Resolution

    func testFastDefaultResolvesLightModelPerAgentAndHeuristics() {
        let settings = CTOComputerUseSettings()

        XCTAssertEqual(
            settings.resolve(orchestrator: .claude, snapshots: mixedCatalog),
            CTOWorkerLaunch(agent: .claude, model: "haiku", effort: "low")
        )
        XCTAssertEqual(
            settings.resolve(orchestrator: .agy, snapshots: mixedCatalog),
            CTOWorkerLaunch(agent: .agy, model: "gemini-4-neon-low", effort: "low")
        )
        XCTAssertEqual(
            settings.resolve(orchestrator: .codex, snapshots: mixedCatalog),
            CTOWorkerLaunch(agent: .codex, model: "gpt-6-luna", effort: "low")
        )

        // Unknown catalog: Claude still uses built-in "haiku", AGY/Codex avoid passing unverified slugs.
        XCTAssertEqual(
            settings.resolve(orchestrator: .claude, snapshots: [:]),
            CTOWorkerLaunch(agent: .claude, model: "haiku", effort: "low")
        )
        XCTAssertEqual(
            settings.resolve(orchestrator: .codex, snapshots: [:]),
            CTOWorkerLaunch(agent: .codex, model: nil, effort: "low")
        )

        // Future catalog without preferred slug picks a fast heuristic model.
        let futureCodex = snapshot(.codex, [
            .init(id: "gpt-7-pro", label: "GPT-7 Pro", efforts: ["low", "high"]),
            .init(id: "gpt-7-mini", label: "GPT-7 Mini", efforts: ["low", "medium"]),
        ])
        XCTAssertEqual(
            settings.resolve(orchestrator: .codex, snapshots: [.codex: futureCodex]),
            CTOWorkerLaunch(agent: .codex, model: "gpt-7-mini", effort: "low")
        )
    }

    func testSameAsCTOAndCustomStrategiesResolveCorrectlyWithFallbacks() {
        let same = CTOComputerUseSettings(strategy: .sameAsCTO)
        XCTAssertEqual(
            same.resolve(
                orchestrator: .claude,
                orchestratorModel: "opus",
                orchestratorEffort: "high",
                snapshots: mixedCatalog
            ),
            CTOWorkerLaunch(agent: .claude, model: "opus", effort: "high")
        )

        // Custom agent with default fast model & effort.
        var custom = CTOComputerUseSettings(strategy: .custom, agent: .claude)
        XCTAssertEqual(
            custom.resolve(orchestrator: .agy, snapshots: mixedCatalog),
            CTOWorkerLaunch(agent: .claude, model: "haiku", effort: "low")
        )

        // Custom explicit model and effort.
        custom.setModel("sonnet", for: .claude)
        custom.setEffort("medium", for: .claude)
        XCTAssertEqual(
            custom.resolve(orchestrator: .agy, snapshots: mixedCatalog),
            CTOWorkerLaunch(agent: .claude, model: "sonnet", effort: "medium")
        )

        // AGY model accepting no effort clears effort cleanly.
        let agyOrchestrator = CTOComputerUseSettings(
            strategy: .custom,
            agent: .agy,
            models: ["agy": "gemini-pro-orchestrator"],
            efforts: ["agy": "low"]
        )
        XCTAssertEqual(
            agyOrchestrator.resolve(orchestrator: .claude, snapshots: mixedCatalog),
            CTOWorkerLaunch(agent: .agy, model: "gemini-pro-orchestrator", effort: nil)
        )

        // Missing model in a known catalog falls back to the agent's fast model with notice.
        let missingModel = CTOComputerUseSettings(
            strategy: .custom,
            agent: .codex,
            models: ["codex": "gpt-removed"],
            efforts: ["codex": "low"]
        )
        let missingLaunch = missingModel.resolve(orchestrator: .claude, snapshots: mixedCatalog)
        XCTAssertEqual(missingLaunch.agent, .codex)
        XCTAssertEqual(missingLaunch.model, "gpt-6-luna")
        XCTAssertEqual(missingLaunch.effort, "low")
        XCTAssertNotNil(missingLaunch.notice)

        // Unavailable agent falls back to an available replacement with notice.
        var catalog = mixedCatalog
        catalog[.codex]?.isAvailable = false
        let unavailableLaunch = CTOComputerUseSettings(strategy: .custom, agent: .codex)
            .resolve(orchestrator: .claude, snapshots: catalog)
        XCTAssertEqual(unavailableLaunch.agent, .claude)
        XCTAssertEqual(unavailableLaunch.model, "haiku")
        XCTAssertEqual(unavailableLaunch.effort, "low")
        XCTAssertEqual(unavailableLaunch.notice, "Codex n’est pas disponible : Claude le remplace.")
    }

    // MARK: - UI (CTOScreenAccessSection)

    @MainActor private func choose(_ value: String, in popup: NSPopUpButton) throws {
        let index = try XCTUnwrap(popup.itemArray.firstIndex { ($0.representedObject as? String) == value })
        popup.selectItem(at: index)
        popup.sendAction(popup.action, to: popup.target)
    }

    @MainActor func testScreenAccessSectionShowsCompactComputerUsePickerOnlyWhenActive() throws {
        _ = NSApplication.shared
        let okStatus = CTOPeekabooStatus(executablePath: "/opt/homebrew/bin/peekaboo", screenRecordingGranted: true, accessibilityGranted: true)
        let controller = CTOScreenAccessController(
            mode: .off,
            status: okStatus,
            computerUseSettings: CTOComputerUseSettings(),
            orchestrator: .claude,
            snapshots: mixedCatalog
        )
        var changes: [CTOComputerUseSettings] = []
        controller.onChangeComputerUse = { changes.append($0) }
        _ = controller.view

        // Mode .off -> computer-use pickers hidden.
        XCTAssertTrue(controller.computerUseAgentRow.isHidden)
        XCTAssertTrue(controller.computerUseModelRow.isHidden)
        XCTAssertTrue(controller.computerUseEffortRow.isHidden)

        // Switch to .viewOnly -> Agent row visible with Auto (rapide), model/effort hidden.
        controller.modeControl.selectedSegment = 1
        controller.modeControl.sendAction(controller.modeControl.action, to: controller.modeControl.target)
        XCTAssertFalse(controller.computerUseAgentRow.isHidden)
        XCTAssertTrue(controller.computerUseModelRow.isHidden)
        XCTAssertTrue(controller.computerUseEffortRow.isHidden)
        XCTAssertEqual(controller.computerUseAgentPopup.selectedItem?.title, "Auto (rapide)")

        // Pick Claude -> Model & Effort rows appear with catalog models and fast defaults.
        try choose("claude", in: controller.computerUseAgentPopup)
        XCTAssertFalse(controller.computerUseModelRow.isHidden)
        XCTAssertFalse(controller.computerUseEffortRow.isHidden)
        XCTAssertEqual(controller.computerUseModelPopup.selectedItem?.title, "Rapide (Haiku)")
        XCTAssertEqual(controller.computerUseEffortPopup.selectedItem?.title, "Rapide (Low)")

        try choose("sonnet", in: controller.computerUseModelPopup)
        try choose("medium", in: controller.computerUseEffortPopup)
        XCTAssertEqual(changes.last?.strategy, .custom)
        XCTAssertEqual(changes.last?.agent, .claude)
        XCTAssertEqual(changes.last?.model(for: .claude), "sonnet")
        XCTAssertEqual(changes.last?.effort(for: .claude), "medium")

        // Pick AGY -> Model row visible, Effort row hidden because AGY bakes effort into each model ID.
        try choose("agy", in: controller.computerUseAgentPopup)
        XCTAssertFalse(controller.computerUseModelRow.isHidden)
        XCTAssertTrue(controller.computerUseEffortRow.isHidden)
        XCTAssertEqual(controller.computerUseModelPopup.selectedItem?.title, "Rapide (Gemini Neon (Low))")

        // Pick Même que CTO -> back to 1 compact row.
        try choose("same", in: controller.computerUseAgentPopup)
        XCTAssertTrue(controller.computerUseModelRow.isHidden)
        XCTAssertTrue(controller.computerUseEffortRow.isHidden)
        XCTAssertEqual(changes.last?.strategy, .sameAsCTO)
    }

    @MainActor func testGPT61TerraIsSelectableInCodexComputerUseAndStandardSelectors() throws {
        _ = NSApplication.shared
        // 1. Built-in Codex fallback catalog contains GPT-6.1 Terra with its exact verified efforts.
        let terraOption = try XCTUnwrap(ChatableAgentConfigResolver.builtInCodexModels.first { $0.id == "gpt-6.1-terra" })
        XCTAssertEqual(terraOption.label, "GPT-6.1 Terra")
        XCTAssertEqual(terraOption.efforts, ["low", "medium", "high", "xhigh", "max", "ultra"])

        // 2. When Codex catalog includes GPT-6.1 Terra (e.g. from ~/.codex/models_cache.json),
        // Computer Use resolves GPT-6.1 Terra (low) as Codex's fast default and offers it in the picker.
        var catalogWithTerra = mixedCatalog
        catalogWithTerra[.codex] = snapshot(.codex, ChatableAgentConfigResolver.builtInCodexModels)

        let autoCodexLaunch = CTOComputerUseSettings().resolve(orchestrator: .codex, snapshots: catalogWithTerra)
        XCTAssertEqual(autoCodexLaunch, CTOWorkerLaunch(agent: .codex, model: "gpt-6.1-terra", effort: "low"))

        let okStatus = CTOPeekabooStatus(executablePath: "/opt/homebrew/bin/peekaboo", screenRecordingGranted: true, accessibilityGranted: true)
        let screenController = CTOScreenAccessController(
            mode: .control,
            status: okStatus,
            computerUseSettings: CTOComputerUseSettings(),
            orchestrator: .claude,
            snapshots: catalogWithTerra
        )
        var changes: [CTOComputerUseSettings] = []
        screenController.onChangeComputerUse = { changes.append($0) }
        _ = screenController.view

        try choose("codex", in: screenController.computerUseAgentPopup)
        XCTAssertEqual(screenController.computerUseModelPopup.selectedItem?.title, "Rapide (GPT-6.1 Terra)")
        XCTAssertTrue(screenController.computerUseModelPopup.itemArray.contains {
            ($0.representedObject as? String) == "gpt-6.1-terra" && $0.title == "GPT-6.1 Terra"
        })
        try choose("gpt-6.1-terra", in: screenController.computerUseModelPopup)
        XCTAssertEqual(
            screenController.computerUseEffortPopup.itemArray.compactMap { $0.representedObject as? String },
            ["", "low", "medium", "high", "xhigh", "max", "ultra"]
        )
        try choose("max", in: screenController.computerUseEffortPopup)
        XCTAssertEqual(changes.last?.agent, .codex)
        XCTAssertEqual(changes.last?.model(for: .codex), "gpt-6.1-terra")
        XCTAssertEqual(changes.last?.effort(for: .codex), "max")

        // 3. Standard Codex model & effort selectors list GPT-6.1 Terra and its exact effort levels.
        let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        let effortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        ChatableAgentSelectors.populateModels(modelPopup, snapshot: catalogWithTerra[.codex], selected: "gpt-6.1-terra")
        XCTAssertEqual(modelPopup.selectedItem?.representedObject as? String, "gpt-6.1-terra")
        XCTAssertEqual(modelPopup.selectedItem?.title, "GPT-6.1 Terra")
        ChatableAgentSelectors.populateEfforts(
            effortPopup,
            agent: .codex,
            model: "gpt-6.1-terra",
            snapshot: catalogWithTerra[.codex],
            selected: "ultra"
        )
        XCTAssertEqual(
            effortPopup.itemArray.compactMap { $0.representedObject as? String },
            ["", "low", "medium", "high", "xhigh", "max", "ultra"]
        )
        XCTAssertEqual(effortPopup.selectedItem?.representedObject as? String, "ultra")
    }

    // MARK: - CTO Prompt

    func testScreenAccessDirectiveMentionsFastComputerUseDelegation() throws {
        let tabID = UUID()
        XCTAssertNil(CTOPromptBuilder.screenAccessDirective(mode: .off, tabID: tabID))

        let viewOnlyFast = try XCTUnwrap(CTOPromptBuilder.screenAccessDirective(
            mode: .viewOnly,
            tabID: tabID,
            computerUseSettings: CTOComputerUseSettings()
        ))
        XCTAssertTrue(viewOnlyFast.contains(#""computer_use":true"#))
        XCTAssertTrue(viewOnlyFast.contains("modèle Computer Use configuré"))
        XCTAssertTrue(viewOnlyFast.contains("aucun `target_id` requis"))
        XCTAssertTrue(viewOnlyFast.contains("Lecture seule"))
        XCTAssertTrue(viewOnlyFast.contains(tabID.uuidString))

        let controlSame = try XCTUnwrap(CTOPromptBuilder.screenAccessDirective(
            mode: .control,
            tabID: tabID,
            computerUseSettings: CTOComputerUseSettings(strategy: .sameAsCTO)
        ))
        XCTAssertTrue(controlSame.contains(#""computer_use":true"#))
        XCTAssertTrue(controlSame.contains("Voir + Contrôler"))
        XCTAssertFalse(controlSame.contains("modèle Computer Use configuré"))

        // Worker prompt contains cto_peekaboo directive for exact mode and tab_id, without delegation hint.
        let workerPrompt = CTOPromptBuilder.computerUseWorkerPrompt(
            "Ouvre Safari et lis l'URL active",
            tabID: tabID,
            mode: .viewOnly
        )
        XCTAssertTrue(workerPrompt.contains("LECTURE SEULE"))
        XCTAssertTrue(workerPrompt.contains("mimpli call cto_peekaboo"))
        XCTAssertTrue(workerPrompt.contains(tabID.uuidString))
        XCTAssertTrue(workerPrompt.contains("n’appelle pas `cto_worker_spawn`"))
        XCTAssertFalse(workerPrompt.contains(#""computer_use":true"#))
        XCTAssertTrue(workerPrompt.contains("Ouvre Safari et lis l'URL active"))
    }

    // MARK: - Execution & cto_worker_spawn with computer_use: true

    @MainActor func testSpawnToolComputerUseResolvesModelInjectsPeekabooAndSkipsTargetRequirement() async throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let suite = "Mimpli.CTOComputerUseTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let ctoStore = CTOStateStore(workspaceStore: store)
        let controller = WorkspaceController(settings: settings, store: store, ctoStore: ctoStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // Open the dedicated CTO view (ctoProjectsOnly == true) with ZERO projects enabled!
        controller.openCTO()
        let chatView = try XCTUnwrap(controller.detail.cto.chat)
        let tabID = chatView.state.id
        let client = ComputerUseStubAgentClient()
        chatView.agentClient = client
        chatView.inspectAgentAvailability = { _ in [] }
        chatView.controlEnvironmentProvider = { ["MIMPLI_CONTROL_CONFIG": "/tmp/termia-test-control.json"] }
        mixedCatalog.values.forEach(chatView.applyConfigSnapshot)

        // Configure heavy coding workers (Codex Astra) vs fast Computer Use (Claude Haiku Low).
        chatView.setCTOWorkerSettings(.init(agent: .codex, models: ["codex": "gpt-6.3-astra"], efforts: ["codex": "high"]))
        var cuSettings = CTOComputerUseSettings(strategy: .custom, agent: .claude)
        cuSettings.setModel("haiku", for: .claude)
        cuSettings.setEffort("low", for: .claude)
        chatView.setCTOComputerUseSettings(cuSettings)

        // 1. screenAccessMode == .off -> strictly rejected!
        do {
            _ = try await controller.performControl("mimpli_cto_worker_spawn", arguments: [
                "tab_id": tabID.uuidString,
                "name": "Écran · vérif",
                "prompt": "Liste les fenêtres ouvertes",
                "computer_use": true,
            ])
            XCTFail("Expected computer_use spawn to fail when screenAccessMode is .off")
        } catch {
            XCTAssertEqual(error as? CTOPeekabooError, .accessDisabled)
        }
        XCTAssertTrue(client.requests.isEmpty)

        // 2. screenAccessMode == .viewOnly -> succeeds with NO target_id and 0 enabled projects!
        chatView.setCTOScreenAccessMode(.viewOnly)
        let viewOnlyResult = try await controller.performControl("mimpli_cto_worker_spawn", arguments: [
            "tab_id": tabID.uuidString,
            "name": "Écran · lecture",
            "prompt": "Liste les fenêtres ouvertes",
            "computer_use": true,
        ])
        XCTAssertEqual(viewOnlyResult["agent"] as? String, "claude")
        XCTAssertEqual(viewOnlyResult["model"] as? String, "haiku")
        XCTAssertEqual(viewOnlyResult["effort"] as? String, "low")
        XCTAssertEqual(viewOnlyResult["computer_use"] as? Bool, true)
        XCTAssertEqual(viewOnlyResult["relative_path"] as? String, "Écran")

        let firstReq = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(firstReq.agent, .claude)
        XCTAssertEqual(firstReq.model, "haiku")
        XCTAssertEqual(firstReq.effort, "low")
        XCTAssertEqual(firstReq.directory, chatView.state.directory)
        XCTAssertTrue(firstReq.prompt.contains("LECTURE SEULE"))
        XCTAssertTrue(firstReq.prompt.contains("mimpli call cto_peekaboo"))
        XCTAssertTrue(firstReq.prompt.contains(tabID.uuidString))
        XCTAssertTrue(firstReq.prompt.contains("Liste les fenêtres ouvertes"))
        XCTAssertEqual(firstReq.extraEnvironment["MIMPLI_CONTROL_CONFIG"], "/tmp/termia-test-control.json")
        XCTAssertEqual(firstReq.extraEnvironment["MIMPLI_CTO_TAB_ID"], tabID.uuidString)

        // Stored turn prompt remains clean for the inspector UI.
        let workerID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(viewOnlyResult["worker_id"] as? String)))
        let storedWorker = try chatView.ctoReadWorker(id: workerID)
        XCTAssertTrue(storedWorker.isComputerUse)
        XCTAssertEqual(storedWorker.turns.first?.prompt, "Liste les fenêtres ouvertes")

        // Complete turn 0 and switch mode to .control, then resume via mimpli_cto_worker_send.
        client.complete(0, text: "Fenêtres listées.", conversationID: "cu-session-1")
        try await Task.sleep(nanoseconds: 80_000_000)

        chatView.setCTOScreenAccessMode(.control)
        let resumed = try await controller.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": tabID.uuidString,
            "worker_id": workerID.uuidString,
            "prompt": "Clique sur le bouton Continuer",
        ])
        XCTAssertEqual(resumed["status"] as? String, "running")
        XCTAssertEqual(client.requests.count, 2)
        let secondReq = client.requests[1]
        XCTAssertEqual(secondReq.conversationID, "cu-session-1")
        XCTAssertTrue(secondReq.prompt.contains("VOIR + CONTRÔLER"))
        XCTAssertTrue(secondReq.prompt.contains("Clique sur le bouton Continuer"))
        XCTAssertEqual(secondReq.extraEnvironment["MIMPLI_CTO_TAB_ID"], tabID.uuidString)

        // Complete turn 1 and disable screen access -> resuming computer_use worker must be rejected.
        client.complete(1, text: "Cliqué.", conversationID: "cu-session-1")
        try await Task.sleep(nanoseconds: 80_000_000)
        chatView.setCTOScreenAccessMode(.off)
        do {
            _ = try await controller.performControl("mimpli_cto_worker_send", arguments: [
                "tab_id": tabID.uuidString,
                "worker_id": workerID.uuidString,
                "prompt": "Vérifie encore",
            ])
            XCTFail("Expected resuming a computer_use worker to fail once screenAccessMode is .off")
        } catch {
            XCTAssertEqual(error as? CTOPeekabooError, .accessDisabled)
        }

        // Verify persistence in cto.json.
        let persisted = try XCTUnwrap(try ctoStore.load())
        XCTAssertEqual(persisted.workspace.conversation.ctoComputerUseSettings, cuSettings)
    }

    @MainActor func testComputerUseSpawnRejectsRemoteSSHTab() throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let ssh = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        let client = ComputerUseStubAgentClient()
        let manager = CTOWorkerManager(tabID: UUID(), rootDirectory: root.path, connection: ssh, agentClient: client)
        manager.screenAccessModeProvider = { .control }

        XCTAssertThrowsError(try manager.spawnWorker(.init(
            name: "Écran",
            prompt: "Capture",
            agent: .claude,
            computerUse: true
        ))) { error in
            XCTAssertEqual(error as? CTOWorkerError, .computerUseUnavailableOnRemote)
        }
    }

    // MARK: - Visual Snapshots (light / dark)

    /// Renders light & dark PNG snapshots of the CTO Settings popover (`CTOScreenAccessSection`)
    /// when `CTO_SNAPSHOT_DIR` is set.
    @MainActor func testRenderScreenAccessSettingsSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else {
            throw XCTSkip("CTO_SNAPSHOT_DIR absent.")
        }
        _ = NSApplication.shared
        let root = try makeRoot()
        let client = ComputerUseStubAgentClient()
        let okStatus = CTOPeekabooStatus(
            executablePath: "/opt/homebrew/bin/peekaboo",
            screenRecordingGranted: true,
            accessibilityGranted: true
        )

        func makePopoverView(
            mode: CTOScreenAccessMode,
            computerUse: CTOComputerUseSettings,
            orchestrator: SessionAgent = .claude
        ) -> NSView {
            let tab = ChatableTabState(
                directory: root.path,
                agent: orchestrator,
                mode: .cto,
                screenAccessMode: mode,
                ctoComputerUseSettings: computerUse,
                ctoWorkerSettings: CTOWorkerSettings(agent: .codex, models: ["codex": "gpt-6.3-astra"], efforts: ["codex": "high"])
            )
            let view = ChatableView(
                state: tab,
                connection: nil,
                transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("t-\(UUID()).json")),
                agentClient: client
            )
            view.inspectAgentAvailability = { _ in [] }
            mixedCatalog.values.forEach(view.applyConfigSnapshot)

            let workers = CTOWorkerSettingsController(
                settings: tab.ctoWorkerSettings,
                orchestrator: tab.agent,
                snapshots: mixedCatalog
            )
            let screen = CTOScreenAccessController(
                mode: mode,
                status: okStatus,
                computerUseSettings: computerUse,
                orchestrator: tab.agent,
                snapshots: mixedCatalog
            )
            let popoverController = CTOSettingsPopoverController(
                agentSelector: view.agentSelector,
                modelSelector: view.modelSelector,
                effortSelector: view.effortSelector,
                usageLabel: view.usageLabel,
                workers: workers,
                screen: screen
            )
            return popoverController.view
        }

        for (name, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", .darkAqua)] {
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            func write(_ view: NSView, _ file: String) throws {
                view.layoutSubtreeIfNeeded()
                let size = view.fittingSize
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: size),
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = view
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let outURL = URL(fileURLWithPath: directory).appendingPathComponent("\(file)-\(name).png")
                try rep.representation(using: .png, properties: [:])?.write(to: outURL)
                window.contentView = nil
            }

            // 1. Control mode with Auto (rapide)
            try write(
                makePopoverView(mode: .control, computerUse: CTOComputerUseSettings()),
                "cto-screen-auto"
            )
            // 2. Control mode with explicit Claude + Haiku + Low
            var claudeFast = CTOComputerUseSettings(strategy: .custom, agent: .claude)
            claudeFast.setModel("haiku", for: .claude)
            claudeFast.setEffort("low", for: .claude)
            try write(
                makePopoverView(mode: .control, computerUse: claudeFast),
                "cto-screen-claude-haiku"
            )
            // 3. ViewOnly mode with AGY + Gemini Neon (Low) (effort hidden automatically)
            var agyFast = CTOComputerUseSettings(strategy: .custom, agent: .agy)
            agyFast.setModel("gemini-4-neon-low", for: .agy)
            try write(
                makePopoverView(mode: .viewOnly, computerUse: agyFast),
                "cto-screen-agy-neon-low"
            )
        }
        NSApplication.shared.appearance = nil
    }
}
