import AppKit
import XCTest
import TerminalCore
import MimpliControlCore
@testable import Termia
@testable import ChatableModule

private final class ControlledTurnHandle: ChatableTurnHandle, @unchecked Sendable {
    let lock = NSLock()
    var cancelled = false
    var onCancel: (() -> Void)?

    func cancel() {
        lock.lock()
        let already = cancelled
        cancelled = true
        let cb = onCancel
        lock.unlock()
        if !already { cb?() }
    }
}

private final class ManualCTOAgentClient: ChatableAgentRunning, @unchecked Sendable {
    struct PendingTurn {
        let request: ChatableTurnRequest
        let handle: ControlledTurnHandle
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }

    private let lock = NSLock()
    private var _turns: [PendingTurn] = []
    var onRunTurn: ((Int, ChatableTurnRequest) -> Void)?

    var turns: [PendingTurn] {
        lock.lock()
        defer { lock.unlock() }
        return _turns
    }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let handle = ControlledTurnHandle()
        lock.lock()
        let index = _turns.count
        let entry = PendingTurn(request: request, handle: handle, onUpdate: onUpdate, onComplete: onComplete)
        _turns.append(entry)
        let hook = onRunTurn
        lock.unlock()
        handle.onCancel = {
            onComplete(.cancelled)
        }
        hook?(index, request)
        return handle
    }

    func complete(index: Int, outcome: ChatableTurnOutcome) {
        lock.lock()
        let entry = _turns[index]
        lock.unlock()
        entry.onComplete(outcome)
    }

    func emit(index: Int, update: ChatableStreamUpdate) {
        lock.lock()
        let entry = _turns[index]
        lock.unlock()
        entry.onUpdate(update)
    }
}

