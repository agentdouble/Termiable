import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class SidebarAgentsPanelTests: XCTestCase {
    func testGroupingOrdersWaitingBeforeWorkingBeforeIdleAndHidesEmptyGroups() {
        let now = Date()
        let idle = makeItem(agent: .agy, title: "test", state: .idle, changedAt: now.addingTimeInterval(-300))
        let working = makeItem(agent: .codex, title: "fourmee", state: .working, changedAt: now.addingTimeInterval(-120))
        let blocked = makeItem(agent: .claude, title: "termia", state: .blocked, changedAt: now.addingTimeInterval(-60))
        let done = makeItem(agent: .agy, title: "agentia", state: .done, changedAt: now.addingTimeInterval(-30))

        let groups = SidebarAgentsPanel.grouped([idle, working, done, blocked])
        XCTAssertEqual(groups.map(\.group), [.waiting, .working, .idle])
        XCTAssertEqual(groups[0].items.map(\.title), ["termia", "agentia"], "blocked ranks ahead of done inside Waiting")
        XCTAssertEqual(groups[1].items.map(\.title), ["fourmee"])
        XCTAssertEqual(groups[2].items.map(\.title), ["test"])

        let idleOnly = SidebarAgentsPanel.grouped([idle])
        XCTAssertEqual(idleOnly.map(\.group), [.idle])
    }

    func testSortToggleAndGroupCollapseUpdateVisibleRows() {
        _ = NSApplication.shared
        let now = Date()
        let oldest = makeItem(agent: .agy, title: "oldest-waiting", state: .blocked, changedAt: now.addingTimeInterval(-600))
        let newest = makeItem(agent: .codex, title: "newest-idle", state: .idle, changedAt: now.addingTimeInterval(-10))
        let middle = makeItem(agent: .claude, title: "middle-working", state: .working, changedAt: now.addingTimeInterval(-180))

        let panel = SidebarAgentsPanel()
        panel.update([oldest, newest, middle])

        XCTAssertEqual(panel.countLabel.stringValue, "3")
        XCTAssertEqual(panel.visibleRowItems.map(\.title), ["oldest-waiting", "middle-working", "newest-idle"])

        panel.toggleGroup(.waiting)
        XCTAssertEqual(panel.visibleRowItems.map(\.title), ["middle-working", "newest-idle"])

        panel.toggleSortMode()
        XCTAssertTrue(panel.sortByRecent)
        XCTAssertEqual(panel.visibleRowItems.map(\.title), ["newest-idle", "middle-working", "oldest-waiting"])

        panel.toggleSortMode()
        XCTAssertFalse(panel.sortByRecent)
        XCTAssertEqual(panel.visibleRowItems.map(\.title), ["middle-working", "newest-idle"], "collapsed group state persists")
    }

    func testFormatElapsedUsesCompactUnits() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(SidebarAgentsPanel.formatElapsed(since: base, now: base), "<1m")
        XCTAssertEqual(SidebarAgentsPanel.formatElapsed(since: base, now: base.addingTimeInterval(59)), "<1m")
        XCTAssertEqual(SidebarAgentsPanel.formatElapsed(since: base, now: base.addingTimeInterval(60)), "1m")
        XCTAssertEqual(SidebarAgentsPanel.formatElapsed(since: base, now: base.addingTimeInterval(300)), "5m")
        XCTAssertEqual(SidebarAgentsPanel.formatElapsed(since: base, now: base.addingTimeInterval(7200)), "2h")
        XCTAssertEqual(SidebarAgentsPanel.formatElapsed(since: base, now: base.addingTimeInterval(86400 * 3)), "3d")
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
