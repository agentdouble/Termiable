import AppKit
import Darwin
import TerminalCore
import ChromiumBrowser

final class WorkspaceController: NSSplitViewController {
    let rail = WorkspaceRail()
    let sidebar = ProjectSidebar()
    let detail: WorkspaceDetail
    var sidebarSplitItem: NSSplitViewItem? { splitViewItem(for: sidebar) }
    /// Sidebar toggle and New, fixed after the traffic lights above both panes.
    let header = WorkspaceHeader()
    private var headerLeading: NSLayoutConstraint?
    private var headerCenterY: NSLayoutConstraint?
    private var sidebarCollapse: NSKeyValueObservation?
    let store: WorkspaceStore
    let codexTitles = CodexConversationStore()
    let agyTitles = AgyConversationStore()
    let claudeIdentity = ClaudeProcessIdentity()
    let codexTitleQueue = DispatchQueue(label: "Termia.CodexTitles", qos: .utility)
    let worktreeQueue = DispatchQueue(label: "Mimpli.Worktrees", qos: .userInitiated)
    var preparingWorktrees: Set<UUID> = []
    let settings: TermiaSettings
    var document = WorkspaceDocument()
    private(set) var sessionIndex = WorkspaceSessionIndex()
    var runs: [UUID: WorkspaceSession] = [:]
    private(set) var canSave = true
    private(set) var isShuttingDown = false
    private(set) var activeTab: WorkspaceTab?
    private(set) var activeConnectionID: UUID?
    /// Explicit machine override chosen inside Chat (via `@machine` or the Chat machine selector).
    /// When `nil`, Chat follows the currently connected/selected machine (`activeConnectionID`).
    var chatMachineOverride: UUID??
    private enum MachineSelection { case space(UUID), project(UUID), session(UUID) }
    private var lastSelectionByMachine: [UUID?: MachineSelection] = [:]
    enum Composer { case newProject, existingFolder, newSpace }
    var composer: Composer?
    var composerConnection: SSHConnection?
    var remoteFolderPicker: RemoteFolderPicker?
    let remoteQueue = DispatchQueue(label: "Mimpli.SSH", qos: .userInitiated)
    var remoteReconnectPolicy = RemoteReconnectPolicy()
    lazy var remotePrepareCoalescer = RemotePrepareCoalescer()
    var remoteReconnectMonitor: RemoteReconnectMonitor?
    var launchRemoteTerminal: (WorkspacePane, SSHConnection, String) throws -> Void = { pane, connection, directory in
        try pane.terminal.launch(
            shell: "/usr/bin/ssh",
            directory: NSHomeDirectory(),
            arguments: connection.arguments(interactive: true)
                + [RemoteExecution.terminalCommand(directory: directory, paneID: pane.id)]
        )
    }
    var endingRemotePanes: Set<UUID> = []
    let archiveQueue = DispatchQueue(label: "Mimpli.WorktreeArchives", qos: .utility)
    var archiveOperations = 0
    var chromeViews: [UUID: ChromiumPageView] = [:]
    var chromeCheckpoint: DispatchWorkItem?
    var chatableViews: [UUID: ChatableView] = [:]
    var chatableIdleSince: [UUID: Date] = [:]
    var fileExplorers: [UUID: FileExplorerView] = [:]
    var explorerCheckpoint: DispatchWorkItem?
    var gitDiffs: [UUID: GitDiffView] = [:]
    var gitDiffCheckpoint: DispatchWorkItem?
    var dockCheckpoint: DispatchWorkItem?
    let kanbanStore: KanbanStore
    let kanbanWatcher = KanbanWatcher()
    var kanbanDocument = KanbanBoardDocument()
    var kanbanLastRawData: Data?
    var kanbanRetryWork: DispatchWorkItem?
    var remoteKanbanBridge = RemoteKanbanBridge.shared
    var kanbanTarget: KanbanMachineTarget = .local
    var remoteKanbanDocument = KanbanBoardDocument()
    var remoteKanbanProjects: [RemoteKanbanProject] = []
    var remoteKanbanFingerprint: String?
    var remoteKanbanPollTimer: Timer?
    var remoteKanbanGeneration = 0
    var remoteKanbanInFlight = false
    var remoteKanbanPendingPoll = false
    var kanbanViewVisible = false
    var sfPollTimer: Timer?
    var sfViewVisible = false
    var openFolderInFinder: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var openExternalURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    init(settings: TermiaSettings, store: WorkspaceStore = WorkspaceStore(), kanbanStore: KanbanStore? = nil) {
        self.settings = settings
        self.store = store
        self.kanbanStore = kanbanStore ?? KanbanStore(url: KanbanStore.defaultURL(for: store))
        detail = WorkspaceDetail(settings: settings)
        super.init(nibName: nil, bundle: nil)
        // The custom split view needs its items before the controller sets it up.
        let split = SkySplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        splitView = split
        // Fixed left dock rail stays visible even when the project sidebar collapses.
        let railItem = NSSplitViewItem(viewController: rail)
        railItem.minimumThickness = WorkspaceRail.width
        railItem.maximumThickness = WorkspaceRail.width
        railItem.canCollapse = false
        railItem.holdingPriority = .required
        addSplitViewItem(railItem)
        let sidebarItem = NSSplitViewItem(viewController: sidebar)
        sidebarItem.minimumThickness = 190
        sidebarItem.maximumThickness = 380
        sidebarItem.preferredThicknessFraction = 0.24
        sidebarItem.canCollapse = true
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        addSplitViewItem(sidebarItem)
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 390
        addSplitViewItem(detailItem)
        sidebarItem.isCollapsed = settings.sidebarCollapsed
        settings.onProjectsRootChanged = { [weak self] in
            guard let self, composer == .newProject else { return }
            detail.updateHeading(self.settings.projectsRoot)
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        remoteReconnectMonitor?.stop()
    }

    var hasActiveSessions: Bool { runs.values.contains { $0.hasActiveShell } }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureHeader()
        configureWorktreeArchives()
        configureChromeTabs()
        configureKanban()
        configureChat()
        configureSoftwareFactory()
        startRemoteReconnectMonitoring()
        detail.terminalTabs.onFileExplorer = { [weak self] in self?.showFileExplorer() }
        detail.terminalTabs.onGitDiff = { [weak self] in self?.showGitDiff() }
        configureDock()

        detail.settingsPanel.connectionsView.read = { [weak self] in self?.document.connections ?? [] }
        detail.settingsPanel.connectionsView.onSave = { [weak self] connection in
            guard let self, canSave else { throw RemoteFailure("The workspace is read-only.") }
            var updated = document
            if let index = updated.connections.firstIndex(where: { $0.id == connection.id }) {
                guard !runs.values.contains(where: { $0.connection?.id == connection.id && $0.hasActiveShell }) else {
                    throw RemoteFailure("Disconnect this machine’s terminals before editing its connection.")
                }
                let previous = updated.connections[index]
                if previous.host != connection.host || previous.user != connection.user || previous.port != connection.port {
                    let referenced = document.spaces.contains { $0.connectionID == connection.id }
                        || document.projects.contains { $0.connectionID == connection.id }
                        || (document.sessions + document.projects.flatMap(\.sessions)).contains { $0.connectionID == connection.id }
                        || document.archivedWorktrees.contains { $0.connectionID == connection.id }
                    guard !referenced else { throw RemoteFailure("Add another connection to use a different machine for existing projects.") }
                }
                updated.connections[index] = connection
            } else { updated.connections.append(connection) }
            try store.save(updated)
            document = updated
            for run in Array(runs.values) where run.connection?.id == connection.id { discardSession(run.record) }
            syncKanbanConnections()
            updateSidebar(selecting: sidebar.selection as AnyObject?)
        }
        detail.settingsPanel.connectionsView.onRemove = { [weak self] id in
            guard let self, canSave else { throw RemoteFailure("The workspace is read-only.") }
            guard !document.spaces.contains(where: { $0.connectionID == id }),
                  !document.projects.contains(where: { $0.connectionID == id }),
                  !(document.sessions + document.projects.flatMap(\.sessions)).contains(where: { $0.connectionID == id }),
                  !document.archivedWorktrees.contains(where: { $0.connectionID == id }) else {
                throw RemoteFailure("Remove this connection’s spaces, projects, sessions and archived worktrees before removing the connection.")
            }
            var updated = document
            updated.connections.removeAll { $0.id == id }
            try store.save(updated); document = updated
            syncKanbanConnections()
            updateSidebar(selecting: sidebar.selection as AnyObject?)
        }

        sidebar.onAddProject = { [weak self] space, connection in self?.addProject(in: space, on: connection) }
        sidebar.onAttachProject = { [weak self] space, connection in self?.attachProject(in: space, on: connection) }
        sidebar.onNewSpace = { [weak self] connection in self?.newSpace(on: connection) }
        sidebar.onNewTerminal = { [weak self] in self?.newTerminal() }
        sidebar.onRemoveProject = { [weak self] project in self?.confirmProjectRemoval(project) }
        sidebar.onRemoveSpace = { [weak self] space in self?.confirmSpaceRemoval(space) }
        sidebar.onRenameProject = { [weak self] project in self?.renameProject(project) }
        sidebar.projectColorInfo = { [weak self] project in
            self?.kanbanProjectColorInfo(for: project) ?? (.cobalt, nil)
        }
        sidebar.onSelectProjectColor = { [weak self] project, color in
            self?.setKanbanProjectColor(color, for: project)
        }
        sidebar.onRenameSpace = { [weak self] space in self?.renameSpace(space) }
        sidebar.onToggleSpaceChat = { [weak self] space in self?.toggleSpaceChat(space) }
        sidebar.onArchiveProject = { [weak self] project in self?.setProjectArchived(project, archived: true) }
        sidebar.onShowArchivedProjects = { [weak self] in self?.showTab(.archivedProjects) }
        detail.archivedProjects.onRestore = { [weak self] project in self?.setProjectArchived(project, archived: false) }
        sidebar.onDrop = { [weak self] drop in self?.performDrop(drop) == true }
        sidebar.onNewSession = { [weak self] project in self?.newSession(in: project) }
        sidebar.onNewIsolatedSession = { [weak self] project in self?.newIsolatedSession(in: project) }
        sidebar.onRefreshRemoteSessions = { [weak self] project in self?.refreshRemoteSessions(project) }
        sidebar.isPreparingWorktree = { [weak self] project in self?.preparingWorktrees.contains(project.id) == true }
        sidebar.onDeleteSession = { [weak self] record in self?.deleteSession(record) }
        sidebar.onSelection = { [weak self] _ in
            guard let self else { return }
            if let current = machineSelection(for: sidebar.selection) {
                lastSelectionByMachine[activeConnectionID] = current
            }
            document.selectedSessionID = (sidebar.selection as? SessionRecord)?.id
            if canSave { try? store.save(document) }
            leaveTab(restoreSelection: false)
            composer = nil
            render(focus: true)
            if let record = sidebar.selection as? SessionRecord, let run = runs[record.id], let pane = run.focusedPane {
                reconnectPausedRemotePaneIfNeeded(pane, in: run)
            }
            refreshSidebarAgents()
        }
        sidebar.setPreferredAgentsHeight(settings.sidebarAgentsHeight)
        sidebar.onAgentsHeightChanged = { [weak self] height in
            self?.settings.sidebarAgentsHeight = height
        }
        sidebar.onSelectAgent = { [weak self] sessionID, paneID in
            self?.openAgentPane(sessionID: sessionID, paneID: paneID)
        }
        sidebar.onSettings = { [weak self] in self?.showSettings() }
        sidebar.onKanban = { [weak self] in self?.showKanban() }
        sidebar.onSoftwareFactory = { [weak self] in self?.showSoftwareFactory() }
        rail.onProjects = { [weak self] in self?.showProjects() }
        rail.onSelectMachine = { [weak self] connectionID in self?.selectMachine(connectionID) }
        rail.onNewSpaceForMachine = { [weak self] connection in self?.newSpace(on: connection) }
        rail.onAddProjectForMachine = { [weak self] connection in self?.addProject(in: nil, on: connection) }
        rail.onAttachProjectForMachine = { [weak self] connection in self?.attachProject(in: nil, on: connection) }
        rail.onChat = { [weak self] in self?.showChat() }
        rail.onKanban = { [weak self] in self?.showKanban() }
        rail.onSoftwareFactory = { [weak self] in self?.showSoftwareFactory() }
        rail.onShowArchivedProjects = { [weak self] in self?.showTab(.archivedProjects) }
        rail.onSettings = { [weak self] in self?.showSettings() }
        rail.onToggleAppearance = { [weak self] in self?.toggleInterfaceAppearance() }
        detail.terminalTabs.onNewTerminal = { [weak self] in self?.newTerminalTab() }
        detail.terminalTabs.onNewChatable = { [weak self] in self?.newChatableTab() }
        detail.terminalTabs.onNewChrome = { [weak self] in self?.newChromeTab() }
        detail.terminalTabs.onSelect = { [weak self] id in self?.selectTerminalTab(id) }
        detail.terminalTabs.onClose = { [weak self] id in self?.closeTerminalTab(id) }
        detail.terminalTabs.onOpenInFinder = { [weak self] id in
            guard let self, let run = selectedRun else { return }
            openInFinder(tabID: id, in: run)
        }
        detail.terminalTabs.onBrowser = { [weak self] in
            guard let self, let run = selectedRun, run.connection == nil, let pane = run.focusedPane else { return }
            showChrome(owner: pane.id, in: run)
        }
        sidebar.sessionActionLabel = { [weak self] record in self?.sessionActionLabel(record) }
        sidebar.onSessionAction = { [weak self] record in self?.performSessionAction(record) }
        sidebar.canOpenSessionInFinder = { [weak self] record in self?.isLocalSession(record) == true }
        sidebar.onOpenSessionInFinder = { [weak self] record in self?.openInFinder(session: record) }
        sidebar.onOpenProjectInFinder = { [weak self] project in self?.openInFinder(project: project) }
        sidebar.presentation = { [weak self] record in self?.presentation(for: record) }
    }

