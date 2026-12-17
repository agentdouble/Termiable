import AppKit
import SQLite3
import XCTest
@testable import Termia

final class SessionConversationTitleTests: XCTestCase {
    func testSidebarFindsTheExactLiveConversationWhenTheTerminalTitleHasNoID() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID()
        let firstRollout = root.appendingPathComponent("rollout-2026-11-13T18-18-28-\(first).jsonl")
        let secondRollout = root.appendingPathComponent("rollout-2026-11-13T18-18-29-\(second).jsonl")
        for file in [firstRollout, secondRollout] { try Data().write(to: file) }
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &database), SQLITE_OK)
        let schema = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, first_user_message TEXT);
        INSERT INTO threads VALUES ('\(first.uuidString.lowercased())', 'First exact conversation', '');
        INSERT INTO threads VALUES ('\(second.uuidString.lowercased())', 'Second exact conversation', '');
        """
        XCTAssertEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        let command = root.appendingPathComponent("fixture.sh")
        try """
        exec 3< \(ShellQuote.quote(firstRollout.path))
        printf '\\033]7501;app=codex:state=idle\\007\\033]0;codex\\007'
        IFS= read -r answer
        exec 3<&-
        exec 3< \(ShellQuote.quote(secondRollout.path))
        printf '\\033]7501;app=codex:state=working\\007'
        IFS= read -r answer
        exec 3<&-
        printf '\\033]7501;app=codex:state=clear\\007'
        """.write(to: command, atomically: true, encoding: .utf8)
        let environment = "export PATH=/usr/bin:/bin\nexport CODEX_HOME=" + ShellQuote.quote(root.path) + "\n"
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try environment.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let previousHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
        let previousZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("CODEX_HOME", root.path, 1)
        setenv("ZDOTDIR", root.path, 1)
        defer {
            if let previousHome { setenv("CODEX_HOME", previousHome, 1) } else { unsetenv("CODEX_HOME") }
            if let previousZdot { setenv("ZDOTDIR", previousZdot, 1) } else { unsetenv("ZDOTDIR") }
        }
        let record = SessionRecord(title: "Terminal")
        record.directory = root.path
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { controller.stopAll() }
        _ = controller.view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 900, height: 600))
        defer { window.close() }
        controller.loadProjects()
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        window.layoutIfNeeded()
        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        let outline = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSOutlineView }.first)
        func sidebarTitle() -> String? {
            let row = outline.row(forItem: run.record)
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView
            return cell?.textField?.stringValue
        }
        pane.terminal.view.onInput?(Data(("/bin/sh " + ShellQuote.quote(command.path) + "\n").utf8))
        waitForTitle("First exact conversation", in: run)
        XCTAssertEqual(pane.codexThreadID, first)
        XCTAssertEqual(sidebarTitle(), "First exact conversation", "the visible sidebar cell must refresh too")
        pane.terminal.view.onInput?(Data("\n".utf8))
        waitForTitle("Second exact conversation", in: run)
        XCTAssertEqual(pane.codexThreadID, second)
        XCTAssertEqual(try store.load().sessions.first?.conversationTitle, "Second exact conversation")
        pane.terminal.view.onInput?(Data("\n".utf8))
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in run.record.conversationTitle == nil }, object: nil)
        wait(for: [cleared], timeout: 4)
        XCTAssertEqual(run.record.displayTitle, "Terminal")
    }

    func testSidebarAcceptsPlainClaudeTitlesFromHooksAndNativeStatus() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let command = root.appendingPathComponent("fixture.sh")
        try """
        printf '\\033]777;termia;app=claude:state=working\\007\\033]0;Claude hook title\\007'
        IFS= read -r answer
        printf '\\033]7501;app=claude-code:state=working\\007\\033]0;Claude native title\\007'
        IFS= read -r answer
        printf '\\033]7501;app=claude-code:state=clear\\007'
        """.write(to: command, atomically: true, encoding: .utf8)
        let environment = "export PATH=/usr/bin:/bin\nexport CODEX_HOME=" + ShellQuote.quote(root.path) + "\n"
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try environment.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let previousHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
        let previousZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("CODEX_HOME", root.path, 1)
        setenv("ZDOTDIR", root.path, 1)
        defer {
            if let previousHome { setenv("CODEX_HOME", previousHome, 1) } else { unsetenv("CODEX_HOME") }
            if let previousZdot { setenv("ZDOTDIR", previousZdot, 1) } else { unsetenv("ZDOTDIR") }
        }
        let record = SessionRecord(title: "Terminal")
        record.directory = root.path
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { controller.stopAll() }
        _ = controller.view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 900, height: 600))
        defer { window.close() }
        controller.loadProjects()
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        window.layoutIfNeeded()
        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        let outline = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSOutlineView }.first)
        func sidebarTitle() -> String? {
            let row = outline.row(forItem: run.record)
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView
            return cell?.textField?.stringValue
        }
        pane.terminal.view.onInput?(Data(("/bin/sh " + ShellQuote.quote(command.path) + "\n").utf8))
        waitForTitle("Claude hook title", in: run)
        XCTAssertEqual(sidebarTitle(), "Claude hook title")
        pane.terminal.view.onInput?(Data("\n".utf8))
        waitForTitle("Claude native title", in: run)
        XCTAssertEqual(sidebarTitle(), "Claude native title")
        pane.terminal.view.onInput?(Data("\n".utf8))
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in run.record.conversationTitle == nil }, object: nil)
        wait(for: [cleared], timeout: 4)
        XCTAssertEqual(run.record.displayTitle, "Terminal")
    }

    private func waitForTitle(_ title: String, in run: WorkspaceSession) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in run.record.displayTitle == title }, object: nil)
        wait(for: [ready], timeout: 4)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
