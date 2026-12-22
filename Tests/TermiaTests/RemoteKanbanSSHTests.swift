import AppKit
import Darwin
import Foundation
import SQLite3
import XCTest
@testable import Termia
@testable import KanbanModule
@testable import SoftwareFactoryModule

final class RemoteKanbanSSHTests: XCTestCase {
    private var tempRoot: URL!
    private var fakeRemoteHome: URL!
    private var fakeSFHome: URL!
    private var fakeKanbanURL: URL!
    private var fakeProjectsRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-kanban-tests-\(UUID().uuidString)", isDirectory: true)
        fakeRemoteHome = tempRoot.appendingPathComponent("remote-home", isDirectory: true)
        fakeSFHome = fakeRemoteHome.appendingPathComponent(".local/state/softwarefactory", isDirectory: true)
        fakeKanbanURL = fakeRemoteHome.appendingPathComponent(".local/state/mimpli/kanban.json")
        fakeProjectsRoot = fakeRemoteHome.appendingPathComponent("Projets", isDirectory: true)

        try FileManager.default.createDirectory(at: fakeSFHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeKanbanURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeProjectsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func makeConnection(name: String = "radis") -> SSHConnection {
        SSHConnection(
            id: UUID(),
            name: name,
            host: "radis",
            user: "",
            port: 22,
            identityFile: "",
            projectsRoot: fakeProjectsRoot.path
        )
    }

    /// Executes the exact Python/shell commands produced by `RemoteKanbanBridge` against a local
    /// sandboxed fake remote HOME, proving the real Python bridge scripts end-to-end without network.
    private func makeLocalBridge(
        commandLog: CommandRecorder? = nil,
        sfOutput: @escaping @Sendable ([String]) -> SFCommandResult = { _ in
            SFCommandResult(exitCode: 0, stdout: #"{"models":{"codex":[{"id":"gpt-5","label":"GPT-5"}]}}"#, stderr: "")
        }
    ) -> RemoteKanbanBridge {
        let homePath = fakeRemoteHome.path
        let sfHomePath = fakeSFHome.path
        return RemoteKanbanBridge { _, command, _, input in
            commandLog?.record(command)
            if command.contains("'sf'") {
                let outcome = sfOutput([command])
                if outcome.exitCode != 0 {
                    throw RemoteFailure(outcome.stderr)
                }
                return Data(outcome.stdout.utf8)
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = homePath
            env["SFACTORY_HOME"] = sfHomePath
            env.removeValue(forKey: "SFACTORY_KANBAN_FILE")
            env.removeValue(forKey: "MIMPLI_KANBAN_FILE")
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            let inPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = inPipe

            try process.run()
            if let input {
                inPipe.fileHandleForWriting.write(input)
            }
            try? inPipe.fileHandleForWriting.close()

            let group = DispatchGroup()
            var outData = Data()
            var errData = Data()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            process.waitUntilExit()
            group.wait()

            guard process.terminationStatus == 0 else {
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw RemoteFailure(errText.isEmpty ? "exit \(process.terminationStatus)" : errText)
            }
            return outData
        }
    }

    private func createFakeSFDatabase(registerProjects: Bool = true) throws {
        let dbURL = fakeSFHome.appendingPathComponent("factory.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let sql = """
        CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE projects(name TEXT PRIMARY KEY, profile TEXT NOT NULL);
        CREATE TABLE jobs(id TEXT PRIMARY KEY, state TEXT, attempt INTEGER, plan TEXT, feedback TEXT, profile TEXT);
        CREATE TABLE events(seq INTEGER, job TEXT, time TEXT, kind TEXT, detail TEXT);
        CREATE TABLE task_outputs(job TEXT, url TEXT, slug TEXT);
        CREATE TABLE unblock_runs(id TEXT, job_id TEXT, state TEXT, action TEXT, summary TEXT, sf_commit TEXT, sf_branch TEXT, error TEXT, created_at TEXT);

        INSERT INTO settings VALUES ('kanban_file', '\(fakeKanbanURL.path)');
        INSERT INTO settings VALUES ('role:coordinator', '{"provider":"claude","effort":"high","model":"opus"}');
        INSERT INTO settings VALUES ('role:worker', '{"provider":"codex","effort":"medium","model":"gpt-5"}');
        INSERT INTO settings VALUES ('kanban_max_parallel', '3');
        INSERT INTO settings VALUES ('kanban_max_parallel_per_project', '1');
        INSERT INTO settings VALUES ('worker_parallel', '4');
        INSERT INTO settings VALUES ('unblock_max_parallel', '2');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        if registerProjects {
            let mimpliRepo = fakeProjectsRoot.appendingPathComponent("mimpli", isDirectory: true)
            let insertProj = """
            INSERT INTO projects VALUES ('mimpli', '{"repo":"\(mimpliRepo.path)","ideas":{"enabled":true,"max_ideas":6,"guidance":"Focus SSH Kanban"}}');
            """
            XCTAssertEqual(sqlite3_exec(db, insertProj, nil, nil, nil), SQLITE_OK)
        }
    }

    private final class CommandRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var commands: [String] = []
        func record(_ cmd: String) {
            lock.lock()
            commands.append(cmd)
            lock.unlock()
        }
        func all() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return commands
        }
    }

    func testRemoteKanbanBridgeCRUDLockingProjectDiscoveryAndPreservesUnknownKeys() throws {
        try createFakeSFDatabase(registerProjects: true)

        // Create two git repos under remote Projets root (one registered in SF, one unregistered)
        for repo in ["mimpli", "formable"] {
            let gitDir = fakeProjectsRoot.appendingPathComponent("\(repo)/.git", isDirectory: true)
            try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        }

        // Seed kanban.json with an extra root key (`auto_merge`) that must survive all mutations
        let seedJSON = """
        {
          "auto_merge": {"all": false, "projects": ["mimpli"]},
          "tickets": [],
          "version": 1
        }
        """
        try seedJSON.write(to: fakeKanbanURL, atomically: true, encoding: .utf8)

        let bridge = makeLocalBridge()
        let conn = makeConnection()

        // 1. Initial load discovers both projects & resolves kanban_file from SQLite
        let firstLoad = try bridge.loadBoard(conn)
        XCTAssertFalse(firstLoad.unchanged)
        XCTAssertEqual(firstLoad.kanbanPath, fakeKanbanURL.path)
        XCTAssertEqual(firstLoad.projects.map(\.name), ["formable", "mimpli"])
        XCTAssertEqual(firstLoad.document?.tickets.count, 0)

        // 2. Subsequent poll with same fingerprint returns unchanged = true
        let cachedPoll = try bridge.loadBoard(conn, previousFingerprint: firstLoad.fingerprint)
        XCTAssertTrue(cachedPoll.unchanged)
        XCTAssertNil(cachedPoll.document)

        // 3. Create ticket
        let mimpliPath = firstLoad.projects.first { $0.name == "mimpli" }!.path
        let ticket = KanbanTicket(
            title: "Kanban SSH sur radis",
            description: "Piloter SF depuis le MacBook",
            status: .todo,
            projectName: "mimpli",
            projectPath: mimpliPath,
            jobID: "job-123"
        )
        let afterCreate = try bridge.createTicket(conn, ticket: ticket)
        XCTAssertEqual(afterCreate.document.tickets.count, 1)
        XCTAssertEqual(afterCreate.document.tickets[0].id, ticket.id)

        // Sibling lock file `.kanban.json.lock` must exist for flock coordination with `sf kanban`
        let lockPath = fakeKanbanURL.deletingLastPathComponent().appendingPathComponent(".kanban.json.lock").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath))

        // 4. Update with reply -> appends reply AND merges review_feedback because job_id is set
        var draft = KanbanTicketDraft(
            request: "Kanban SSH sur radis\nPiloter SF depuis le MacBook",
            status: .review,
            projectID: nil,
            projectName: "mimpli",
            projectPath: mimpliPath,
            progress: "PR ouverte",
            prURL: "https://github.com/agentdouble/termia/pull/42",
            branch: "factory/radis",
            jobID: "job-123",
            paused: false,
            needsAttention: false,
            error: nil,
            reviewFeedback: nil,
            addedReply: KanbanReply(author: "user", text: "Ajoute aussi le sélecteur dans Settings")
        )
        let afterUpdate = try bridge.updateTicket(conn, id: ticket.id, title: "Kanban SSH sur radis", description: "Piloter SF depuis le MacBook", draft: draft)
        let updated = try XCTUnwrap(afterUpdate.document.tickets.first)
        XCTAssertEqual(updated.status, .review)
        XCTAssertEqual(updated.replies.count, 1)
        XCTAssertEqual(updated.reviewFeedback, "Ajoute aussi le sélecteur dans Settings")

        // 5. Move, pause ticket, resume ticket, pause project, project color
        let afterMove = try bridge.moveTicket(conn, id: ticket.id, to: .merge, targetIndex: 0, visibleIDs: [ticket.id])
        XCTAssertEqual(afterMove.document.tickets.first?.status, .merge)

        let afterPause = try bridge.setTicketPaused(conn, id: ticket.id, paused: true)
        XCTAssertEqual(afterPause.document.tickets.first?.paused, true)
        XCTAssertEqual(afterPause.document.tickets.first?.progress, "En pause · Fusion")

        let afterResume = try bridge.resumeTicket(conn, id: ticket.id)
        XCTAssertEqual(afterResume.document.tickets.first?.resumeRequested, true)
        XCTAssertEqual(afterResume.document.tickets.first?.paused, false)
        XCTAssertEqual(afterResume.document.tickets.first?.progress, "Reprise fusion…")

        let afterProjPause = try bridge.setProjectPaused(conn, paused: true, name: "mimpli", path: mimpliPath)
        XCTAssertTrue(afterProjPause.document.effectivePause.isProjectPaused(name: "mimpli", path: mimpliPath))

        let colorKey = KanbanProjectPaletteResolver.projectKey(forPath: mimpliPath)
        let afterColor = try bridge.setProjectColor(conn, color: .emerald, projectKey: colorKey)
        XCTAssertEqual(afterColor.document.projectColors[colorKey], .emerald)

        // Verify extra root key `auto_merge` survived all mutations untouched
        let rawObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fakeKanbanURL)) as? [String: Any])
        let autoMerge = try XCTUnwrap(rawObj["auto_merge"] as? [String: Any])
        XCTAssertEqual(autoMerge["projects"] as? [String], ["mimpli"])

        // 6. Delete ticket
        let afterDelete = try bridge.deleteTicket(conn, id: ticket.id)
        XCTAssertTrue(afterDelete.document.tickets.isEmpty)
        draft.status = .done
        _ = draft
    }

    func testRemoteActivitySnapshotReadsSQLiteLiveLocksAndLogTailAndBlocksTraversal() throws {
        try createFakeSFDatabase()
        let jobID = "job-remote-42"

        var db: OpaquePointer?
        let dbURL = fakeSFHome.appendingPathComponent("factory.sqlite3")
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let seedJob = """
        INSERT INTO jobs VALUES ('\(jobID)', 'running', 1, '{"criteria":["Tests verts"],"tasks":[{"id":"t1","instructions":"Implémenter bridge"}]}', '', '{"github_origin":"agentdouble/termia"}');
        INSERT INTO events VALUES (1, '\(jobID)', '2026-12-02T20:00:00Z', 'coordinator_started', '');
        INSERT INTO events VALUES (2, '\(jobID)', '2026-12-02T20:01:00Z', 'worker_started', 't1');
        """
        XCTAssertEqual(sqlite3_exec(db, seedJob, nil, nil, nil), SQLITE_OK)

        // Create active run lock + worker log
        let runDir = fakeSFHome.appendingPathComponent("runs/\(jobID)", isDirectory: true)
        let workerDir = runDir.appendingPathComponent("attempt-1/worker-t1", isDirectory: true)
        try FileManager.default.createDirectory(at: workerDir, withIntermediateDirectories: true)
        let workerLog = workerDir.appendingPathComponent("agent.log")
        try "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"Bridge SSH prêt\"}}\n"
            .write(to: workerLog, atomically: true, encoding: .utf8)

        let lockURL = runDir.appendingPathComponent("lock")
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)
        defer {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
        }

        let bridge = makeLocalBridge()
        let conn = makeConnection()
        let store = KanbanAgentActivityStore(target: .remote(conn), remoteBridge: bridge)

        let snap = store.loadSnapshot(jobID: jobID, prURLs: [])
        XCTAssertEqual(snap.jobID, jobID)
        XCTAssertEqual(snap.state, "running")
        XCTAssertEqual(snap.attempt, 1)
        XCTAssertTrue(snap.isControllerLive)
        XCTAssertEqual(snap.planTasks.first?.id, "t1")
        XCTAssertEqual(snap.timeline.count, 2)

        let workerSource = try XCTUnwrap(snap.sources.first(where: { $0.kind == .agent }))
        XCTAssertEqual(workerSource.title, "Worker · t1")
        XCTAssertTrue(workerSource.isLive)

        let parsed = store.loadSourceContent(workerSource, snapshot: snap)
        XCTAssertTrue(parsed.markdown.contains("Bridge SSH prêt"))

        // Path traversal outside SFACTORY_HOME must be rejected
        XCTAssertThrowsError(try bridge.readActivityLogTail(conn, remotePath: "/etc/hosts"))
    }

    func testRemoteSoftwareFactorySettingsLoadLiveLocksAndRunRemoteCLI() throws {
        try createFakeSFDatabase(registerProjects: true)

        // Create fake executable `sf` inside remote ~/.local/bin/sf
        let binDir = fakeRemoteHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let fakeSF = binDir.appendingPathComponent("sf")
        try "#!/bin/sh\nexit 0\n".write(to: fakeSF, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSF.path)

        // Hold one live task lock
        let runDir = fakeSFHome.appendingPathComponent("runs/live-job", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        let lockFD = open(runDir.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)
        defer {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
        }

        let recorder = CommandRecorder()
        let bridge = makeLocalBridge(commandLog: recorder)
        let conn = makeConnection()
        let store = SoftwareFactorySettingsStore(target: .remote(conn), remoteBridge: bridge)

        let expLoad = expectation(description: "remote SF settings snapshot")
        store.loadSnapshotAsync { result in
            switch result {
            case .failure(let error):
                XCTFail("Unexpected error: \(error)")
            case .success(let snap):
                XCTAssertTrue(snap.sfAvailable)
                XCTAssertTrue(snap.databasePresent)
                XCTAssertEqual(snap.roles[.coordinator], SFRoleConfig(provider: .claude, effort: "high", model: "opus"))
                XCTAssertEqual(snap.roles[.worker], SFRoleConfig(provider: .codex, effort: "medium", model: "gpt-5"))
                XCTAssertEqual(snap.allocation.tasks, 3)
                XCTAssertEqual(snap.allocation.tasksPerProject, 1)
                XCTAssertEqual(snap.allocation.workers, 4)
                XCTAssertEqual(snap.allocation.unblockers, 2)
                XCTAssertEqual(snap.allocation.tasksRunning, 1)
                XCTAssertEqual(snap.projects.first?.project, "mimpli")
                XCTAssertEqual(snap.projects.first?.guidance, "Focus SSH Kanban")
            }
            expLoad.fulfill()
        }

        let expSave = expectation(description: "remote save allocation")
        store.saveAllocation(SFAllocationConfig(tasks: 5, tasksPerProject: 2, workers: 3, unblockers: 1, tasksRunning: 0, unblockersRunning: 0)) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            expSave.fulfill()
        }

        wait(for: [expLoad, expSave], timeout: 5)

        let commands = recorder.all()
        XCTAssertTrue(commands.contains(where: { $0.contains("'sf' 'allocation' '--tasks' '5' '--per-project' '2' '--workers' '3' '--unblockers' '1'") }))
    }

    @MainActor
    func testWorkspaceSwitchesBetweenLocalAndRemoteKanbanAndSyncsSFSettingsCleanly() throws {
        try createFakeSFDatabase(registerProjects: true)
        let gitDir = fakeProjectsRoot.appendingPathComponent("mimpli/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)

        let remoteTicket = KanbanTicket(
            title: "Tâche distante radis",
            status: .inProgress,
            projectName: "mimpli",
            projectPath: fakeProjectsRoot.appendingPathComponent("mimpli").path,
            progress: "Worker actif"
        )
        let encoder = JSONEncoder()
        let remoteData = try encoder.encode(KanbanBoardDocument(tickets: [remoteTicket]))
        try remoteData.write(to: fakeKanbanURL)

        let suite = "remote-kanban-ui-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)

        let workspaceURL = tempRoot.appendingPathComponent("workspace.json")
        let workspaceStore = WorkspaceStore(url: workspaceURL)
        let localKanbanURL = tempRoot.appendingPathComponent("local-kanban.json")
        let localKanbanStore = KanbanStore(url: localKanbanURL)
        let localTicket = KanbanTicket(title: "Tâche locale Mac", status: .todo)
        try localKanbanStore.save(KanbanBoardDocument(tickets: [localTicket]))

        let conn = makeConnection(name: "radis")
        var wsDoc = WorkspaceDocument()
        wsDoc.connections = [conn]
        try workspaceStore.save(wsDoc)

        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: localKanbanStore)
        controller.remoteKanbanBridge = makeLocalBridge()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.loadProjects()
        controller.showKanban()
        window.layoutIfNeeded()

        // Initially on local Mac, machine selector is visible because `radis` connection exists
        XCTAssertFalse(controller.detail.kanban.filterView.machineSelector.isHidden)
        XCTAssertEqual(controller.kanbanTarget, .local)
        XCTAssertEqual(controller.detail.kanban.tickets.map(\.title), ["Tâche locale Mac"])
        XCTAssertFalse(controller.detail.kanban.view.hasAmbiguousLayout)

        // Switch to `radis`
        controller.selectKanbanMachine(connectionID: conn.id)
        XCTAssertEqual(settings.kanbanConnectionID, conn.id)
        XCTAssertEqual(controller.kanbanTarget, .remote(conn))

        let deadline = Date().addingTimeInterval(5)
        while controller.detail.kanban.tickets.map(\.title) != ["Tâche distante radis"] && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(controller.detail.kanban.tickets.map(\.title), ["Tâche distante radis"])
        XCTAssertEqual(controller.detail.kanban.projects.map(\.name), ["mimpli"])
        // Only a failure deserves a place in the bar.
        XCTAssertTrue(controller.detail.kanban.remoteStatusButton.isHidden)
        controller.detail.kanban.setRemoteSyncState(.error("délai dépassé"))
        XCTAssertFalse(controller.detail.kanban.remoteStatusButton.isHidden)
        window.layoutIfNeeded()
        XCTAssertFalse(controller.detail.kanban.view.hasAmbiguousLayout)

        // Local Control API still reads local kanbanStore, never remote!
        let localControl = try controller.controlKanbanList([:])
        let localTickets = try XCTUnwrap(localControl["tickets"] as? [[String: Any]])
        XCTAssertEqual(localTickets.count, 1)
        XCTAssertEqual(localTickets.first?["title"] as? String, "Tâche locale Mac")

        // Opening SF Settings inherits `radis` target and renders without ambiguous layout
        controller.showSoftwareFactorySettings(projectName: "mimpli")
        window.layoutIfNeeded()
        XCTAssertEqual(controller.detail.settingsPanel.sfSettingsStore.target, .remote(conn))
        XCTAssertFalse(controller.detail.settingsPanel.softwareFactorySettings.machinePopup.isHidden)
        XCTAssertFalse(controller.detail.settingsPanel.softwareFactorySettings.hasAmbiguousLayout)

        // Remote Kanban polling must stop when switching away from Kanban tab
        XCTAssertNil(controller.remoteKanbanPollTimer)

        // Switching back to Ce Mac restores local board and clears saved connection ID
        controller.selectKanbanMachine(connectionID: nil)
        XCTAssertNil(settings.kanbanConnectionID)
        XCTAssertEqual(controller.kanbanTarget, .local)
        XCTAssertEqual(controller.detail.kanban.tickets.map(\.title), ["Tâche locale Mac"])
        XCTAssertTrue(controller.detail.kanban.remoteStatusButton.isHidden)
    }

    func testLiveReadOnlyRemoteKanbanAndSFSettings() throws {
        guard let host = ProcessInfo.processInfo.environment["TERMISH_TEST_SSH_HOST"] else {
            throw XCTSkip("Set TERMISH_TEST_SSH_HOST to verify live SSH Kanban & SoftwareFactory bridge.")
        }
        let conn = try SSHConnection(
            name: host,
            host: host,
            user: ProcessInfo.processInfo.environment["TERMISH_TEST_SSH_USER"] ?? "",
            identityFile: ProcessInfo.processInfo.environment["TERMISH_TEST_SSH_KEY"] ?? ""
        ).validated()

        let board = try RemoteKanbanBridge.shared.loadBoard(conn)
        XCTAssertFalse(board.kanbanPath.isEmpty)
        XCTAssertFalse(board.unchanged)
        XCTAssertFalse(board.projects.isEmpty, "Expected at least one remote git repo / SF project on \(host)")

        let sf = try RemoteKanbanBridge.shared.loadSFSettings(conn)
        XCTAssertNotNil(sf.sfBinary, "Expected `sf` binary on \(host)")
        XCTAssertTrue(sf.dbPresent, "Expected factory.sqlite3 on \(host)")
    }
}
