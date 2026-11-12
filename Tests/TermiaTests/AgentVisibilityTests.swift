import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class AgentVisibilityTests: XCTestCase {
    func testNumberedAgentsSkipCollapsedProjectsAndSpacesAndReturnWhenExpanded() throws {
        _ = NSApplication.shared
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: "/tmp/project", spaceID: space.id)
        let agent = SessionRecord(title: "Agent")
        project.sessions = [agent]
        let standalone = SessionRecord(title: "Standalone agent")
        standalone.spaceID = space.id
        let outside = SessionRecord(title: "Root agent")
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        document.sessions = [standalone, outside]
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        let runs = [agent, standalone, outside].map {
            WorkspaceSession(record: $0, project: $0 === agent ? project : nil,
                             appearance: TerminalAppearance())
        }
        let terminal = Terminal()
        terminal.feed("\u{1b}]7501;app=codex:state=idle\u{7}".utf8)
        for run in runs { run.focusedPane?.program = try XCTUnwrap(terminal.programStatus) }
        let index = WorkspaceSessionIndex(projects: document.projects, sessions: document.sessions, spaces: document.spaces)
        func navigation() -> AgentNavigation {
            AgentNavigation(sessions: runs, index: index, visibleSessionIDs: sidebar.visibleSessionIDs)
        }
        XCTAssertEqual(navigation()[1]?.pane.id, agent.id)

        sidebar.outline.collapseItem(project)
        XCTAssertEqual(navigation()[1]?.pane.id, standalone.id)
        XCTAssertEqual(navigation()[2]?.pane.id, outside.id)
        XCTAssertNil(navigation()[3])
        sidebar.outline.collapseItem(space)
        XCTAssertEqual(navigation()[1]?.pane.id, outside.id)
        XCTAssertNil(navigation()[2])

        sidebar.outline.expandItem(space)
        XCTAssertEqual(navigation()[1]?.pane.id, standalone.id)
        sidebar.outline.expandItem(project)
        XCTAssertEqual(navigation()[1]?.pane.id, agent.id)
        XCTAssertEqual(navigation()[2]?.pane.id, standalone.id)
        XCTAssertEqual(navigation()[3]?.pane.id, outside.id)
    }

    func testHiddenCardsAreSkippedAndTheFirstVisibleAgentGetsFocus() throws {
        _ = NSApplication.shared
        let suite = "Termish.AgentVisibility.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let detail = WorkspaceDetail(settings: TermiaSettings(defaults: defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        defer { window.close() }
        let run = WorkspaceSession(record: SessionRecord(title: "Agent"), project: nil,
                                   appearance: TerminalAppearance())
        let pane = try XCTUnwrap(run.focusedPane)
        let second = try XCTUnwrap(run.addPane(beside: pane.id, direction: .right))
        let terminal = Terminal()
        terminal.feed("\u{1b}]7501;app=codex:state=idle\u{7}".utf8)
        pane.program = try XCTUnwrap(terminal.programStatus)
        second.program = pane.program
        let index = WorkspaceSessionIndex(sessions: [run.record])
        func navigation() -> AgentNavigation {
            AgentNavigation(sessions: [run], index: index, visiblePaneIDs: detail.agentOverview.visiblePaneIDs)
        }
        detail.showTab(.agents)
        detail.agentOverview.update([
            AgentOverviewEntry(id: pane.id, sessionID: run.record.id, title: "Agent", terminal: pane.terminal.view),
            AgentOverviewEntry(id: second.id, sessionID: run.record.id, title: "Second", terminal: second.terminal.view),
        ])
        XCTAssertEqual(navigation()[1]?.pane.id, pane.id)
        window.layoutIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let hide = try XCTUnwrap(descendants(detail.agentOverview.view).compactMap { $0 as? NSButton }
            .first { $0.toolTip == "Hide" })
        hide.performClick(nil)
        XCTAssertFalse(pane.terminal.view.isDescendant(of: detail.agentOverview.view))
        let target = try XCTUnwrap(navigation()[1])
        XCTAssertEqual(target.pane.id, second.id)
        XCTAssertNil(navigation()[2])

        let restore = try XCTUnwrap(descendants(detail.agentOverview.view).compactMap { $0 as? NSButton }
            .first { $0.toolTip == "Show Hidden (1)" })
        restore.performClick(nil)
        XCTAssertEqual(navigation()[1]?.pane.id, pane.id)
        XCTAssertEqual(navigation()[2]?.pane.id, second.id)

        detail.hideTab(.agents)
        detail.show(terminals: target.session.layout)
        target.session.layout.focus(target.pane.id)
        XCTAssertTrue(target.pane.terminal.view.isDescendant(of: target.session.layout))
        XCTAssertTrue(window.firstResponder === target.pane.terminal.view)
    }
}
