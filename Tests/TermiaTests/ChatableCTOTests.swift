import AVFoundation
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
        XCTAssertEqual(read["lifecycle"] as? String, "closed")
        XCTAssertEqual(read["conversation_id"] as? String, "c-1")
        XCTAssertEqual(read["last_summary"] as? String, "Feature OK.")

        // Resume via cto_worker_send
        let resumed = try await controller.performControl("mimpli_cto_worker_send", arguments: [
            "tab_id": tabIDStr,
            "worker_id": workerIDStr,
            "prompt": "Ajuste le style",
        ])
        XCTAssertEqual(resumed["status"] as? String, "running")
        XCTAssertEqual(resumed["lifecycle"] as? String, "active")
        XCTAssertEqual(client.turns.count, 2)
        XCTAssertEqual(client.turns[1].request.conversationID, "c-1")

        // Stop & remove
        let stopped = try await controller.performControl("mimpli_cto_worker_stop", arguments: [
            "tab_id": tabIDStr,
            "worker_id": workerIDStr,
        ])
        XCTAssertEqual(stopped["status"] as? String, "cancelled")
        XCTAssertEqual(stopped["lifecycle"] as? String, "attention")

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

    func testVADStateMachineDetectsUtteranceRejectsBlipsAndRespectsCooldown() {
        var vad = CTOVADStateMachine(speechThreshold: 0.45, silenceDuration: 1.0, minimumSpeechDuration: 0.25, postAssistantCooldown: 0.4)

        // Short noise blip (0.1s) should not emit speechEnded
        XCTAssertEqual(vad.process(probability: 0.8, at: 1.0, gated: false), .speechStarted)
        XCTAssertNil(vad.process(probability: 0.8, at: 1.1, gated: false))
        XCTAssertNil(vad.process(probability: 0.1, at: 2.2, gated: false))

        // Real utterance (0.6s) followed by 1.0s silence -> emits speechEnded
        XCTAssertEqual(vad.process(probability: 0.9, at: 3.0, gated: false), .speechStarted)
        XCTAssertNil(vad.process(probability: 0.85, at: 3.6, gated: false))
        XCTAssertNil(vad.process(probability: 0.1, at: 4.2, gated: false))
        if case .speechEnded(let duration) = vad.process(probability: 0.05, at: 4.65, gated: false) {
            XCTAssertEqual(duration, 0.6, accuracy: 0.01)
        } else {
            XCTFail("Expected speechEnded after silenceDuration")
        }

        // Echo cooldown after assistant stops speaking
        vad.noteAssistantStoppedSpeaking(at: 10.0)
        XCTAssertNil(vad.process(probability: 0.95, at: 10.2, gated: false))
        XCTAssertEqual(vad.process(probability: 0.95, at: 10.5, gated: false), .speechStarted)
    }

    func testSpeechTextCleanerStripsMarkdownCodeAndSplitsNaturalSentences() {
        let md = """
        ## Résultat
        J'ai lancé **Claude** sur `test1` ([voir](https://example.com)).

        ```cto-action
        {"action":"spawn","name":"test1","path":"test1","prompt":"Fix"}
        ```

        - Tout compile proprement !
        - Tu veux que je regarde `test2` ?
        """
        let sentences = CTOSpeechTextCleaner.sentences(from: md)
        XCTAssertEqual(sentences.count, 3)
        XCTAssertFalse(sentences.joined(separator: " ").contains("cto-action"))
        XCTAssertFalse(sentences.joined(separator: " ").contains("https://"))
        XCTAssertTrue(sentences[0].contains("Claude"))
        XCTAssertTrue(sentences[1].contains("Tout compile proprement"))
        XCTAssertTrue(sentences[2].contains("test2"))
    }

    func testOrchestrationGuideLoadsAgentsMDAndVoicePromptStaysConcise() throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        try "Toujours utiliser Claude pour frontend et Codex pour backend.\n".write(
            to: root.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )
        let guide = try XCTUnwrap(CTOScopeResolver.loadLocalOrchestrationGuide(in: root.path))
        XCTAssertEqual(guide.filename, "AGENTS.md")
        XCTAssertTrue(guide.content.contains("Claude pour frontend"))

        let prompt = CTOPromptBuilder.wrapUserPrompt(
            "Lance le refactor",
            tabID: UUID(),
            rootDirectory: root.path,
            projects: [],
            workers: [],
            isRemoteSSH: false,
            includeFullSystemInstructions: true,
            orchestrationGuide: guide,
            voiceMode: true
        )
        XCTAssertTrue(prompt.contains("Consignes locales du dossier (`AGENTS.md`)"))
        XCTAssertTrue(prompt.contains("Claude pour frontend"))
        XCTAssertTrue(prompt.contains("[Mode Vocal actif]"))
        XCTAssertTrue(prompt.contains("1 à 3 phrases"))
    }

    @MainActor func testSpawningWorkerInsertsLiveInlineCardInCTOChatTranscript() throws {
        _ = NSApplication.shared
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("test1"), withIntermediateDirectories: true)

        let client = ManualCTOAgentClient()
        let tab = ChatableTabState(directory: root.path, agent: .agy, mode: .cto)
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        let view = ChatableView(state: tab, connection: nil, transcriptStore: store, agentClient: client)

        XCTAssertFalse(view.voiceModeButton.isHidden)
        let worker = try view.ctoSpawnWorker(CTOWorkerSpawnOptions(
            name: "test1 · UI",
            path: "test1",
            prompt: "Ajuste le bouton",
            agent: .claude
        ))
        let cardMessage = view.transcript.messages.first { $0.role == .workerCard && $0.workerID == worker.id }
        XCTAssertNotNil(cardMessage)
    }

    func testLocalVoiceDaemonRoundTripsKokoroTTSSileroVADAndWhisperTurbo() throws {
        let pythonPath = CTOVoiceDaemonClient.defaultVenvPythonPath()
        guard FileManager.default.isExecutableFile(atPath: pythonPath) else {
            throw XCTSkip("Environnement vocal local non installé.")
        }

        let daemon = CTOVoiceDaemonClient()
        defer { daemon.stop() }

        let readyExp = expectation(description: "voice daemon ready")
        var readyCaps = CTOVoiceCapabilities()
        daemon.onCapabilitiesChanged = { caps in
            if caps.daemonConnected {
                readyCaps = caps
                readyExp.fulfill()
            }
        }

        XCTAssertTrue(daemon.start(pythonPath: pythonPath))
        wait(for: [readyExp], timeout: 20)
        XCTAssertTrue(readyCaps.sileroVAD)
        XCTAssertTrue(readyCaps.kokoro)
        XCTAssertTrue(readyCaps.whisperTurbo)
        XCTAssertEqual(readyCaps.kokoroVoices.first, "ff_siwis", "French voice ff_siwis must always be first in Kokoro voice list")

        // 1. Stream French speech with Kokoro, even if a stale English voice ID was sent with lang=fr-fr
        final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }
        func speak(_ engine: String, voice: String) -> [Int16] {
            let done = expectation(description: "\(engine) tts")
            let pcm = Box(Data())
            daemon.synthesize(text: "Bonjour, les agents sont prêts.", engine: engine, voice: voice, onChunk: { chunk, rate in
                XCTAssertEqual(rate, 24_000)
                pcm.value.append(chunk)
            }, completion: { result in
                if case .failure(let error) = result { XCTFail("\(engine) failed: \(error)") }
                done.fulfill()
            })
            wait(for: [done], timeout: 30)
            return pcm.value.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        }
        var voices = [speak("kokoro", voice: "af_alloy")]
        if readyCaps.naturalVoice {
            XCTAssertEqual(readyCaps.naturalVoices, ["claire", "hugo"])
            voices.append(speak("natural", voice: "claire"))
        }

        // 2. Whisper Turbo understands each of them
        for samples in voices {
            XCTAssertGreaterThan(samples.count, 12_000)
            let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent("cto-test-\(UUID()).wav")
            defer { try? FileManager.default.removeItem(at: wavURL) }
            try CTOVoiceWAVWriter.writePCM16Mono(samples, sampleRate: 24_000, to: wavURL)
            let text = try transcript(of: wavURL, with: daemon)
            XCTAssertTrue(text.lowercased().contains("bonjour"), "Expected 'bonjour' in transcript: \(text)")
        }

        // 3. Silence gives nothing back: neither the vocabulary prompt nor a subtitle credit
        let silenceURL = FileManager.default.temporaryDirectory.appendingPathComponent("cto-test-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: silenceURL) }
        let noise = (0..<32_000).map { _ in Int16.random(in: -150...150) }
        try CTOVoiceWAVWriter.writePCM16Mono(noise, to: silenceURL)
        XCTAssertEqual(try transcript(of: silenceURL, with: daemon), "")
    }

    private func transcript(of url: URL, with daemon: CTOVoiceDaemonClient) throws -> String {
        final class Box: @unchecked Sendable { var result: Result<String, Error>? }
        let done = expectation(description: "whisper turbo transcribe")
        let box = Box()
        let prompt = CTOVoiceVocabulary.whisperInitialPrompt(language: "fr", dynamicTerms: [], customCSV: "")
        daemon.transcribe(wavURL: url, language: "fr", initialPrompt: prompt) { result in
            box.result = result
            done.fulfill()
        }
        wait(for: [done], timeout: 45)
        return try XCTUnwrap(box.result).get()
    }

    /// Two dictations in a row: the second must not start with the first, and neither may lose its last words.
    func testEachDictationOnlyContainsItsOwnWords() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("SpeechAnalyzer absent.") }
        final class Box: @unchecked Sendable { var text = ""; var partials: [String] = [] }
        func dictate(_ sentence: String) throws -> Box {
            let samples = try Self.spokenSamples(sentence)
            let transcriber = try XCTUnwrap(CTOLiveTranscriberFactory.make(localeIdentifier: "fr-FR", contextualTerms: []))
            let box = Box()
            transcriber.onPartialText = { box.partials.append($0) }
            for start in stride(from: 0, to: samples.count, by: 1600) {
                transcriber.append(Array(samples[start..<min(start + 1600, samples.count)]))
            }
            let done = expectation(description: sentence)
            transcriber.finish { box.text = $0.lowercased(); done.fulfill() }
            wait(for: [done], timeout: 10)
            return box
        }
        let first = try dictate("Lance les tests sur le projet principal.")
        guard !first.text.isEmpty else { throw XCTSkip("Modèle vocal français d’Apple non installé.") }
        XCTAssertTrue(first.text.contains("principal"), first.text)
        let second = try dictate("Ouvre une nouvelle session demain matin.")
        XCTAssertTrue(second.text.contains("matin"), second.text)
        XCTAssertFalse(second.text.contains("tests"), second.text)
        XCTAssertFalse(second.partials.contains { $0.lowercased().contains("tests") })
    }

    private static func spokenSamples(_ sentence: String) throws -> [Int16] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cto-say-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Thomas", "--data-format=LEI16@16000", "-o", url.path, sentence]
        try say.run()
        say.waitUntilExit()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.int16ChannelData)[0], count: Int(buffer.frameLength)))
    }

    @MainActor func testPlayerSpeaksSentencesInOneGoAndStopsAtOnce() throws {
        let pythonPath = CTOVoiceDaemonClient.defaultVenvPythonPath()
        guard FileManager.default.isExecutableFile(atPath: pythonPath) else { throw XCTSkip("Environnement vocal local non installé.") }
        let daemon = CTOVoiceDaemonClient()
        defer { daemon.stop() }
        let player = CTOSpeechPlayer(daemon: daemon)
        player.volume = 0
        daemon.onCapabilitiesChanged = { _ in player.pump() }
        var changes: [(speaking: Bool, at: Date)] = []
        var settled = expectation(description: "spoken")
        player.onSpeakingChanged = { speaking in
            changes.append((speaking, Date()))
            if !speaking { settled.fulfill() }
        }
        var drained = 0
        player.onDrained = { if !changes.isEmpty { drained += 1 } }
        let preferences = CTOVoicePreferences()
        XCTAssertTrue(daemon.start(pythonPath: pythonPath))
        // Asked before the models are ready: it must wait for them, not fall back to the system voice.
        player.enqueue(["Bonjour, les agents sont prêts.", "Je lance la suite."], preferences: preferences)
        XCTAssertTrue(changes.isEmpty)
        wait(for: [settled], timeout: 40)
        XCTAssertEqual(changes.map(\.speaking), [true, false], "No silence between the two sentences")
        XCTAssertEqual(drained, 1, "The next reply may start")
        XCTAssertGreaterThan(changes[1].at.timeIntervalSince(changes[0].at), 2)

        settled = expectation(description: "stopped")
        changes = []
        let asked = Date()
        player.enqueue(["Cette phrase est volontairement assez longue pour être interrompue avant sa fin."], preferences: preferences)
        while changes.isEmpty, Date().timeIntervalSince(asked) < 10 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        print("Délai du premier son : \(Date().timeIntervalSince(asked)) s")
        player.stop()
        wait(for: [settled], timeout: 1)
        XCTAssertEqual(changes.map(\.speaking), [true, false])
    }

    func testReplyIsSpokenSentenceBySentenceWithoutRepeating() {
        var feed = CTOSpeechFeed()
        XCTAssertEqual(feed.sentences(in: "J'ai lancé deux ag", isComplete: false), [])
        XCTAssertEqual(feed.sentences(in: "J'ai lancé deux agents. Le premier corr", isComplete: false), ["J'ai lancé deux agents."])
        let withAction = "J'ai lancé deux agents. Le premier corrige la dictée. Voilà.\n```cto-action\n{\"action\":\"spawn. Secret. \""
        XCTAssertEqual(feed.sentences(in: withAction, isComplete: false), ["Le premier corrige la dictée."])
        XCTAssertEqual(feed.sentences(in: "J'ai lancé deux agents. Le premier corrige la dictée. Voilà.", isComplete: true), ["Voilà."])

        feed.reset()
        XCTAssertEqual(feed.sentences(in: "J'ai lancé deux agents. Suite", isComplete: false).count, 1)
        feed.silence()
        XCTAssertEqual(feed.sentences(in: "J'ai lancé deux agents. Suite de la réponse.", isComplete: true), [])
    }

    @MainActor func testManualReviewKeepsTwoSentencesDictatedInARow() {
        _ = NSApplication.shared
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        var sent: String?
        overlay.onSendDraft = { sent = $0 }
        overlay.presentEditableDraft("Lance les tests.", mode: .manual)
        overlay.presentEditableDraft("Puis publie.", mode: .manual)
        overlay.confirmCurrentDraft()
        XCTAssertEqual(sent, "Lance les tests. Puis publie.")
    }

    @MainActor func testCTOConfigurableLocalAndRemoteTargetsScopeWorkersAndPrompt() throws {
        _ = NSApplication.shared
        let primary = try makeTempWorkspace()
        let secondary = try makeTempWorkspace()
        defer {
            try? FileManager.default.removeItem(at: primary)
            try? FileManager.default.removeItem(at: secondary)
        }
        let sub = secondary.appendingPathComponent("api", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let client = ManualCTOAgentClient()
        let tab = ChatableTabState(directory: primary.path, agent: .agy, mode: .cto)
        let store = ChatableTranscriptStore(url: primary.appendingPathComponent("transcript.json"))
        let view = ChatableView(state: tab, connection: nil, transcriptStore: store, agentClient: client)

        let localTarget = CTOScopeTarget(label: "backend-extra", directory: secondary.path)
        let remoteConnID = UUID()
        let remoteTarget = CTOScopeTarget(
            label: "radis:formable",
            directory: "/Users/radis/Projets/formable",
            connectionID: remoteConnID,
            connectionName: "radis"
        )
        view.addCTOTarget(localTarget)
        view.addCTOTarget(remoteTarget)
        XCTAssertEqual(view.state.ctoTargets?.count, 2)

        // Prompt includes both local and remote SSH configured targets
        view.submit(prompt: "Liste les projets")
        XCTAssertEqual(client.turns.count, 1)
        XCTAssertTrue(client.turns[0].request.prompt.contains(localTarget.id.uuidString))
        XCTAssertTrue(client.turns[0].request.prompt.contains("radis:formable"))
        XCTAssertTrue(client.turns[0].request.prompt.contains("/Users/radis/Projets/formable"))

        // Spawning by explicit target_id resolves inside secondary folder
        let w1 = try view.ctoSpawnWorker(CTOWorkerSpawnOptions(
            name: "extra api",
            path: "api",
            prompt: "Inspecte l'API",
            agent: .claude,
            targetID: localTarget.id
        ))
        XCTAssertEqual(w1.directory, sub.path)
        XCTAssertEqual(w1.targetID, localTarget.id)
        XCTAssertEqual(w1.relativePath, "backend-extra/api")

        // Spawning by target label prefix also resolves cleanly
        let w2 = try view.ctoSpawnWorker(CTOWorkerSpawnOptions(
            name: "extra root",
            path: "backend-extra/api",
            prompt: "Audit",
            agent: .codex
        ))
        XCTAssertEqual(w2.directory, sub.path)
        XCTAssertEqual(w2.targetID, localTarget.id)

        // Traversal outside secondary target is still strictly rejected
        XCTAssertThrowsError(try view.ctoSpawnWorker(CTOWorkerSpawnOptions(
            name: "escape",
            path: "../",
            prompt: "Bad",
            agent: .claude,
            targetID: localTarget.id
        )))

        // Changing primary directory updates manager root cleanly
        view.setCTODirectory(secondary.path)
        XCTAssertEqual(view.state.directory, secondary.path)
        XCTAssertEqual(view.ctoManager?.rootDirectory, secondary.path)

        view.removeCTOTarget(id: remoteTarget.id)
        XCTAssertEqual(view.state.ctoTargets?.count, 1)
    }

    @MainActor func testCTOScreenAccessModeInjectsPeekabooDirectivesAndDetectsBinary() throws {
        _ = NSApplication.shared
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let client = ManualCTOAgentClient()
        let tab = ChatableTabState(directory: root.path, agent: .agy, mode: .cto)
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        let view = ChatableView(state: tab, connection: nil, transcriptStore: store, agentClient: client)

        XCTAssertEqual(view.state.screenAccessMode, .off)
        XCTAssertNotNil(view.makeCTOSettingsController().screen)

        // Turn 0 with screen access off -> no Peekaboo directive
        view.submit(prompt: "Salut")
        XCTAssertFalse(client.turns[0].request.prompt.contains("Peekaboo"))
        client.complete(index: 0, outcome: .success(ChatableTurnResult(conversationID: "c-screen", responseText: "OK")))
        let wait0 = expectation(description: "turn 0 done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { wait0.fulfill() }
        wait(for: [wait0], timeout: 2)

        // Enable read-only screen access -> injects read-only Peekaboo RPC directive immediately on next turn
        view.setCTOScreenAccessMode(.viewOnly)
        XCTAssertEqual(view.state.screenAccessMode, .viewOnly)
        view.submit(prompt: "Regarde mon écran")
        XCTAssertTrue(client.turns[1].request.prompt.contains("LECTURE SEULE"))
        XCTAssertTrue(client.turns[1].request.prompt.contains("mimpli call cto_peekaboo"))
        XCTAssertTrue(client.turns[1].request.prompt.contains(tab.id.uuidString))
        XCTAssertTrue(client.turns[1].request.prompt.contains(#""args":["see","--mode","screen","--json"]"#))
        client.complete(index: 1, outcome: .success(ChatableTurnResult(conversationID: "c-screen", responseText: "Vu")))
        let wait1 = expectation(description: "turn 1 done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { wait1.fulfill() }
        wait(for: [wait1], timeout: 2)

        // Enable full control -> injects view + control Peekaboo RPC directive
        view.setCTOScreenAccessMode(.control)
        view.submit(prompt: "Clique sur Valider")
        XCTAssertTrue(client.turns[2].request.prompt.contains("VOIR + CONTRÔLER"))
        XCTAssertTrue(client.turns[2].request.prompt.contains("mimpli call cto_peekaboo"))
        XCTAssertTrue(client.turns[2].request.prompt.contains(tab.id.uuidString))
        XCTAssertTrue(client.turns[2].request.prompt.contains("click"))

        // Verify Peekaboo binary detection on this MacBook
        let status = CTOPeekabooStatus.inspect()
        XCTAssertTrue(status.isInstalled, "Expected /opt/homebrew/bin/peekaboo to be installed")
    }

    @MainActor func testCTODetailedRepliesToggleUpdatesPromptAndPersistsState() throws {
        _ = NSApplication.shared
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let client = ManualCTOAgentClient()
        let tab = ChatableTabState(directory: root.path, agent: .agy, mode: .cto)
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        let view = ChatableView(state: tab, connection: nil, transcriptStore: store, agentClient: client)

        var persistedStates: [ChatableTabState] = []
        view.onStateChanged = { persistedStates.append($0) }

        // Default state is OFF (short replies)
        XCTAssertFalse(view.isDetailedRepliesEnabled)
        XCTAssertFalse(view.state.ctoDetailedReplies)
        XCTAssertFalse(view.detailedRepliesButton.emphasized)
        XCTAssertEqual(view.detailedRepliesButton.accessibilityIdentifier(), "chatable.cto.detailedReplies")
        XCTAssertEqual(view.detailedRepliesButton.accessibilityValue() as? Int, 0)

        // Turn 0 with detailed OFF -> short directive injected
        view.submit(prompt: "État du dépôt")
        XCTAssertTrue(client.turns[0].request.prompt.contains("[Réponse courte]"))
        XCTAssertTrue(client.turns[0].request.prompt.contains("1 à 3 phrases"))
        XCTAssertFalse(client.turns[0].request.prompt.contains("[Réponse détaillée active]"))
        client.complete(index: 0, outcome: .success(ChatableTurnResult(conversationID: "c-detail", responseText: "Tout est propre.")))
        let wait0 = expectation(description: "turn 0 done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { wait0.fulfill() }
        wait(for: [wait0], timeout: 2)

        // Toggle ON via UI button -> persists state and removes length limit on next turn
        view.detailedRepliesButton.performClick(nil)
        XCTAssertTrue(view.isDetailedRepliesEnabled)
        XCTAssertTrue(view.state.ctoDetailedReplies)
        XCTAssertTrue(view.detailedRepliesButton.emphasized)
        XCTAssertEqual(view.detailedRepliesButton.accessibilityValue() as? Int, 1)
        XCTAssertEqual(persistedStates.last?.ctoDetailedReplies, true)

        view.submit(prompt: "Analyse complète de l'architecture")
        XCTAssertTrue(client.turns[1].request.prompt.contains("[Réponse détaillée active]"))
        XCTAssertFalse(client.turns[1].request.prompt.contains("[Réponse courte]"))
        XCTAssertFalse(client.turns[1].request.prompt.contains("1 à 3 phrases"))
        client.complete(index: 1, outcome: .success(ChatableTurnResult(conversationID: "c-detail", responseText: "Analyse complète.")))
        let wait1 = expectation(description: "turn 1 done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { wait1.fulfill() }
        wait(for: [wait1], timeout: 2)

        // Restoring a new view from the saved state preserves detailedReplies ON
        let restoredState = try XCTUnwrap(persistedStates.last)
        let restoredView = ChatableView(state: restoredState, connection: nil, transcriptStore: store, agentClient: client)
        XCTAssertTrue(restoredView.isDetailedRepliesEnabled)
        XCTAssertTrue(restoredView.detailedRepliesButton.emphasized)

        // Toggle back OFF -> returns to short directive
        view.detailedRepliesButton.performClick(nil)
        XCTAssertFalse(view.isDetailedRepliesEnabled)
        XCTAssertFalse(view.detailedRepliesButton.emphasized)
        XCTAssertEqual(persistedStates.last?.ctoDetailedReplies, false)

        view.submit(prompt: "Prochaine étape ?")
        XCTAssertTrue(client.turns[2].request.prompt.contains("[Réponse courte]"))
        XCTAssertFalse(client.turns[2].request.prompt.contains("[Réponse détaillée active]"))
    }

    @MainActor func testWorkspaceControlCTOPeekabooEnforcesScreenAccessModes() async throws {
        _ = NSApplication.shared
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let projRoot = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: projRoot, withIntermediateDirectories: true)

        let fakeBin = root.appendingPathComponent("fake-peekaboo")
        try "#!/bin/sh\nprintf '{\"ok\":true,\"args\":\"%s\"}\\n' \"$*\"\n".write(to: fakeBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

        let suite = "Mimpli.CTOPeekabooControlTests.\(UUID())"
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
        let fakePath = fakeBin.path
        controller.ctoPeekabooRunner = { args, mode, directory in
            try CTOPeekabooBridge.run(
                args: args,
                mode: mode,
                workingDirectory: directory,
                statusProvider: {
                    CTOPeekabooStatus(
                        executablePath: fakePath,
                        screenRecordingGranted: true,
                        accessibilityGranted: true
                    )
                }
            )
        }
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
        let tabIDStr = try XCTUnwrap(opened["tab_id"] as? String)
        let tabID = try XCTUnwrap(UUID(uuidString: tabIDStr))
        let chatView = try XCTUnwrap(controller.chatableViews[tabID])

        // 1. Default mode (.off) -> refused
        do {
            _ = try await controller.performControl("mimpli_cto_peekaboo", arguments: [
                "tab_id": tabIDStr,
                "args": ["see", "--mode", "screen", "--json"],
            ])
            XCTFail("Expected cto_peekaboo to fail when screenAccessMode is .off")
        } catch {
            XCTAssertEqual(error as? CTOPeekabooError, .accessDisabled)
        }

        // 2. .viewOnly -> allows read-only and appends --no-remote, rejects click
        chatView.setCTOScreenAccessMode(.viewOnly)
        let seeResult = try await controller.performControl("mimpli_cto_peekaboo", arguments: [
            "tab_id": tabIDStr,
            "args": ["see", "--mode", "screen", "--json"],
        ])
        XCTAssertEqual(seeResult["exit_code"] as? Int, 0)
        XCTAssertEqual(seeResult["mode"] as? String, "viewOnly")
        XCTAssertEqual(seeResult["args"] as? [String], ["see", "--mode", "screen", "--json", "--no-remote"])
        XCTAssertTrue((seeResult["stdout"] as? String)?.contains("see --mode screen --json --no-remote") == true)
        let perms = try XCTUnwrap(seeResult["permissions"] as? [String: Any])
        XCTAssertEqual(perms["screen_recording"] as? Bool, true)
        XCTAssertEqual(perms["accessibility"] as? Bool, true)

        do {
            _ = try await controller.performControl("mimpli_cto_peekaboo", arguments: [
                "tab_id": tabIDStr,
                "args": ["click", "--on", "B1"],
            ])
            XCTFail("Expected click to be rejected in .viewOnly mode")
        } catch {
            XCTAssertEqual(error as? CTOPeekabooError, .actionNotAllowedInViewOnly("click"))
        }

        // 3. .control -> allows background click without forcing --foreground or duplicating --no-remote
        chatView.setCTOScreenAccessMode(.control)
        let clickResult = try await controller.performControl("mimpli_cto_peekaboo", arguments: [
            "tab_id": tabIDStr,
            "args": ["click", "--on", "B1", "--no-remote", "--json"],
        ])
        XCTAssertEqual(clickResult["exit_code"] as? Int, 0)
        XCTAssertEqual(clickResult["mode"] as? String, "control")
        XCTAssertEqual(clickResult["args"] as? [String], ["click", "--on", "B1", "--no-remote", "--json"])
        XCTAssertNil(clickResult["pre_move_args"])
    }

    func testPushToTalkKeyBindingAndPreferencesPersistence() throws {
        // Standalone modifier key (Right Option = 61)
        let opt = CTOVoiceKeyBinding.rightOption
        XCTAssertEqual(opt.transitionForFlagsChanged(keyCode: 61, flags: [.option]), .pressed)
        XCTAssertEqual(opt.transitionForFlagsChanged(keyCode: 61, flags: []), .released)
        XCTAssertEqual(opt.transitionForFlagsChanged(keyCode: 58, flags: [.option]), .none) // Left Option ignored

        // Regular key with modifier (Ctrl + Space = 49)
        let ctrlSpace = CTOVoiceKeyBinding(
            keyCode: 49,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.control.rawValue,
            displayLabel: "⌃ Espace"
        )
        XCTAssertTrue(ctrlSpace.matchesKeyDown(keyCode: 49, flags: [.control], isRepeat: false))
        XCTAssertFalse(ctrlSpace.matchesKeyDown(keyCode: 49, flags: [.control], isRepeat: true))
        XCTAssertFalse(ctrlSpace.matchesKeyDown(keyCode: 49, flags: [], isRepeat: false))
        XCTAssertTrue(ctrlSpace.matchesKeyUp(keyCode: 49))

        // Persistence round-trip in isolated UserDefaults
        let suite = "Mimpli.CTOVoicePrefs.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let saved = CTOVoicePreferences(
            triggerMode: .pushToTalk,
            pushToTalkKey: ctrlSpace,
            reviewMode: .manual,
            showFloatingOverlay: true,
            customVocabulary: "Brefgo, Kipilote",
            sttMode: .whisperTurbo,
            ttsMode: .kokoro
        )
        saved.save(to: defaults)
        let loaded = CTOVoicePreferences.load(from: defaults)
        XCTAssertEqual(loaded, saved)
        XCTAssertEqual(CTOVoicePhase.readyToHold(ctrlSpace.displayLabel).displayLabel, "Maintenir ⌃ Espace pour parler")

        let prompt = CTOVoiceVocabulary.whisperInitialPrompt(
            language: "fr",
            dynamicTerms: ["formable", "agentia"],
            customCSV: "Brefgo, Kipilote"
        )
        XCTAssertTrue(prompt.contains("Vocabulaire technique"))
        XCTAssertTrue(prompt.contains("Brefgo"))
        XCTAssertTrue(prompt.contains("formable"))
        XCTAssertTrue(prompt.contains("Termiable"))

        // Verify v1 -> v2 migration repairs polluted English af_alloy + appleSpeechAnalyzer defaults once
        let migSuite = "Mimpli.CTOVoiceMig.\(UUID())"
        let migDefaults = try XCTUnwrap(UserDefaults(suiteName: migSuite))
        defer { migDefaults.removePersistentDomain(forName: migSuite) }
        migDefaults.set("af_alloy", forKey: "termia.cto.voice.kokoroVoice")
        migDefaults.set("appleSpeechAnalyzer", forKey: "termia.cto.voice.sttMode")
        migDefaults.set(false, forKey: "termia.cto.voice.showFloatingOverlay")
        migDefaults.set("fr-FR", forKey: "termia.cto.voice.locale")

        let migrated = CTOVoicePreferences.load(from: migDefaults)
        XCTAssertEqual(migrated.kokoroVoice, "ff_siwis")
        XCTAssertEqual(migrated.sttMode, .whisperTurbo)
        XCTAssertEqual(migrated.ttsMode, .natural)
        XCTAssertTrue(migrated.showFloatingOverlay)

        // Subsequent explicit user choices in v2 are preserved without being overwritten
        var manual = migrated
        manual.sttMode = .appleSpeechAnalyzer
        manual.showFloatingOverlay = false
        manual.ttsMode = .kokoro
        manual.save(to: migDefaults)
        let reloaded = CTOVoicePreferences.load(from: migDefaults)
        XCTAssertEqual(reloaded.sttMode, .appleSpeechAnalyzer)
        XCTAssertFalse(reloaded.showFloatingOverlay)
        XCTAssertEqual(reloaded.ttsMode, .kokoro)
    }

    @MainActor func testFloatingVoiceOverlaySupportsEditableDraftAndAssistantResponse() {
        _ = NSApplication.shared
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }

        var sentText: String?
        var cancelled = false
        overlay.onSendDraft = { sentText = $0 }
        overlay.onCancelDraft = { cancelled = true }

        overlay.presentEditableDraft("Lance claude sur termiable", mode: .manual)
        XCTAssertTrue(overlay.hasPendingDraft)
        overlay.confirmCurrentDraft()
        XCTAssertEqual(sentText, "Lance claude sur termiable")
        XCTAssertFalse(overlay.hasPendingDraft)

        overlay.presentEditableDraft("Erreur à annuler", mode: .autoGrace, graceDuration: 5.0)
        XCTAssertTrue(overlay.hasPendingDraft)
        overlay.cancelCurrentDraft()
        XCTAssertTrue(cancelled)
        XCTAssertFalse(overlay.hasPendingDraft)

        overlay.updateAssistantResponse("J'ai lancé Claude sur Termiable.", isStreaming: false)
        overlay.updateActiveWorkersCount(2)
    }

    func testVoiceOverlayShowsOneTextAtATime() {
        func resolve(_ phase: CTOVoicePhase, draft: Bool = false, _ transcript: String = "", _ response: String = "") -> CTOVoiceOverlayContent {
            .resolve(phase: phase, hasDraft: draft, transcript: transcript, response: response)
        }
        XCTAssertEqual(resolve(.starting("Préparation du micro…")), .none)
        XCTAssertEqual(resolve(.listening), .none)
        XCTAssertEqual(resolve(.readyToHold("⌥")), .none)
        XCTAssertEqual(resolve(.readyToToggle("⌥")), .none)
        XCTAssertEqual(resolve(.thinking, "", "Réponse en cours"), .none)
        XCTAssertEqual(resolve(.userSpeaking, "", "Ancienne réponse"), .none)
        XCTAssertEqual(resolve(.dictationLocked, "", "Ancienne réponse"), .none)
        XCTAssertEqual(resolve(.userSpeaking, "Bonjour", "Ancienne réponse"), .none)
        XCTAssertEqual(resolve(.transcribing, "Bonjour"), .none)
        XCTAssertEqual(resolve(.listening, draft: true, "", "Réponse"), .draft)
        XCTAssertEqual(resolve(.assistantSpeaking, "", "Réponse"), .none)
        XCTAssertEqual(resolve(.muted, "Bonjour", "Réponse"), .none)
        XCTAssertEqual(resolve(.error("Micro absent"), "Bonjour"), .status("Micro absent"))
    }

    func testVoiceOverlayStaysAnchoredWhileItsTextGrows() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let icon = CTOVoiceOverlayLayout()
        let text = CTOVoiceOverlayLayout(textHeight: 64)
        let hovered = CTOVoiceOverlayLayout(textHeight: 64, controlsWidth: 56)

        let bottom = NSPoint(x: 720, y: 28)
        XCTAssertEqual(icon.frame(anchor: bottom, in: screen).minY, 28)
        XCTAssertEqual(text.frame(anchor: bottom, in: screen).minY, 28)
        XCTAssertEqual(text.frame(anchor: bottom, in: screen).midX, 720)
        XCTAssertEqual(hovered.frame(anchor: bottom, in: screen).minX, text.frame(anchor: bottom, in: screen).minX)

        let top = NSPoint(x: 720, y: 880)
        XCTAssertEqual(text.frame(anchor: top, in: screen).maxY, 880)
        for layout in [icon, text, hovered] {
            XCTAssertEqual(layout.anchor(for: layout.frame(anchor: bottom, in: screen), in: screen), bottom)
            XCTAssertEqual(layout.anchor(for: layout.frame(anchor: top, in: screen), in: screen), top)
            let corner = layout.frame(anchor: NSPoint(x: 5000, y: -400), in: screen)
            XCTAssertTrue(screen.contains(corner))
        }
    }

    @MainActor func testVoiceOverlayFollowsTheEndOfALongDictation() {
        _ = NSApplication.shared
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        overlay.update(phase: .userSpeaking, isMuted: false)
        overlay.show()
        XCTAssertEqual(overlay.icon.symbolName, "mic.fill")
        XCTAssertFalse(overlay.icon.speakingMeter.isHidden)
        XCTAssertEqual(overlay.icon.speakingMeter.mode, .recording)
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertFalse(overlay.cancelRecordingButton.isHidden)
        let recordingSize = overlay.panel.frame.size
        XCTAssertEqual(recordingSize, NSSize(width: 56, height: 28))

        // Live transcript must not bloat the tiny orange recording indicator.
        let sentence = "Lance les tests puis corrige la dictée avant de publier. "
        overlay.updateLiveTranscript(String(repeating: sentence, count: 6))
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertEqual(overlay.panel.frame.size, recordingSize)

        overlay.updateLevel(0.85)
        XCTAssertTrue(overlay.icon.speakingMeter.barHeights.contains { $0 > 7.0 })

        overlay.update(phase: .dictationLocked, isMuted: false)
        XCTAssertEqual(overlay.icon.speakingMeter.mode, .recording)
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertEqual(overlay.panel.frame.size, recordingSize)

        overlay.update(phase: .transcribing, isMuted: false)
        XCTAssertEqual(overlay.icon.symbolName, "ellipsis")
        XCTAssertTrue(overlay.textArea.isHidden)

        overlay.presentEditableDraft(String(repeating: sentence, count: 12), mode: .manual)
        XCTAssertTrue(overlay.textArea.textView.isEditable)
        XCTAssertTrue(overlay.textArea.isAtEnd)
        XCTAssertEqual(overlay.panel.frame.height, 6 * 16 + 12)

        overlay.confirmCurrentDraft()
        overlay.update(phase: .thinking, isMuted: false)
        XCTAssertFalse(overlay.textArea.textView.isEditable)
        XCTAssertEqual(overlay.panel.frame.size, NSSize(width: 34, height: 28))

        overlay.updateAssistantResponse("C’est lancé.", isStreaming: true)
        XCTAssertEqual(overlay.content, .none)
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertEqual(overlay.panel.frame.size, NSSize(width: 34, height: 28))

        overlay.update(phase: .assistantSpeaking, isMuted: false)
        overlay.updateAssistantResponse("Voici une réponse longue de CTO qui ne doit jamais apparaître à côté de l’icône.", isStreaming: false)
        XCTAssertEqual(overlay.content, .none)
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertLessThanOrEqual(overlay.panel.frame.width, 64)

        overlay.update(phase: .userSpeaking, isMuted: false)
        XCTAssertEqual(overlay.content, .none)
    }

    @MainActor func testVoiceOverlayKeyboardEditPausesAutomaticSending() {
        _ = NSApplication.shared
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        var sent: String?
        overlay.onSendDraft = { sent = $0 }
        overlay.presentEditableDraft("Lance clode", mode: .autoGrace, graceDuration: 0.8)
        let editor = overlay.textArea.textView
        editor.insertText("Claude", replacementRange: NSRange(location: 6, length: 5))
        XCTAssertTrue(overlay.isUserEditingDraft)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertNil(sent)
        XCTAssertTrue(overlay.textView(editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(sent, "Lance Claude")

        overlay.presentEditableDraft("Publie", mode: .autoGrace, graceDuration: 0.8)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(sent, "Publie")
    }
}
