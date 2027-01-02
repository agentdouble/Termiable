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
    static let minimumDetailWidth: CGFloat = 390
    let sidebarHandle = SidebarResizeHandle()
    /// The width chosen by the user; the window may only borrow from it while it is too narrow.
    private(set) lazy var sidebarWidth = sidebar.view.widthAnchor.constraint(equalToConstant: SidebarLayout.defaultWidth)
    let store: WorkspaceStore
    let ctoStore: CTOStateStore
    var ctoLocalDirectoryExists: (String) -> Bool = CTOWorkspace.defaultLocalDirectoryExists
    let codexTitles = CodexConversationStore()
    let agyTitles = AgyConversationStore()
    let claudeIdentity = ClaudeProcessIdentity()
    let codexTitleQueue = DispatchQueue(label: "Termia.CodexTitles", qos: .utility)
    let worktreeQueue = DispatchQueue(label: "Mimpli.Worktrees", qos: .userInitiated)
    var preparingWorktrees: Set<UUID> = []
    let settings: TermiaSettings
    let ctoNotifications: CTONotificationManager
    var document = WorkspaceDocument()
    private(set) var sessionIndex = WorkspaceSessionIndex()
    var runs: [UUID: WorkspaceSession] = [:]
    private(set) var canSave = true
    private(set) var isShuttingDown = false
    private(set) var activeTab: WorkspaceTab?
    private(set) var activeConnectionID: UUID?
    private enum MachineSelection { case space(UUID), project(UUID), session(UUID) }
    private var lastSelectionByMachine: [UUID?: MachineSelection] = [:]
    enum Composer { case newProject, existingFolder, newSpace }
    var composer: Composer?
    /// The CTO that receives projects from the sidebar while another tab is on screen.
    var lastCTOTabID: UUID?
    var composerConnection: SSHConnection?
    var remoteFolderPicker: RemoteFolderPicker?
    var quickNewProjectSheet: QuickNewProjectSheet?
    var connectionEditor: SSHConnectionEditor?
    var pendingConnectionRemovalObserver: NSObjectProtocol?
    let remoteQueue = DispatchQueue(label: "Mimpli.SSH", qos: .userInitiated)
    var remoteReconnectPolicy = RemoteReconnectPolicy()
    lazy var remotePrepareCoalescer = RemotePrepareCoalescer()
    var remoteReconnectMonitor: RemoteReconnectMonitor?
    var launchRemoteTerminal: (WorkspacePane, SSHConnection, String) throws -> Void = { pane, connection, directory in
        try pane.terminal.launch(
            shell: "/usr/bin/ssh",
            directory: NSHomeDirectory(),
            arguments: connection.arguments(interactive: true)
                + [RemoteExecution.terminalCommand(for: connection, directory: directory, paneID: pane.id)]
        )
    }
    var publishRemoteSessionHandler: (SSHConnection, UUID, Data) throws -> Void = { connection, id, data in
        try RemoteSessionCatalog.publish(connection, id: id, data: data)
    }
    var terminateRemoteSessionHandler: (SSHConnection, [UUID], UUID) throws -> Void = { connection, paneIDs, sessionID in
        try RemoteExecution.terminate(connection, panes: paneIDs)
        try RemoteSessionCatalog.remove(connection, id: sessionID)
    }
    var endingRemotePanes: Set<UUID> = []
    let archiveQueue = DispatchQueue(label: "Mimpli.WorktreeArchives", qos: .utility)
    var archiveOperations = 0
    let dockPanesState = SessionPanesWorkspaceState()
    var openFolderInFinder: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var openExternalURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Test hook overriding destructive confirmation sheets for session/tab closing.
    var confirmClosePrompt: ((_ title: String, _ message: String, _ confirmTitle: String, _ onConfirm: @escaping () -> Void) -> Void)?
    var ctoWorkerStateChangedAt: [UUID: (state: SidebarAgentState, date: Date)] = [:]
    /// Test hook overriding direct Peekaboo execution for `mimpli_cto_peekaboo`.
    var ctoPeekabooRunner: @Sendable ([String], CTOScreenAccessMode, String) throws -> CTOPeekabooExecution = { args, mode, directory in
        try CTOPeekabooBridge.run(args: args, mode: mode, workingDirectory: directory)
    }
    /// Remote TTS synthesizer used by `mimpli_cto_tts` (overridable in unit tests).
    var ctoRemoteTTSSynthesizer: @Sendable (String, CTOVoicePreferences) async throws -> CTOSynthesizedAudio = { text, preferences in
        try await CTORemoteTTSService.shared.synthesize(text: text, preferences: preferences)
    }
    /// Strategic notes kept by CTO. Set by the running app only, so that tests never reach the real Obsidian vault.
    var ctoStrategyMemory: CTOStrategyMemory?
    /// Kanban board of Factory Studio. Set by the running app only, so that tests never create real tickets.
    var ctoFactoryStudio: CTOFactoryStudioClient?
    /// Test hooks for `mimpli_cto_project_*` search, GitHub clone, and remote SSH folder helpers.
    var ctoProjectSearchRootsProvider: (() -> [String])?
    var ctoGitHubSearchRunner: (@Sendable (_ query: String, _ limit: Int) throws -> [CTOGitHubRepoCandidate])?
    var ctoGitHubCloneRunner: (@Sendable (_ spec: CTOGitHubRepoSpec, _ destination: URL) throws -> Void)?
    var ctoRemoteFolderResolver: @Sendable (_ connection: SSHConnection, _ path: String) throws -> String = { connection, path in
        try RemoteExecution.folders(connection, at: path).path
    }
    var ctoRemoteFolderCreator: @Sendable (_ connection: SSHConnection, _ name: String) throws -> String = { connection, name in
        try RemoteExecution.createFolder(connection, name: name)
    }

    init(
        settings: TermiaSettings,
        store: WorkspaceStore = WorkspaceStore(),
        ctoStore: CTOStateStore? = nil,
        ctoNotifications: CTONotificationManager? = nil
    ) {
        self.settings = settings
        self.store = store
        self.ctoStore = ctoStore ?? CTOStateStore(workspaceStore: store)
        let manager = ctoNotifications ?? CTONotificationManager(preferencesProvider: { settings.ctoNotificationPreferences })
        self.ctoNotifications = manager
        detail = WorkspaceDetail(settings: settings, notifications: manager)
        super.init(nibName: nil, bundle: nil)
        manager.onOpenNotificationTarget = { [weak self] tabID, workerID in
            self?.handleCTONotificationClick(tabID: tabID, workerID: workerID)
        }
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
        sidebarItem.minimumThickness = SidebarLayout.minimumWidth
        sidebarItem.maximumThickness = SidebarLayout.maximumWidth
        sidebarItem.canCollapse = true
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        addSplitViewItem(sidebarItem)
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = Self.minimumDetailWidth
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
        if let pendingConnectionRemovalObserver {
            NotificationCenter.default.removeObserver(pendingConnectionRemovalObserver)
        }
    }

    var hasActiveSessions: Bool { runs.values.contains { $0.hasActiveShell } }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureHeader()
        configureSidebarWidth()
        configureWorktreeArchives()
        configureChromeTabs()
        startRemoteReconnectMonitoring()
        detail.terminalTabs.onFileExplorer = { [weak self] in self?.showFileExplorer() }
        detail.terminalTabs.onGitDiff = { [weak self] in self?.showGitDiff() }
        configureDock()

        detail.settingsPanel.connectionsView.read = { [weak self] in self?.document.connections ?? [] }
        detail.settingsPanel.connectionsView.onSave = { [weak self] connection in
            guard let self else { throw RemoteFailure("L’espace de travail est en lecture seule.") }
            try self.saveConnection(connection)
        }
        detail.settingsPanel.connectionsView.onRemove = { [weak self] id in
            guard let self else { throw RemoteFailure("L’espace de travail est en lecture seule.") }
            try self.removeConnection(id: id)
        }
        detail.settingsPanel.connectionsView.describeRemoval = { [weak self] connection in
            self?.describeConnectionRemoval(connection)
                ?? "Aucun fichier ne sera supprimé sur la machine distante. Vos clés et votre configuration SSH ne seront pas modifiées."
        }
        detail.settingsPanel.mcpSettings.readContext = { [weak self] in
            guard let conversation = self?.document.cto?.conversation else {
                return MCPInspectionContext()
            }
            return MCPInspectionContext(
                ctoRuntime: conversation.agent,
                workerSettings: conversation.ctoWorkerSettings
            )
        }

        sidebar.onAddProject = { [weak self] space, connection in self?.addProject(in: space, on: connection) }
        sidebar.onAttachProject = { [weak self] space, connection in self?.attachProject(in: space, on: connection) }
        sidebar.onNewSpace = { [weak self] connection in self?.newSpace(on: connection) }
        sidebar.onNewTerminal = { [weak self] in self?.newTerminal() }
        sidebar.onCreateSession = { [weak self] in self?.newSession() }
        sidebar.shortcut = { [weak self] action in self?.settings.shortcut(for: action) }
        sidebar.onRemoveProject = { [weak self] project in self?.confirmProjectRemoval(project) }
        sidebar.onRemoveSpace = { [weak self] space in self?.confirmSpaceRemoval(space) }
        sidebar.onRenameProject = { [weak self] project in self?.renameProject(project) }
        sidebar.onRenameSpace = { [weak self] space in self?.renameSpace(space) }
        sidebar.onArchiveProject = { [weak self] project in self?.setProjectArchived(project, archived: true) }
        detail.archivedProjects.onRestore = { [weak self] project in self?.setProjectArchived(project, archived: false) }
        detail.archivedProjects.onRemove = { [weak self] project in self?.confirmProjectRemoval(project) }
        sidebar.onDrop = { [weak self] drop in self?.performDrop(drop) == true }
        sidebar.onNewSession = { [weak self] project in self?.newSession(in: project) }
        sidebar.onNewIsolatedSession = { [weak self] project in self?.newIsolatedSession(in: project) }
        sidebar.onRefreshRemoteSessions = { [weak self] project in self?.refreshRemoteSessions(project) }
        sidebar.isPreparingWorktree = { [weak self] project in self?.preparingWorktrees.contains(project.id) == true }
        sidebar.onDeleteSession = { [weak self] record in self?.confirmSessionDeletion(record) }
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
        sidebar.setAgentsCollapsed(settings.sidebarAgentsCollapsed)
        sidebar.onAgentsCollapsedChanged = { [weak self] collapsed in
            self?.settings.sidebarAgentsCollapsed = collapsed
        }
        sidebar.apply(settings.sidebarPreferences)
        rail.showsUsage = settings.sidebarPreferences.showsUsage
        settings.onSidebarPreferencesChanged = { [weak self] preferences in
            self?.sidebar.apply(preferences)
            self?.rail.showsUsage = preferences.showsUsage
        }
        settings.onCTOVoicePreferencesChanged = { preferences in
            CTOVoiceEngine.broadcastPreferences(preferences)
        }
        sidebar.onSelectAgent = { [weak self] sessionID, paneID in
            self?.openAgentPane(sessionID: sessionID, paneID: paneID)
        }
        sidebar.onSelectAgentItem = { [weak self] item in
            guard let self else { return }
            if let ctoTabID = item.ctoTabID {
                openCTOWorker(tabID: ctoTabID, workerID: item.id)
            } else {
                openAgentPane(sessionID: item.sessionID, paneID: item.id)
            }
        }
        rail.onProjects = { [weak self] in self?.showProjects() }
        rail.onSelectMachine = { [weak self] connectionID in self?.selectMachine(connectionID) }
        rail.onNewSpaceForMachine = { [weak self] connection in self?.newSpace(on: connection) }
        rail.onAddProjectForMachine = { [weak self] connection in self?.addProject(in: nil, on: connection) }
        rail.onAttachProjectForMachine = { [weak self] connection in self?.attachProject(in: nil, on: connection) }
        rail.onEditMachine = { [weak self] connection in self?.editConnectionFromRail(connection) }
        rail.onRemoveMachine = { [weak self] connection in self?.confirmConnectionRemoval(connection) }
        rail.onCTO = { [weak self] in self?.openCTO() }
        rail.onSettings = { [weak self] in self?.showSettings() }
        detail.settingsPanel.onShow = { [weak self] in self?.showTab(.settings) }
        detail.settingsPanel.onShowArchivedProjects = { [weak self] in self?.showTab(.archivedProjects) }
        detail.settingsPanel.navigation.onBack = { [weak self] in
            self?.leaveTab()
            self?.render(focus: true)
        }
        detail.terminalTabs.onNewTerminal = { [weak self] in self?.newTerminalTab() }
        detail.terminalTabs.onNewChatable = { [weak self] in self?.newChatableTab() }
        detail.terminalTabs.onNewCTO = { [weak self] in self?.newChatableTab(mode: .cto) }
        detail.terminalTabs.onNewChrome = { [weak self] in self?.newChromeTab() }
        detail.terminalTabs.onSelect = { [weak self] id in self?.selectTerminalTab(id) }
        detail.terminalTabs.onClose = { [weak self] id in self?.requestCloseTab(id) }
        detail.terminalTabs.onCloseOthers = { [weak self] anchor, candidates in
            self?.requestCloseTabs(candidates, keeping: anchor)
        }
        detail.terminalTabs.onCloseToRight = { [weak self] anchor, candidates in
            self?.requestCloseTabs(candidates, keeping: anchor)
        }
        detail.terminalTabs.canCloseBatch = { [weak self] candidates, anchor in
            guard let self, let run = selectedRun else { return false }
            return canCloseBatchTargets(candidates, keeping: anchor, in: run)
        }
        detail.terminalTabs.onOpenInFinder = { [weak self] id in
            guard let self, let run = selectedRun else { return }
            openInFinder(tabID: id, in: run)
        }
        sidebar.sessionActionLabel = { [weak self] record in self?.sessionActionLabel(record) }
        sidebar.onSessionAction = { [weak self] record in self?.performSessionAction(record) }
        sidebar.canOpenSessionInFinder = { [weak self] record in self?.isLocalSession(record) == true }
        sidebar.onOpenSessionInFinder = { [weak self] record in self?.openInFinder(session: record) }
        sidebar.onOpenProjectInFinder = { [weak self] project in self?.openInFinder(project: project) }
        configureCTOScope()
        configureCTOView()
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
            let ctoChanged = restorePersistedCTOState()
            if clearedAgents { try store.save(document) }
            else if ctoChanged { try? store.save(document) }
            let records = document.activeSessions
            let initial = records.first { $0.id == document.selectedSessionID }.map { $0 as AnyObject }
                ?? document.activeProjects.first.map { $0 as AnyObject } ?? document.sessions.first
            updateSidebar(selecting: initial)
            if document.cto != nil {
                _ = ctoChatView()
                refreshSidebarAgents()
            }
        } catch {
            canSave = false
            showError("Les projets n’ont pas pu être ouverts", error)
        }
        render()
    }

    func stopAll() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        stopRemoteReconnectMonitoring()
        stopAllChatableTurns()
        flushCTOStateOnShutdown()
        dockPanesState.flushAndStopMonitoring()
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
        // Last chance for the CTO and Chatable transcripts still being written.
        StateFileWriter.shared.flush()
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
        // Also follows a collapse made by dragging the handle, and keeps the choice per channel.
        sidebarCollapse = sidebarSplitItem?.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] item, _ in
            guard let self else { return }
            header.update(sidebarCollapsed: item.isCollapsed)
            sidebarHandle.isResizable = !item.isCollapsed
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
        if sidebarSplitItem?.isCollapsed == true {
            // The page then starts right after the fixed rail. Its own frame may still be the one it had
            // beside the open sidebar, which would leave no room for the toggle.
            let pageOrigin = WorkspaceRail.width + splitView.dividerThickness
            detail.setHeaderInset(max(0, placement.leading + WorkspaceHeader.buttonHeight + 10 - pageOrigin))
        } else {
            let detailOriginX = detail.view.convert(detail.view.bounds, to: view).minX
            let minEdge = placement.leading + WorkspaceHeader.buttonHeight + 14
            if detailOriginX > minEdge {
                header.updateBadgeMaxWidth(detailOriginX - minEdge)
            }
            detail.setHeaderInset(0)
        }
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        // The rail is fixed and `sidebarHandle` resizes the sidebar.
        .zero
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

    func clearMachineMemory(for connectionID: UUID) {
        lastSelectionByMachine.removeValue(forKey: connectionID)
        detail.cto.sidebar.removeCollapsedState(for: connectionID)
        var collapsedKeys = settings.ctoCollapsedMachineKeys
        if collapsedKeys.remove(CTOSidebarView.machineKey(for: connectionID)) != nil {
            settings.ctoCollapsedMachineKeys = collapsedKeys
        }
        if activeConnectionID == connectionID {
            activeConnectionID = nil
        }
    }

    func fallbackSelectionAfterMachineRemoval() -> AnyObject? {
        defaultSelection(for: nil)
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

    private func refreshHeader() {
        let connection = activeConnection
        let machine = activeTab == nil
            ? MachinePresentation(connection, in: document.connections) : nil
        header.update(machine: machine,
                      detail: connection.map { [$0.destination, $0.projectsRoot].joined(separator: " · ") })
        updateHeaderPlacement()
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
        refreshHeader()
        sidebar.update(document, activeConnectionID: activeConnectionID, selecting: item, expanding: project)
        if let current = machineSelection(for: sidebar.selection) {
            lastSelectionByMachine[activeConnectionID] = current
        }
        if activeTab == .archivedProjects { detail.archivedProjects.update(document) }
        refreshSidebarAgents()
        refreshCTOSidebar()
    }

    func sidebarAgentItems() -> [SidebarAgentItem] {
        var items: [SidebarAgentItem] = []
        var seenCTOWorkerIDs = Set<UUID>()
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
                let subtitle = paneCount > 1 ? "Panneau \(pane.number)" : nil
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
                let isTabSelected = isActiveSession && activeTargetID == tab.id
                let chatView = chatableViews[tab.id]
                let inspectingWorker = isTabSelected && chatView?.inspectedWorkerID != nil
                items.append(sidebarAgentItem(for: tab, sessionID: run.record.id, title: run.sidebarAgentTitle(for: tab),
                                              connection: run.connection,
                                              isSelected: isTabSelected && !inspectingWorker))
                if tab.mode == .cto {
                    items.append(contentsOf: ctoWorkerAgentItems(
                        for: tab,
                        sessionID: run.record.id,
                        isTabVisible: isTabSelected,
                        defaultProjectName: run.project?.name,
                        seenWorkerIDs: &seenCTOWorkerIDs
                    ))
                }
            }
        }
        // The dedicated CTO belongs to no session; it shows up once it was opened.
        if let tab = document.cto?.conversation, let chatView = chatableViews[tab.id] {
            let inspectingWorker = isShowingCTO && chatView.inspectedWorkerID != nil
            items.append(sidebarAgentItem(for: tab, sessionID: tab.id, title: tab.tabTitle, connection: nil,
                                          isSelected: isShowingCTO && !inspectingWorker))
            items.append(contentsOf: ctoWorkerAgentItems(
                for: tab,
                sessionID: tab.id,
                isTabVisible: isShowingCTO,
                defaultProjectName: nil,
                seenWorkerIDs: &seenCTOWorkerIDs
            ))
        }
        ctoWorkerStateChangedAt = ctoWorkerStateChangedAt.filter { seenCTOWorkerIDs.contains($0.key) }
        return items
    }

    private func sidebarAgentItem(for tab: ChatableTabState, sessionID: UUID, title: String,
                                  connection: SSHConnection?, isSelected: Bool) -> SidebarAgentItem {
        let chatView = chatableViews[tab.id]
        let changedAt: Date
        if let chatView {
            changedAt = chatView.agentStateChangedAt
        } else if let existing = chatableIdleSince[tab.id] {
            changedAt = existing
        } else {
            changedAt = Date()
            chatableIdleSince[tab.id] = changedAt
        }
        return SidebarAgentItem(
            id: tab.id,
            sessionID: sessionID,
            agent: tab.agent,
            title: title,
            subtitle: "Chatable",
            machineName: connection?.name,
            connectionID: connection?.id,
            state: SidebarAgentState(programState: chatView?.agentState ?? .idle),
            stateChangedAt: changedAt,
            isSelected: isSelected
        )
    }

    func refreshSidebarAgents() {
        sidebar.updateAgents(sidebarAgentItems())
        sidebar.refreshCTOMembership()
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
        if paneID == document.cto?.conversation.id {
            openCTO()
            return
        }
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

    func showTab(_ tab: WorkspaceTab) {
        guard activeTab != tab, view.window?.attachedSheet == nil else { return }
        if let activeTab { detail.hideTab(activeTab) }
        activeTab = tab
        composer = nil
        refreshHeader()
        rail.setActiveTab(tab)
        sidebar.selectTab(tab)
        detail.showTab(tab)
        switch tab {
        case .settings, .archivedProjects: sidebar.setContext(detail.settingsPanel.navigation, keepsAgents: false)
        case .cto: sidebar.setContext(detail.cto.sidebar)
        }
        if tab == .archivedProjects { detail.archivedProjects.update(document) }
        refreshSidebarAgents()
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
        refreshHeader()
        rail.setActiveTab(nil)
        sidebar.setContext(nil)
        sidebar.leaveTab(restoreSelection: restoreSelection)
        detail.hideTab(activeTab)
        refreshSidebarAgents()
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
        catch { showError("Les terminaux n’ont pas pu être enregistrés", error) }
    }

    func isSelected(_ record: SessionRecord) -> Bool {
        (sidebar.selection as? SessionRecord)?.id == record.id
    }

    func project(containing record: SessionRecord) -> WorkspaceProject? {
        sessionIndex[record.id]?.project
    }

    private func presentation(for record: SessionRecord) -> SessionPresentation? {
        if record.chromeTabs?.contains(where: { ChromiumEngine.shared.needsAttention($0.id) }) == true {
            return .init(label: "Action de l’agent à valider", sign: .waiting)
        }
        guard let run = runs[record.id], let program = displayedProgram(in: run) else { return nil }
        let name = agentName(program.application)
        switch program.state {
        case .working: return .init(label: "\(name) est au travail", sign: .working)
        case .blocked: return .init(label: "\(name) attend une réponse", sign: .waiting)
        case .error: return .init(label: "\(name) a rencontré une erreur", sign: .waiting)
        case .done: return .init(label: "\(name) a terminé sa réponse", sign: .waiting)
        default: return nil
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
        sidebar.refreshCTOMembership()
        if let record = sidebar.selection as? SessionRecord, let location = sessionIndex[record.id] {
            guard let run = runs[record.id] else {
                openShell(record, in: location.project)
                return
            }
            showDock(in: run, focus: focus)
            if selectedExplorerID(run) == nil, selectedGitDiffID(run) == nil, selectedChatableTabID(run) == nil, run.record.selectedChromeTabID == nil, let pane = run.focusedPane, pane.state == .saved { launch(pane, in: run) }
        } else if let project = sidebar.selection as? WorkspaceProject {
            detail.show(placeholder: project.sessions.isEmpty ? "Aucune session" : "Sélectionnez une session",
                        button: "Nouvelle session", perform: { [weak self] in self?.newSession(in: project) })
        } else if let machine = sidebar.selection as? WorkspaceMachine {
            detail.show(title: machine.connection.projectsRoot,
                        placeholder: machine.name, button: "Nouvel espace",
                        perform: { [weak self] in self?.newSpace(on: machine.connection) },
                        secondaryButton: "Nouveau projet",
                        secondaryPerform: { [weak self] in self?.addProject(in: nil, on: machine.connection) })
        } else if let space = sidebar.selection as? WorkspaceSpace {
            let machineTitle = document.connection(withID: space.connectionID)?.name ?? ""
            detail.show(title: machineTitle, placeholder: space.name, button: "Nouveau projet",
                        perform: { [weak self] in self?.addProject(in: space) },
                        secondaryButton: "Dossier existant…",
                        secondaryPerform: { [weak self] in self?.attachProject(in: space) })
        } else if let connection = activeConnectionID.flatMap({ document.connection(withID: $0) }) {
            detail.show(title: connection.projectsRoot,
                        placeholder: connection.name, button: "Nouvel espace",
                        perform: { [weak self] in self?.newSpace(on: connection) },
                        secondaryButton: "Nouveau projet",
                        secondaryPerform: { [weak self] in self?.addProject(in: nil, on: connection) })
        } else {
            detail.show(placeholder: canSave ? "" : "Projets indisponibles",
                        button: canSave ? "Nouveau projet" : nil, perform: { [weak self] in self?.addProject() },
                        secondaryButton: canSave ? "Dossier existant…" : nil,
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
