import AppKit
import XCTest
@testable import Termia

@MainActor
final class PullRequestJourneyTests: XCTestCase {
    func testProjectPullRequestJourney() throws {
        let fixture = try makeFixture(origin: "git@github.com:example/mimpli.git", list: """
            [{"number":17,"title":"Add AppKit support","isDraft":false},{"number":23,"title":"Draft cleanup","isDraft":true}]
            """)
        XCTAssertTrue(fixture.workspace.document.projects[0].sessions.isEmpty)
        let sheet = try openProjectSheet(fixture)
        let table = try view(NSTableView.self, id: "pull-request-list", in: sheet)
        waitUntil { table.numberOfRows == 2 }
        let cells = (0..<2).map { table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView }
        XCTAssertEqual(cells.map { $0?.textField?.stringValue }, ["#17 Add AppKit support", "#23 Draft cleanup"])
        XCTAssertEqual(table.accessibilityIdentifier(), "pull-request-list")

        let description = try view(NSTextView.self, id: "pull-request-description", in: sheet)
        let diff = try view(NSTextView.self, id: "pull-request-diff", in: sheet)
        XCTAssertEqual(description.accessibilityIdentifier(), "pull-request-description")
        XCTAssertEqual(diff.accessibilityIdentifier(), "pull-request-diff")
        XCTAssertFalse(description.isEditable)
        XCTAssertFalse(diff.isEditable)
        XCTAssertTrue(description.isSelectable)
        XCTAssertTrue(diff.isSelectable)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        waitUntil { fixture.hasFile("draft-started") }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        waitUntil { description.string == "The PR description.\nSecond line." && diff.string.contains("+Added line") }
        XCTAssertTrue(labels(in: sheet).contains("#17 Add AppKit support"))
        try Data().write(to: fixture.root.appendingPathComponent("release-draft"))
        assertDraftWasDiscarded(fixture)
        XCTAssertEqual(description.string, "The PR description.\nSecond line.")
        XCTAssertTrue(diff.string.contains("+Added line"))
        try close(sheet, in: fixture.window)
        let project = try XCTUnwrap(fixture.workspace.sidebar.selection as? WorkspaceProject)
        XCTAssertEqual(project.id, fixture.workspace.document.projects[0].id)

        fixture.workspace.newSession(in: project)
        let session = try XCTUnwrap(fixture.workspace.selectedRun)
        fixture.workspace.newTerminalTab()
        let tabs = session.terminalTabs.map(\.id)
        XCTAssertEqual(tabs.count, 2)
        _ = try fixture.workspace.controlMoveTab([
            "tab_id": tabs[1].uuidString, "target_tab_id": tabs[0].uuidString, "position": "right",
        ])
        fixture.workspace.selectTerminalTab(tabs[0])
        fixture.window.layoutIfNeeded()
        fixture.workspace.detail.dock.layoutSubtreeIfNeeded()
        let layout = try XCTUnwrap(session.record.dockLayout)
        let pane = try XCTUnwrap(session.focusedPane)
        XCTAssertTrue(pane.terminal.isRunning)
        XCTAssertTrue(fixture.window.firstResponder === pane.terminal.view)
        let bars = descendants(fixture.workspace.detail.dock).compactMap { $0 as? SessionTabBar }
        XCTAssertEqual(bars.count, 2)
        let otherGroup = try XCTUnwrap(bars.first { bar in
            bar.superview.map { !pane.terminal.view.isDescendant(of: $0) } ?? false
        })
        let menu = otherGroup.creationMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Terminal", "Chrome", "File Explorer", "Pull Requests"])
        let item = try XCTUnwrap(menu.item(withTitle: "Pull Requests"))
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        let sessionSheet = try XCTUnwrap(self.sheet(in: fixture.window))
        let sessionTable = try view(NSTableView.self, id: "pull-request-list", in: sessionSheet)
        waitUntil { sessionTable.numberOfRows == 2 }
        sessionTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let sessionDescription = try view(NSTextView.self, id: "pull-request-description", in: sessionSheet)
        let sessionDiff = try view(NSTextView.self, id: "pull-request-diff", in: sessionSheet)
        waitUntil { sessionDescription.string == "Draft description." && sessionDiff.string.contains("+Draft line") }
        XCTAssertTrue(labels(in: sessionSheet).contains("#23 Draft cleanup (Draft)"))
        try close(sessionSheet, in: fixture.window)
        XCTAssertTrue(fixture.workspace.selectedRun === session)
        XCTAssertEqual(session.record.dockLayout, layout)
        XCTAssertTrue(session.focusedPane === pane)
        XCTAssertTrue(pane.terminal.isRunning)
        XCTAssertTrue(fixture.window.firstResponder === pane.terminal.view)
    }

