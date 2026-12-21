import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class SidebarAgentsPanelTests: XCTestCase {
    func testListPutsWaitingAgentsFirstThenWorkingThenIdle() {
        let now = Date()
        let idle = makeItem(agent: .agy, title: "test", state: .idle, changedAt: now)
        let working = makeItem(agent: .codex, title: "fourmee", state: .working, changedAt: now.addingTimeInterval(-120))
        let blocked = makeItem(agent: .claude, title: "termia", state: .blocked, changedAt: now.addingTimeInterval(-60))
        let done = makeItem(agent: .agy, title: "agentia", state: .done, changedAt: now.addingTimeInterval(-30))

        XCTAssertEqual(SidebarAgentsPanel.ordered([idle, working, done, blocked]).map(\.title),
                       ["termia", "agentia", "fourmee", "test"], "a blocked agent ranks ahead of a finished one")
        XCTAssertEqual([blocked, done, working, idle].map(\.state.sign), [.waiting, .waiting, .working, .none])
    }

    func testFoldedPanelKeepsAWaitingDotInItsHeader() {
        _ = NSApplication.shared
        let panel = SidebarAgentsPanel()
        let working = makeItem(agent: .codex, title: "a", state: .working, changedAt: Date())
        let blocked = makeItem(agent: .claude, title: "b", state: .blocked, changedAt: Date())
        var changes: [Bool] = []
        panel.onCollapsedChanged = { changes.append($0) }

        panel.toggleCollapsed()
        XCTAssertFalse(panel.isCollapsed, "nothing to fold without agents")
        panel.update([working, blocked])
        XCTAssertEqual(panel.header.signView.sign, .none, "the rows already show who waits")

        panel.header.performClick(nil)
        XCTAssertTrue(panel.isCollapsed)
        XCTAssertTrue(panel.visibleRowItems.isEmpty)
        XCTAssertEqual(panel.header.signView.sign, .waiting)

        panel.update([working])
        XCTAssertEqual(panel.header.signView.sign, .none)
        panel.header.performClick(nil)
        XCTAssertEqual(panel.visibleRowItems.map(\.title), ["a"])
        XCTAssertEqual(changes, [true, false])
    }

    func testWorkspaceControllerSyncsLiveAgentsIntoSidebarWithoutAmbiguousLayout() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.SidebarAgents.\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let project = WorkspaceProject(path: folder.path)
        let first = SessionRecord(title: "Terminal")
        let second = SessionRecord(title: "Terminal 2")
        project.sessions = [first, second]
        var document = WorkspaceDocument()
        document.projects = [project]
        document.selectedSessionID = first.id

        let suite = "Mimpli.SidebarAgents.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(url: folder.appendingPathComponent("workspace.json"))
        try store.save(document)

        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()
        window.layoutIfNeeded()

        XCTAssertTrue(controller.sidebar.agentsPanel.items.isEmpty)
        XCTAssertFalse(controller.sidebar.agentsDivider.isResizable)
        XCTAssertFalse(controller.sidebar.view.hasAmbiguousLayout)

        let loadedProject = try XCTUnwrap(controller.document.projects.first)
        let loadedFirst = loadedProject.sessions[0]
        let loadedSecond = loadedProject.sessions[1]
        let firstRun = try XCTUnwrap(controller.runs[loadedFirst.id])
        let firstPane = try XCTUnwrap(firstRun.focusedPane)

        controller.openShell(loadedSecond, in: loadedProject)
        let secondRun = try XCTUnwrap(controller.runs[loadedSecond.id])
        let secondPane = try XCTUnwrap(secondRun.focusedPane)

        controller.updateProgram(TerminalProgramStatus(application: "antigravity", state: .idle),
                                 title: nil, for: firstPane, in: firstRun)
        controller.updateProgram(TerminalProgramStatus(application: "claude-code", state: .blocked),
                                 title: "✳ Review auth flow", for: secondPane, in: secondRun)
        window.layoutIfNeeded()

        XCTAssertEqual(controller.sidebar.agentsPanel.items.count, 2)
        XCTAssertTrue(controller.sidebar.agentsDivider.isResizable)
        XCTAssertFalse(controller.sidebar.view.hasAmbiguousLayout)
        XCTAssertEqual(controller.sidebar.agentsPanel.visibleRowItems.map(\.agent), [.claude, .agy])
        XCTAssertEqual(controller.sidebar.agentsPanel.visibleRowItems[0].state, .blocked)
        XCTAssertEqual(controller.sidebar.agentsPanel.visibleRowItems[1].state, .idle)
        XCTAssertTrue(controller.sidebar.agentsPanel.visibleRowItems[0].title.contains("Review auth flow"))
        XCTAssertEqual(controller.sidebar.agentsPanel.visibleRowItems[1].title, loadedProject.name)

        controller.sidebar.onSelectAgent?(loadedSecond.id, secondPane.id)
        XCTAssertTrue(controller.isSelected(loadedSecond))
        XCTAssertEqual(controller.sidebar.agentsPanel.visibleRowItems.first(where: { $0.id == secondPane.id })?.isSelected, true)

        controller.updateProgram(nil, title: nil, for: firstPane, in: firstRun)
        controller.updateProgram(nil, title: nil, for: secondPane, in: secondRun)
        window.layoutIfNeeded()

        XCTAssertTrue(controller.sidebar.agentsPanel.items.isEmpty)
        XCTAssertFalse(controller.sidebar.agentsDivider.isResizable)
        XCTAssertFalse(controller.sidebar.view.hasAmbiguousLayout)
    }

    func testOpeningChatableNeverGrowsOrShiftsWindowFrame() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.ChatableWindow.\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let project = WorkspaceProject(path: folder.path)
        let session = SessionRecord(title: "Terminal")
        project.sessions = [session]
        var document = WorkspaceDocument()
        document.projects = [project]
        document.selectedSessionID = session.id

        let suite = "Mimpli.ChatableWindow.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(url: folder.appendingPathComponent("workspace.json"))
        try store.save(document)

        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1040, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        WorkspaceTheme.style(window, titleBar: WorkspaceTheme.skyTop, fullHeight: true)
        window.setContentSize(NSSize(width: 1040, height: 640))
        defer {
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()
        window.layoutIfNeeded()

        let beforeFrame = window.frame
        let loadedSession = try XCTUnwrap(controller.document.projects.first?.sessions.first)
        let run = try XCTUnwrap(controller.runs[loadedSession.id])

        _ = controller.openChatable(in: run, directory: folder.path, agent: .agy)
        window.layoutIfNeeded()

        let afterFrame = window.frame
        XCTAssertEqual(afterFrame.width, beforeFrame.width, accuracy: 1, "Opening Chatable must not widen window")
        XCTAssertEqual(afterFrame.height, beforeFrame.height, accuracy: 1, "Opening Chatable must not grow window height")
        XCTAssertEqual(afterFrame.maxY, beforeFrame.maxY, accuracy: 1, "Opening Chatable must not push window top off-screen")

        _ = controller.openChatable(in: run, directory: folder.path, agent: .claude, split: true)
        window.layoutIfNeeded()

        let afterSplitFrame = window.frame
        XCTAssertEqual(afterSplitFrame.width, beforeFrame.width, accuracy: 1, "Opening split Chatable must not widen window")
        XCTAssertEqual(afterSplitFrame.height, beforeFrame.height, accuracy: 1, "Opening split Chatable must not grow window height")
        XCTAssertEqual(afterSplitFrame.maxY, beforeFrame.maxY, accuracy: 1, "Opening split Chatable must not push window top off-screen")
    }

    private func makeItem(agent: SessionAgent, title: String, state: SidebarAgentState, changedAt: Date) -> SidebarAgentItem {
        SidebarAgentItem(
            id: UUID(),
            sessionID: UUID(),
            agent: agent,
            title: title,
            subtitle: nil,
            machineName: nil,
            connectionID: nil,
            state: state,
            stateChangedAt: changedAt,
            isSelected: false
        )
    }
}
