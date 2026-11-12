import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class AgentNavigationTests: XCTestCase {
    func testNumberedAgentsFollowSidebarOrderIncludeSplitPanesAndSkipClosedAgents() throws {
        _ = NSApplication.shared
        let space = try WorkspaceSpace(name: "Team")
        let root = WorkspaceProject(path: "/tmp/root")
        let grouped = WorkspaceProject(path: "/tmp/team", spaceID: space.id)
        let standalone = SessionRecord(title: "Independent")
        let shell = SessionRecord(title: "Shell without an agent")
        let first = SessionRecord(title: "Grouped agent")
        let second = SessionRecord(title: "Root agent")
        grouped.sessions = [shell, first]
        root.sessions = [second]
        let appearance = TerminalAppearance()
        let groupedRun = WorkspaceSession(record: first, project: grouped, appearance: appearance)
        let split = try XCTUnwrap(groupedRun.addPane(beside: first.id, direction: .right))
        let rootRun = WorkspaceSession(record: second, project: root, appearance: appearance)
        let standaloneRun = WorkspaceSession(record: standalone, project: nil, appearance: appearance)
        let shellRun = WorkspaceSession(record: shell, project: grouped, appearance: appearance)
        let terminal = Terminal()
        terminal.feed(Array("\u{1b}]7501;app=codex:state=idle\u{7}".utf8))
        for pane in [groupedRun.focusedPane, groupedRun.panes[first.id], rootRun.focusedPane, standaloneRun.focusedPane] {
            pane?.program = try XCTUnwrap(terminal.programStatus)
        }
        let index = WorkspaceSessionIndex(projects: [root, grouped], sessions: [standalone], spaces: [space])
        let runs = [standaloneRun, rootRun, shellRun, groupedRun]
        var navigation = AgentNavigation(sessions: runs, index: index)
        XCTAssertEqual(navigation.targets.map(\.pane.id), [first.id, split.id, second.id, standalone.id])
        XCTAssertEqual(navigation[2]?.session.record.id, first.id)
        XCTAssertEqual(navigation[2]?.pane.id, split.id)
        XCTAssertNil(navigation[0])
        XCTAssertNil(navigation[9])

        split.state = .stopping
        rootRun.focusedPane?.program = nil
        navigation = AgentNavigation(sessions: runs, index: index)
        XCTAssertEqual(navigation.targets.map(\.pane.id), [first.id, standalone.id])
    }

    func testAgentShortcutsPersistAndDoNotReplaceExistingCustomBindings() throws {
        let suite = "Termish.AgentShortcuts.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        XCTAssertEqual(settings.shortcut(for: .showProjects), Shortcut("0"))
        XCTAssertNil(settings.conflict(for: Shortcut("0"), excluding: .showProjects))
        for (offset, action) in ShortcutAction.agentActions.enumerated() {
            let shortcut = Shortcut(String(offset + 1))
            XCTAssertEqual(settings.shortcut(for: action), shortcut)
            XCTAssertNil(settings.conflict(for: shortcut, excluding: action))
        }

        settings.setShortcut(Shortcut("1"), for: .newSession)
        var updated = TermiaSettings(defaults: defaults)
        XCTAssertNil(updated.shortcut(for: .agent1))
        XCTAssertEqual(updated.shortcut(for: .newSession), Shortcut("1"))
        var changed = false
        updated.onShortcutsChanged = { changed = true }
        let custom = Shortcut("j", [.command, .shift])
        updated.setShortcut(custom, for: .agent2)
        XCTAssertTrue(changed)
        updated = TermiaSettings(defaults: defaults)
        XCTAssertEqual(updated.shortcut(for: .agent2), custom)
        XCTAssertEqual(updated.conflict(for: custom, excluding: .agent3), "Agent 2")
        updated.resetShortcuts()
        XCTAssertEqual(updated.shortcut(for: .agent1), Shortcut("1"))
        XCTAssertEqual(updated.shortcut(for: .showProjects), Shortcut("0"))
    }
}
