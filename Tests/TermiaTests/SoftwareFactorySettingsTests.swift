import AppKit
import Foundation
import SQLite3
import XCTest
@testable import Termia
@testable import KanbanModule
@testable import SoftwareFactoryModule

final class SoftwareFactorySettingsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sf-settings-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func createFixtureDB() throws -> URL {
        let dbURL = tempDir.appendingPathComponent("factory.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE projects(name TEXT PRIMARY KEY, profile TEXT NOT NULL);
        INSERT INTO settings VALUES ('role:coordinator', '{"provider":"agy","effort":"high","model":"gemini-4-neon-medium"}');
        INSERT INTO settings VALUES ('role:worker', '{"provider":"agy","effort":"medium","model":"gemini-4-neon-medium"}');
        INSERT INTO settings VALUES ('role:reviewer', '{"provider":"claude","effort":"medium","model":"opus"}');
        INSERT INTO settings VALUES ('kanban_max_parallel', '4');
        INSERT INTO settings VALUES ('kanban_max_parallel_per_project', '2');
        INSERT INTO settings VALUES ('worker_parallel', '3');
        INSERT INTO settings VALUES ('unblock_max_parallel', '2');
        INSERT INTO projects VALUES ('ProjetB', '{"repo":"/tmp/projetb","ideas":{"enabled":true,"max_ideas":5,"guidance":"Sécurité et UX"}}');
        INSERT INTO projects VALUES ('Alpha', '{"repo":"/tmp/alpha"}');
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        return dbURL
    }

    func testLoadSnapshotParsesRolesFallbacksAllocationAndProjects() throws {
        _ = try createFixtureDB()
        let store = SoftwareFactorySettingsStore(sfHomeURL: tempDir, binaryPath: "/usr/bin/true")
        let snap = store.loadSnapshot()

        XCTAssertTrue(snap.sfAvailable)
        XCTAssertTrue(snap.databasePresent)

        // Explicit roles
        XCTAssertEqual(snap.roles[.coordinator], SFRoleConfig(provider: .agy, effort: "high", model: "gemini-4-neon-medium"))
        XCTAssertEqual(snap.roles[.reviewer], SFRoleConfig(provider: .claude, effort: "medium", model: "opus"))
        // Fallbacks: ideator/unblocker -> coordinator, bug-hunter/merger -> reviewer
        XCTAssertEqual(snap.roles[.ideator], snap.roles[.coordinator])
        XCTAssertEqual(snap.roles[.unblocker], snap.roles[.coordinator])
        XCTAssertEqual(snap.roles[.bugHunter], snap.roles[.reviewer])
        XCTAssertEqual(snap.roles[.merger], snap.roles[.reviewer])

        // Allocation
        XCTAssertEqual(snap.allocation.tasks, 4)
        XCTAssertEqual(snap.allocation.tasksPerProject, 2)
        XCTAssertEqual(snap.allocation.workers, 3)
        XCTAssertEqual(snap.allocation.unblockers, 2)

        // Projects sorted case-insensitively
        XCTAssertEqual(snap.projects.map(\.project), ["Alpha", "ProjetB"])
        XCTAssertFalse(snap.projects[0].enabled)
        XCTAssertEqual(snap.projects[0].maxIdeas, 4)
        XCTAssertEqual(snap.projects[0].guidance, "")
        XCTAssertTrue(snap.projects[1].enabled)
        XCTAssertEqual(snap.projects[1].maxIdeas, 5)
        XCTAssertEqual(snap.projects[1].guidance, "Sécurité et UX")
    }

