import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class SessionTabTests: XCTestCase {
    func testTabsKeepIndependentSplitsAndClosingOnePreservesTheOther() throws {
        _ = NSApplication.shared
        let run = WorkspaceSession(record: SessionRecord(title: "Work"), project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        let firstTab = run.selectedTerminalTab
        let firstSplit = try XCTUnwrap(run.addPane(beside: first.id, direction: .right))
        let second = run.addTerminalTab()
        let secondTab = run.selectedTerminalTab
        let secondSplit = try XCTUnwrap(run.addPane(beside: second.id, direction: .down))
        XCTAssertFalse(run.layout === firstTab.layout)
        XCTAssertEqual(run.panes.count, 4)

        XCTAssertTrue(run.selectTab(firstTab.id))
        XCTAssertTrue(run.layout === firstTab.layout)
        XCTAssertTrue(run.focusedPane === firstSplit)
        XCTAssertEqual(run.tab(containing: secondSplit.id)?.id, secondTab.id)
        let replacement = run.replace(second, restartedAfterExit: false)
        XCTAssertTrue(replacement.terminal.view.isDescendant(of: secondTab.layout))
        XCTAssertFalse(replacement.terminal.view.isDescendant(of: firstTab.layout))

        let removed = run.removeTab(secondTab.id)
        XCTAssertEqual(Set(removed.map(\.id)), [second.id, secondSplit.id])
        XCTAssertEqual(run.panes.count, 2)
        XCTAssertTrue(run.focusedPane === firstSplit)
        XCTAssertTrue(run.removeTab(firstTab.id).isEmpty, "The last tab stays open")
        XCTAssertFalse(run.selectTab(UUID()))
    }

    func testExitingTheLastPaneOfABackgroundTabKeepsTheVisibleTab() throws {
        _ = NSApplication.shared
        let run = WorkspaceSession(record: SessionRecord(title: "Work"), project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        let second = run.addTerminalTab()
        let selectedID = run.selectedTabID
        run.removePane(first)
        XCTAssertEqual(run.selectedTabID, selectedID)
        XCTAssertEqual(run.terminalTabs.count, 1)
        XCTAssertTrue(run.focusedPane === second)
        XCTAssertEqual(run.panes.count, 1)
        let third = run.addTerminalTab()
        XCTAssertEqual(run.selectedTerminalTab.title, "Terminal 3", "Closed tab numbers are not reused")
        run.removePane(third)
        XCTAssertTrue(run.focusedPane === second)
    }

    func testSwitchingTabsKeepsBothRealShellsAliveAndRoutesInputSeparately() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("tab-shell")
        try """
        #!/bin/sh
        printf '\\033]0;ready\\007'
        while IFS= read -r title; do printf 'line:%s\\n\\033]0;%s\\007' "$title" "$title"; done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let run = WorkspaceSession(record: SessionRecord(title: "Work"), project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        let firstID = run.selectedTabID
        let firstLayout = run.layout
        let second = run.addTerminalTab()
        defer { first.terminal.stop(); second.terminal.stop() }
        let firstReady = expectation(description: "first shell ready")
        let secondReady = expectation(description: "second shell ready")
        let background = expectation(description: "hidden tab receives output")
        let foreground = expectation(description: "visible tab receives its own output")
        first.terminal.onTitle = { title in
            if title == "ready" { firstReady.fulfill() }
            else if title == "first-background" { background.fulfill() }
            else { XCTFail("Unexpected first shell output: \(title)") }
        }
        second.terminal.onTitle = { title in
            if title == "ready" { secondReady.fulfill() }
            else if title == "second-visible" { foreground.fulfill() }
            else { XCTFail("Unexpected second shell output: \(title)") }
        }
        try first.terminal.launch(shell: script.path, directory: directory.path)
        try second.terminal.launch(shell: script.path, directory: directory.path)
        wait(for: [firstReady, secondReady], timeout: 5)
        let detail = WorkspaceDetail(settings: TermiaSettings())
        detail.show(terminals: firstLayout)
        detail.show(terminals: run.layout)
        XCTAssertNil(firstLayout.superview)
        first.terminal.view.onInput?(Data("first-background\n".utf8))
        second.terminal.view.onInput?(Data("second-visible\n".utf8))
        wait(for: [background, foreground], timeout: 5)
        run.selectTab(firstID)
        detail.show(terminals: run.layout)
        XCTAssertTrue(first.terminal.view.isDescendant(of: firstLayout))
        XCTAssertTrue(run.focusedPane === first)
        func text(_ pane: WorkspacePane) -> String {
            let terminal = pane.terminal.view.terminal
            return (0..<terminal.rows).map { terminal.line(at: $0).map(\.text).joined() }.joined(separator: "\n")
        }
        XCTAssertTrue(text(first).contains("line:first-background"))
        XCTAssertFalse(text(first).contains("second-visible"))
        XCTAssertTrue(text(second).contains("line:second-visible"))
        XCTAssertFalse(text(second).contains("first-background"))
    }

    func testAgentsInInactiveTabsRemainReachableInTheSharedNavigation() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Work")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        let second = run.addTerminalTab()
        let terminal = Terminal()
        terminal.feed("\u{1b}]7501;app=codex:state=idle\u{7}".utf8)
        first.program = try XCTUnwrap(terminal.programStatus)
        second.program = first.program
        let navigation = AgentNavigation(sessions: [run], index: WorkspaceSessionIndex(sessions: [record]))
        XCTAssertEqual(navigation.targets.map(\.pane.id), [first.id, second.id])
        let target = try XCTUnwrap(navigation[1])
        let tab = try XCTUnwrap(target.session.tab(containing: target.pane.id))
        XCTAssertTrue(run.selectTab(tab.id))
        XCTAssertTrue(run.focusedPane === first)
    }

    func testTabOverflowKeepsThePlusVisibleAndChromeAvailableLocally() throws {
        _ = NSApplication.shared
        let bar = SessionTabBar()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 36),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = bar
        defer { window.close() }
        let items = (1...12).map { SessionTabBar.Item(id: UUID(), title: "Terminal \($0)") }
        bar.update(items, selectedID: items[11].id)
        window.layoutIfNeeded()
        bar.layoutSubtreeIfNeeded()
        XCTAssertTrue(bar.bounds.contains(bar.addButton.frame))
        XCTAssertGreaterThan(bar.addButton.frame.minX, 350)
        let menu = bar.creationMenu()
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Terminal")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Navigateur")).isEnabled)
        bar.browserAvailable = false
        XCTAssertFalse(try XCTUnwrap(bar.creationMenu().item(withTitle: "Navigateur")).isEnabled)
    }
}
