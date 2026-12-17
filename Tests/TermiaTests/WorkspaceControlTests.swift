import AppKit
import XCTest
import MimpliControlCore
@testable import Termia

final class WorkspaceControlTests: XCTestCase {
    @MainActor func testAgentCreatesOrganizesAndUsesARealTerminal() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Mimpli.ControlTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        // Isolate shell startup; this test never invokes a real agent or network.
        for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try "export PATH=/usr/bin:/bin\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let original = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", root.path, 1)
        defer { if let original { setenv("ZDOTDIR", original, 1) } else { unsetenv("ZDOTDIR") } }
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view; controller.loadProjects()
        defer { controller.stopAll() }
        func call(_ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            try await controller.performControl(tool, arguments: args)
        }
        let space = try await call("mimpli_space_create", ["name": "Builds"])
        let spaceID = try XCTUnwrap(space["id"] as? String)
        let project = try await call("mimpli_project_create", ["name": "Démo agent", "space_id": spaceID])
        let projectID = try XCTUnwrap(project["id"] as? String)
        let duplicate = try await call("mimpli_project_attach", ["path": project["path"]!])
        XCTAssertEqual(duplicate["id"] as? String, projectID)
        let session = try await call("mimpli_session_create", ["project_id": projectID, "name": "Verification"])
        let sessionID = try XCTUnwrap(session["id"] as? String), paneID = try XCTUnwrap(session["pane_id"] as? String)
        let pane = try controller.controlPane(UUID(uuidString: paneID)!).1
        let output = expectation(description: "input reaches the real PTY")
        pane.terminal.onTitle = { if $0 == "control-done" { output.fulfill() } }
        _ = try await call("mimpli_terminal_send", ["pane_id": paneID, "text": "printf 'CONTROL_OK\\n\\033]0;control-done\\007'", "submit": true])
        await fulfillment(of: [output], timeout: 5)
        let read = try await call("mimpli_terminal_read", ["pane_id": paneID, "lines": 100])
        XCTAssertTrue((read["text"] as? String)?.contains("CONTROL_OK") == true)
        let projectPath = project["path"] as! String
        for args in [["init", "--quiet"], ["-c", "commit.gpgsign=false", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "--allow-empty", "-m", "Fixture"]] {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", projectPath] + args
            try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
        }
        try "local-only".write(to: URL(fileURLWithPath: projectPath).appendingPathComponent("untracked"), atomically: true, encoding: .utf8)
        let isolated = try await call("mimpli_session_create", ["project_id": projectID, "isolated": true])
        let worktree = try XCTUnwrap(isolated["worktree"] as? [String: Any])
        XCTAssertEqual(worktree["source_has_changes"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: (worktree["path"] as! String) + "/untracked"))
        let split = try await call("mimpli_terminal_split", ["pane_id": paneID, "direction": "right"])
        let tab = try await call("mimpli_terminal_tab_create", ["session_id": sessionID])
        XCTAssertEqual(controller.runs[UUID(uuidString: sessionID)!]?.panes.count, 3)
        _ = try await call("mimpli_rename", ["kind": "project", "id": projectID, "name": "Agent project"])
        _ = try await call("mimpli_move", ["kind": "session", "id": sessionID, "destination_kind": "space", "destination_id": spaceID])
        XCTAssertTrue(try controller.controlPane(UUID(uuidString: paneID)!).1 === pane)
        XCTAssertEqual(controller.document.sessions.first?.directory, project["path"] as? String)
        _ = try await call("mimpli_disclosure", ["kind": "space", "id": spaceID, "expanded": false])
        XCTAssertTrue(pane.terminal.isRunning)
        _ = try await call("mimpli_remove", ["kind": "pane", "id": split["pane_id"]!])
        _ = try await call("mimpli_remove", ["kind": "tab", "id": tab["tab_id"]!])
        _ = try await call("mimpli_remove", ["kind": "project", "id": projectID])
        XCTAssertTrue(pane.terminal.isRunning, "The session moved out of the project survives")
        _ = try await call("mimpli_remove", ["kind": "session", "id": sessionID])
        _ = try await call("mimpli_remove", ["kind": "space", "id": spaceID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: project["path"] as! String))
        let saved = try store.load()
        XCTAssertTrue(saved.projects.isEmpty && saved.sessions.isEmpty && saved.spaces.isEmpty)
        XCTAssertTrue(controller.runs.isEmpty)
        controller.newSpace()
        XCTAssertEqual(controller.controlView, "composer")
        _ = try await call("mimpli_view", ["view": "projects"])
        XCTAssertEqual(controller.controlView, "projects")
    }

    @MainActor func testSaveFailureRollsBackAndBadTargetsHaveNoEffects() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = TermiaSettings()
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view; controller.loadProjects()
        defer { controller.stopAll() }
        let space = try await controller.performControl("mimpli_space_create", arguments: ["name": "Original"])
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
        do {
            _ = try await controller.performControl("mimpli_rename", arguments: ["kind": "space", "id": space["id"]!, "name": "Changed"])
            XCTFail("A failed save must be reported")
        } catch { XCTAssertEqual(controller.document.spaces.first?.name, "Original") }
        do {
            _ = try await controller.performControl("mimpli_session_create", arguments: ["project_id": UUID().uuidString])
            XCTFail("Unknown project must fail")
        } catch { XCTAssertTrue(controller.runs.isEmpty); XCTAssertTrue(controller.document.sessions.isEmpty) }
    }

    @MainActor func testControlRejectsRemoteProjectInLocalSpaceAndScopesSessionToSpaceMachine() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let radis = SSHConnection(name: "radis", host: "radis.local", projectsRoot: "~/Projects")
        let localSpace = try WorkspaceSpace(name: "Local Space")
        let remoteSpace = try WorkspaceSpace(name: "Remote Space", connectionID: radis.id)
        var initial = WorkspaceDocument()
        initial.connections = [radis]
        initial.spaces = [localSpace, remoteSpace]
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(initial)

        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        do {
            _ = try await controller.performControl("mimpli_project_create", arguments: [
                "name": "BadRemote",
                "space_id": localSpace.id.uuidString,
                "connection_id": radis.id.uuidString,
            ])
            XCTFail("Remote project must not be created inside a local space")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Ce Mac"))
        }

        // Creating a session inside an SSH space inherits the space's connectionID.
        let created = try await controller.performControl("mimpli_session_create", arguments: [
            "name": "Remote Loose",
            "space_id": remoteSpace.id.uuidString,
        ])
        let sessionID = try XCTUnwrap(created["id"] as? String)
        let savedRecord = try XCTUnwrap(controller.document.sessions.first(where: { $0.id.uuidString == sessionID }))
        XCTAssertEqual(savedRecord.connectionID, radis.id)
        XCTAssertEqual(savedRecord.spaceID, remoteSpace.id)
    }
}
