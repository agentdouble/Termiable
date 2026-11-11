import Foundation
import TerminalCore

final class WorkspacePane {
    enum State {
        case running, stopping, failed

        var isActive: Bool { self != .failed }
    }

    let id: UUID
    let number: Int
    let terminal = TerminalPane()
    let restartedAfterExit: Bool
    var restartRequested = false
    var state = State.running
    var program: TerminalProgramStatus?
    var conversationTitle: String?
    var codexThreadID: UUID?
    var showsInAgentOverview: Bool { state == .running && program != nil }

    init(id: UUID = UUID(), number: Int, restartedAfterExit: Bool = false) {
        self.id = id
        self.number = number
        self.restartedAfterExit = restartedAfterExit
    }
}

final class WorkspaceSession {
    let record: SessionRecord
    let project: WorkspaceProject
    lazy var codexProjectNames = CodexTerminalTitle.projectNames(for: project.path)
    let layout: TerminalSplitView
    private(set) var panes: [UUID: WorkspacePane]
    private var nextNumber = 2

    init(record: SessionRecord, project: WorkspaceProject) {
        self.record = record
        self.project = project
        let pane = WorkspacePane(id: record.id, number: 1)
        panes = [pane.id: pane]
        layout = TerminalSplitView(id: pane.id, terminal: pane.terminal.view)
    }

    var focusedPane: WorkspacePane? { panes[layout.activeID] }
    var hasActiveShell: Bool { panes.values.contains { $0.state.isActive } }
    var hasAgents: Bool { panes.values.contains { $0.showsInAgentOverview } }

    func addPane(beside sourceID: UUID, direction: TerminalSplitDirection) -> WorkspacePane? {
        let pane = WorkspacePane(number: nextNumber)
        guard layout.split(sourceID, direction: direction, adding: pane.id, number: pane.number,
                           terminal: pane.terminal.view) else { return nil }
        nextNumber += 1
        panes[pane.id] = pane
        return pane
    }

    func replace(_ pane: WorkspacePane, restartedAfterExit: Bool) -> WorkspacePane {
        let replacement = WorkspacePane(id: pane.id, number: pane.number, restartedAfterExit: restartedAfterExit)
        panes[pane.id] = replacement
        layout.replaceTerminal(replacement.terminal.view, in: pane.id)
        return replacement
    }

    func removePane(_ pane: WorkspacePane) {
        layout.removePane(pane.id)
        panes.removeValue(forKey: pane.id)
    }

    func agentTitle(for pane: WorkspacePane) -> String {
        let fallback = panes.count == 1 ? record.displayTitle : "\(record.title) · Pane \(pane.number)"
        return "\(project.name) · \(pane.conversationTitle ?? fallback)"
    }
}