    func testClosingSheetDiscardsPendingDetail() throws {
        let fixture = try makeFixture(origin: "https://github.com/example/mimpli.git", list: """
            [{"number":23,"title":"Draft cleanup","isDraft":true}]
            """)
        let sheet = try openProjectSheet(fixture)
        let table = try view(NSTableView.self, id: "pull-request-list", in: sheet)
        waitUntil { table.numberOfRows == 1 }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        waitUntil { fixture.hasFile("draft-started") }
        try close(sheet, in: fixture.window)
        try Data().write(to: fixture.root.appendingPathComponent("release-draft"))
        assertDraftWasDiscarded(fixture)
        XCTAssertNil(self.sheet(in: fixture.window))
        XCTAssertTrue(fixture.workspace.sidebar.selection is WorkspaceProject)
    }

    func testEmptyListCanBeRefreshed() throws {
        let fixture = try makeFixture(origin: "https://github.com/example/mimpli.git", list: "[]")
        let sheet = try openProjectSheet(fixture)
        waitUntil { self.labels(in: sheet).contains("No open pull requests.") }
        let table = try view(NSTableView.self, id: "pull-request-list", in: sheet)
        XCTAssertEqual(table.numberOfRows, 0)
        try """
            [{"number":17,"title":"Add AppKit support","isDraft":false}]
            """.write(to: fixture.root.appendingPathComponent("list.json"), atomically: true, encoding: .utf8)
        try click("Refresh", in: sheet)
        waitUntil { table.numberOfRows == 1 }
        try close(sheet, in: fixture.window)
    }

    func testUnsupportedRemoteCanBeCheckedAgain() throws {
        let fixture = try makeFixture(origin: "https://github.com.example.org/example/mimpli.git", list: "[]")
        let sheet = try openProjectSheet(fixture)
        waitUntil { self.labels(in: sheet).contains { $0.contains("A github.com repository is required.") } }
        XCTAssertFalse(fixture.hasFile("gh-called"))
        try git(["remote", "set-url", "origin", "ssh://git@ssh.github.com:443/example/mimpli.git"], in: fixture.root)
        try click("Check Again", in: sheet)
        waitUntil { self.labels(in: sheet).contains("No open pull requests.") }
        XCTAssertTrue(fixture.hasFile("gh-called"))
        try close(sheet, in: fixture.window)
    }

    func testGitHubCLIAuthenticationFailureCanBeRetried() throws {
        let fixture = try makeFixture(origin: "https://github.com/example/mimpli", list: "[]")
        let needsAuth = fixture.root.appendingPathComponent("needs-auth")
        try Data().write(to: needsAuth)
        let sheet = try openProjectSheet(fixture)
        waitUntil { self.labels(in: sheet).contains { $0.contains("gh auth login --hostname github.com on this Mac") } }
        XCTAssertFalse(labels(in: sheet).contains("No open pull requests."))
        try FileManager.default.removeItem(at: needsAuth)
        try click("Retry", in: sheet)
        waitUntil { self.labels(in: sheet).contains("No open pull requests.") }
        try close(sheet, in: fixture.window)
    }

    private struct Fixture {
        let root: URL
        let workspace: WorkspaceController
        let window: NSWindow

