import AppKit
import TerminalCore
import XCTest
import BrowserModel
@testable import Termia

final class LocalTerminalRestoreTests: XCTestCase {
    func testSplitsLaunchInTheSourceShellDirectory() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let firstDirectory = root.appendingPathComponent("first folder")
        let secondDirectory = root.appendingPathComponent("second 'folder")
        for folder in [firstDirectory, secondDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let record = SessionRecord(title: "Work")
        record.directory = root.path
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { controller.stopAll() }
        _ = controller.view
        controller.loadProjects()
        let run = try XCTUnwrap(controller.runs[record.id])
        let first = try XCTUnwrap(run.focusedPane)

        func directory(of pane: WorkspacePane) -> String? {
            pane.terminal.workingDirectory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        }

        func checkDirectory(_ pane: WorkspacePane, _ expected: URL, change: Bool = false) {
            let reported = expectation(description: "directory reported by the shell")
            let title = UUID().uuidString
            pane.terminal.onTitle = { value in
                if value == title { reported.fulfill() }
            }
            let cd = change ? "cd " + ShellQuote.quote(expected.path) + " && " : ""
            XCTAssertTrue(pane.terminal.sendInput(cd + "printf '\\033]0;\(title)\\007'\n"))
            wait(for: [reported], timeout: 5)
            XCTAssertEqual(directory(of: pane), expected.resolvingSymlinksInPath().path)
        }

        checkDirectory(first, firstDirectory, change: true)
        run.layout.splitRight(nil)
        let second = try XCTUnwrap(run.focusedPane)
        XCTAssertNotEqual(second.id, first.id)
        checkDirectory(second, firstDirectory)
        checkDirectory(second, secondDirectory, change: true)

        let result = try controller.controlAddTerminal("mimpli_terminal_split", args: [
            "pane_id": first.id.uuidString, "direction": "down",
        ])
        let splitID = try XCTUnwrap((result["pane_id"] as? String).flatMap(UUID.init(uuidString:)))
        checkDirectory(try XCTUnwrap(run.panes[splitID]), firstDirectory)
        XCTAssertEqual(directory(of: second), secondDirectory.resolvingSymlinksInPath().path)
    }

    func testQuitAndReopenResumesTheForegroundCodexWithoutAnIdentifierInItsTitle() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let thread = UUID()
        let rollout = root.appendingPathComponent("rollout-2026-11-13T18-18-28-\(thread).jsonl")
        try Data().write(to: rollout)
        let argumentsFile = root.appendingPathComponent("arguments")
        let command = root.appendingPathComponent("codex")
        try """
        #!/bin/sh
        if [ "$1" = resume ]; then printf '%s\\n' "$@" > \(ShellQuote.quote(argumentsFile.path)); fi
        exec 3< \(ShellQuote.quote(rollout.path))
        printf '\\033]7501;app=codex:state=idle\\007\\033]0;fixture-ready\\007'
        IFS= read -r answer
        exec 3<&-
        printf '\\033]7501;app=codex:state=clear\\007\\033]0;fixture-exited\\007'
        """.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        // Keep this test's login shells away from the user's startup files and real Codex.
        let environment = "export PATH=" + ShellQuote.quote(root.path + ":/usr/bin:/bin")
            + "\nexport CODEX_HOME=" + ShellQuote.quote(root.appendingPathComponent(".codex").path) + "\n"
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try environment.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let original = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", root.path, 1)
        defer {
            if let original { setenv("ZDOTDIR", original, 1) } else { unsetenv("ZDOTDIR") }
        }
        let record = SessionRecord(title: "Work")
        record.directory = root.path
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let first = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { first.stopAll() }
        _ = first.view
        first.loadProjects()
        let pane = try XCTUnwrap(first.runs[record.id]?.focusedPane)
        let started = expectation(description: "Codex has no session UUID in its title")
        pane.terminal.onTitle = { if $0 == "fixture-ready" { started.fulfill() } }
        pane.terminal.view.onInput?(Data((ShellQuote.quote(command.path) + "\n").utf8))
        wait(for: [started], timeout: 8)
        XCTAssertEqual(pane.program?.application, "codex")
        XCTAssertEqual(pane.codexThreadID, thread, "The foreground rollout supplies the identity missing from the title")
        first.stopAll()
        let saved = try XCTUnwrap(store.load().sessions.first?.localTerminalState?.panes.first)
        XCTAssertEqual(saved.codexThreadID, thread)