final class ChatableCTOTests: XCTestCase {
    private func makeTempWorkspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    func testScopeResolverAcceptsSubfoldersAndRejectsTraversalAndSymlinkEscapes() throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let outside = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: outside) }

        let test1 = root.appendingPathComponent("test1", isDirectory: true)
        let nested = test1.appendingPathComponent("web", isDirectory: true)
        let test2 = root.appendingPathComponent("test2", isDirectory: true)
        let nodeModules = root.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: test2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"),
            withDestinationURL: outside
        )

        let rootResolved = try CTOScopeResolver.resolveLocal(requestedPath: ".", rootDirectory: root.path)
        XCTAssertEqual(rootResolved.directory, root.path)
        XCTAssertEqual(rootResolved.relativePath, ".")

        let subResolved = try CTOScopeResolver.resolveLocal(requestedPath: "test1/web", rootDirectory: root.path)
        XCTAssertEqual(subResolved.directory, nested.path)
        XCTAssertEqual(subResolved.relativePath, "test1/web")

        let absResolved = try CTOScopeResolver.resolveLocal(requestedPath: test2.path, rootDirectory: root.path)
        XCTAssertEqual(absResolved.directory, test2.path)
        XCTAssertEqual(absResolved.relativePath, "test2")

        XCTAssertThrowsError(try CTOScopeResolver.resolveLocal(requestedPath: "../", rootDirectory: root.path)) { error in
            guard case CTOScopeError.outsideRoot = error else {
                return XCTFail("Expected outsideRoot, got \(error)")
            }
        }
        XCTAssertThrowsError(try CTOScopeResolver.resolveLocal(requestedPath: outside.path, rootDirectory: root.path)) { error in
            guard case CTOScopeError.outsideRoot = error else {
                return XCTFail("Expected outsideRoot, got \(error)")
            }
        }
        XCTAssertThrowsError(try CTOScopeResolver.resolveLocal(requestedPath: "escape", rootDirectory: root.path)) { error in
            guard case CTOScopeError.outsideRoot = error else {
                return XCTFail("Expected outsideRoot for symlink escape, got \(error)")
            }
        }
        XCTAssertThrowsError(try CTOScopeResolver.resolveLocal(requestedPath: "missing", rootDirectory: root.path)) { error in
            guard case CTOScopeError.targetNotFound = error else {
                return XCTFail("Expected targetNotFound, got \(error)")
            }
        }

        let discovered = CTOScopeResolver.discoverLocalProjects(in: root.path)
        XCTAssertEqual(discovered.map(\.name), ["test1", "test2"])
        XCTAssertFalse(discovered.contains { $0.name == "node_modules" })
        XCTAssertFalse(discovered.contains { $0.name == "escape" })
    }

    func testScopeResolverCreatesIsolatedGitWorktreeInsideProject() throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = root.appendingPathComponent("test1", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [
            ["init", "--quiet"],
            ["-c", "commit.gpgsign=false", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
             "commit", "--quiet", "--allow-empty", "-m", "Init"],
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo.path] + args
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        let tabID = UUID()
        let workerID = UUID()
        let wt = try CTOScopeResolver.createLocalWorktree(
            targetDirectory: repo.path,
            tabID: tabID,
            workerID: workerID,
            slug: "refonte header"
        )
        defer {
            let clean = Process()
            clean.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            clean.arguments = ["-C", repo.path, "worktree", "remove", "--force", wt.path]
            try? clean.run()
            clean.waitUntilExit()
            let base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/share/termish/cto-worktrees/\(tabID.uuidString.lowercased())")
            try? FileManager.default.removeItem(at: base)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: wt.path))
        XCTAssertTrue(wt.branch.hasPrefix("cto/refonte-header-"))
        XCTAssertFalse(wt.sourceHasChanges)

        let discovered = CTOScopeResolver.discoverLocalProjects(in: root.path)
        XCTAssertEqual(discovered.first?.name, "test1")
        XCTAssertEqual(discovered.first?.isGitRepo, true)
    }

    func testCTOActionBlockParserExtractsSpawnSendAndStopDirectives() {
        let workerID = UUID()
        let markdown = """
        Je lance les agents demandés.

        ```cto-action
        [
          {"action":"spawn","name":"test1 · dark mode","path":"test1","agent":"claude","isolated":true,"prompt":"Ajoute le mode sombre"},
          {"action":"send","worker_id":"\(workerID.uuidString)","prompt":"Passe le bouton en bleu"},
          {"action":"stop","worker_id":"\(workerID.uuidString)"}
        ]
        ```
        """
        let directives = CTOActionBlockParser.parse(from: markdown)
        XCTAssertEqual(directives.count, 3)
        XCTAssertEqual(
            directives[0],
            .spawn(
                name: "test1 · dark mode",
                path: "test1",
                prompt: "Ajoute le mode sombre",
                agent: .claude,
                model: nil,
                effort: nil,
                isolated: true
            )
        )
        XCTAssertEqual(directives[1], .send(workerID: workerID, prompt: "Passe le bouton en bleu"))
        XCTAssertEqual(directives[2], .stop(workerID: workerID))
    }

    func testChatableTabStateAndOSC7503SupportCTOModeBackwardsCompatibly() throws {
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","directory":"/tmp/proj","agent":"claude"}"#
        let legacy = try JSONDecoder().decode(ChatableTabState.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.mode, .direct)
        XCTAssertEqual(legacy.tabTitle, "Claude · proj")

        let ctoState = ChatableTabState(directory: "/tmp/proj", agent: .agy, mode: .cto)
        XCTAssertEqual(ctoState.tabTitle, "CTO · proj")

        let terminal = Terminal()
        var payloads: [String] = []
        terminal.onChatableOpen = { payloads.append($0) }
        let json = #"{"cwd":"/Users/jeremy/Projects","agent":"codex","mode":"cto","prompt":"Audit","split":true}"#
        let b64 = Data(json.utf8).base64EncodedString()
        _ = terminal.feed(Array("\u{1b}]7503;\(b64)\u{07}".utf8))

        let decoded = try XCTUnwrap(ChatableCommandPayload.decode(from: try XCTUnwrap(payloads.first)))
        XCTAssertEqual(decoded.resolvedMode, .cto)
        XCTAssertEqual(decoded.resolvedAgent, .codex)
        XCTAssertEqual(decoded.resolvedDirectory, "/Users/jeremy/Projects")
        XCTAssertEqual(decoded.resolvedPrompt, "Audit")
        XCTAssertEqual(decoded.split, true)
    }

    @MainActor func testWorkerManagerSpawnsParallelWorkersAndResumesConversationID() throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let test1 = root.appendingPathComponent("test1", isDirectory: true)
        let test2 = root.appendingPathComponent("test2", isDirectory: true)
        try FileManager.default.createDirectory(at: test1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: test2, withIntermediateDirectories: true)

        let client = ManualCTOAgentClient()
        let manager = CTOWorkerManager(tabID: UUID(), rootDirectory: root.path, connection: nil, agentClient: client)

        var finished: [CTOWorkerRecord] = []
        let bothDone = expectation(description: "both parallel workers finish")
        bothDone.expectedFulfillmentCount = 2
        manager.onWorkerFinished = { worker in
            finished.append(worker)
            bothDone.fulfill()
        }

        let w1 = try manager.spawnWorker(CTOWorkerSpawnOptions(name: "test1 · header", path: "test1", prompt: "Refais le header", agent: .claude))
        let w2 = try manager.spawnWorker(CTOWorkerSpawnOptions(name: "test2 · tests", path: "test2", prompt: "Corrige les tests", agent: .codex))

        XCTAssertEqual(manager.runningCount, 2)
        XCTAssertEqual(client.turns.count, 2)
        XCTAssertEqual(client.turns[0].request.directory, test1.path)
        XCTAssertEqual(client.turns[1].request.directory, test2.path)

        // Cannot send a follow-up while still running
        XCTAssertThrowsError(try manager.sendToWorker(id: w1.id, prompt: "Encore"))
        // Cannot remove while still running
        XCTAssertThrowsError(try manager.removeWorker(id: w1.id))

        client.emit(index: 0, update: .conversationID("claude-conv-1"))
        client.emit(index: 0, update: .activity("Modification de Header.swift"))
        client.complete(index: 0, outcome: .success(ChatableTurnResult(conversationID: "claude-conv-1", responseText: "Header refait.")))
        client.complete(index: 1, outcome: .success(ChatableTurnResult(conversationID: "codex-thr-2", responseText: "Tests verts.")))

        wait(for: [bothDone], timeout: 3)

        XCTAssertEqual(manager.runningCount, 0)
        XCTAssertEqual(finished.count, 2)
        XCTAssertEqual(manager.worker(id: w1.id)?.conversationID, "claude-conv-1")
        XCTAssertEqual(manager.worker(id: w1.id)?.isResumable, true)

        // Resume w1 with a follow-up change — must preserve exact conversationID and directory!
        let resumedDone = expectation(description: "resumed worker completes")
        manager.onWorkerFinished = { worker in
            XCTAssertEqual(worker.id, w1.id)
            XCTAssertEqual(worker.turns.count, 2)
            resumedDone.fulfill()
        }

        _ = try manager.sendToWorker(id: w1.id, prompt: "Mets le bouton en bleu")
        XCTAssertEqual(client.turns.count, 3)
        XCTAssertEqual(client.turns[2].request.conversationID, "claude-conv-1")
        XCTAssertEqual(client.turns[2].request.directory, test1.path)
        XCTAssertEqual(client.turns[2].request.agent, .claude)

        client.complete(index: 2, outcome: .success(ChatableTurnResult(conversationID: "claude-conv-1", responseText: "Bouton passé en bleu.")))
        wait(for: [resumedDone], timeout: 3)

        XCTAssertEqual(manager.worker(id: w1.id)?.lastSummary, "Bouton passé en bleu.")
        try manager.removeWorker(id: w2.id)
        XCTAssertEqual(manager.workers.count, 1)
    }

    @MainActor func testCTOChatableViewInjectsContextAndAutoWakesWhenWorkerFinishes() throws {
        _ = NSApplication.shared
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("test1"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("test2"), withIntermediateDirectories: true)

        let client = ManualCTOAgentClient()
        let tab = ChatableTabState(directory: root.path, agent: .agy, mode: .cto)
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        let view = ChatableView(state: tab, connection: nil, transcriptStore: store, agentClient: client)
        view.ctoCompletionDebounceInterval = 0.02
        view.controlEnvironmentProvider = { ["MIMPLI_CONTROL_CONFIG": "/tmp/fake.json"] }

        // Turn 0: User speaks to CTO
        view.submit(prompt: "Fais une refonte sur test1")
        XCTAssertEqual(client.turns.count, 1)
        let firstReq = client.turns[0].request
        XCTAssertTrue(firstReq.prompt.contains("[Contexte CTO — Orchestrateur Termiable]"))
        XCTAssertTrue(firstReq.prompt.contains("test1"))
        XCTAssertTrue(firstReq.prompt.contains("test2"))
        XCTAssertTrue(firstReq.prompt.contains(tab.id.uuidString))
        XCTAssertEqual(firstReq.extraEnvironment["MIMPLI_CTO_TAB_ID"], tab.id.uuidString)
        XCTAssertEqual(firstReq.extraEnvironment["MIMPLI_CONTROL_CONFIG"], "/tmp/fake.json")
        // User transcript message stays clean without boilerplate
        XCTAssertEqual(view.transcript.messages.first?.text, "Fais une refonte sur test1")

        // CTO spawns a headless worker mid-turn (simulating `mimpli call cto_worker_spawn`)
        let worker = try view.ctoSpawnWorker(CTOWorkerSpawnOptions(
            name: "test1 · refonte",
            path: "test1",
            prompt: "Refais la page d'accueil",
            agent: .claude
        ))
        XCTAssertEqual(client.turns.count, 2) // index 0 = CTO, index 1 = worker
        XCTAssertEqual(view.programStatus?.state, .working)

        // CTO finishes Turn 0 while worker is still running -> programStatus stays .working because worker is active!
        let ctoTurn0Done = expectation(description: "CTO finishes turn 0")
        client.complete(index: 0, outcome: .success(ChatableTurnResult(
            conversationID: "cto-conv-1",
            responseText: "J’ai lancé Claude sur test1, je te préviens dès qu’il a fini."
        )))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { ctoTurn0Done.fulfill() }
        wait(for: [ctoTurn0Done], timeout: 2)
        XCTAssertFalse(view.isRunning)
        XCTAssertEqual(view.programStatus?.state, .working)

        // Now worker completes -> CTO must auto-wake with a `.system` event row and resume `cto-conv-1`!
        let ctoWokeUp = expectation(description: "CTO wakes up on worker completion")
        client.onRunTurn = { idx, req in
            if idx == 2 {
                XCTAssertEqual(req.conversationID, "cto-conv-1")
                XCTAssertTrue(req.prompt.contains("[Événement CTO"))
                XCTAssertTrue(req.prompt.contains(worker.id.uuidString))
                XCTAssertTrue(req.prompt.contains("Page d'accueil refaite."))
                ctoWokeUp.fulfill()
            }
        }
        client.complete(index: 1, outcome: .success(ChatableTurnResult(
            conversationID: "worker-conv-1",
            responseText: "Page d'accueil refaite."
        )))
        wait(for: [ctoWokeUp], timeout: 3)

        // Complete CTO's synthesis turn
        let synthesisDone = expectation(description: "CTO completes synthesis")
        client.complete(index: 2, outcome: .success(ChatableTurnResult(
            conversationID: "cto-conv-1",
            responseText: "C’est fait sur test1 : la page d’accueil a été refaite."
        )))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { synthesisDone.fulfill() }
        wait(for: [synthesisDone], timeout: 2)

        XCTAssertTrue(view.transcript.messages.contains { $0.role == .system && $0.text.contains("test1 · refonte") })
        XCTAssertEqual(view.transcript.messages.last?.text, "C’est fait sur test1 : la page d’accueil a été refaite.")
        XCTAssertEqual(view.ctoListWorkers().first?.conversationID, "worker-conv-1")
    }

    @MainActor func testWorkspaceControlToolsDriveCTOWorkersEndToEnd() async throws {
        _ = NSApplication.shared
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let projRoot = root.appendingPathComponent("workspace", isDirectory: true)
        let test1 = projRoot.appendingPathComponent("test1", isDirectory: true)
        try FileManager.default.createDirectory(at: test1, withIntermediateDirectories: true)

        let suite = "Mimpli.CTOControlTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)

        for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try "export PATH=/usr/bin:/bin\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let originalZdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", root.path, 1)
        defer {
            if let originalZdotdir { setenv("ZDOTDIR", originalZdotdir, 1) } else { unsetenv("ZDOTDIR") }
        }

        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        let attached = try await controller.performControl("mimpli_project_attach", arguments: ["path": projRoot.path])
        let projectID = try XCTUnwrap(attached["id"] as? String)
        let session = try await controller.performControl("mimpli_session_create", arguments: ["project_id": projectID])
        let sessionID = try XCTUnwrap(session["id"] as? String)

        let opened = try await controller.performControl("mimpli_chatable_open", arguments: [
            "session_id": sessionID,
            "directory": projRoot.path,
            "agent": "agy",
            "mode": "cto",
        ])
        XCTAssertEqual(opened["mode"] as? String, "cto")
        let tabIDStr = try XCTUnwrap(opened["tab_id"] as? String)
        let tabID = try XCTUnwrap(UUID(uuidString: tabIDStr))

        let client = ManualCTOAgentClient()
        let chatView = try XCTUnwrap(controller.chatableViews[tabID])
        chatView.agentClient = client
        chatView.ctoCompletionDebounceInterval = 60 // prevent auto-wakeup race during manual read/send checks

        let spawned = try await controller.performControl("mimpli_cto_worker_spawn", arguments: [
            "tab_id": tabIDStr,
            "name": "test1 · feature",
            "path": "test1",
            "agent": "claude",
            "prompt": "Ajoute la feature",
        ])
        let workerIDStr = try XCTUnwrap(spawned["worker_id"] as? String)
        XCTAssertEqual(spawned["status"] as? String, "running")
        XCTAssertEqual(spawned["relative_path"] as? String, "test1")

        let listed = try await controller.performControl("mimpli_cto_worker_list", arguments: ["tab_id": tabIDStr])
        XCTAssertEqual(listed["running_count"] as? Int, 1)

        // Complete worker turn
        client.complete(index: 0, outcome: .success(ChatableTurnResult(conversationID: "c-1", responseText: "Feature OK.")))
        try await Task.sleep(nanoseconds: 80_000_000)

        let read = try await controller.performControl("mimpli_cto_worker_read", arguments: [
            "tab_id": tabIDStr,
            "worker_id": workerIDStr,
        ])
        XCTAssertEqual(read["status"] as? String, "done")
        XCTAssertEqual(read["conversation_id"] as? String, "c-1")
        XCTAssertEqual(read["last_summary"] as? String, "Feature OK.")

        // Resume via cto_worker_send
        let resumed = try await controller.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": tabIDStr,
            "worker_id": workerIDStr,
            "prompt": "Ajuste le style",
        ])
        XCTAssertEqual(resumed["status"] as? String, "running")
        XCTAssertEqual(client.turns.count, 2)
        XCTAssertEqual(client.turns[1].request.conversationID, "c-1")

        // Stop & remove
        let stopped = try await controller.performControl("mimpli_cto_worker_stop", arguments: [
            "tab_id": tabIDStr,
            "worker_id": workerIDStr,
        ])
        XCTAssertEqual(stopped["status"] as? String, "cancelled")

        let removed = try await controller.performControl("mimpli_cto_worker_remove", arguments: [
            "tab_id": tabIDStr,
            "worker_id": workerIDStr,
        ])
        XCTAssertEqual(removed["removed_worker_id"] as? String, workerIDStr)

        let afterList = try await controller.performControl("mimpli_cto_worker_list", arguments: ["tab_id": tabIDStr])
        XCTAssertEqual((afterList["workers"] as? [[String: Any]])?.count, 0)
    }

    func testRemoteSessionResourcesBundleCtoCommand() throws {
        let files = try RemoteSessionResources.files()
        let encoded = try XCTUnwrap(files["bin/cto"])
        let raw = try XCTUnwrap(Data(base64Encoded: encoded))
        let script = String(decoding: raw, as: UTF8.self)
        XCTAssertTrue(script.contains(#""mode": "cto""#))
        XCTAssertTrue(script.contains("7503;"))
    }
}