        func hasFile(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)
        }
    }

    private func makeFixture(origin: String, list: String) throws -> Fixture {
        _ = NSApplication.shared
        let suite = "Mimpli.PullRequests.\(UUID())"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let directory = root.appendingPathComponent("nested 'folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: root)
        }
        try git(["init", "--quiet"], in: root)
        try git(["remote", "add", "origin", origin], in: root)
        try list.write(to: root.appendingPathComponent("list.json"), atomically: true, encoding: .utf8)
        let gh = root.appendingPathComponent("gh")
        try Self.ghScript.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        var document = WorkspaceDocument()
        document.projects = [WorkspaceProject(path: directory.path)]
        try store.save(document)
        let workspace = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store,
                                            pullRequestExecutable: gh)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = workspace
        window.orderFront(nil)
        workspace.loadProjects()
        window.layoutIfNeeded()
        addTeardownBlock { @MainActor in
            if let sheet = NSApp.windows.first(where: { $0.sheetParent === window }) { window.endSheet(sheet) }
            workspace.stopAll()
            window.close()
        }
        return Fixture(root: root, workspace: workspace, window: window)
    }

    private func git(_ arguments: [String], in directory: URL) throws {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        command.arguments = ["-C", directory.path] + arguments
        try command.run()
        command.waitUntilExit()
        XCTAssertEqual(command.terminationStatus, 0)
    }

    private func openProjectSheet(_ fixture: Fixture) throws -> NSWindow {
        let open = try button("Pull Requests", in: fixture.window)
        XCTAssertEqual(open.accessibilityLabel(), "Pull Requests")
        XCTAssertTrue(fixture.workspace.view.window === fixture.window)
        XCTAssertTrue(fixture.workspace.sidebar.selection is WorkspaceProject)
        try click(open)
        return try XCTUnwrap(sheet(in: fixture.window))
    }

    private func close(_ sheet: NSWindow, in parent: NSWindow) throws {
        try click("Close", in: sheet)
        waitUntil { self.sheet(in: parent) == nil }
    }

    private func sheet(in parent: NSWindow) -> NSWindow? {
        NSApp.windows.first { $0.sheetParent === parent }
    }

    private func button(_ title: String, in window: NSWindow) throws -> NSButton {
        try XCTUnwrap(descendants(try XCTUnwrap(window.contentView))
            .compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor })
    }

    private func click(_ title: String, in window: NSWindow) throws {
        try click(button(title, in: window))
    }

    private func click(_ button: NSButton) throws {
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
    }

    private func view<T: NSView>(_ type: T.Type, id: String, in window: NSWindow) throws -> T {
        try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).first { $0.identifier?.rawValue == id } as? T)
    }

    private func labels(in window: NSWindow) -> [String] {
        guard let content = window.contentView else { return [] }
        return descendants(content).filter { !$0.isHiddenOrHasHiddenAncestor }.compactMap { ($0 as? NSTextField)?.stringValue }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func assertDraftWasDiscarded(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil({ fixture.hasFile("draft-finished") }, file: file, line: line)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(fixture.hasFile("draft-diff-called"), file: file, line: line)
    }

    private static let ghScript = #"""
        #!/bin/sh
        fixture="${0%/*}"
        : > "$fixture/gh-called"
        [ "$GH_PROMPT_DISABLED" = 1 ] && [ "$1" = pr ] || exit 2
        case "$*" in
            *" --repo github.com/example/mimpli") ;;
            *) exit 2 ;;
        esac
        if [ -f "$fixture/needs-auth" ]; then
            printf '%s\n' 'To get started with GitHub CLI, please run: gh auth login' >&2
            exit 4
        fi
        case "$2 $3" in
            "list --state")
                [ "$#" = 10 ] && [ "$4" = open ] && [ "$5" = --limit ] &&
                    [ "$6" -gt 30 ] && [ "$7" = --json ] && [ "$8" = number,title,isDraft ] || exit 2
                /bin/cat "$fixture/list.json" ;;
            "view 17")
                [ "$#" = 7 ] && [ "$4" = --json ] && [ "$5" = title,body ] || exit 2
                printf '%s\n' '{"title":"Add AppKit support","body":"The PR description.\nSecond line."}' ;;
            "view 23")
                [ "$#" = 7 ] && [ "$4" = --json ] && [ "$5" = title,body ] || exit 2
                : > "$fixture/draft-started"
                for i in 1 2 3 4 5 6 7 8 9 10; do
                    [ ! -f "$fixture/release-draft" ] || break
                    /bin/sleep 0.25
                done
                printf '%s\n' '{"title":"Draft cleanup","body":"Draft description."}'
                : > "$fixture/draft-finished" ;;
            "diff 17")
                [ "$#" = 7 ] && [ "$4" = --color ] && [ "$5" = never ] || exit 2
                printf '%s\n' 'diff --git a/README.md b/README.md' '-Old line' '+Added line' ;;
            "diff 23")
                [ "$#" = 7 ] && [ "$4" = --color ] && [ "$5" = never ] || exit 2
                : > "$fixture/draft-diff-called"
                printf '%s\n' 'diff --git a/draft.txt b/draft.txt' '+Draft line' ;;
            *) exit 2 ;;
        esac
        """#
}
