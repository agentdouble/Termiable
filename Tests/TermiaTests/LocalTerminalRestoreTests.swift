import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class LocalTerminalRestoreTests: XCTestCase {
    func testLayoutFoldersAndExactThreadsSurviveTwoRestartsWithoutStartingProcesses() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Work")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        first.savedDirectory = "/tmp/first folder"
        let second = try XCTUnwrap(run.addPane(beside: first.id, direction: .right))
        let thread = UUID()
        second.savedDirectory = "/tmp/second folder"
        second.program = codexStatus()
        second.codexThreadID = thread
        _ = run.addTerminalTab()
        let selected = run.selectedTabID
        XCTAssertTrue(run.saveLocalState())

        for _ in 0..<2 {
            let saved = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
            let restored = WorkspaceSession(record: saved, project: nil, appearance: TerminalAppearance())
            XCTAssertEqual(restored.selectedTabID, selected)
            XCTAssertEqual(restored.terminalTabs.map { $0.layout.snapshot }, run.terminalTabs.map { $0.layout.snapshot })
            XCTAssertEqual(restored.panes[first.id]?.savedDirectory, "/tmp/first folder")
            XCTAssertEqual(restored.panes[second.id]?.savedDirectory, "/tmp/second folder")
            XCTAssertEqual(restored.panes[second.id]?.resumeCodexThreadID, thread)
            XCTAssertFalse(restored.hasActiveShell)
            XCTAssertTrue(restored.panes.values.allSatisfy { $0.state == .saved && !$0.terminal.isRunning })
            _ = restored.saveLocalState()
            record.localTerminalState = saved.localTerminalState
        }
    }

    func testQuittingCodexDoesNotResumeItsOldConversation() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Work")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let pane = try XCTUnwrap(run.focusedPane)
        pane.program = codexStatus()
        pane.codexThreadID = UUID()
        XCTAssertTrue(run.saveLocalState())
        XCTAssertNotNil(record.localTerminalState?.panes.first?.codexThreadID)
        pane.program = nil
        _ = run.refreshAgentMetadata()
        XCTAssertTrue(run.saveLocalState())
        XCTAssertNil(record.localTerminalState?.panes.first?.codexThreadID)
    }

    func testWorkspaceOpensOnlyTheSelectedPaneAndSavesTheRealShellDirectory() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("folder with ' quote and $ characters")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let record = SessionRecord(title: "Restored")
        let first = UUID(), second = UUID(), hidden = UUID(), otherSessionPane = UUID()
        let dormantThread = UUID()
        record.localTerminalState = LocalTerminalState(tabs: [
            TerminalTabSnapshot(id: first, number: 1, layout: .split(.right, .pane(first), .pane(second)), activePaneID: first),
            TerminalTabSnapshot(id: hidden, number: 2, layout: .pane(hidden), activePaneID: hidden)
        ], selectedTabID: first, panes: [first, second, hidden].map {
            LocalTerminalPane(id: $0, directory: root.path, codexThreadID: $0 == hidden ? dormantThread : nil)
        })
        let unopened = SessionRecord(title: "Unopened")
        unopened.localTerminalState = LocalTerminalState(tabs: [
            TerminalTabSnapshot(id: otherSessionPane, number: 1, layout: .pane(otherSessionPane), activePaneID: otherSessionPane)
        ], selectedTabID: otherSessionPane, panes: [LocalTerminalPane(id: otherSessionPane, directory: root.path, codexThreadID: UUID())])
        var document = WorkspaceDocument()
        document.sessions = [record, unopened]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }
        let run = try XCTUnwrap(controller.runs[record.id])
        XCTAssertEqual(controller.runs.count, 1, "Unopened sessions must not create terminals or agents")
        XCTAssertTrue(try XCTUnwrap(run.panes[first]).terminal.isRunning)
        XCTAssertFalse(try XCTUnwrap(run.panes[second]).terminal.isRunning)
        XCTAssertFalse(try XCTUnwrap(run.panes[hidden]).terminal.isRunning)
        run.layout.focus(second)
        let pane = try XCTUnwrap(run.panes[second])
        XCTAssertTrue(pane.terminal.isRunning, "Focusing a saved pane starts only that pane")
        XCTAssertFalse(try XCTUnwrap(run.panes[hidden]).terminal.isRunning)
        let changed = expectation(description: "shell changed its directory")
        pane.terminal.onTitle = { if $0 == "directory-ready" { changed.fulfill() } }
        pane.terminal.view.onInput?(Data(("cd -- " + ShellQuote.quote(folder.path)
            + "; printf '\\033]0;directory-ready\\007'\n").utf8))
        wait(for: [changed], timeout: 8)
        XCTAssertEqual(pane.terminal.workingDirectory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       folder.resolvingSymlinksInPath().path)
        controller.stopAll()
        let saved = try store.load()
        let state = try XCTUnwrap(saved.sessions.first?.localTerminalState)
        XCTAssertEqual(saved.selectedSessionID, record.id)
        XCTAssertEqual(state.panes.first { $0.id == second }.map { URL(fileURLWithPath: $0.directory).resolvingSymlinksInPath().path },
                       folder.resolvingSymlinksInPath().path)
        XCTAssertEqual(state.panes.first { $0.id == hidden }?.codexThreadID, dormantThread)
        XCTAssertNotNil(saved.sessions[1].localTerminalState?.panes.first?.codexThreadID)
        XCTAssertLessThan(try Data(contentsOf: store.url).count, 4096)
    }

    func testResumeUsesExactArgumentsAndReturnsToAnInteractiveShell() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("folder ' $(ignored) `ignored`")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let argumentsFile = root.appendingPathComponent("arguments")
        let command = root.appendingPathComponent("codex fixture")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > \(ShellQuote.quote(argumentsFile.path))
        printf '\\033]0;codex-resumed\\007'
        IFS= read -r answer
        """.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        let id = UUID()
        let pane = TerminalPane(appearance: TerminalAppearance())
        defer { pane.stop() }
        let resumed = expectation(description: "Codex resumed without sending a prompt")
        let shell = expectation(description: "normal shell still accepts commands")
        pane.onTitle = { title in
            if title == "codex-resumed" { resumed.fulfill() }
            if title == "shell-returned" { shell.fulfill() }
        }
        let arguments = AgentCommands.resumeArguments(thread: id, directory: folder.path, shell: "/bin/zsh", command: command.path)
        try pane.launch(shell: "/bin/zsh", directory: folder.path, arguments: arguments)
        wait(for: [resumed], timeout: 8)
        let received = try String(contentsOf: argumentsFile, encoding: .utf8).components(separatedBy: "\n")
        XCTAssertEqual(received, ["resume", id.uuidString.lowercased(), "--cd", folder.path, ""])
        pane.view.onInput?(Data("\n".utf8))
        // Input is buffered by the PTY while the login shell finishes its startup files.
        pane.view.onInput?(Data("printf '\\033]0;shell-returned\\007'\n".utf8))
        wait(for: [shell], timeout: 8)
        XCTAssertTrue(pane.isRunning)
    }

    func testMalformedSavedLayoutFallsBackToAFreshTerminal() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Work")
        let pane = UUID()
        record.localTerminalState = LocalTerminalState(tabs: [
            TerminalTabSnapshot(id: UUID(), number: 1, layout: .split(.right, .pane(pane), .pane(pane)), activePaneID: pane)
        ], selectedTabID: UUID(), panes: [LocalTerminalPane(id: pane, directory: "/tmp", codexThreadID: nil)])
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        XCTAssertEqual(run.panes.count, 1)
        XCTAssertEqual(run.focusedPane?.id, record.id)
        XCTAssertNil(run.focusedPane?.resumeCodexThreadID)
    }

    func testResizedSplitProportionsSurviveReloading() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Work")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        run.layout.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        _ = run.addPane(beside: try XCTUnwrap(run.focusedPane).id, direction: .right)
        let divider = try XCTUnwrap(run.layout.subviews.first as? NSSplitView)
        divider.setPosition(230, ofDividerAt: 0)
        let fraction = try XCTUnwrap(run.layout.dividerFractions.first)
        XCTAssertEqual(fraction, 230.0 / 796.0, accuracy: 0.01)
        _ = run.saveLocalState()
        let restored = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        restored.layout.frame = run.layout.frame
        restored.layout.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(restored.layout.dividerFractions.first), fraction, accuracy: 0.01)
    }

    private func codexStatus() -> TerminalProgramStatus? {
        let terminal = Terminal()
        terminal.feed("\u{1b}]7501;app=codex:state=idle\u{7}".utf8)
        return terminal.programStatus
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}
