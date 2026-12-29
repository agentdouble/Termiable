import AgentsCore
import AppKit
import AppUI
import RemoteSSH
import XCTest
@testable import ChatableModule
@testable import Termia

private final class StubAgentClient: ChatableAgentRunning, @unchecked Sendable {
    final class Handle: ChatableTurnHandle, @unchecked Sendable {
        private(set) var cancelled = false
        private(set) var detached = false
        func cancel() { cancelled = true }
        func detach() { detached = true }
    }
    struct Turn {
        let request: ChatableTurnRequest
        let handle = Handle()
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }
    private(set) var turns: [Turn] = []

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let turn = Turn(request: request, onUpdate: onUpdate, onComplete: onComplete)
        turns.append(turn)
        return turn.handle
    }
}

@MainActor
final class CTOWorkerLifecycleTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cto-lifecycle-\(UUID())").resolvingSymlinksInPath()
        for name in ["app", "bin"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeManager(_ client: ChatableAgentRunning, connection: SSHConnection? = nil, workers: [CTOWorkerRecord] = []) throws -> CTOWorkerManager {
        CTOWorkerManager(tabID: UUID(), rootDirectory: try makeRoot().path, connection: connection, agentClient: client, initialWorkers: workers)
    }

    private func makeView(workers: [CTOWorkerRecord] = [], mode: ChatableMode = .cto) throws -> (ChatableView, StubAgentClient, ChatableTranscriptStore) {
        _ = NSApplication.shared
        let root = try makeRoot()
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        if !workers.isEmpty { try store.save(ChatableTranscriptDocument(ctoWorkers: workers)) }
        let client = StubAgentClient()
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .claude, mode: mode),
            connection: nil, transcriptStore: store, agentClient: client
        )
        view.ctoCompletionDebounceInterval = 60
        view.inspectAgentAvailability = { _ in [] }
        return (view, client, store)
    }

    private func spawn(_ manager: CTOWorkerManager, _ name: String) throws -> CTOWorkerRecord {
        try manager.spawnWorker(.init(name: name, path: "app", prompt: "Tâche \(name)", agent: .claude))
    }

    /// Updates and outcomes reach the main queue asynchronously.
    private func settle(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func waitUntil(_ timeout: TimeInterval = 6, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { settle(0.02) }
        return condition()
    }

    private func record(_ name: String, _ status: CTOWorkerStatus, closedAt: Date? = nil, conversation: String? = "c") -> CTOWorkerRecord {
        CTOWorkerRecord(
            name: name, agent: .claude, relativePath: "app", directory: "/tmp/app", conversationID: conversation, status: status,
            lastSummary: status == .done ? "## Résultat\nTout est prêt." : "", lastError: status == .error ? "Quota atteint" : nil,
            turns: [CTOWorkerTurn(prompt: "Tâche \(name)")], closedAt: closedAt
        )
    }

    // MARK: Closing

    func testSuccessClosesTheWorkerWhileFailureAndStopWaitForTheUser() throws {
        let client = StubAgentClient()
        let manager = try makeManager(client)
        let done = try spawn(manager, "a"), failed = try spawn(manager, "b"), stopped = try spawn(manager, "c")
        XCTAssertEqual(manager.workers.map(\.lifecycle), [.active, .active, .active])
        XCTAssertThrowsError(try manager.closeWorker(id: done.id)) {
            XCTAssertEqual($0 as? CTOWorkerError, .cannotCloseRunningWorker("a"))
        }

        client.turns[0].onComplete(.success(.init(conversationID: "c-a", responseText: "Fait")))
        client.turns[1].onComplete(.failure("Quota atteint"))
        try manager.stopWorker(id: stopped.id)
        settle()
        XCTAssertEqual(manager.workers.map(\.lifecycle), [.closed, .attention, .attention])
        XCTAssertNotNil(manager.worker(id: done.id)?.closedAt)
        XCTAssertEqual(manager.workers.open.map(\.name), ["b", "c"])
        XCTAssertTrue(client.turns[2].handle.cancelled)

        var persisted = 0
        manager.onWorkersChanged = { _, persist in persisted += persist ? 1 : 0 }
        try manager.closeWorker(id: failed.id)
        try manager.closeWorker(id: stopped.id)
        XCTAssertEqual(persisted, 2)
        XCTAssertEqual(manager.workers.closedByDate.map(\.name), ["c", "b", "a"])
        XCTAssertEqual(manager.worker(id: failed.id)?.status, .error, "Closing keeps how it ended")

        let running = try spawn(manager, "d")
        manager.removeClosedWorkers()
        XCTAssertEqual(manager.workers.map(\.id), [running.id])
    }

    // MARK: Relaunching

    func testRelaunchReusesTheConversationAndMakesTheWorkerActiveAgain() throws {
        let client = StubAgentClient()
        let manager = try makeManager(client)
        let worker = try spawn(manager, "a")
        client.turns[0].onComplete(.success(.init(conversationID: "session-42", responseText: "Fait")))
        settle()

        let relaunched = try manager.relaunchWorker(id: worker.id, followUp: "  Passe le bouton en bleu ")
        XCTAssertEqual(relaunched.lifecycle, .active)
        XCTAssertNil(relaunched.closedAt)
        XCTAssertEqual(client.turns[1].request.conversationID, "session-42")
        XCTAssertEqual(client.turns[1].request.directory, worker.directory)
        XCTAssertEqual(client.turns[1].request.prompt, "Passe le bouton en bleu")
        XCTAssertThrowsError(try manager.relaunchWorker(id: worker.id))

        client.turns[1].onComplete(.success(.init(conversationID: "session-42", responseText: "Bleu")))
        settle()
        XCTAssertEqual(manager.worker(id: worker.id)?.lifecycle, .closed)
        try manager.relaunchWorker(id: worker.id)
        XCTAssertTrue(client.turns[2].request.prompt.hasPrefix("Reprends cette tâche"))
        XCTAssertEqual(client.turns[2].request.conversationID, "session-42")
    }

    func testRelaunchWithoutConversationSendsTheTaskAgain() throws {
        let client = StubAgentClient()
        let manager = try makeManager(client)
        let worker = try spawn(manager, "a")
        client.turns[0].onComplete(.failure("CLI introuvable"))
        settle()
        try manager.relaunchWorker(id: worker.id)
        XCTAssertNil(client.turns[1].request.conversationID)
        XCTAssertEqual(client.turns[1].request.prompt, "Tâche a")
    }

    func testRelaunchNeverFallsBackToAnotherMachine() throws {
        var worker = record("distant", .done)
        worker.connectionID = UUID()
        worker.connectionName = "radis"
        let client = StubAgentClient()
        let manager = try makeManager(client, workers: [worker])
        XCTAssertThrowsError(try manager.relaunchWorker(id: worker.id)) {
            XCTAssertEqual($0 as? CTOWorkerError, .missingSSHConnection("radis"))
        }
        XCTAssertTrue(client.turns.isEmpty)
        XCTAssertEqual(manager.worker(id: worker.id)?.lifecycle, .closed)
    }

    // MARK: /new preserves active and recent workers

    func testNewConversationInCTOPreservesRunningAndRecentWorkersAndReattachesToNextTurn() throws {
        let (view, client, store) = try makeView()

        // Spawn three workers: one stays running, one finishes (closed), one errors (attention).
        let runningWorker = try view.ctoSpawnWorker(.init(name: "Jeu1 · Blender", path: "app", prompt: "Crée l’arène", agent: .claude))
        let closedWorker = try view.ctoSpawnWorker(.init(name: "Lumiable · identité", path: "bin", prompt: "Configure Lumi", agent: .agy))
        let erroredWorker = try view.ctoSpawnWorker(.init(name: "Tests · lint", path: "app", prompt: "Lance lint", agent: .codex))
        XCTAssertEqual(client.turns.count, 3)

        client.turns[1].onComplete(.success(.init(conversationID: "closed-conv-1", responseText: "Identité configurée.")))
        client.turns[2].onComplete(.failure("Timeout réseau"))
        settle()

        // Have an active conversation message in CTO before running /new.
        view.submit(prompt: "Où en sont les agents ?")
        XCTAssertEqual(client.turns.count, 4)
        client.turns[3].onComplete(.success(.init(conversationID: "cto-old-conv", responseText: "En cours.")))
        settle()
        XCTAssertEqual(view.state.conversationID(for: .claude), "cto-old-conv")

        // Run `/new` in CTO.
        view.submit(prompt: "/new")
        settle()

        // Conversation is fresh, previous conversation was archived, but NO worker was killed or lost.
        XCTAssertTrue(view.transcript.messages.isEmpty)
        XCTAssertNil(view.state.conversationID(for: .claude))
        XCTAssertFalse(client.turns[0].handle.cancelled, "Running worker must NOT be cancelled on /new")
        XCTAssertEqual(view.ctoListWorkers().count, 3)
        XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == runningWorker.id })?.status, .running)
        XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == closedWorker.id })?.lifecycle, .closed)
        XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == erroredWorker.id })?.lifecycle, .attention)
        XCTAssertEqual(store.load().ctoWorkers?.count, 3, "Preserved workers must remain persisted on disk after /new")
        XCTAssertFalse(view.activeWorkersBar.isHidden, "Active workers bar must remain visible after /new")
        XCTAssertEqual(view.activeWorkersBar.cards.map(\.worker.id), [runningWorker.id, erroredWorker.id])
        XCTAssertFalse(view.closedWorkersButton.isHidden, "Recent closed workers must remain accessible after /new")

        // Next user prompt in the fresh CTO conversation includes all preserved workers in its roster.
        let turnsBeforeFreshPrompt = client.turns.count
        view.submit(prompt: "Fais le point sur mes agents")
        XCTAssertEqual(client.turns.count, turnsBeforeFreshPrompt + 1)
        let freshTurn = try XCTUnwrap(client.turns.last)
        let freshPrompt = freshTurn.request.prompt
        XCTAssertTrue(freshPrompt.contains(runningWorker.id.uuidString))
        XCTAssertTrue(freshPrompt.contains(closedWorker.id.uuidString))
        XCTAssertTrue(freshPrompt.contains(erroredWorker.id.uuidString))
        freshTurn.onComplete(.success(.init(conversationID: "cto-new-conv", responseText: "Tout est suivi.")))
        settle()

        // Resuming a preserved closed worker from the new CTO session keeps its conversation ID.
        let resumed = try view.ctoSendToWorker(id: closedWorker.id, prompt: "Ajoute un test")
        XCTAssertEqual(resumed.status, .running)
        XCTAssertEqual(client.turns.last?.request.conversationID, "closed-conv-1")

        // When the worker that was already running before `/new` finishes, it still updates and notifies the new CTO session.
        view.ctoCompletionDebounceInterval = 0.02
        client.turns[0].onComplete(.success(.init(conversationID: "run-conv-1", responseText: "Arène prête.")))
        XCTAssertTrue(waitUntil(2.0) {
            view.ctoListWorkers().first(where: { $0.id == runningWorker.id })?.status == .done
                && view.transcript.messages.contains(where: { $0.role == .system && $0.text.contains("Jeu1 · Blender") })
        }, "Running worker finishing after /new must report back to the new CTO session")
    }

    // MARK: Persistence

    func testWorkersSavedBeforeClosingExistedAreSortedCorrectly() throws {
        func legacy(_ status: String) -> String {
            """
            {"id":"\(UUID())","name":"\(status)","agent":"claude","relativePath":"app","directory":"/tmp/app","status":"\(status)",
            "conversationID":"c","lastSummary":"","turns":[],"createdAt":0,"updatedAt":0}
            """
        }
        let json = "[" + ["done", "error", "cancelled", "running"].map(legacy).joined(separator: ",") + "]"
        let old = try JSONDecoder().decode([CTOWorkerRecord].self, from: Data(json.utf8))
        let manager = try makeManager(StubAgentClient(), workers: old)
        XCTAssertEqual(manager.workers.map(\.lifecycle), [.closed, .attention, .attention, .attention])
        XCTAssertEqual(manager.runningCount, 0)
        XCTAssertEqual(manager.workers[3].lastError, "Interrompu lors de la fermeture précédente.")
    }

    func testClosingSurvivesARelaunchOfTheApp() throws {
        let (view, client, store) = try makeView()
        let worker = try view.ctoSpawnWorker(.init(name: "a", path: "app", prompt: "Go", agent: .claude))
        client.turns[0].onComplete(.failure("Quota"))
        settle()
        try view.ctoCloseWorker(id: worker.id)

        let reopened = ChatableView(state: view.state, connection: nil, transcriptStore: store, agentClient: client)
        XCTAssertEqual(reopened.ctoListWorkers().map(\.lifecycle), [.closed])
        XCTAssertTrue(reopened.activeWorkersBar.isHidden)
        XCTAssertEqual(reopened.closedWorkersButton.title, "Terminés (1)")

        // Opening an older conversation keeps the tab's workers on disk too.
        reopened.restoreConversation(.init(id: UUID(), directory: "/tmp", title: "Ancienne", agent: .claude, conversationIDs: [:], messages: [], updatedAt: Date()))
        XCTAssertEqual(store.load().ctoWorkers?.map(\.id), [worker.id])
    }

    // MARK: Processes

    private func makeCLI(_ script: String) throws -> (manager: CTOWorkerManager, pidFile: URL) {
        let root = try makeRoot()
        let cli = root.appendingPathComponent("bin/claude"), pidFile = root.appendingPathComponent("pid")
        try "#!/bin/sh\necho $$ > '\(pidFile.path).tmp'; mv '\(pidFile.path).tmp' '\(pidFile.path)'\n\(script)\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return (CTOWorkerManager(tabID: UUID(), rootDirectory: root.path, connection: nil, agentClient: ChatableCLIClient(resolveExecutable: { _ in cli })), pidFile)
    }

    private func pid(in file: URL) throws -> pid_t {
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: file.path) })
        return try XCTUnwrap(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    func testNoProcessIsLeftOnceTheWorkerIsDoneOrFailed() throws {
        let result = #"{"type":"result","subtype":"success","is_error":false,"result":"Fait","session_id":"s-1"}"#
        for (script, status) in [("echo '\(result)'", CTOWorkerStatus.done), ("echo Quota >&2; exit 3", .error)] {
            let (manager, pidFile) = try makeCLI(script)
            let worker = try spawn(manager, "a")
            let pid = try pid(in: pidFile)
            XCTAssertTrue(waitUntil { manager.worker(id: worker.id)?.status == status })
            XCTAssertFalse(isAlive(pid))
        }
    }

    func testStoppingKillsEvenAProcessThatIgnoresTermination() throws {
        let (manager, pidFile) = try makeCLI("trap '' TERM HUP\nwhile :; do sleep 0.1; done")
        let worker = try spawn(manager, "a")
        let pid = try pid(in: pidFile)
        XCTAssertTrue(isAlive(pid))
        try manager.stopWorker(id: worker.id)
        XCTAssertEqual(manager.worker(id: worker.id)?.lifecycle, .attention)
        XCTAssertTrue(waitUntil { !isAlive(pid) })
    }

    func testQuittingStopsLocalWorkersAndFollowsRemoteOnesAgain() throws {
        let connection = SSHConnection(name: "radis", host: "radis.example")
        let client = StubAgentClient()
        let manager = try makeManager(client)
        let local = try spawn(manager, "local")
        var remote = record("distant", .cancelled)
        remote.connectionID = connection.id
        remote.connectionName = connection.name
        let both = try makeManager(client, workers: [remote])
        both.connectionResolver = { $0 == connection.id ? connection : nil }
        try both.relaunchWorker(id: remote.id)
        var saved: [CTOWorkerRecord] = []
        both.onWorkersChanged = { workers, persist in if persist { saved = workers } }
        client.turns[1].onUpdate(.remoteRunStarted(runID: "run-7"))
        settle()
        XCTAssertEqual(saved.first?.remoteRunID, "run-7")

        manager.suspendAll()
        both.suspendAll()
        XCTAssertTrue(client.turns[0].handle.cancelled)
        XCTAssertEqual(manager.worker(id: local.id)?.lifecycle, .attention)
        XCTAssertTrue(client.turns[1].handle.detached)
        XCTAssertFalse(client.turns[1].handle.cancelled)

        let stored = try JSONDecoder().decode([CTOWorkerRecord].self, from: JSONEncoder().encode(saved))
        let reopened = try makeManager(client, workers: stored)
        reopened.connectionResolver = both.connectionResolver
        XCTAssertEqual(reopened.runningCount, 1)
        reopened.reattachRemoteRuns()
        XCTAssertEqual(client.turns[2].request.runID, "run-7")
        XCTAssertEqual(client.turns[2].request.connection?.id, connection.id)
        client.turns[2].onComplete(.success(.init(conversationID: "c", responseText: "Fini à distance")))
        settle()
        XCTAssertEqual(reopened.workers.first?.lifecycle, .closed)
        XCTAssertNil(reopened.workers.first?.remoteRunID)

        // The machine was removed meanwhile: nothing to follow, the user is told.
        let orphan = try makeManager(client, workers: stored)
        orphan.reattachRemoteRuns()
        XCTAssertEqual(orphan.workers.first?.lifecycle, .attention)
        XCTAssertEqual(client.turns.count, 3)
    }

    // MARK: Orchestrator context

    func testContextSeparatesActiveWorkersFromClosedOnes() throws {
        let workers = [record("actif", .running), record("fini", .done), record("raté", .error), record("classé", .error, closedAt: Date())]
        let roster = CTOPromptBuilder.formatWorkerRoster(workers)
        let order = try ["Agents en cours", "**actif**", "Agents en erreur ou arrêtés", "**raté**", "Agents clôturés", "**classé**", "**fini**"].map {
            try XCTUnwrap(roster.range(of: $0), "\($0) manque").lowerBound
        }
        XCTAssertEqual(order, order.sorted())
        for worker in workers { XCTAssertTrue(roster.contains(worker.id.uuidString)) }

        let idle = CTOPromptBuilder.formatWorkerRoster([record("fini", .done)])
        XCTAssertTrue(idle.contains("Agents en cours : aucun."))
        for remote in [false, true] {
            let prompt = CTOPromptBuilder.systemInstructions(tabID: UUID(), rootDirectory: "/tmp", projects: [], workers: workers, isRemoteSSH: remote)
            XCTAssertTrue(prompt.contains(roster))
            XCTAssertTrue(prompt.contains("ne le présente jamais comme actif"))
            XCTAssertTrue(prompt.contains("même clôturé"))
        }
        XCTAssertTrue(CTOPromptBuilder.workerCompletionPrompt(completedWorkers: [workers[1]], allWorkers: workers, tabID: UUID()).contains("clôturé, reprenable"))
    }

    // MARK: Interface

    func testBarOnlyShowsOpenWorkersAndDisappearsWithTheLastOne() throws {
        let (view, client, _) = try makeView()
        XCTAssertTrue(view.activeWorkersBar.isHidden)
        XCTAssertTrue(view.closedWorkersButton.isHidden)
        for name in ["a", "b"] { try view.ctoSpawnWorker(.init(name: name, path: "app", prompt: "Go", agent: .claude)) }
        XCTAssertEqual(view.activeWorkersBar.cards.map(\.worker.name), ["a", "b"])

        let card = view.activeWorkersBar.cards[0]
        client.turns[0].onUpdate(.activity("Lecture de App.swift"))
        settle(0.2)
        XCTAssertTrue(view.activeWorkersBar.cards[0] === card, "A live update must not replace the card under the pointer")
        XCTAssertEqual(card.worker.headline, "app · Lecture de App.swift")
        XCTAssertFalse(card.stopButton.isHidden)
        XCTAssertTrue(card.closeButton.isHidden)

        client.turns[0].onComplete(.success(.init(conversationID: "c-a", responseText: "Fait")))
        settle()
        XCTAssertEqual(view.activeWorkersBar.cards.map(\.worker.name), ["b"])
        XCTAssertEqual(view.closedWorkersButton.title, "Terminés (1)")
        XCTAssertFalse(view.closedWorkersButton.isHidden)

        let failing = view.activeWorkersBar.cards[0]
        client.turns[1].onComplete(.failure("Quota atteint"))
        settle()
        XCTAssertEqual(failing.worker.headline, "app · Quota atteint")
        XCTAssertTrue(failing.stopButton.isHidden)
        failing.closeButton.performClick(nil)
        XCTAssertTrue(view.activeWorkersBar.isHidden)
        XCTAssertEqual(view.closedWorkersButton.title, "Terminés (2)")
    }

    func testRelaunchingFromTheBarAndRemovingFromTheHistory() throws {
        let done = record("fini", .done), failed = record("raté", .error)
        let (view, client, store) = try makeView(workers: [done, failed])
        view.activeWorkersBar.cards[0].relaunchButton.performClick(nil)
        XCTAssertEqual(client.turns[0].request.conversationID, "c")
        XCTAssertEqual(view.programStatus?.state, .working)

        try view.ctoRelaunchWorker(id: done.id, followUp: "Ajuste le titre")
        XCTAssertEqual(view.activeWorkersBar.cards.map(\.worker.name), ["fini", "raté"])
        XCTAssertTrue(view.closedWorkersButton.isHidden)
        client.turns[1].onComplete(.success(.init(conversationID: "c", responseText: "Ok")))
        settle()
        view.ctoRemoveClosedWorkers()
        XCTAssertEqual(store.load().ctoWorkers?.map(\.id), [failed.id])
    }

    func testClosedListActsOnItsWorkersAndConfirmsBeforeClearing() throws {
        _ = NSApplication.shared
        let old = record("ancien", .done, closedAt: Date(timeIntervalSinceNow: -7200)), recent = record("récent", .error, closedAt: Date())
        let controller = CTOClosedWorkersController(workers: [old, record("actif", .running), recent])
        var events: [String] = []
        controller.onSelect = { events.append("voir \($0.name)") }
        controller.onRelaunch = { events.append("relancer \($0 == recent.id)") }
        controller.onRemove = { events.append("supprimer \($0 == old.id)") }
        controller.onRemoveAll = { events.append("tout") }
        _ = controller.view
        XCTAssertEqual(controller.rows.count, 2)
        XCTAssertTrue(controller.rows[0].accessibilityPerformPress())
        controller.rows[0].relaunchButton.performClick(nil)
        controller.rows[1].removeButton.performClick(nil)
        controller.clearButton.performClick(nil)
        XCTAssertEqual(events, ["voir récent", "relancer true", "supprimer true"])
        controller.clearButton.performClick(nil)
        XCTAssertEqual(events.last, "tout")
        controller.update(workers: [old])
        XCTAssertEqual(controller.rows.count, 1)
        XCTAssertEqual(old.headline, "app · Tout est prêt.", "The summary skips Markdown headings")
    }

    func testInspectorOffersWhatTheStateAllows() throws {
        _ = NSApplication.shared
        let controller = CTOWorkerInspectorController(worker: record("a", .running))
        _ = controller.view
        func visible() -> [Bool] {
            [controller.stopButton, controller.closeButton, controller.relaunchButton, controller.removeButton].map { !$0.isHiddenOrHasHiddenAncestor }
        }
        XCTAssertEqual(visible(), [true, false, false, false])
        controller.update(worker: record("a", .error))
        XCTAssertEqual(visible(), [false, true, true, true])
        controller.update(worker: record("a", .done))
        XCTAssertEqual(visible(), [false, false, true, true])
        var sent: String?
        controller.onRelaunch = { sent = $1 }
        controller.followUpField.stringValue = "Ajoute un test"
        controller.relaunchButton.performClick(nil)
        XCTAssertEqual(sent, "Ajoute un test")
    }

    func testCTOHeaderKeepsOnlyTheEverydayControls() throws {
        let (view, _, _) = try makeView()
        XCTAssertNil(view.agentSelector.superview, "Technical settings live in the popover")
        XCTAssertNotNil(view.historyButton.superview)
        XCTAssertNotNil(view.detailedRepliesButton.superview)
        XCTAssertFalse(view.isDetailedRepliesEnabled)
        XCTAssertNotNil(view.voiceModeButton.superview)
        XCTAssertEqual(view.settingsPill.title, "Claude")
        XCTAssertTrue(view.settingsPill.marks.isEmpty)
        XCTAssertEqual(view.makeMoreMenu().items.map(\.title), ["Nouvelle discussion", "Reprendre dans un terminal"])

        view.setCTOWorkerSettings(.init(agent: .codex, isDynamic: true))
        view.setCTOScreenAccessMode(.control)
        XCTAssertEqual(view.settingsPill.marks.map(\.symbol), ["sparkles", "display"])
        XCTAssertEqual(view.settingsPill.toolTip, "Orchestrateur : Claude\nWorkers : mode dynamique\nÉcran : voir et contrôler")

        let settings = view.makeCTOSettingsController()
        _ = settings.view
        for control in [view.agentSelector, view.modelSelector, view.effortSelector, settings.workers.agentPopup, settings.screen?.modeControl] {
            XCTAssertTrue(try XCTUnwrap(control).isDescendant(of: settings.view))
        }
        XCTAssertEqual(settings.screen?.modeControl.selectedSegment, 2)

        let (direct, _, _) = try makeView(mode: .direct)
        XCTAssertNotNil(direct.agentSelector.superview)
        XCTAssertNotNil(direct.historyButton.superview)
        XCTAssertNil(direct.detailedRepliesButton.superview)
        XCTAssertNil(direct.settingsPill.superview)
    }

    // MARK: Elapsed duration & live timer

    func testElapsedDurationFormattingCoversSecondsMinutesAndHours() {
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(-10), "0s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(.nan), "0s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(0), "0s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(0.9), "0s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(12), "12s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(42), "42s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(59.8), "59s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(60), "1m 00s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(65), "1m 05s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(225), "3m 45s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(750), "12m 30s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(3599), "59m 59s")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(3600), "1h 00m")
        XCTAssertEqual(CTOWorkerRecord.formatElapsedDuration(3840), "1h 04m")
    }

    func testElapsedDurationUsesActiveTurnForResumedWorkerAndFreezesWhenFinished() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let firstTurn = CTOWorkerTurn(
            prompt: "Premier tour",
            startedAt: base,
            finishedAt: base.addingTimeInterval(600)
        )
        let activeTurn = CTOWorkerTurn(
            prompt: "Deuxième tour",
            startedAt: base.addingTimeInterval(700),
            finishedAt: nil
        )
        var resumed = CTOWorkerRecord(
            name: "Repris",
            agent: .claude,
            relativePath: "app",
            directory: "/tmp/app",
            conversationID: "c-1",
            status: .running,
            turns: [firstTurn, activeTurn],
            createdAt: base,
            updatedAt: base.addingTimeInterval(700)
        )
        XCTAssertEqual(resumed.turns.count, 2)
        // 42 seconds into the second turn (742s since worker creation, but only 42s for the active turn).
        XCTAssertEqual(resumed.elapsedDisplay(at: base.addingTimeInterval(742)), "42s")
        XCTAssertEqual(resumed.elapsedDisplay(at: base.addingTimeInterval(925)), "3m 45s")

        // Once the turn ends with an error, the elapsed duration stays frozen even as `now` advances.
        resumed.status = .error
        resumed.turns[1].finishedAt = base.addingTimeInterval(835) // 135s = 2m 15s
        resumed.updatedAt = base.addingTimeInterval(835)
        XCTAssertEqual(resumed.elapsedDisplay(at: base.addingTimeInterval(835)), "2m 15s")
        XCTAssertEqual(resumed.elapsedDisplay(at: base.addingTimeInterval(5000)), "2m 15s")
    }

    func testActiveWorkersBarTimerLifecycleAndCardRendering() throws {
        _ = NSApplication.shared
        let bar = CTOActiveWorkersBar()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        bar.nowProvider = { currentNow }

        XCTAssertFalse(bar.isElapsedTimerRunning, "Idle bar must not run a timer")

        let runningStart = currentNow.addingTimeInterval(-65)
        var runningWorker = CTOWorkerRecord(
            name: "Refonte en-tête très longue pour vérifier la troncature",
            agent: .claude,
            usedModel: "claude-opus-5-6",
            usedEffort: "high",
            relativePath: "app",
            directory: "/tmp/app",
            status: .running,
            liveActivity: "Modification de CTOActiveWorkersBar.swift",
            turns: [CTOWorkerTurn(prompt: "Go", startedAt: runningStart)],
            createdAt: runningStart,
            updatedAt: runningStart
        )
        let failedStart = currentNow.addingTimeInterval(-500)
        let failedEnd = failedStart.addingTimeInterval(135) // 2m 15s
        let failedWorker = CTOWorkerRecord(
            name: "Migration",
            agent: .codex,
            usedModel: "gpt-6.2-sol",
            relativePath: "app",
            directory: "/tmp/app",
            status: .error,
            lastError: "Quota atteint",
            turns: [CTOWorkerTurn(prompt: "Migrate", startedAt: failedStart, finishedAt: failedEnd)],
            createdAt: failedStart,
            updatedAt: failedEnd
        )

        // Only a failed (non-running) worker: bar is visible, timer stays off.
        bar.update(workers: [failedWorker])
        XCTAssertFalse(bar.isHidden)
        XCTAssertFalse(bar.isElapsedTimerRunning, "No running worker -> timer must stay off")
        XCTAssertEqual(bar.cards.count, 1)
        XCTAssertEqual(bar.cards[0].elapsedLabel.stringValue, "2m 15s")

        // Add a running worker: shared timer starts.
        bar.update(workers: [runningWorker, failedWorker])
        XCTAssertTrue(bar.isElapsedTimerRunning, "At least one running worker -> timer must be active")
        XCTAssertEqual(bar.cards.count, 2)
        let runningCard = bar.cards[0]
        let failedCard = bar.cards[1]
        XCTAssertEqual(runningCard.elapsedLabel.stringValue, "1m 05s")
        XCTAssertEqual(failedCard.elapsedLabel.stringValue, "2m 15s")
        XCTAssertEqual(
            runningCard.elapsedLabel.font,
            NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        )

        // Advance time and refresh: running card updates, failed card stays frozen.
        currentNow = currentNow.addingTimeInterval(1)
        bar.refreshElapsedDurations()
        XCTAssertEqual(runningCard.elapsedLabel.stringValue, "1m 06s")
        XCTAssertEqual(failedCard.elapsedLabel.stringValue, "2m 15s")

        // Verify card layout fits within fixed 256x58 bounds without overlapping buttons.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 80),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = bar
        bar.frame = NSRect(x: 0, y: 0, width: 600, height: 74)
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(runningCard.frame.size, NSSize(width: 256, height: 58))
        let elapsedInCard = runningCard.convert(runningCard.elapsedLabel.bounds, from: runningCard.elapsedLabel)
        let stopInCard = runningCard.convert(runningCard.stopButton.bounds, from: runningCard.stopButton)
        let closeInFailedCard = failedCard.convert(failedCard.closeButton.bounds, from: failedCard.closeButton)
        XCTAssertGreaterThan(elapsedInCard.width, 20)
        XCTAssertLessThanOrEqual(elapsedInCard.maxX, stopInCard.minX + 0.5)
        XCTAssertEqual(stopInCard.maxX, runningCard.bounds.maxX - 7, accuracy: 1.5)
        XCTAssertEqual(closeInFailedCard.maxX, failedCard.bounds.maxX - 7, accuracy: 1.5)
        window.contentView = nil

        // Stop the running worker: timer automatically stops.
        runningWorker.status = .cancelled
        runningWorker.turns[0].finishedAt = currentNow
        runningWorker.updatedAt = currentNow
        bar.update(workers: [runningWorker, failedWorker])
        XCTAssertFalse(bar.isElapsedTimerRunning, "Zero running workers -> timer must stop automatically")
        XCTAssertEqual(bar.cards[0].elapsedLabel.stringValue, "1m 06s")

        // Close all workers: bar hides and timer remains off.
        bar.update(workers: [])
        XCTAssertTrue(bar.isHidden)
        XCTAssertFalse(bar.isElapsedTimerRunning)
    }

    /// Writes PNGs in both appearances when `CTO_SNAPSHOT_DIR` is set, for a visual check without launching the app.
    func testRenderSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else { throw XCTSkip("CTO_SNAPSHOT_DIR absent.") }
        var running = record("Refonte de l’en-tête", .done)
        func ran(_ worker: CTOWorkerRecord, _ agent: SessionAgent, _ model: String, _ effort: String?) -> CTOWorkerRecord {
            var copy = worker
            (copy.agent, copy.usedModel, copy.usedEffort) = (agent, model, effort)
            return copy
        }
        let workers = [
            ran(record("Traduction", .done), .agy, "gemini-4-neon-xhigh", nil),
            ran(record("Audit des dépendances", .error, closedAt: Date(timeIntervalSinceNow: -5400)), .codex, "gpt-6.2-sol", "medium"),
            ran(record("Migration", .error), .agy, "gemini-4-neon-xhigh", nil),
        ]
        for (name, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", .darkAqua)] {
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            func write(_ view: NSView, _ file: String, size: NSSize? = nil) throws {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size ?? view.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                window.setContentSize(size ?? view.fittingSize)
                view.layoutSubtreeIfNeeded()
                settle(0.3)
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(file)-\(name).png"))
                window.contentView = nil
            }
            let (view, client, _) = try makeView(workers: workers)
            view.setCTOWorkerSettings(.init(agent: .codex, isDynamic: true))
            view.setCTOScreenAccessMode(.viewOnly)
            for task in ["Refonte de l’en-tête", "Tests du moteur vocal"] {
                running = try view.ctoSpawnWorker(.init(name: task, path: "app", prompt: "Simplifie l’en-tête et garde les contrôles du quotidien.", agent: .claude, effort: "high"))
            }
            client.turns[0].onUpdate(.model("claude-opus-5-6"))
            client.turns[1].onUpdate(.model("claude-sonnet-5-6"))
            client.turns[0].onUpdate(.activity("Modification de ChatableView.swift"))
            client.turns[1].onUpdate(.activity("swift test --filter CTOVoiceEngineTests"))
            settle(0.2)
            try write(view, "onglet", size: NSSize(width: 980, height: 560))
            try write(view, "onglet-etroit", size: NSSize(width: 460, height: 420))
            let (idle, _, _) = try makeView(workers: Array(workers.prefix(2)))
            try write(idle, "repos", size: NSSize(width: 980, height: 420))
            let codex = ChatableAgentConfigSnapshot(agent: .codex, configuredModel: nil, configuredEffort: nil, availableModels: [
                .init(id: "gpt-6-astra", label: "GPT-6-Astra", efforts: ["low", "high", "ultra"]), .init(id: "gpt-6-luna", label: "GPT-6-Luna", efforts: ["low", "high"]),
            ], availableEfforts: ["low", "high"])
            let agy = ChatableAgentConfigSnapshot(agent: .agy, configuredModel: nil, configuredEffort: nil, availableModels: ChatableAgentConfigResolver.parseAgyModelsOutput(
                "gemini-4-neon-low\tGemini Neon (Low)\ngemini-4-neon-medium\tGemini Neon (Medium)\ngemini-4-neon-high\tGemini Neon (High)"
            ), availableEfforts: [])
            let claude = ChatableAgentConfigResolver.loadLocal(for: .claude, home: URL(fileURLWithPath: "/nonexistent"))
            let catalog = [SessionAgent.codex: codex, .agy: agy, .claude: claude]
            catalog.values.forEach(view.applyConfigSnapshot)
            var mixed = CTOWorkerSettings(agent: .codex, isDynamic: true)
            mixed.setProfile(agent: .agy, model: "gemini-4-neon-low", effort: nil, for: .simple, orchestrator: .claude, snapshots: catalog)
            mixed.setProfile(agent: .claude, model: "opus", effort: "high", for: .complex, orchestrator: .claude, snapshots: catalog)
            func settings(_ settings: CTOWorkerSettings) -> NSView {
                view.setCTOWorkerSettings(settings)
                catalog.values.forEach(view.applyConfigSnapshot)
                return view.makeCTOSettingsController().view
            }
            try write(settings(mixed), "reglages")
            try write(settings(.init(agent: .claude, models: ["claude": "opus"])), "reglages-fixe")
            try write(CTOClosedWorkersController(workers: view.ctoListWorkers() + [record("Export", .cancelled, closedAt: Date(timeIntervalSinceNow: -90_000))]).view, "termines")
            let currentHistoryID = UUID()
            let historyEntries: [ChatableArchivedConversation] = [
                .init(
                    id: currentHistoryID,
                    directory: "/tmp/cto",
                    title: "CTO · Ajouter l’accès à l’histor…",
                    agent: .claude,
                    conversationIDs: ["claude": "c-now"],
                    messages: [.init(role: .user, text: "Ajouter l’accès à l’historique des conversations CTO")],
                    updatedAt: Date()
                ),
                .init(
                    id: UUID(),
                    directory: "/tmp/cto",
                    title: "CTO · Audit des performances SSH",
                    agent: .codex,
                    conversationIDs: ["codex": "c-1"],
                    messages: [.init(role: .user, text: "Audit des performances SSH sur radis")],
                    updatedAt: Date(timeIntervalSinceNow: -3600)
                ),
                .init(
                    id: UUID(),
                    directory: "/tmp/cto",
                    title: "CTO · Migration du store Kanban",
                    agent: .agy,
                    conversationIDs: ["agy": "c-2"],
                    messages: [.init(role: .user, text: "Migration du store Kanban vers SQLite")],
                    updatedAt: Date(timeIntervalSinceNow: -86_400)
                ),
            ]
            try write(CTOHistoryPopoverController(conversations: historyEntries, currentThreadID: currentHistoryID).view, "historique")
            try write(CTOHistoryPopoverController(conversations: [], currentThreadID: currentHistoryID).view, "historique-vide")
            try write(CTOWorkerInspectorController(worker: record("Migration", .error)).view, "detail", size: CTOWorkerInspectorController.size)
            try write(CTOWorkerInspectorController(worker: running).view, "detail-en-cours", size: CTOWorkerInspectorController.size)

            // Worker card & inspector with clickable links and screenshots
            let shotURL = URL(fileURLWithPath: directory).appendingPathComponent("tmp-proof-\(name).png")
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 200, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            )!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.systemIndigo.setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 320, height: 200)).fill()
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: NSRect(x: 24, y: 36, width: 272, height: 128), xRadius: 12, yRadius: 12).fill()
            NSGraphicsContext.restoreGraphicsState()
            try rep.representation(using: .png, properties: [:])?.write(to: shotURL)
            defer { try? FileManager.default.removeItem(at: shotURL) }

            var withProof = ran(record("Aperçu dashboard", .done), .claude, "claude-sonnet-5-6", "medium")
            withProof.lastSummary = "Nouvelle page prête sur http://localhost:3000/dashboard et PR #42 ouverte."
            withProof.turns = [CTOWorkerTurn(prompt: "Ajoute la vue dashboard", response: "Feature prête sur [Preview locale](http://localhost:3000/dashboard) et [PR #42](https://github.com/agentdouble/termia/pull/42).")]
            withProof.testLinks = [
                CTOWorkerLink(title: "Preview locale", target: "http://localhost:3000/dashboard"),
                CTOWorkerLink(title: "PR #42", target: "https://github.com/agentdouble/termia/pull/42"),
            ]
            withProof.screenshots = [CTOWorkerScreenshot(path: shotURL.path, title: "Dashboard")]
            let cardContainer = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 190))
            WorkspaceTheme.fill(cardContainer, color: WorkspaceTheme.canvas)
            let cardView = CTOWorkerCardRowView(worker: withProof)
            cardContainer.addSubview(cardView)
            NSLayoutConstraint.activate([
                cardView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor, constant: 12),
                cardView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor, constant: -12),
                cardView.topAnchor.constraint(equalTo: cardContainer.topAnchor, constant: 12),
            ])
            try write(cardContainer, "carte-preuves", size: NSSize(width: 520, height: 190))
            try write(CTOWorkerInspectorController(worker: withProof).view, "detail-preuves", size: CTOWorkerInspectorController.size)

            // Multi-machine agent cards: Ce Mac (local) vs agentia vs windows in CTO bar, chat, and Agents sidebar.
            let agentiaConn = SSHConnection(name: "agentia", host: "agentia.invalid")
            let windowsConn = SSHConnection(name: "windows", host: "windows.invalid")
            let snapshotConnections = [agentiaConn, windowsConn]
            let snapNow = Date()
            var localRunning = ran(record("Refonte cartes", .running), .claude, "claude-opus-5-6", "high")
            localRunning.liveActivity = "Mise en couleur par machine"
            localRunning.turns = [CTOWorkerTurn(prompt: "Refonte", startedAt: snapNow.addingTimeInterval(-42))]
            var agentiaRunning = ran(record("Sync backend", .running), .codex, "gpt-6.2-sol", "medium")
            agentiaRunning.connectionID = agentiaConn.id
            agentiaRunning.connectionName = agentiaConn.name
            agentiaRunning.liveActivity = "Déploiement service API"
            agentiaRunning.turns = [CTOWorkerTurn(prompt: "Sync", startedAt: snapNow.addingTimeInterval(-225))]
            var windowsRunning = ran(record("Build natif", .running), .agy, "gemini-4-neon-medium", nil)
            windowsRunning.connectionID = windowsConn.id
            windowsRunning.connectionName = windowsConn.name
            windowsRunning.liveActivity = "Tests PowerShell SSH"
            windowsRunning.turns = [CTOWorkerTurn(prompt: "Build", startedAt: snapNow.addingTimeInterval(-3840))]
            var pausedWorker = ran(record("Migration SQL", .error), .claude, "claude-sonnet-5-6", "medium")
            pausedWorker.lastError = "Timeout réseau"
            pausedWorker.turns = [CTOWorkerTurn(
                prompt: "Migration",
                startedAt: snapNow.addingTimeInterval(-600),
                finishedAt: snapNow.addingTimeInterval(-465)
            )]
            pausedWorker.updatedAt = snapNow.addingTimeInterval(-465)
            let multiWorkers = [localRunning, agentiaRunning, windowsRunning, pausedWorker]

            let multiRoot = try makeRoot()
            let multiStore = ChatableTranscriptStore(url: multiRoot.appendingPathComponent("multi.json"))
            var multiDoc = ChatableTranscriptDocument()
            multiDoc.ctoWorkers = multiWorkers
            multiDoc.messages = [
                ChatableMessage(role: .user, text: "Lance les trois workers sur Ce Mac, agentia et windows."),
            ] + multiWorkers.prefix(3).map {
                ChatableMessage(role: .workerCard, agent: $0.agent, text: $0.name, workerID: $0.id)
            }
            try multiStore.save(multiDoc)
            let multiView = ChatableView(
                state: ChatableTabState(directory: multiRoot.path, agent: .claude, mode: .cto),
                connection: nil,
                transcriptStore: multiStore,
                agentClient: StubAgentClient()
            )
            multiView.availableConnectionsProvider = { snapshotConnections }
            // Keep running workers active in the bar snapshot (local running workers are normally marked interrupted on disk load).
            multiView.activeWorkersBar.update(workers: multiWorkers)
            try write(multiView, "machines-cto", size: NSSize(width: 1080, height: 520))

            let agentsPanel = SidebarAgentsPanel(frame: NSRect(x: 0, y: 0, width: 240, height: 150))
            WorkspaceTheme.fill(agentsPanel, color: WorkspaceTheme.sidebar)
            agentsPanel.accentColorForItem = { item in
                WorkspaceMachineAccent.color(forConnectionID: item.connectionID, name: item.machineName, in: snapshotConnections)
            }
            let now = Date()
            agentsPanel.update([
                SidebarAgentItem(id: localRunning.id, sessionID: UUID(), agent: .claude, title: "Refonte cartes", subtitle: nil, machineName: nil, connectionID: nil, state: .working, stateChangedAt: now, isSelected: true, projectName: "termia", ctoTabID: multiView.state.id),
                SidebarAgentItem(id: agentiaRunning.id, sessionID: UUID(), agent: .codex, title: "Sync backend", subtitle: nil, machineName: "agentia", connectionID: agentiaConn.id, state: .working, stateChangedAt: now.addingTimeInterval(-5), isSelected: false, projectName: "api", ctoTabID: multiView.state.id),
                SidebarAgentItem(id: windowsRunning.id, sessionID: UUID(), agent: .agy, title: "Build natif", subtitle: nil, machineName: "windows", connectionID: windowsConn.id, state: .working, stateChangedAt: now.addingTimeInterval(-10), isSelected: false, projectName: "win", ctoTabID: multiView.state.id),
            ])
            try write(agentsPanel, "machines-agents", size: NSSize(width: 240, height: 145))
        }
        NSApplication.shared.appearance = nil
    }
}