        let second = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { second.stopAll() }
        _ = second.view
        second.loadProjects()
        let resumed = try XCTUnwrap(second.runs[record.id]?.focusedPane)
        let ready = expectation(description: "restored pane automatically resumes exact Codex")
        resumed.terminal.onTitle = { if $0 == "fixture-ready" { ready.fulfill() } }
        wait(for: [ready], timeout: 8)
        let screen = resumed.terminal.view.terminal
        XCTAssertTrue(FileManager.default.fileExists(atPath: argumentsFile.path),
                      (0..<screen.rows).map { screen.line(at: $0).map(\.text).joined() }.joined(separator: "\n"))
        XCTAssertEqual(try String(contentsOf: argumentsFile, encoding: .utf8),
                       "resume\n\(thread.uuidString.lowercased())\n--cd\n\(saved.directory)\n")
        let exited = expectation(description: "user explicitly exits Codex")
        resumed.terminal.onTitle = { if $0 == "fixture-exited" { exited.fulfill() } }
        resumed.terminal.view.onInput?(Data("\n".utf8))
        wait(for: [exited], timeout: 8)
        second.stopAll()
        XCTAssertNil(try store.load().sessions.first?.localTerminalState?.panes.first?.codexThreadID)
    }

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

    func testChromeSelectionAndOwnershipSurviveAlongsideExactTerminalRestoration() throws {
        let record = SessionRecord(title: "Browser and Codex")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        let second = run.addTerminalTab()
        let thread = UUID()
        second.resumeCodexThreadID = thread
        second.savedDirectory = "/tmp/second folder"
        _ = run.saveLocalState()
        let terminalState = record.localTerminalState
        let page = ChromiumTab(sessionID: record.id, ownerID: first.id, url: "https://example.com")
        record.chromeTabs = [page]
        record.selectedChromeTabID = page.id
        let saved = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        let reopened = WorkspaceSession(record: saved, project: nil, appearance: TerminalAppearance())
        XCTAssertEqual(saved.chromeTabs, [page])
        XCTAssertEqual(saved.selectedChromeTabID, page.id)
        XCTAssertEqual(saved.localTerminalState, terminalState)
        XCTAssertEqual(reopened.panes[second.id]?.resumeCodexThreadID, thread)
        XCTAssertFalse(reopened.hasActiveShell)
        reopened.selectTab(first.id)
        XCTAssertNil(saved.selectedChromeTabID)
        XCTAssertEqual(saved.chromeTabs, [page])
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
        let space = try WorkspaceSpace(name: "Work")
        record.spaceID = space.id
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
        document.spaces = [space]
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
        run.layout.focus(first)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                      timestamp: 0, windowNumber: 0, context: nil,
                                                      eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(pane.terminal.view.menu(for: click))
        let create = try XCTUnwrap(menu.item(withTitle: "Créer un projet depuis ce dossier"))
        let createAction = try XCTUnwrap(create.action)
        XCTAssertTrue(NSApp.sendAction(createAction, to: create.target, from: create))
        XCTAssertTrue(NSApp.sendAction(createAction, to: create.target, from: create))
        let attached = try store.load().projects
        XCTAssertEqual(attached.map(\.path), [folder.resolvingSymlinksInPath().path])
        XCTAssertEqual(attached.first?.spaceID, space.id)
        XCTAssertTrue(pane.terminal.isRunning)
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