    func testLoadSnapshotReadsProviderKeyedEffortAndModelSettings() throws {
        let dbURL = tempDir.appendingPathComponent("factory.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE projects(name TEXT PRIMARY KEY, profile TEXT NOT NULL);
        INSERT INTO settings VALUES ('role:worker', '{"provider":"claude"}');
        INSERT INTO settings VALUES ('effort:claude', 'high');
        INSERT INTO settings VALUES ('model:claude', 'sonnet');
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        let store = SoftwareFactorySettingsStore(sfHomeURL: tempDir, binaryPath: "/usr/bin/true")
        let snap = store.loadSnapshot()
        XCTAssertEqual(snap.roles[.worker], SFRoleConfig(provider: .claude, effort: "high", model: "sonnet"))
    }

    @MainActor
    func testUpdateMachinesDetectsSwitchEvenAfterStoreTargetMutated() throws {
        _ = try createFixtureDB()
        let store = SoftwareFactorySettingsStore(
            sfHomeURL: tempDir,
            binaryPath: "/fake/sf",
            runner: { _, _ in SFCommandResult(exitCode: 0, stdout: #"{"models":{}}"#, stderr: "") }
        )
        let view = SoftwareFactorySettingsView(store: store)
        let remote = SSHConnection(name: "radis", host: "radis.local", user: "radis")

        // Simulate parent controller already updating store.target before calling view.updateMachines.
        store.target = .remote(remote)
        view.updateMachines([remote], selected: .remote(remote))
        XCTAssertEqual(view.machinePopup.selectedItem?.title, "radis")
    }

    @MainActor
    func testStepperPressesSaveInOrderWithoutASaveButton() throws {
        _ = NSApplication.shared
        _ = try createFixtureDB()
        let recorder = CallRecorder()
        let store = SoftwareFactorySettingsStore(sfHomeURL: tempDir, binaryPath: "/fake/sf") { _, args in
            recorder.record(args)
            return SFCommandResult(exitCode: 0, stdout: "{}", stderr: "")
        }
        let view = SoftwareFactorySettingsView(store: store)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let steppers = descendants(view).compactMap { $0 as? SettingsStepper }
        let tasks = try XCTUnwrap(steppers.first { $0.increment.accessibilityLabel() == "Augmenter : Tâches en parallèle" })
        let initial = tasks.value
        tasks.increment.performClick(nil)
        tasks.increment.performClick(nil)
        XCTAssertEqual(tasks.value, initial + 2)
        let saved = { recorder.all().filter { $0.contains("allocation") }.compactMap { args in
            args.firstIndex(of: "--tasks").map { args[$0 + 1] }
        } }
        let deadline = Date().addingTimeInterval(5)
        while saved().count < 2, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(saved(), ["\(initial + 1)", "\(initial + 2)"])

        tasks.setValue(tasks.range.upperBound)
        XCTAssertFalse(tasks.increment.isEnabled)
        XCTAssertTrue(tasks.decrement.isEnabled)
    }

    private final class CallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        func record(_ args: [String]) {
            lock.lock()
            calls.append(args)
            lock.unlock()
        }
        func all() -> [[String]] {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    func testCommandMutationsSendExactCLIArguments() throws {
        _ = try createFixtureDB()
        let recorder = CallRecorder()

        let store = SoftwareFactorySettingsStore(
            sfHomeURL: tempDir,
            binaryPath: "/fake/sf",
            runner: { _, args in
                recorder.record(args)
                if args.contains("--list-models") {
                    return SFCommandResult(
                        exitCode: 0,
                        stdout: #"{"models":{"claude":[{"id":"opus","label":"Opus"},{"id":"sonnet","label":"Sonnet"}]}}"#,
                        stderr: ""
                    )
                }
                if args.contains("run") {
                    return SFCommandResult(exitCode: 0, stdout: #"{"created":[{"id":"1"},{"id":"2"}],"summary":"2 idées"}"#, stderr: "")
                }
                return SFCommandResult(exitCode: 0, stdout: "{}", stderr: "")
            }
        )

        let expModels = expectation(description: "models")
        store.fetchAvailableModels { result in
            if case .success(let models) = result {
                XCTAssertEqual(models[.claude]?.map(\.id), ["opus", "sonnet"])
            } else {
                XCTFail("Expected models")
            }
            expModels.fulfill()
        }

        let expRole = expectation(description: "role")
        store.saveRole(.reviewer, config: SFRoleConfig(provider: .claude, effort: "high", model: "opus")) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            expRole.fulfill()
        }

        let expAlloc = expectation(description: "alloc")
        store.saveAllocation(SFAllocationConfig(tasks: 6, tasksPerProject: 3, workers: 4, unblockers: 2, tasksRunning: 0, unblockersRunning: 0)) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            expAlloc.fulfill()
        }

        let expIdeas = expectation(description: "ideas")
        store.saveIdeasPolicy(SFProjectIdeasPolicy(project: "ProjetB", repoPath: "/tmp/projetb", enabled: true, maxIdeas: 6, guidance: "Tests E2E")) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            expIdeas.fulfill()
        }

        let expRun = expectation(description: "run")
        store.runIdeasNow(project: "ProjetB") { result in
            XCTAssertEqual(try? result.get(), "2 idée(s) ajoutée(s) dans le Kanban.")
            expRun.fulfill()
        }

        wait(for: [expModels, expRole, expAlloc, expIdeas, expRun], timeout: 5)

        let calls = recorder.all()

        XCTAssertTrue(calls.contains(["--home", tempDir.path, "settings", "--role", "reviewer", "--provider", "claude", "--effort", "high", "--model", "opus"]))
        XCTAssertTrue(calls.contains(["--home", tempDir.path, "allocation", "--tasks", "6", "--per-project", "3", "--workers", "4", "--unblockers", "2"]))
        XCTAssertTrue(calls.contains(["--home", tempDir.path, "ideas", "policy", "ProjetB", "--on", "--max", "6", "--guidance", "Tests E2E"]))
        XCTAssertTrue(calls.contains(["--home", tempDir.path, "ideas", "run", "ProjetB"]))
    }

    @MainActor
    func testSettingsTabAndKanbanShortcutRenderCleanlyAndPreselectProject() throws {
        _ = try createFixtureDB()
        let store = SoftwareFactorySettingsStore(
            sfHomeURL: tempDir,
            binaryPath: "/fake/sf",
            runner: { _, _ in SFCommandResult(exitCode: 0, stdout: #"{"models":{}}"#, stderr: "") }
        )
        let suite = "sf-settings-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        let controller = SettingsController(settings: settings, sfSettingsStore: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 760),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.showSoftwareFactory(projectName: "ProjetB")
        window.layoutIfNeeded()

        XCTAssertEqual(controller.softwareFactorySettings.ideasProjectPopup.selectedItem?.representedObject as? String, "ProjetB")
        XCTAssertEqual(controller.softwareFactorySettings.ideasEnabledSwitch.state, NSControl.StateValue.on)
        XCTAssertEqual(controller.softwareFactorySettings.ideasGuidanceView.string, "Sécurité et UX")
        XCTAssertFalse(controller.view.hasAmbiguousLayout)
        XCTAssertFalse(controller.softwareFactorySettings.hasAmbiguousLayout)

        // Verify Kanban options pass the active project filter
        let kanban = KanbanController()
        let kanbanWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        kanbanWindow.contentViewController = kanban
        let projID = UUID()
        kanban.update(
            tickets: [],
            projects: [KanbanProjectOption(id: projID, name: "ProjetB", path: "/tmp/projetb")]
        )
        kanban.setProjectFilter(projID)
        var openedProject: String?
        kanban.onOpenSFSettings = { openedProject = $0 }
        let open = try XCTUnwrap(kanban.makeOptionsMenu().item(withTitle: "Réglages SoftwareFactory") as? ActionMenuItem)
        open.run()
        XCTAssertEqual(openedProject, "ProjetB")
        kanbanWindow.layoutIfNeeded()
        XCTAssertFalse(kanban.view.hasAmbiguousLayout)
    }
}
