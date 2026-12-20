import Foundation
import TerminalCore

final class WorkspacePane {
    enum State {
        case running, stopping, failed, saved

        var isActive: Bool { self == .running || self == .stopping }
    }

    let id: UUID
    let number: Int
    let terminal: TerminalPane
    let restartedAfterExit: Bool
    var restartRequested = false
    var state = State.running
    var program: TerminalProgramStatus?
    var programStateChangedAt: Date?
    var conversationTitle: String?
    var codexThreadID: UUID?
    var codexThreadPrefix: String?
    var claudeSessionID: UUID?
    var agyConversationID: UUID?
    var agyTitleIsFinal = false
    var identityProbeWork: DispatchWorkItem?
    var savedDirectory: String?
    var remoteSplitSourceID: UUID?
    var remoteReconnectWork: DispatchWorkItem?
    var remoteReconnectAttempt = 0
    var remoteConnected = false
    var remoteLaunchedAt: Date?
    var remoteReconnectSuppressed = false
    var isRemoteReconnecting = false
    var resumeConversation: SavedAgentConversation?
    var resumeCodexThreadID: UUID? {
        get { resumeConversation?.agent == .codex ? resumeConversation?.id : nil }
        set { resumeConversation = newValue.map { SavedAgentConversation(agent: .codex, id: $0) } }
    }
    var hasLaunched = false
    var showsInAgentOverview: Bool { state == .running && program != nil }

    deinit {
        identityProbeWork?.cancel()
        remoteReconnectWork?.cancel()
    }

    func cancelIdentityProbe() {
        identityProbeWork?.cancel()
        identityProbeWork = nil
    }

    func cancelRemoteReconnect() {
        remoteReconnectWork?.cancel()
        remoteReconnectWork = nil
        isRemoteReconnecting = false
    }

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
    let connection: SSHConnection?
    var workingDirectory: String { record.workingDirectory(in: project) }
    lazy var codexProjectNames = projectNames()
    private(set) var terminalTabs: [SessionTerminalTab]
    private(set) var selectedTabID: UUID
    var selectedTerminalTab: SessionTerminalTab { terminalTabs.first { $0.id == selectedTabID }! }
    var layout: TerminalSplitView { selectedTerminalTab.layout }
    private let appearance: TerminalAppearance
    private(set) var panes: [UUID: WorkspacePane]
    private var nextNumber = 2
    private var nextTabNumber = 2

    init(record: SessionRecord, project: WorkspaceProject?, appearance: TerminalAppearance, connection: SSHConnection? = nil) {
        self.record = record
        if let selected = record.selectedChromeTabID, record.chromeTabs?.contains(where: { $0.id == selected }) != true {
            record.selectedChromeTabID = nil
        }
        if let selected = record.selectedChatableTabID, record.chatableTabs?.contains(where: { $0.id == selected }) != true {
            record.selectedChatableTabID = nil
        }
        self.project = project
        self.connection = connection
        self.appearance = appearance
        let pane = WorkspacePane(id: record.id, number: 1, appearance: appearance)
        panes = [pane.id: pane]
        terminalTabs = [SessionTerminalTab(pane: pane, number: 1)]
        selectedTabID = pane.id
        let local = connection == nil ? record.localTerminalState.flatMap { $0.isValid ? $0 : nil } : nil
        if let saved = connection != nil ? record.remoteTabs : local?.tabs, !saved.isEmpty {
            let ids = saved.flatMap { $0.layout.paneIDs }
            if Set(ids).count == ids.count, !ids.isEmpty {
                panes = Dictionary(uniqueKeysWithValues: ids.enumerated().map { offset, id in
                    (id, WorkspacePane(id: id, number: offset + 1, appearance: appearance))
                })
                if let local {
                    for state in local.panes {
                        let pane = panes[state.id]!
                        pane.state = .saved
                        pane.savedDirectory = state.directory
                        pane.resumeConversation = state.agentConversation
                    }
                }
                terminalTabs = saved.map { state in
                    let tab = SessionTerminalTab(pane: panes[state.layout.firstPane]!, number: state.number, id: state.id)
                    tab.paneIDs = Set(state.layout.paneIDs)
                    tab.layout.restore(state.layout, panes: panes, active: state.activePaneID, fractions: state.dividerFractions)
                    return tab
                }
                let selection = connection != nil ? record.selectedRemoteTabID : local?.selectedTabID
                selectedTabID = saved.first { $0.id == selection }?.id ?? saved[0].id
                nextNumber = ids.count + 1
                nextTabNumber = (saved.map(\.number).max() ?? 1) + 1
            }
        }
    }

