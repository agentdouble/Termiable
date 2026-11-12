import Foundation
import TerminalCore

final class WorkspacePane {
    enum State {
        case running, stopping, failed

        var isActive: Bool { self != .failed }
    }

    let id: UUID
    let number: Int
    let terminal: TerminalPane
    let restartedAfterExit: Bool
    var restartRequested = false
    var state = State.running
    var program: TerminalProgramStatus?
    var conversationTitle: String?
    var codexThreadID: UUID?
    var showsInAgentOverview: Bool { state == .running && program != nil }

    init(id: UUID = UUID(), number: Int, appearance: TerminalAppearance, restartedAfterExit: Bool = false) {
        self.id = id
        self.number = number
        terminal = TerminalPane(appearance: appearance)
        self.restartedAfterExit = restartedAfterExit
    }
}

final class WorkspaceSession {
    let record: SessionRecord
    private(set) var project: WorkspaceProject?
    var workingDirectory: String { record.workingDirectory(in: project) }
    lazy var codexProjectNames = CodexTerminalTitle.projectNames(for: workingDirectory)
        .union(project.map { CodexTerminalTitle.projectNames(for: $0.path) } ?? [])
    let layout: TerminalSplitView
    private let appearance: TerminalAppearance
    private(set) var panes: [UUID: WorkspacePane]
    private var nextNumber = 2

    init(record: SessionRecord, project: WorkspaceProject?, appearance: TerminalAppearance) {
        self.record = record
        self.project = project
        self.appearance = appearance
        let pane = WorkspacePane(id: record.id, number: 1, appearance: appearance)
        panes = [pane.id: pane]
        layout = TerminalSplitView(id: pane.id, terminal: pane.terminal.view)
    }

    var focusedPane: WorkspacePane? { panes[layout.activeID] }
    var hasActiveShell: Bool { panes.values.contains { $0.state.isActive } }
    var hasAgents: Bool { panes.values.contains { $0.showsInAgentOverview } }

    /// Agent titles and identities describe live panes, never a previous conversation.
    @discardableResult
    func refreshAgentMetadata() -> Bool {
        for pane in panes.values where !pane.showsInAgentOverview {
            pane.conversationTitle = nil
            pane.codexThreadID = nil
        }
        let active = panes.values.filter(\.showsInAgentOverview).sorted { $0.number < $1.number }
        let detected = Set(active.compactMap {
            $0.program.flatMap { SessionAgent(application: $0.application) }
        })
        guard !active.isEmpty else { return record.clearAgentMetadata() }
        let applications = SessionAgent.allCases.filter { detected.contains($0) }.map(\.rawValue)
        let titles = active.compactMap(\.conversationTitle)
        let title = record.conversationTitle.flatMap { titles.contains($0) ? $0 : nil } ?? titles.first
        let agents = applications.isEmpty ? nil : applications
        guard record.agentApplications != agents || record.conversationTitle != title else { return false }
        record.agentApplications = agents
        record.conversationTitle = title
        return true
    }

    func move(to project: WorkspaceProject?) {
        self.project = project
        codexProjectNames = CodexTerminalTitle.projectNames(for: workingDirectory)
            .union(project.map { CodexTerminalTitle.projectNames(for: $0.path) } ?? [])
    }

    func addPane(beside sourceID: UUID, direction: TerminalSplitDirection) -> WorkspacePane? {
        let pane = WorkspacePane(number: nextNumber, appearance: appearance)
        guard layout.split(sourceID, direction: direction, adding: pane.id, number: pane.number,
                           terminal: pane.terminal.view) else { return nil }
        nextNumber += 1
        panes[pane.id] = pane
        return pane
    }

    func replace(_ pane: WorkspacePane, restartedAfterExit: Bool) -> WorkspacePane {
        let replacement = WorkspacePane(id: pane.id, number: pane.number, appearance: appearance,
                                        restartedAfterExit: restartedAfterExit)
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
        let title = pane.conversationTitle ?? fallback
        return project.map { "\($0.name) · \(title)" } ?? title
    }
}
