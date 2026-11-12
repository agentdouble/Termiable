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
    private(set) var terminalTabs: [SessionTerminalTab]
    private(set) var selectedTabID: UUID
    var selectedTerminalTab: SessionTerminalTab { terminalTabs.first { $0.id == selectedTabID }! }
    var layout: TerminalSplitView { selectedTerminalTab.layout }
    private let appearance: TerminalAppearance
    private(set) var panes: [UUID: WorkspacePane]
    private var nextNumber = 2
    private var nextTabNumber = 2

    init(record: SessionRecord, project: WorkspaceProject?, appearance: TerminalAppearance) {
        self.record = record
        self.project = project
        self.appearance = appearance
        let pane = WorkspacePane(id: record.id, number: 1, appearance: appearance)
        panes = [pane.id: pane]
        terminalTabs = [SessionTerminalTab(pane: pane, number: 1)]
        selectedTabID = pane.id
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
        guard let tab = tab(containing: sourceID) else { return nil }
        let pane = WorkspacePane(number: nextNumber, appearance: appearance)
        guard tab.layout.split(sourceID, direction: direction, adding: pane.id, number: pane.number,
                           terminal: pane.terminal.view) else { return nil }
        nextNumber += 1
        panes[pane.id] = pane
        tab.paneIDs.insert(pane.id)
        return pane
    }

    func addTerminalTab() -> WorkspacePane {
        let pane = WorkspacePane(number: nextNumber, appearance: appearance)
        let tab = SessionTerminalTab(pane: pane, number: nextTabNumber)
        nextNumber += 1
        nextTabNumber += 1
        panes[pane.id] = pane
        terminalTabs.append(tab)
        selectedTabID = tab.id
        return pane
    }

    @discardableResult
    func selectTab(_ id: UUID) -> Bool {
        guard terminalTabs.contains(where: { $0.id == id }) else { return false }
        selectedTabID = id
        return true
    }

    func tab(containing paneID: UUID) -> SessionTerminalTab? {
        terminalTabs.first { $0.paneIDs.contains(paneID) }
    }

    /// Returns detached panes so the controller can stop their shells and forget agent cards.
    func removeTab(_ id: UUID) -> [WorkspacePane] {
        guard terminalTabs.count > 1, let index = terminalTabs.firstIndex(where: { $0.id == id }) else { return [] }
        let tab = terminalTabs.remove(at: index)
        if selectedTabID == id { selectedTabID = terminalTabs[min(index, terminalTabs.count - 1)].id }
        return tab.paneIDs.compactMap { panes.removeValue(forKey: $0) }
    }

    func replace(_ pane: WorkspacePane, restartedAfterExit: Bool) -> WorkspacePane {
        let replacement = WorkspacePane(id: pane.id, number: pane.number, appearance: appearance,
                                        restartedAfterExit: restartedAfterExit)
        panes[pane.id] = replacement
        tab(containing: pane.id)?.layout.replaceTerminal(replacement.terminal.view, in: pane.id)
        return replacement
    }

    func removePane(_ pane: WorkspacePane) {
        guard let tab = tab(containing: pane.id) else { return }
        if tab.paneIDs.count == 1 {
            _ = removeTab(tab.id)
            return
        }
        tab.layout.removePane(pane.id)
        tab.paneIDs.remove(pane.id)
        panes.removeValue(forKey: pane.id)
    }

    func agentTitle(for pane: WorkspacePane) -> String {
        let fallback = panes.count == 1 ? record.displayTitle : "\(record.title) · Pane \(pane.number)"
        let title = pane.conversationTitle ?? fallback
        return project.map { "\($0.name) · \(title)" } ?? title
    }
}