    var focusedPane: WorkspacePane? { panes[layout.activeID] }
    var hasActiveShell: Bool { panes.values.contains { $0.state.isActive } }
    var hasAgents: Bool {
        panes.values.contains { $0.showsInAgentOverview }
            || (record.chatableTabs?.isEmpty == false)
    }

    /// Agent titles and identities describe live panes, never a previous conversation.
    @discardableResult
    func refreshAgentMetadata() -> Bool {
        for pane in panes.values where !pane.showsInAgentOverview {
            pane.conversationTitle = nil
            pane.programStateChangedAt = nil
            pane.codexThreadID = nil
            pane.codexThreadPrefix = nil
            pane.claudeSessionID = nil
            pane.agyConversationID = nil
            pane.agyTitleIsFinal = false
            pane.cancelIdentityProbe()
        }
        let active = panes.values.filter(\.showsInAgentOverview).sorted { $0.number < $1.number }
        var detected = Set(active.compactMap {
            $0.program.flatMap { SessionAgent(application: $0.application) }
        })
        let chatableTabs = record.chatableTabs ?? []
        for tab in chatableTabs {
            detected.insert(tab.agent)
        }
        guard !active.isEmpty || !chatableTabs.isEmpty else { return record.clearAgentMetadata() }
        let applications = SessionAgent.allCases.filter { detected.contains($0) }.map(\.rawValue)
        let titles = active.compactMap(\.conversationTitle) + chatableTabs.compactMap { $0.title }
        let title = record.conversationTitle.flatMap { titles.contains($0) ? $0 : nil } ?? titles.first
        let agents = applications.isEmpty ? nil : applications
        guard record.agentApplications != agents || record.conversationTitle != title else { return false }
        record.agentApplications = agents
        record.conversationTitle = title
        return true
    }

    func move(to project: WorkspaceProject?) {
        self.project = project
        codexProjectNames = projectNames()
    }

    private func projectNames() -> Set<String> {
        if connection != nil {
            return Set([workingDirectory, project?.path].compactMap { $0 }.map { URL(fileURLWithPath: $0).lastPathComponent })
        }
        return CodexTerminalTitle.projectNames(for: workingDirectory)
            .union(project.map { CodexTerminalTitle.projectNames(for: $0.path) } ?? [])
    }

    @discardableResult
    func saveRemoteLayout() -> Bool {
        guard connection != nil else { return false }
        let tabs = terminalTabs.map { RemoteTerminalTab(id: $0.id, number: $0.number,
            layout: $0.layout.snapshot, activePaneID: $0.layout.activeID, dividerFractions: $0.layout.dividerFractions) }
        guard record.remoteTabs != tabs || record.selectedRemoteTabID != selectedTabID else { return false }
        record.remoteTabs = tabs
        record.selectedRemoteTabID = selectedTabID
        return true
    }

    @discardableResult
    func saveLocalState(inspectForeground: Bool = true) -> Bool {
        guard connection == nil else { return false }
        let tabs = terminalTabs.map { TerminalTabSnapshot(id: $0.id, number: $0.number,
            layout: $0.layout.snapshot, activePaneID: $0.layout.activeID, dividerFractions: $0.layout.dividerFractions) }
        let claudeIdentity = ClaudeProcessIdentity()
        let savedPanes = panes.values.sorted { $0.number < $1.number }.map { pane in
            let conversation: SavedAgentConversation?
            if pane.state == .saved {
                conversation = pane.resumeConversation
            } else if pane.state == .running {
                switch pane.program.flatMap({ SessionAgent(application: $0.application) }) {
                case .codex:
                    let live = inspectForeground ? CodexProcessIdentity.thread(in: pane.terminal.foregroundFilePaths) : nil
                    let fallback = pane.resumeConversation?.agent == .codex ? pane.resumeConversation?.id : nil
                    conversation = (live ?? pane.codexThreadID ?? fallback).map { SavedAgentConversation(agent: .codex, id: $0) }
                case .claude:
                    let live = inspectForeground ? claudeIdentity.sessionID(forForegroundPIDs: pane.terminal.foregroundProcessIDs) : nil
                    let fallback = pane.resumeConversation?.agent == .claude ? pane.resumeConversation?.id : nil
                    conversation = (live ?? pane.claudeSessionID ?? fallback).map { SavedAgentConversation(agent: .claude, id: $0) }
                case .agy:
                    let live = inspectForeground ? AgyProcessIdentity.conversation(in: pane.terminal.foregroundFilePaths) : nil
                    let fallback = pane.resumeConversation?.agent == .agy ? pane.resumeConversation?.id : nil
                    conversation = (live ?? pane.agyConversationID ?? fallback).map { SavedAgentConversation(agent: .agy, id: $0) }
                case nil:
                    if let pending = pane.resumeConversation {
                        if pane.hasLaunched && pane.terminal.isRunning && pane.terminal.isForegroundShell {
                            pane.resumeConversation = nil
                            conversation = nil
                        } else {
                            conversation = pending
                        }
                    } else {
                        conversation = nil
                    }
                }
            } else {
                conversation = nil
            }
            return LocalTerminalPane(id: pane.id,
                directory: pane.terminal.workingDirectory ?? pane.savedDirectory ?? workingDirectory,
                agentConversation: conversation)
        }
        let state = LocalTerminalState(tabs: tabs, selectedTabID: selectedTabID, panes: savedPanes)
        guard state.isValid, record.localTerminalState != state else { return false }
        record.localTerminalState = state
        return true
    }