    func loadProjects() {
        do {
            document = try store.load()
            ChromiumEngine.shared.restore((document.sessions + document.projects.flatMap(\.sessions)).flatMap { $0.chromeTabs ?? [] })
            // Shells are opened afresh; saved agent metadata belongs to exited processes.
            var clearedAgents = false
            for record in document.sessions + document.projects.flatMap(\.sessions) {
                if record.clearAgentMetadata() { clearedAgents = true }
            }
            if clearedAgents { try store.save(document) }
            let records = document.activeSessions
            let initial = records.first { $0.id == document.selectedSessionID }.map { $0 as AnyObject }
                ?? document.activeProjects.first.map { $0 as AnyObject } ?? document.sessions.first
            updateSidebar(selecting: initial)
        } catch {
            canSave = false
            showError("Couldn’t open projects", error)
        }
        loadKanban()
        loadChat()
        render()
    }

    func stopAll() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        stopRemoteReconnectMonitoring()
        stopKanban()
        stopChat()
        stopAllChatableTurns()
        stopSoftwareFactory()
        explorerCheckpoint?.cancel(); explorerCheckpoint = nil
        for explorer in fileExplorers.values { explorer.checkpoint() }
        gitDiffCheckpoint?.cancel(); gitDiffCheckpoint = nil
        for gitDiff in gitDiffs.values { gitDiff.stopMonitoring() }
        chromeCheckpoint?.cancel(); chromeCheckpoint = nil
        dockCheckpoint?.cancel(); dockCheckpoint = nil
        document.selectedSessionID = (sidebar.selection as? SessionRecord)?.id ?? document.selectedSessionID
        for run in runs.values {
            if run.connection == nil {
                for pane in run.panes.values where pane.program?.application == "codex" && pane.codexThreadID == nil {
                    if let prefix = pane.codexThreadPrefix { pane.codexThreadID = codexTitles.thread(matching: prefix) }
                }
            }
            _ = run.saveRemoteLayout()
            _ = run.saveLocalState()
        }
        if canSave { try? store.save(document) }
        for run in runs.values {
            for pane in run.panes.values {
                pane.cancelIdentityProbe()
                pane.cancelRemoteReconnect()
                if pane.state.isActive { pane.terminal.stop() }
            }
        }
    }

    private func configureHeader() {
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header, positioned: .above, relativeTo: splitView)
        let leading = header.leadingAnchor.constraint(equalTo: view.leadingAnchor,
                                                      constant: SidebarLayout.gutter - SidebarLayout.symbolInset)
        let centerY = header.centerYAnchor.constraint(equalTo: view.topAnchor, constant: WorkspaceHeader.bandHeight / 2)
        headerLeading = leading
        headerCenterY = centerY
        NSLayoutConstraint.activate([leading, centerY])
        header.sidebarToggle.target = self
        header.sidebarToggle.action = #selector(toggleSidebar(_:))
        // Also follows a collapse made by dragging the divider, and keeps the choice per channel.
        sidebarCollapse = sidebarSplitItem?.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] item, _ in
            guard let self else { return }
            header.update(sidebarCollapsed: item.isCollapsed)
            detail.setSidebarCollapsed(item.isCollapsed)
            updateHeaderPlacement()
            if settings.sidebarCollapsed != item.isCollapsed { settings.sidebarCollapsed = item.isCollapsed }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateHeaderPlacement()
    }

    private func updateHeaderPlacement() {
        let placement = WorkspaceHeader.placement(in: view)
        if abs((headerLeading?.constant ?? 0) - placement.leading) > 0.5 { headerLeading?.constant = placement.leading }
        if abs((headerCenterY?.constant ?? 0) - placement.centerFromTop) > 0.5 {
            headerCenterY?.constant = placement.centerFromTop
        }
        let collapsed = sidebarSplitItem?.isCollapsed == true
        let detailOriginX = detail.view.convert(detail.view.bounds, to: view).minX
        if collapsed {
            header.updateBadgeMaxWidth(140)
            let headerWidth = max(WorkspaceHeader.buttonHeight, header.fittingSize.width)
            let inset = max(0, placement.leading + headerWidth + 10 - detailOriginX)
            detail.setHeaderInset(inset)
        } else {
            let minEdge = placement.leading + WorkspaceHeader.buttonHeight + 14
            if detailOriginX > minEdge {
                header.updateBadgeMaxWidth(detailOriginX - minEdge)
            }
            detail.setHeaderInset(0)
        }
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        dividerIndex == 0 ? .zero : proposedEffectiveRect
    }

    override func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        dividerIndex == 1 && sidebarSplitItem?.isCollapsed == true
    }

    override func toggleSidebar(_ sender: Any?) {
        guard let item = sidebarSplitItem else { return }
        item.isCollapsed.toggle()
    }

    private func machineSelection(for object: Any?) -> MachineSelection? {
        switch object {
        case let space as WorkspaceSpace: return .space(space.id)
        case let project as WorkspaceProject: return .project(project.id)
        case let session as SessionRecord: return .session(session.id)
        default: return nil
        }
    }

    private func resolve(_ selection: MachineSelection, in connectionID: UUID?) -> AnyObject? {
        switch selection {
        case .space(let id):
            guard let space = document.space(withID: id),
                  effectiveConnectionID(space.connectionID) == connectionID else { return nil }
            return space
        case .project(let id):
            guard let project = document.activeProjects.first(where: { $0.id == id }),
                  effectiveConnectionID(project.connectionID) == connectionID else { return nil }
            return project
        case .session(let id):
            guard let record = document.activeSessions.first(where: { $0.id == id }),
                  self.connectionID(for: record) == connectionID else { return nil }
            return record
        }
    }

    var activeConnection: SSHConnection? {
        activeConnectionID.flatMap { document.connection(withID: $0) }
    }

    func effectiveConnectionID(_ raw: UUID?) -> UUID? {
        raw.flatMap { id in document.connections.contains(where: { $0.id == id }) ? id : nil }
    }

    func connectionID(for item: AnyObject?) -> UUID? {
        switch item {
        case let machine as WorkspaceMachine:
            return effectiveConnectionID(machine.id)
        case let space as WorkspaceSpace:
            return effectiveConnectionID(space.connectionID)
        case let project as WorkspaceProject:
            return effectiveConnectionID(project.connectionID)
        case let record as SessionRecord:
            if let project = sessionIndex[record.id]?.project {
                return effectiveConnectionID(project.connectionID)
            }
            return effectiveConnectionID(record.connectionID)
        default:
            return nil
        }
    }

    func selectSessionRecord(_ record: SessionRecord, expanding project: WorkspaceProject?) {
        if connectionID(for: record) != activeConnectionID {
            updateSidebar(selecting: record, expanding: project)
        } else {
            sidebar.select(record, expanding: project)
            if let current = machineSelection(for: sidebar.selection) {
                lastSelectionByMachine[activeConnectionID] = current
            }
        }
    }

    private func defaultSelection(for connectionID: UUID?) -> AnyObject? {
        if let saved = lastSelectionByMachine[connectionID], let resolved = resolve(saved, in: connectionID) {
            return resolved
        }
        let scopedProjects = document.activeProjects.filter { effectiveConnectionID($0.connectionID) == connectionID }
        if let firstProjectSession = scopedProjects.flatMap(\.sessions).first {
            return firstProjectSession
        }
        if let firstRootSession = document.sessions.first(where: { effectiveConnectionID($0.connectionID) == connectionID }) {
            return firstRootSession
        }
        if let firstProject = scopedProjects.first {
            return firstProject
        }
        if let firstSpace = document.spaces.first(where: { effectiveConnectionID($0.connectionID) == connectionID }) {
            return firstSpace
        }
        return nil
    }

    func selectMachine(_ connectionID: UUID?) {
        guard view.window?.attachedSheet == nil else { return }
        let targetConnectionID = effectiveConnectionID(connectionID)
        if let current = machineSelection(for: sidebar.selection) {
            lastSelectionByMachine[activeConnectionID] = current
        }
        if activeConnectionID == targetConnectionID, activeTab == nil, composer == nil {
            render(focus: true)
            return
        }
        activeConnectionID = targetConnectionID
        chatMachineOverride = nil
        leaveTab(restoreSelection: false)
        composer = nil
        let target = defaultSelection(for: targetConnectionID)
        document.selectedSessionID = (target as? SessionRecord)?.id
        if canSave { try? store.save(document) }
        updateSidebar(selecting: target)
        render(focus: true)
        if let record = sidebar.selection as? SessionRecord, let run = runs[record.id], let pane = run.focusedPane {
            reconnectPausedRemotePaneIfNeeded(pane, in: run)
        }
    }

    func updateSidebar(selecting item: AnyObject?, expanding project: WorkspaceProject? = nil) {
        sessionIndex = WorkspaceSessionIndex(projects: document.projects, sessions: document.sessions,
                                             spaces: document.spaces, connections: document.connections)
        if let item {
            activeConnectionID = connectionID(for: item)
        } else {
            activeConnectionID = effectiveConnectionID(activeConnectionID)
        }
        rail.updateMachines(document.connections, activeConnectionID: activeConnectionID)
        let activeConnection = activeConnectionID.flatMap { document.connection(withID: $0) }
        let headerAccent = activeConnectionID.map { WorkspaceMachineAccent.color(for: $0, in: document.connections) } ?? WorkspaceTheme.spark
        header.update(machine: activeConnection, accentColor: headerAccent)
        updateHeaderPlacement()
        sidebar.update(document, activeConnectionID: activeConnectionID, selecting: item, expanding: project)
        if let current = machineSelection(for: sidebar.selection) {
            lastSelectionByMachine[activeConnectionID] = current
        }
        if activeTab == .archivedProjects { detail.archivedProjects.update(document) }
        refreshSidebarAgents()
        refreshKanbanUI()
        refreshChatContext()
    }

    func sidebarAgentItems() -> [SidebarAgentItem] {
        var items: [SidebarAgentItem] = []
        let activeSessionID: UUID? = (activeTab == nil && composer == nil)
            ? (sidebar.selection as? SessionRecord)?.id
            : nil
        for run in runs.values where run.project?.archivedAt == nil {
            let isActiveSession = activeSessionID == run.record.id
            let activeTargetID: UUID?
            if isActiveSession {
                if let chatableID = selectedChatableTabID(run) {
                    activeTargetID = chatableID
                } else if selectedGitDiffID(run) == nil, selectedExplorerID(run) == nil, run.record.selectedChromeTabID == nil {
                    activeTargetID = run.focusedPane?.id
                } else {
                    activeTargetID = nil
                }
            } else {
                activeTargetID = nil
            }

            let paneCount = run.panes.count
            for pane in run.panes.values where pane.state == .running {
                guard let program = pane.program,
                      let agent = SessionAgent(application: program.application) else { continue }
                let needsApproval = run.record.chromeTabs?.contains(where: {
                    $0.ownerID == pane.id && ChromiumEngine.shared.needsAttention($0.id)
                }) == true
                let state = SidebarAgentState(programState: program.state, needsApproval: needsApproval)
                let changedAt: Date
                if let existing = pane.programStateChangedAt {
                    changedAt = existing
                } else {
                    let now = Date()
                    pane.programStateChangedAt = now
                    changedAt = now
                }
                let subtitle = paneCount > 1 ? "Pane \(pane.number)" : nil
                items.append(SidebarAgentItem(
                    id: pane.id,
                    sessionID: run.record.id,
                    agent: agent,
                    title: run.sidebarAgentTitle(for: pane),
                    subtitle: subtitle,
                    machineName: run.connection?.name,
                    connectionID: run.connection?.id,
                    state: state,
                    stateChangedAt: changedAt,
                    isSelected: isActiveSession && activeTargetID == pane.id
                ))
            }

            for tab in run.record.chatableTabs ?? [] {
                let chatView = chatableViews[tab.id]
                let programState = chatView?.agentState ?? .idle
                let state = SidebarAgentState(programState: programState)
                let changedAt: Date
                if let chatView {
                    changedAt = chatView.agentStateChangedAt
                } else if let existing = chatableIdleSince[tab.id] {
                    changedAt = existing
                } else {
                    let now = Date()
                    chatableIdleSince[tab.id] = now
                    changedAt = now
                }
                items.append(SidebarAgentItem(
                    id: tab.id,
                    sessionID: run.record.id,
                    agent: tab.agent,
                    title: run.sidebarAgentTitle(for: tab),
                    subtitle: "Chatable",
                    machineName: run.connection?.name,
                    connectionID: run.connection?.id,
                    state: state,
                    stateChangedAt: changedAt,
                    isSelected: isActiveSession && activeTargetID == tab.id
                ))
            }
        }
        return items
    }

    func refreshSidebarAgents() {
        sidebar.updateAgents(sidebarAgentItems())
    }

    private func agentNavigation(visibleOnly: Bool = false) -> AgentNavigation {
        AgentNavigation(sessions: runs.values.filter { $0.project?.archivedAt == nil }, index: sessionIndex,
                        visibleSessionIDs: visibleOnly ? sidebar.visibleSessionIDs : nil)
    }

    func showAgent(number: Int) {
        guard let target = agentNavigation(visibleOnly: true)[number] else { return }
        openAgentPane(sessionID: target.session.record.id, paneID: target.pane.id)
    }

    func openAgentPane(sessionID: UUID, paneID: UUID) {
        guard view.window?.attachedSheet == nil, let run = runs[sessionID],
              run.project?.archivedAt == nil else { return }
        if run.record.chatableTabs?.contains(where: { $0.id == paneID }) == true {
            _ = selectChatableTab(paneID)
            return
        }
        guard run.panes[paneID] != nil else { return }
        leaveTab(restoreSelection: false)
        composer = nil
        selectSessionRecord(run.record, expanding: run.project)
        if let tab = run.tab(containing: paneID) {
            run.selectTab(tab.id)
            run.record.dockLayout?.select(tab.id)
        }
        render()
        run.layout.focus(paneID)
        if let pane = run.panes[paneID] {
            reconnectPausedRemotePaneIfNeeded(pane, in: run)
        }
        refreshSidebarAgents()
    }

    func showSettings() {
        showTab(.settings)
    }

    func toggleInterfaceAppearance() {
        let current = InterfaceColorScheme(appearance: NSApp?.effectiveAppearance)
        let next: InterfaceAppearance = current == .day ? .night : .day
        settings.setInterfaceAppearance(next)
        rail.updateAppearanceButton(isNight: next == .night)
        detail.settingsPanel.updateAppearanceChoice()
    }

    func showSoftwareFactorySettings(projectName: String? = nil) {
        detail.settingsPanel.updateSoftwareFactoryMachines(document.connections, selected: kanbanTarget)
        showTab(.settings)
        detail.settingsPanel.showSoftwareFactory(projectName: projectName)
    }

    func showTab(_ tab: WorkspaceTab) {
        guard activeTab != tab, view.window?.attachedSheet == nil else { return }
        if let activeTab { detail.hideTab(activeTab) }
        activeTab = tab
        composer = nil
        rail.setActiveTab(tab)
        sidebar.selectTab(tab)
        detail.showTab(tab)
        if tab == .archivedProjects { detail.archivedProjects.update(document) }
        refreshSidebarAgents()
        reconcileRemoteKanbanPolling()
        reconcileSoftwareFactoryPolling()
    }

    func showProjects() {
        selectMachine(nil)
    }

    func cancelShortcutRecording() {
        if activeTab == .settings { detail.cancelShortcutRecording() }
    }

    func leaveTab(restoreSelection: Bool = true) {
        guard let activeTab else { return }
        self.activeTab = nil
        rail.setActiveTab(nil)
        sidebar.leaveTab(restoreSelection: restoreSelection)
        detail.hideTab(activeTab)
        refreshSidebarAgents()
        reconcileRemoteKanbanPolling()
        reconcileSoftwareFactoryPolling()
    }

    func refresh(_ record: SessionRecord, focus: Bool = false) {
        if let run = runs[record.id] {
            let metadataChanged = run.refreshAgentMetadata()
            persistTerminalState(run, metadataChanged: metadataChanged)
        }
        sidebar.refresh(record)
        refreshSidebarAgents()
        if isSelected(record) { render(focus: focus) }
    }

    func persistTerminalState(_ run: WorkspaceSession, metadataChanged: Bool = false,
                              inspectForeground: Bool = true) {
        guard canSave else { return }
        let changed = run.connection == nil ? run.saveLocalState(inspectForeground: inspectForeground) : run.saveRemoteLayout()
        guard changed || metadataChanged else { return }
        do { try store.save(document); publishRemoteSession(run) }
        catch { showError("Couldn’t save terminals", error) }
    }

    func isSelected(_ record: SessionRecord) -> Bool {
        (sidebar.selection as? SessionRecord)?.id == record.id
    }

    func project(containing record: SessionRecord) -> WorkspaceProject? {
        sessionIndex[record.id]?.project
    }

    private func presentation(for record: SessionRecord) -> SessionPresentation? {
        if record.chromeTabs?.contains(where: { ChromiumEngine.shared.needsAttention($0.id) }) == true {
            return .init(label: "Action de l’agent à valider", symbol: "exclamationmark.circle.fill", color: WorkspaceTheme.attention)
        }
        guard let run = runs[record.id], let program = displayedProgram(in: run) else { return nil }
        let name = agentName(program.application)
        switch program.state {
        case .working:
            return .init(label: "\(name) is working", symbol: "", color: WorkspaceTheme.accent, animates: true)
        case .blocked:
            return .init(label: "\(name) is waiting for input", symbol: "questionmark", color: WorkspaceTheme.attention)
        case .error:
            return .init(label: "\(name) encountered an error", symbol: "exclamationmark.triangle.fill", color: WorkspaceTheme.attention)
        case .done:
            return .init(label: "\(name) finished the response", symbol: "questionmark", color: WorkspaceTheme.attention)
        default:
            return nil
        }
    }

    private func displayedProgram(in run: WorkspaceSession) -> TerminalProgramStatus? {
        var displayed: TerminalProgramStatus?
        var highest = 0
        var earliest = Int.max
        for pane in run.panes.values where pane.state == .running {
            guard let program = pane.program else { continue }
            let priority: Int
            switch program.state {
            case .blocked, .error: priority = 3
            case .working: priority = 2
            case .done: priority = 1
            default: continue
            }
            if priority > highest || (priority == highest && pane.number < earliest) {
                displayed = program
                highest = priority
                earliest = pane.number
            }
        }
        for (offset, tab) in (run.record.chatableTabs ?? []).enumerated() {
            guard let program = chatableViews[tab.id]?.programStatus else { continue }
            let priority: Int
            switch program.state {
            case .blocked, .error: priority = 3
            case .working: priority = 2
            case .done: priority = 1
            default: continue
            }
            let order = 10_000 + offset
            if priority > highest || (priority == highest && order < earliest) {
                displayed = program
                highest = priority
                earliest = order
            }
        }
        return displayed
    }

    private func agentName(_ application: String) -> String {
        let agent = SessionAgent(application: application)
        return agent == .claude ? "Claude Code" : agent?.title ?? application
    }

    func render(focus: Bool = false) {
        guard composer == nil, activeTab == nil else { return }
        if let record = sidebar.selection as? SessionRecord, let location = sessionIndex[record.id] {
            guard let run = runs[record.id] else {
                openShell(record, in: location.project)
                return
            }
            showDock(in: run, focus: focus)
            if selectedExplorerID(run) == nil, selectedGitDiffID(run) == nil, selectedChatableTabID(run) == nil, run.record.selectedChromeTabID == nil, let pane = run.focusedPane, pane.state == .saved { launch(pane, in: run) }
        } else if let project = sidebar.selection as? WorkspaceProject {
            detail.show(placeholder: project.sessions.isEmpty ? "No sessions yet" : "Select a session",
                        button: "New Session", perform: { [weak self] in self?.newSession(in: project) })
        } else if let machine = sidebar.selection as? WorkspaceMachine {
            detail.show(title: machine.connection.projectsRoot,
                        placeholder: machine.name, button: "New Space",
                        perform: { [weak self] in self?.newSpace(on: machine.connection) },
                        secondaryButton: "New Project",
                        secondaryPerform: { [weak self] in self?.addProject(in: nil, on: machine.connection) })
        } else if let space = sidebar.selection as? WorkspaceSpace {
            let machineTitle = document.connection(withID: space.connectionID)?.name ?? ""
            detail.show(title: machineTitle, placeholder: space.name, button: "New Project",
                        perform: { [weak self] in self?.addProject(in: space) },
                        secondaryButton: "Existing Folder…",
                        secondaryPerform: { [weak self] in self?.attachProject(in: space) })
        } else if let connection = activeConnectionID.flatMap({ document.connection(withID: $0) }) {
            detail.show(title: connection.projectsRoot,
                        placeholder: connection.name, button: "New Space",
                        perform: { [weak self] in self?.newSpace(on: connection) },
                        secondaryButton: "New Project",
                        secondaryPerform: { [weak self] in self?.addProject(in: nil, on: connection) })
        } else {
            detail.show(placeholder: canSave ? "" : "Projects unavailable",
                        button: canSave ? "New Project" : nil, perform: { [weak self] in self?.addProject() },
                        secondaryButton: canSave ? "Existing Folder…" : nil,
                        secondaryPerform: { [weak self] in self?.attachProject(in: nil) })
        }
    }

    func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        if let window = view.window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    /// Shared UI refresh for successful native control operations.
    func controlRefresh(selecting item: AnyObject?, expanding project: WorkspaceProject? = nil) {
        leaveTab(restoreSelection: false)
        composer = nil
        updateSidebar(selecting: item, expanding: project)
        render(focus: false)
    }

    var controlView: String {
        if let activeTab { return activeTab.rawValue }
        return composer == nil ? "projects" : "composer"
    }
}
