import AppKit
import XCTest
@testable import CodeToolsModule
@testable import Termia

final class SSHConnectionTests: XCTestCase {
    func testRejectsOptionInjectionAndInvalidConnectionFields() throws {
        for host in ["-oProxyCommand=evil", "host; touch x", "user@host", "host\nother", ""] {
            XCTAssertThrowsError(try SSHConnection(name: "Remote", host: host).validated())
        }
        var connection = SSHConnection(name: "Remote", host: "build-machine")
        connection.user = "user;id"
        XCTAssertThrowsError(try connection.validated())
        connection.user = "builder"
        connection.port = 65536
        XCTAssertThrowsError(try connection.validated())
        connection.port = 22
        connection.identityFile = "relative-key"
        XCTAssertThrowsError(try connection.validated())
        connection.identityFile = "~/key with spaces"
        let valid = try connection.validated()
        XCTAssertEqual(valid.destination, "builder@build-machine")
        XCTAssertTrue(valid.arguments(interactive: false).contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(valid.arguments(interactive: false).contains("ForwardAgent=no"))
    }

    func testQuotedPathsArePassedLiterallyThroughTheRemoteShell() throws {
        let value = "/tmp/project ' $(touch SHOULD_NOT_EXIST) `id` ; $HOME"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' " + ShellQuote.quote(value)]
        let output = Pipe(); process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), value)
    }

    func testRemoteProjectAndAllPaneIdentitiesSurviveReloading() throws {
        _ = NSApplication.shared
        let connection = SSHConnection(name: "Build machine", host: "build-machine")
        let project = WorkspaceProject(path: "/remote/project", connectionID: connection.id)
        let record = SessionRecord(title: "Remote work")
        record.connectionID = connection.id
        record.directory = project.path
        project.sessions = [record]
        let run = WorkspaceSession(record: record, project: project, appearance: TerminalAppearance(), connection: connection)
        let first = try XCTUnwrap(run.focusedPane)
        let second = try XCTUnwrap(run.addPane(beside: first.id, direction: .down))
        _ = run.addPane(beside: second.id, direction: .right)
        let tab = run.addTerminalTab()
        _ = run.addPane(beside: tab.id, direction: .down)
        XCTAssertTrue(run.saveRemoteLayout())
        var document = WorkspaceDocument()
        document.connections = [connection]; document.projects = [project]
        let loaded = try JSONDecoder().decode(WorkspaceDocument.self, from: JSONEncoder().encode(document))
        let savedProject = try XCTUnwrap(loaded.projects.first)
        let savedRecord = try XCTUnwrap(savedProject.sessions.first)
        let restored = WorkspaceSession(record: savedRecord, project: savedProject, appearance: TerminalAppearance(), connection: loaded.connections.first)
        XCTAssertEqual(Set(restored.panes.keys), Set(run.panes.keys))
        XCTAssertEqual(restored.terminalTabs.map { $0.layout.snapshot }, run.terminalTabs.map { $0.layout.snapshot })
        XCTAssertEqual(restored.selectedTabID, run.selectedTabID)
        XCTAssertEqual(restored.focusedPane?.id, run.focusedPane?.id)
        XCTAssertEqual(savedProject.connectionID, connection.id)
        XCTAssertEqual(restored.workingDirectory, "/remote/project")
    }

    func testMovingRemoteAndLocalSessionsPreservesTheirExecutionMachineAndUndo() throws {
        let connection = SSHConnection(name: "Build", host: "build-machine")
        let remote = WorkspaceProject(path: "/remote/project", connectionID: connection.id)
        let local = WorkspaceProject(path: "/local/project")
        let remoteRecord = SessionRecord(title: "Remote")
        remoteRecord.connectionID = connection.id
        let localRecord = SessionRecord(title: "Local")
        remote.sessions = [remoteRecord]; local.sessions = [localRecord]
        var document = WorkspaceDocument(); document.projects = [remote, local]; document.connections = [connection]
        let remoteDrop = WorkspaceDrop(item: WorkspaceDragItem(remoteRecord)!, destination: .project(local.id), childIndex: -1)
        let undo = try WorkspaceMove.apply(remoteDrop, to: &document)
        XCTAssertEqual(remoteRecord.connectionID, connection.id)
        XCTAssertEqual(remoteRecord.directory, remote.path)
        undo.apply(to: &document)
        XCTAssertNil(remoteRecord.directory)
        let localDrop = WorkspaceDrop(item: WorkspaceDragItem(localRecord)!, destination: .project(remote.id), childIndex: -1)
        _ = try WorkspaceMove.apply(localDrop, to: &document)
        XCTAssertNil(localRecord.connectionID)
        XCTAssertEqual(localRecord.directory, local.path)
    }

    func testWindowsRemoteProjectPreservesExactPathNameAndGracefulFallbacks() throws {
        let winConnection = SSHConnection(
            name: "Windows PC",
            host: "windows.invalid",
            projectsRoot: "C:\\Users\\rekta\\Projects",
            platform: .windows
        )
        let project = WorkspaceProject(path: "C:\\Users\\rekta\\Projects\\Termiable", connectionID: winConnection.id)
        XCTAssertEqual(project.name, "Termiable")
        XCTAssertEqual(project.path, "C:\\Users\\rekta\\Projects\\Termiable")

        // Remote session catalog is a clean no-op on Windows (no tmux / python3).
        let record = SessionRecord(title: "PowerShell")
        record.connectionID = winConnection.id
        record.directory = project.path
        let encoded = try RemoteSessionCatalog.encode(record, projectPath: project.path)
        XCTAssertNoThrow(try RemoteSessionCatalog.publish(winConnection, id: record.id, data: encoded))
        XCTAssertEqual(try RemoteSessionCatalog.sessions(winConnection, projectPath: project.path).count, 0)
        XCTAssertNoThrow(try RemoteSessionCatalog.remove(winConnection, id: record.id))

        // POSIX-only remote features fail gracefully with a clear non-blocking message.
        let fs = FileExplorerFileSystem(connection: winConnection)
        XCTAssertThrowsError(try fs.list(project.path)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Linux ou macOS"))
        }
        let gitDiff = GitDiffService(connection: winConnection)
        XCTAssertThrowsError(try gitDiff.snapshot(directories: [project.path], scope: .all)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Linux ou macOS"))
        }
        let kanban = RemoteKanbanBridge()
        XCTAssertThrowsError(try kanban.loadBoard(winConnection)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Linux ou macOS"))
        }
        let sfResult = kanban.runSFCommand(winConnection, arguments: ["status"])
        XCTAssertNotEqual(sfResult.exitCode, 0)
        XCTAssertTrue(sfResult.stderr.contains("Linux ou macOS"))
    }
}