    func addPane(beside sourceID: UUID, direction: TerminalSplitDirection) -> WorkspacePane? {
        guard let source = panes[sourceID], let tab = tab(containing: sourceID) else { return nil }
        let pane = WorkspacePane(number: nextNumber, appearance: appearance)
        if connection == nil {
            pane.savedDirectory = source.terminal.workingDirectory ?? source.savedDirectory
        } else {
            pane.remoteSplitSourceID = source.id
        }
        guard tab.layout.split(sourceID, direction: direction, adding: pane.id, number: pane.number,
                           terminal: pane.terminal.view) else { return nil }
        nextNumber += 1
        panes[pane.id] = pane
        tab.paneIDs.insert(pane.id)
        return pane
    }

    func addTerminalTab() -> WorkspacePane {
        record.selectedChromeTabID = nil
        record.selectedChatableTabID = nil
        record.fileExplorerSelected = nil
        record.gitDiffSelected = nil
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
        record.selectedChromeTabID = nil
        record.selectedChatableTabID = nil
        record.fileExplorerSelected = nil
        record.gitDiffSelected = nil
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
        pane.cancelRemoteReconnect()
        let replacement = WorkspacePane(id: pane.id, number: pane.number, appearance: appearance,
                                        restartedAfterExit: restartedAfterExit)
        replacement.savedDirectory = connection == nil ? (pane.terminal.workingDirectory ?? pane.savedDirectory) : pane.savedDirectory
        replacement.remoteSplitSourceID = pane.remoteSplitSourceID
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
        let components = [pane.program.flatMap { SessionAgent(application: $0.application) == .agy ? SessionAgent.agy.title : nil },
                          project?.name, title]
        return components.compactMap { $0 }.joined(separator: " · ")
    }

    func sidebarAgentTitle(for pane: WorkspacePane) -> String {
        let conversation = pane.conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let conversation, !conversation.isEmpty {
            if let projectName = project?.name, !projectName.isEmpty {
                return "\(projectName) · \(conversation)"
            }
            return conversation
        }
        if let projectName = project?.name, !projectName.isEmpty {
            return Self.isGenericSessionTitle(record.title) ? projectName : "\(projectName) · \(record.title)"
        }
        return record.displayTitle
    }

    func sidebarAgentTitle(for tab: ChatableTabState) -> String {
        let trimmed = tab.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            if let projectName = project?.name, !projectName.isEmpty {
                return "\(projectName) · \(trimmed)"
            }
            return trimmed
        }
        if let projectName = project?.name, !projectName.isEmpty {
            return projectName
        }
        return tab.tabTitle
    }

    private static func isGenericSessionTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "Terminal" || trimmed == "Isolated Terminal" { return true }
        for prefix in ["Terminal ", "Isolated Terminal "] where trimmed.hasPrefix(prefix) {
            let suffix = trimmed.dropFirst(prefix.count)
            if !suffix.isEmpty, suffix.allSatisfy(\.isNumber) { return true }
        }
        return false
    }
}

extension TerminalSplitView {
    func restore(_ snapshot: TerminalLayoutSnapshot, panes: [UUID: WorkspacePane], active: UUID,
                 fractions: [Double]? = nil) {
        restore(snapshot, active: active, fractions: fractions) { id in
            panes[id].map { ($0.number, $0.terminal.view) }
        }
    }
}
