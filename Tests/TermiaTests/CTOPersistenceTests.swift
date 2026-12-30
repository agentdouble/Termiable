import AppKit
import XCTest
@testable import ChatableModule
@testable import SpacesModule
@testable import Termia

private final class PersistenceStubAgentClient: ChatableAgentRunning, @unchecked Sendable {
    final class Handle: ChatableTurnHandle, @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false
        private var _detached = false
        var cancelled: Bool { lock.withLock { _cancelled } }
        var detached: Bool { lock.withLock { _detached } }
        func cancel() { lock.withLock { _cancelled = true } }
        func detach() { lock.withLock { _detached = true } }
    }

    struct Turn {
        let request: ChatableTurnRequest
        let handle = Handle()
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }

    private let lock = NSLock()
    private var recorded: [Turn] = []
    var turns: [Turn] { lock.withLock { recorded } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let turn = Turn(request: request, onUpdate: onUpdate, onComplete: onComplete)
        lock.withLock { recorded.append(turn) }
        return turn.handle
    }
}

@MainActor
final class CTOPersistenceTests: XCTestCase {
    private var root: URL!
    private var suites: [String] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("cto-persistence-\(UUID())", isDirectory: true)
        for name in ["projects/app", "projects/site", "projects/removed", "projects/gone", "projects/archived", "extra", "extra-gone"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    private func path(_ relative: String) -> String {
        root.appendingPathComponent(relative).path
    }

    private var workspaceStore: WorkspaceStore {
        WorkspaceStore(url: root.appendingPathComponent("data/workspace.json"))
    }

    private var ctoStore: CTOStateStore {
        CTOStateStore(workspaceStore: workspaceStore)
    }

    private func settle(_ seconds: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func makeController(seed document: WorkspaceDocument? = nil, load: Bool = true) throws -> WorkspaceController {
        _ = NSApplication.shared
        if let document {
            try workspaceStore.save(document)
        }
        let suite = "Mimpli.CTOPersistenceTests.\(UUID())"
        suites.append(suite)
        let settings = TermiaSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try settings.setProjectsRoot(path("projects"))
        let controller = WorkspaceController(settings: settings, store: workspaceStore, ctoStore: ctoStore)
        _ = controller.view
        if load {
            controller.loadProjects()
        }
        return controller
    }

    // MARK: - Store round-trip

    func testCTOStateStoreAtomicRoundTrip() throws {
        XCTAssertFalse(ctoStore.exists)
        XCTAssertNil(try ctoStore.load())

        var workspace = CTOWorkspace(
            directory: path("data/CTO"),
            folders: [CTOScopeTarget(directory: path("extra"))]
        )
        workspace.conversation.agent = .claude
        workspace.conversation.title = "CTO · Architecture"
        workspace.conversation.setConversationID("conv-cto-1", for: .claude)
        workspace.conversation.setModelOverride("opus", for: .claude)
        workspace.conversation.setEffortOverride("high", for: .claude)
        workspace.conversation.screenAccessMode = .control
        workspace.conversation.ctoWorkerSettings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        workspace.conversation.ctoTargets = [
            CTOScopeTarget(projectName: "app", path: path("projects/app"), connectionID: nil, connectionName: nil),
        ]

        let worker = CTOWorkerRecord(
            name: "Worker API",
            agent: .codex,
            model: "gpt-6.2-sol",
            effort: "medium",
            relativePath: "app",
            directory: path("projects/app"),
            conversationID: "worker-conv-9",
            status: .done,
            lastSummary: "API corrigée et testée.",
            turns: [CTOWorkerTurn(prompt: "Corrige l'API", response: "API corrigée et testée.", finishedAt: Date())],
            closedAt: Date()
        )
        let transcript = ChatableTranscriptDocument(
            messages: [
                ChatableMessage(role: .user, agent: .claude, text: "Lance le worker API"),
                ChatableMessage(role: .workerCard, agent: .codex, text: worker.name, workerID: worker.id),
                ChatableMessage(role: .assistant, agent: .claude, text: "Worker lancé."),
            ],
            ctoWorkers: [worker]
        )

        let saved = CTOPersistedState(workspace: workspace, transcript: transcript)
        try ctoStore.save(saved)
        XCTAssertTrue(ctoStore.exists)

        let loaded = try XCTUnwrap(try ctoStore.load())
        XCTAssertEqual(loaded.version, CTOPersistedState.currentVersion)
        XCTAssertEqual(loaded.workspace, workspace)
        XCTAssertEqual(loaded.transcript?.messages.count, 3)
        XCTAssertEqual(loaded.transcript?.ctoWorkers?.first?.conversationID, "worker-conv-9")
        XCTAssertEqual(loaded.transcript?.ctoWorkers?.first?.lastSummary, "API corrigée et testée.")

        ctoStore.remove()
        XCTAssertFalse(ctoStore.exists)
        XCTAssertNil(try ctoStore.load())
    }

    // MARK: - Full restart & resume

    func testFullCTOStateSurvivesAppRestartIncludingProjectsConversationSettingsWorkersAndResume() async throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        var doc = WorkspaceDocument()
        doc.connections = [radis]
        doc.projects = [
            WorkspaceProject(path: path("projects/app")),
            WorkspaceProject(path: path("projects/site")),
            WorkspaceProject(path: "/srv/formable", connectionID: radis.id),
        ]

        let first = try makeController(seed: doc)
        first.openCTO()
        let chat = try XCTUnwrap(first.detail.cto.chat)
        let client1 = PersistenceStubAgentClient()
        chat.agentClient = client1
        chat.ctoCompletionDebounceInterval = 60

        // Enable local + remote projects and an extra folder.
        first.toggleCTOScope(of: first.document.projects[0])
        first.toggleCTOScope(of: first.document.projects[2])
        first.addCTOFolder(at: path("extra"), on: nil)

        // Configure CTO settings.
        chat.selectAgent(.claude)
        chat.setCTOScreenAccessMode(.control)
        var workerSettings = CTOWorkerSettings(agent: .codex, isDynamic: true)
        workerSettings.setProfile(
            agent: .claude,
            model: "opus",
            effort: "high",
            for: .complex,
            orchestrator: .claude,
            snapshots: [:]
        )
        chat.setCTOWorkerSettings(workerSettings)

        // Send a CTO conversation turn and capture its CLI session ID.
        chat.submit(prompt: "Fais avancer app et formable")
        XCTAssertEqual(client1.turns.count, 1)
        client1.turns[0].onUpdate(.conversationID("cto-session-42"))
        client1.turns[0].onComplete(.success(ChatableTurnResult(
            conversationID: "cto-session-42",
            responseText: "Je coordonne les deux chantiers."
        )))
        try await Task.sleep(nanoseconds: 80_000_000)

        // Spawn two workers: one completed (resumable), one errored (needs attention).
        let doneWorker = try chat.ctoSpawnWorker(.init(name: "Backend app", path: "app", prompt: "Audit backend", agent: .agy))
        let errWorker = try chat.ctoSpawnWorker(.init(name: "Front extra", path: "extra", prompt: "Fix CSS", agent: .codex))
        client1.turns[1].onComplete(.success(ChatableTurnResult(
            conversationID: "worker-done-1",
            responseText: "Audit terminé : 0 régression."
        )))
        client1.turns[2].onUpdate(.conversationID("worker-err-2"))
        client1.turns[2].onComplete(.failure("Quota temporairement atteint"))
        try await Task.sleep(nanoseconds: 80_000_000)

        let originalTabID = chat.state.id
        XCTAssertTrue(ctoStore.exists, "cto.json must be saved automatically before quit")
        first.stopAll()
        // Nothing may still be waiting in the background: the process ends right after.
        for url in [ctoStore.url, ChatableTranscriptStore.url(for: originalTabID, workspaceStore: workspaceStore)] {
            let onQuit = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(onQuit.contains("Quota temporairement atteint"), url.lastPathComponent)
            XCTAssertTrue(onQuit.contains("Je coordonne les deux chantiers."), url.lastPathComponent)
        }

        // Relaunch Termiable cleanly from disk.
        let second = try makeController()
        defer { second.stopAll() }

        // CTO & its attention worker are preloaded and visible in the Agents panel before even clicking CTO.
        let agentItems = second.sidebarAgentItems()
        XCTAssertTrue(agentItems.contains(where: { $0.id == originalTabID }))
        XCTAssertTrue(agentItems.contains(where: { $0.id == errWorker.id && $0.isCTOWorker && $0.state == .error }))
        XCTAssertFalse(agentItems.contains(where: { $0.id == doneWorker.id }), "Closed worker stays out of active Agents list")

        second.openCTO()
        let restoredChat = try XCTUnwrap(second.detail.cto.chat)
        let client2 = PersistenceStubAgentClient()
        restoredChat.agentClient = client2
        restoredChat.ctoCompletionDebounceInterval = 60

        // Singleton identity, enabled projects, extra folders, settings, conversation IDs & transcript all restored.
        XCTAssertEqual(restoredChat.state.id, originalTabID)
        XCTAssertEqual(restoredChat.state.agent, .claude)
        XCTAssertEqual(restoredChat.state.screenAccessMode, .control)
        XCTAssertEqual(restoredChat.state.ctoWorkerSettings, workerSettings)
        XCTAssertEqual(restoredChat.state.conversationID(for: .claude), "cto-session-42")
        XCTAssertEqual(Set(restoredChat.state.ctoTargets?.map(\.label) ?? []), Set(["app", "radis:formable", "extra"]))
        XCTAssertEqual(restoredChat.ctoManager?.targets.count, 3)

        let enabledButtons = second.detail.cto.sidebar.projectButtons.filter(\.isOn).map(\.title)
        XCTAssertEqual(Set(enabledButtons), Set(["app", "extra", "formable"]))

        // Transcript messages and inline worker cards rendered properly on reload.
        XCTAssertTrue(restoredChat.transcript.messages.contains(where: { $0.role == .user && $0.text == "Fais avancer app et formable" }))
        XCTAssertTrue(restoredChat.transcript.messages.contains(where: { $0.role == .assistant && $0.text == "Je coordonne les deux chantiers." }))
        XCTAssertEqual(restoredChat.activeWorkerCardRows[doneWorker.id]?.count, 1, "Inline worker card must render after reload")
        XCTAssertEqual(restoredChat.activeWorkerCardRows[errWorker.id]?.count, 1)

        // Restored workers preserve conversation IDs and summaries.
        let restoredDone = try XCTUnwrap(restoredChat.ctoListWorkers().first(where: { $0.id == doneWorker.id }))
        XCTAssertEqual(restoredDone.status, .done)
        XCTAssertEqual(restoredDone.conversationID, "worker-done-1")
        XCTAssertEqual(restoredDone.lastSummary, "Audit terminé : 0 régression.")

        // Follow-up in CTO resumes the saved CLI conversation ID.
        restoredChat.submit(prompt: "Et la suite ?")
        XCTAssertEqual(client2.turns.count, 1)
        XCTAssertEqual(client2.turns[0].request.conversationID, "cto-session-42")
        client2.turns[0].onComplete(.success(ChatableTurnResult(conversationID: "cto-session-42", responseText: "On continue.")))
        try await Task.sleep(nanoseconds: 80_000_000)

        // Resuming a restored worker via mimpli_cto_worker_send reuses its saved conversation ID.
        let sendResult = try await second.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": originalTabID.uuidString,
            "worker_id": doneWorker.id.uuidString,
            "prompt": "Ajoute un test de charge",
        ])
        XCTAssertEqual(sendResult["status"] as? String, "running")
        XCTAssertEqual(client2.turns.count, 2)
        XCTAssertEqual(client2.turns[1].request.conversationID, "worker-done-1")
        XCTAssertEqual(client2.turns[1].request.directory, path("projects/app"))
    }

    // MARK: - Singleton protection

    func testSingletonCTOSurvivesWhenWorkspaceJSONLosesCTOFieldAndTranscriptFileIsMissing() throws {
        var doc = WorkspaceDocument()
        doc.projects = [WorkspaceProject(path: path("projects/app"))]

        let first = try makeController(seed: doc)
        first.openCTO()
        let chat = try XCTUnwrap(first.detail.cto.chat)
        let client = PersistenceStubAgentClient()
        chat.agentClient = client
        chat.ctoCompletionDebounceInterval = 60

        first.toggleCTOScope(of: first.document.projects[0])
        chat.submit(prompt: "État du projet app")
        client.turns[0].onComplete(.success(ChatableTurnResult(conversationID: "cto-singleton-1", responseText: "Tout roule.")))
        settle()
        let worker = try chat.ctoSpawnWorker(.init(name: "Docs", path: "app", prompt: "Mets à jour README", agent: .agy))
        client.turns[1].onComplete(.success(ChatableTurnResult(conversationID: "w-doc-1", responseText: "README prêt.")))
        settle()

        let savedID = chat.state.id
        first.stopAll()

        // Wipe `cto` from workspace.json AND delete Chatable/<id>.json to verify cto.json acts as atomic singleton.
        var stripped = try workspaceStore.load()
        stripped.cto = nil
        try workspaceStore.save(stripped)
        let transcriptURL = ChatableTranscriptStore.url(for: savedID, workspaceStore: workspaceStore)
        try FileManager.default.removeItem(at: transcriptURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transcriptURL.path))

        let second = try makeController()
        defer { second.stopAll() }
        second.openCTO()
        let restored = try XCTUnwrap(second.detail.cto.chat)

        XCTAssertEqual(restored.state.id, savedID, "Must reload singleton CTO instead of creating a fresh blank CTO")
        XCTAssertEqual(restored.state.ctoTargets?.map(\.label), ["app"])
        XCTAssertEqual(restored.state.conversationID(for: .agy), "cto-singleton-1")
        XCTAssertEqual(restored.transcript.messages.filter { $0.role == .user }.map(\.text), ["État du projet app"])
        XCTAssertEqual(restored.ctoListWorkers().map(\.id), [worker.id])
        XCTAssertEqual(restored.ctoListWorkers().first?.conversationID, "w-doc-1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcriptURL.path), "Transcript file must be rehydrated")
    }

    func testOpeningCTOWhenDocumentCTOIsNilReloadsFromSingletonStoreWithoutOverwriting() throws {
        var workspace = CTOWorkspace(directory: path("data/CTO"))
        workspace.conversation.setConversationID("existing-singleton", for: .agy)
        workspace.conversation.ctoTargets = [
            CTOScopeTarget(projectName: "app", path: path("projects/app"), connectionID: nil, connectionName: nil),
        ]
        try ctoStore.save(CTOPersistedState(workspace: workspace, transcript: ChatableTranscriptDocument(
            messages: [ChatableMessage(role: .user, agent: .agy, text: "Conversation conservée")]
        )))

        var doc = WorkspaceDocument()
        doc.projects = [WorkspaceProject(path: path("projects/app"))]
        // Simulate a controller whose in-memory document has `cto == nil` before openCTO().
        let controller = try makeController(seed: doc, load: false)
        controller.document = doc
        defer { controller.stopAll() }

        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        XCTAssertEqual(chat.state.id, workspace.conversation.id)
        XCTAssertEqual(chat.state.conversationID(for: .agy), "existing-singleton")
        XCTAssertEqual(chat.state.ctoTargets?.map(\.label), ["app"])
        XCTAssertEqual(chat.transcript.messages.first?.text, "Conversation conservée")
    }

    // MARK: - Deleted projects & folders reconciliation

    func testRestoringEnabledProjectsIgnoresDeletedProjectsAndDeletedLocalFolders() throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        let appProject = WorkspaceProject(path: path("projects/app"))
        let removedProject = WorkspaceProject(path: path("projects/removed"))
        let goneDiskProject = WorkspaceProject(path: path("projects/gone"))
        let archivedProject = WorkspaceProject(path: path("projects/archived"))
        let remoteProject = WorkspaceProject(path: "/srv/formable", connectionID: radis.id)

        var doc = WorkspaceDocument()
        doc.connections = [radis]
        doc.projects = [appProject, removedProject, goneDiskProject, archivedProject, remoteProject]

        let first = try makeController(seed: doc)
        first.openCTO()
        for project in first.document.projects {
            first.toggleCTOScope(of: project)
        }
        first.addCTOFolder(at: path("extra"), on: nil)
        first.addCTOFolder(at: path("extra-gone"), on: nil)
        first.stopAll()

        // Mutate workspace & filesystem between launches:
        // - remove `removed` project from workspace.json
        // - archive `archived` project (still in workspace.projects -> remains visible while enabled)
        // - delete `projects/gone` and `extra-gone` from disk
        var mutated = try workspaceStore.load()
        mutated.projects.removeAll { $0.id == removedProject.id }
        mutated.projects.first(where: { $0.id == archivedProject.id })?.archivedAt = Date()
        try workspaceStore.save(mutated)
        try FileManager.default.removeItem(atPath: path("projects/gone"))
        try FileManager.default.removeItem(atPath: path("extra-gone"))

        let second = try makeController()
        defer { second.stopAll() }
        second.openCTO()
        let restored = try XCTUnwrap(second.detail.cto.chat)

        let keptLabels = Set(restored.state.ctoTargets?.map(\.label) ?? [])
        XCTAssertEqual(keptLabels, Set(["app", "archived", "radis:formable", "extra"]))
        XCTAssertFalse(keptLabels.contains("removed"))
        XCTAssertFalse(keptLabels.contains("gone"))
        XCTAssertFalse(keptLabels.contains("extra-gone"))
        XCTAssertEqual(second.document.cto?.folders.map(\.label), ["extra"])

        // Live project deletion while CTO is running also removes it from CTO targets and cto.json.
        let liveApp = try XCTUnwrap(second.document.projects.first(where: { $0.id == appProject.id }))
        second.removeProject(liveApp)
        XCTAssertFalse(restored.state.ctoTargets?.contains(where: { $0.id == appProject.id }) == true)
        let persistedAfterDelete = try XCTUnwrap(try ctoStore.load())
        XCTAssertFalse(persistedAfterDelete.workspace.conversation.ctoTargets?.contains(where: { $0.id == appProject.id }) == true)
    }

    // MARK: - Worker normalization on clean quit and hard crash

    func testRunningLocalWorkerIsNormalizedAndPreservesBufferedOutputOnCleanQuit() throws {
        var doc = WorkspaceDocument()
        doc.projects = [WorkspaceProject(path: path("projects/app"))]

        let first = try makeController(seed: doc)
        first.openCTO()
        let chat = try XCTUnwrap(first.detail.cto.chat)
        let client = PersistenceStubAgentClient()
        chat.agentClient = client
        chat.ctoCompletionDebounceInterval = 60

        first.toggleCTOScope(of: first.document.projects[0])
        let worker = try chat.ctoSpawnWorker(.init(name: "Migration", path: "app", prompt: "Migre la base", agent: .claude))
        client.turns[0].onUpdate(.conversationID("worker-live-99"))
        client.turns[0].onUpdate(.activity("Écriture du schéma"))
        client.turns[0].onUpdate(.activityLog("edit schema.sql"))
        client.turns[0].onUpdate(.textDelta("Étape 1/2 terminée"))
        settle()

        // Quit cleanly while local worker is still running.
        first.stopAll()

        let second = try makeController()
        defer { second.stopAll() }
        second.openCTO()
        let restoredChat = try XCTUnwrap(second.detail.cto.chat)
        let restoredWorker = try XCTUnwrap(restoredChat.ctoListWorkers().first(where: { $0.id == worker.id }))

        XCTAssertEqual(restoredWorker.status, .cancelled)
        XCTAssertEqual(restoredWorker.lifecycle, .attention)
        XCTAssertNil(restoredWorker.liveActivity)
        XCTAssertEqual(restoredWorker.lastError, "Interrompu lors de la fermeture précédente.")
        XCTAssertEqual(restoredWorker.conversationID, "worker-live-99")
        XCTAssertEqual(restoredWorker.lastSummary, "Étape 1/2 terminée")
        XCTAssertEqual(restoredWorker.turns.last?.response, "Étape 1/2 terminée")
        XCTAssertEqual(restoredWorker.turns.last?.activities, ["edit schema.sql"])
        XCTAssertNotNil(restoredWorker.turns.last?.finishedAt)
    }

    func testCrashedLocalWorkerAndTrailingEmptyAssistantPlaceholderNormalizeOnRelaunch() throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        var doc = WorkspaceDocument()
        doc.connections = [radis]
        doc.projects = [
            WorkspaceProject(path: path("projects/app")),
            WorkspaceProject(path: "/srv/formable", connectionID: radis.id),
        ]

        var workspace = CTOWorkspace(directory: path("data/CTO"))
        workspace.conversation.ctoTargets = [
            doc.ctoTarget(for: doc.projects[0]),
            doc.ctoTarget(for: doc.projects[1]),
        ]

        let crashedLocal = CTOWorkerRecord(
            name: "Crash local",
            agent: .agy,
            relativePath: "app",
            directory: path("projects/app"),
            conversationID: "crashed-local-id",
            status: .running,
            liveActivity: "Compilation en cours",
            liveOutputPreview: "Building…",
            lastSummary: "Sortie avant crash",
            turns: [CTOWorkerTurn(prompt: "Compile", response: "Sortie avant crash", finishedAt: nil)]
        )
        let detachedRemote = CTOWorkerRecord(
            name: "Run SSH",
            agent: .claude,
            relativePath: "radis:formable",
            directory: "/srv/formable",
            connectionID: radis.id,
            connectionName: radis.name,
            conversationID: "remote-id",
            status: .running,
            turns: [CTOWorkerTurn(prompt: "Tests distants")],
            remoteRunID: "run-42"
        )
        let transcript = ChatableTranscriptDocument(
            messages: [
                ChatableMessage(role: .user, agent: .agy, text: "Lance les tâches"),
                ChatableMessage(role: .assistant, agent: .agy, text: ""),
            ],
            ctoWorkers: [crashedLocal, detachedRemote]
        )

        try ctoStore.save(CTOPersistedState(workspace: workspace, transcript: transcript))
        let controller = try makeController(seed: doc)
        defer { controller.stopAll() }
        controller.openCTO()

        let chat = try XCTUnwrap(controller.detail.cto.chat)
        // Trailing empty assistant placeholder from hard crash was cleaned up.
        XCTAssertEqual(chat.transcript.messages.count, 1)
        XCTAssertEqual(chat.transcript.messages.first?.role, .user)

        let local = try XCTUnwrap(chat.ctoListWorkers().first(where: { $0.id == crashedLocal.id }))
        XCTAssertEqual(local.status, .cancelled)
        XCTAssertEqual(local.lifecycle, .attention)
        XCTAssertNil(local.liveActivity)
        XCTAssertNil(local.liveOutputPreview)
        XCTAssertEqual(local.lastError, "Interrompu lors de la fermeture précédente.")
        XCTAssertEqual(local.conversationID, "crashed-local-id")
        XCTAssertEqual(local.lastSummary, "Sortie avant crash")
        XCTAssertNotNil(local.turns.last?.finishedAt)

        // Remote worker with remoteRunID stays eligible for reattachment.
        let remote = try XCTUnwrap(chat.ctoListWorkers().first(where: { $0.id == detachedRemote.id }))
        XCTAssertEqual(remote.status, .running)
        XCTAssertEqual(remote.remoteRunID, "run-42")
    }

    // MARK: - Migration & corrupt store resilience

    func testLegacyWorkspaceCTOMigratesToCTOStoreAndCorruptCTOJSONFallsBackGracefully() throws {
        var workspace = CTOWorkspace(directory: path("data/CTO"))
        workspace.conversation.setConversationID("legacy-conv", for: .agy)
        workspace.conversation.ctoTargets = [
            CTOScopeTarget(projectName: "app", path: path("projects/app"), connectionID: nil, connectionName: nil),
        ]

        var doc = WorkspaceDocument()
        doc.projects = [WorkspaceProject(path: path("projects/app"))]
        doc.cto = workspace

        let legacyTranscriptURL = ChatableTranscriptStore.url(for: workspace.conversation.id, workspaceStore: workspaceStore)
        try ChatableTranscriptStore(url: legacyTranscriptURL).save(ChatableTranscriptDocument(
            messages: [ChatableMessage(role: .user, agent: .agy, text: "Historique legacy")]
        ))

        // 1. No cto.json yet -> loadProjects() migrates workspace.json's `cto` + transcript into cto.json.
        XCTAssertFalse(ctoStore.exists)
        let migrated = try makeController(seed: doc)
        XCTAssertTrue(ctoStore.exists)
        let persisted = try XCTUnwrap(try ctoStore.load())
        XCTAssertEqual(persisted.workspace.conversation.id, workspace.conversation.id)
        XCTAssertEqual(persisted.transcript?.messages.first?.text, "Historique legacy")
        migrated.stopAll()

        // 2. Corrupt cto.json -> app still loads cleanly and falls back to workspace.json's `cto`.
        try Data("{corrupt json".utf8).write(to: ctoStore.url, options: .atomic)
        let fallback = try makeController()
        defer { fallback.stopAll() }
        XCTAssertTrue(fallback.canSave)
        fallback.openCTO()
        XCTAssertEqual(fallback.detail.cto.chat?.state.id, workspace.conversation.id)
        XCTAssertEqual(fallback.detail.cto.chat?.state.conversationID(for: .agy), "legacy-conv")
        XCTAssertEqual(fallback.detail.cto.chat?.transcript.messages.first?.text, "Historique legacy")
    }
}
