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
}
