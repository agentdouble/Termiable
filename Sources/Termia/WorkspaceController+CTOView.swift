import AppKit

/// The dedicated CTO view: one conversation for the whole app, limited to the projects enabled in its sidebar.
extension WorkspaceController {
    var isShowingCTO: Bool { activeTab == .cto }

    func configureCTOView() {
        let panel = detail.cto.sidebar
        panel.onToggle = { [weak self] target in self?.toggleCTOFolder(target) }
        panel.onAddFolder = { [weak self] connectionID in self?.browseForCTOFolder(on: connectionID) }
        panel.onForget = { [weak self] target in self?.forgetCTOFolder(target) }
        panel.onOpenConversation = { [weak self] id in
            guard let self, selectChatableTab(id) else { return }
            chatableViews[id]?.focus()
        }
    }

    func openCTO() {
        guard canSave, !isShuttingDown, view.window?.attachedSheet == nil else { return }
        let chat = ctoChatView()
        detail.cto.show(chat)
        lastCTOTabID = chat.state.id
        showTab(.cto)
        refreshCTOSidebar()
        chat.focus()
    }

    /// Restores the conversation, or starts it with no project enabled.
    func ctoChatView() -> ChatableView {
        // A neutral folder: the agent's conversations stay found there whatever the enabled projects.
        let folder = store.url.deletingLastPathComponent().appendingPathComponent("CTO", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var cto = document.cto ?? CTOWorkspace(directory: folder.path)
        if let existing = chatableViews[cto.conversation.id] { return existing }
        cto.conversation.directory = folder.path
        document.cto = cto
        saveChatableState()

        let id = cto.conversation.id
        let view = makeChatableView(for: cto.conversation, connection: nil)
        view.onStateChanged = { [weak self] updated in
            guard let self, !isShuttingDown, var cto = document.cto, cto.conversation.id == id else { return }
            cto.conversation = updated
            cto.rememberFolders(besides: document.ctoProjectTargets)
            document.cto = cto
            refreshCTOSidebar()
            refreshSidebarAgents()
            saveChatableState()
        }
        view.onStatusChanged = { [weak self] _ in
            guard let self, !isShuttingDown else { return }
            refreshSidebarAgents()
        }
        view.onWorkersChanged = { [weak self] _ in
            guard let self, !isShuttingDown else { return }
            refreshSidebarAgents()
        }
        view.onOpenInTerminal = { [weak self] state in
            guard let self, let run = openSessionForCTO(directory: nil, connectionID: nil) else { return }
            openTerminalFromChatable(state, in: run)
        }
        view.onOpenWorkerInChatable = { [weak self] worker in
            guard let self, let run = openSessionForCTO(directory: worker.directory, connectionID: worker.connectionID) else { return }
            openChatableFromCTOWorker(worker, in: run)
        }
        view.onOpenWorkerInTerminal = { [weak self] worker in
            guard let self, let run = openSessionForCTO(directory: worker.directory, connectionID: worker.connectionID) else { return }
            openTerminalFromCTOWorker(worker, in: run)
        }
        view.onFocusTabWindow = { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.view.window?.makeKeyAndOrderFront(nil)
            openCTO()
        }
        chatableViews[id] = view
        return view
    }

    /// Opens the CTO tab owning `workerID` and reveals/inspects that worker's card.
    func openCTOWorker(tabID: UUID, workerID: UUID) {
        guard view.window?.attachedSheet == nil else { return }
        if tabID == document.cto?.conversation.id {
            openCTO()
            if let chat = detail.cto.chat {
                _ = chat.focusWorkerCard(id: workerID)
            }
            refreshSidebarAgents()
            return
        }
        guard selectChatableTab(tabID) else { return }
        if let chat = chatableViews[tabID] {
            _ = chat.focusWorkerCard(id: workerID)
        }
        refreshSidebarAgents()
    }

    /// Open workers (active or needing attention) from a CTO tab, formatted for the sidebar Agents list.
    func ctoWorkerAgentItems(
        for tab: ChatableTabState,
        sessionID: UUID,
        isTabVisible: Bool,
        defaultProjectName: String?,
        seenWorkerIDs: inout Set<UUID>
    ) -> [SidebarAgentItem] {
        guard tab.mode == .cto, let chatView = chatableViews[tab.id] else { return [] }
        let inspectedID = isTabVisible ? chatView.inspectedWorkerID : nil
        return chatView.ctoListWorkers().compactMap { worker -> SidebarAgentItem? in
            guard worker.lifecycle != .closed, seenWorkerIDs.insert(worker.id).inserted else { return nil }
            let state = SidebarAgentState(ctoWorkerStatus: worker.status)
            let changedAt: Date
            if let cached = ctoWorkerStateChangedAt[worker.id], cached.state == state {
                changedAt = cached.date
            } else {
                let timestamp = worker.updatedAt
                ctoWorkerStateChangedAt[worker.id] = (state, timestamp)
                changedAt = timestamp
            }
            let projectName = ctoWorkerProjectName(for: worker, in: tab, fallback: defaultProjectName)
            return SidebarAgentItem(
                id: worker.id,
                sessionID: sessionID,
                agent: worker.agent,
                title: worker.name,
                subtitle: worker.worktreeBranch,
                machineName: worker.connectionName,
                connectionID: worker.connectionID,
                state: state,
                stateChangedAt: changedAt,
                isSelected: inspectedID == worker.id,
                projectName: projectName,
                ctoTabID: tab.id
            )
        }
    }

    private func ctoWorkerProjectName(
        for worker: CTOWorkerRecord,
        in tab: ChatableTabState,
        fallback: String?
    ) -> String? {
        if let matchedProject = document.projects
            .filter({ $0.connectionID == worker.connectionID && (worker.directory == $0.path || worker.directory.hasPrefix($0.path + "/")) })
            .max(by: { $0.path.count < $1.path.count }) {
            return matchedProject.name
        }
        if let targetID = worker.targetID,
           let target = tab.ctoTargets?.first(where: { $0.id == targetID }) {
            return strippedMachinePrefix(target.label, machine: target.connectionName ?? worker.connectionName)
        }
        let dirName = URL(fileURLWithPath: worker.directory).lastPathComponent
        if !dirName.isEmpty && dirName != "/" { return dirName }
        return fallback
    }

    private func strippedMachinePrefix(_ label: String, machine: String?) -> String {
        guard let machine, !machine.isEmpty else { return label }
        let prefix = "\(machine):"
        return label.hasPrefix(prefix) ? String(label.dropFirst(prefix.count)) : label
    }

    /// The CTO view belongs to no session: what leaves it opens one, in the project it is about when there is one.
    private func openSessionForCTO(directory: String?, connectionID: UUID?) -> WorkspaceSession? {
        guard canSave, view.window?.attachedSheet == nil else { return nil }
        let project = directory.flatMap { directory in
            document.activeProjects
                .filter { $0.connectionID == connectionID && (directory == $0.path || directory.hasPrefix($0.path + "/")) }
                .max { $0.path.count < $1.path.count }
        }
        if project == nil, let directory, let connection = document.connection(withID: connectionID) {
            newSession(at: directory, on: connection)
        } else {
            newSession(in: project)
        }
        return selectedRun
    }

    // MARK: Projects

    func refreshCTOSidebar() {
        guard isShowingCTO else { return }
        let connections = document.connections
        detail.cto.sidebar.update(document.ctoSections, conversations: ctoSessionConversations()) { id in
            id.map { WorkspaceMachineAccent.color(for: $0, in: connections) } ?? WorkspaceTheme.spark
        }
    }

    /// CTO tabs opened inside sessions, which keep their own folder and history.
    private func ctoSessionConversations() -> [CTOSidebarView.Conversation] {
        document.activeSessions.flatMap { record in
            (record.chatableTabs ?? []).filter { $0.mode == .cto }.map { tab in
                let prefix = "CTO · "
                let title = tab.tabTitle.hasPrefix(prefix) ? String(tab.tabTitle.dropFirst(prefix.count)) : tab.tabTitle
                let location = [project(containing: record)?.name, record.title].compactMap { $0 }.joined(separator: " · ")
                return .init(id: tab.id, title: title, location: location)
            }
        }
    }

    func toggleCTOFolder(_ target: CTOScopeTarget) {
        guard canSave, let cto = document.cto else { return }
        toggleCTOTarget(target, in: .init(record: nil, tab: cto.conversation))
    }

    private func forgetCTOFolder(_ target: CTOScopeTarget) {
        guard canSave, let cto = document.cto else { return }
        if cto.isEnabled(target) { toggleCTOFolder(target) }
        document.cto?.forgetFolder(target)
        saveChatableState()
        refreshCTOSidebar()
    }

    /// Opens a folder to CTO without turning it into a Termiable project.
    func addCTOFolder(at path: String, on connection: SSHConnection?) {
        let folder = CTOScopeTarget(directory: path, connectionID: connection?.id, connectionName: connection?.name)
        // An existing project keeps its name and identity.
        let target = document.ctoProjectTargets.first { $0.isSameFolder(as: folder) } ?? folder
        guard document.cto?.isEnabled(target) == false else { return }
        toggleCTOFolder(target)
    }

    private func browseForCTOFolder(on connectionID: UUID?) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        if let connection = document.connection(withID: connectionID) {
            pickRemoteFolder(on: connection) { [weak self] path in self?.addCTOFolder(at: path, on: connection) }
            return
        }
        let panel = NSOpenPanel()
        panel.prompt = "Ajouter"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls { self?.addCTOFolder(at: url.path, on: nil) }
        }
    }
}
