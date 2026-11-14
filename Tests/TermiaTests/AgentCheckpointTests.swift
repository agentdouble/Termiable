import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class AgentCheckpointTests: XCTestCase {
    func testAgentEventsPersistImmediatelyWithoutWakingOtherPanesOrChangingSavedRecords() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let benchmarking = ProcessInfo.processInfo.environment["MIMPLI_CHECKPOINT_BENCHMARK"] == "1"
        let record = SessionRecord(title: "Terminal")
        record.directory = root.path
        let draft = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(draft.focusedPane)
        let second = try XCTUnwrap(draft.addPane(beside: first.id, direction: .right))
        let thread = UUID()
        second.state = .saved
        second.savedDirectory = root.path
        second.resumeCodexThreadID = thread
        draft.layout.focus(first.id)
        XCTAssertTrue(draft.saveLocalState())
        var document = WorkspaceDocument()
        document.sessions = [record] + (0..<(benchmarking ? 1_000 : 20)).map { SessionRecord(title: "Saved \($0)") }
        document.selectedSessionID = record.id
        let archive = ArchivedWorktree(id: UUID(), name: "Kept archive", workspace:
            IsolatedWorkspace(path: "/saved/worktree", rootPath: "/saved/worktree", branch: "kept", baseCommit: "abc"),
            connectionID: nil, archivedAt: Date())
        document.archivedWorktrees = [archive]
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { controller.stopAll() }
        _ = controller.view
        controller.loadProjects()
        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.panes[first.id])
        let savedPane = try XCTUnwrap(run.panes[second.id])
        let terminal = Terminal()
        terminal.feed("\u{1b}]7501;app=claude-code:state=working\u{7}".utf8)
        let program = try XCTUnwrap(terminal.programStatus)
        let events = benchmarking ? 200 : 8
        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<events {
            if index > 0 { pane.terminal.onProgramUpdate?(nil, nil) }
            pane.terminal.onProgramUpdate?(program, "Task \(index)")
        }
        let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        if benchmarking { print("agent checkpoints: \(milliseconds) ms / \(events) agent title/exit cycles, 1001 saved sessions") }
        let saved = try store.load()
        XCTAssertEqual(saved.sessions.count, document.sessions.count)
        XCTAssertEqual(saved.sessions.dropFirst().map(\.title), document.sessions.dropFirst().map(\.title))
        XCTAssertEqual(saved.archivedWorktrees, [archive])
        XCTAssertEqual(saved.sessions.first?.conversationTitle, "Task \(events - 1)")
        XCTAssertEqual(saved.sessions.first?.agentKinds, [.claude])
        XCTAssertEqual(saved.sessions.first?.localTerminalState?.panes.first { $0.id == second.id }?.codexThreadID, thread)
        XCTAssertEqual(savedPane.state, .saved)
        XCTAssertFalse(savedPane.terminal.isRunning)
        pane.terminal.onProgramUpdate?(nil, nil)
        XCTAssertNil(try store.load().sessions.first?.conversationTitle)
        XCTAssertNil(try store.load().sessions.first?.agentApplications)
    }
}
