import AppKit

/// The dedicated CTO view: one conversation for the whole app, limited to the projects enabled in its sidebar.
extension WorkspaceController {
    var isShowingCTO: Bool { activeTab == .cto }

    func configureCTOView() {
        let panel = detail.cto.sidebar
        panel.setCollapsedMachineKeys(settings.ctoCollapsedMachineKeys)
        panel.onCollapsedMachinesChanged = { [weak self] keys in
            self?.settings.ctoCollapsedMachineKeys = keys
        }
        panel.onToggle = { [weak self] target in self?.toggleCTOFolder(target) }
        panel.onCreateBlankProject = { [weak self] connectionID in self?.presentQuickNewProjectForCTO(on: connectionID) }
        panel.onAddFolder = { [weak self] connectionID in self?.browseForCTOFolder(on: connectionID) }
        panel.onForget = { [weak self] target in self?.forgetCTOFolder(target) }
        panel.onArchiveProject = { [weak self] id in
            guard let self, let project = document.projects.first(where: { $0.id == id }) else { return }
            setProjectArchived(project, archived: true)
        }
        panel.onRestoreProject = { [weak self] id in
            guard let self, let project = document.projects.first(where: { $0.id == id }) else { return }
            setProjectArchived(project, archived: false)
        }
        panel.onRemoveProject = { [weak self] id in
            guard let self, let project = document.projects.first(where: { $0.id == id }) else { return }
            confirmProjectRemoval(project)
        }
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

    /// Neutral directory where the singleton CTO agent runs, independent of enabled projects.
    func ctoDirectoryURL() -> URL {
        store.url.deletingLastPathComponent().appendingPathComponent("CTO", isDirectory: true)
    }

    /// Restores the unique per-machine CTO from `cto.json` (or migrates legacy `document.cto`),
    /// reconciles enabled projects against the current workspace, and normalizes persisted workers.
    @discardableResult
    func restorePersistedCTOState() -> Bool {
        let previousDocumentCTO = document.cto
        let persisted = try? ctoStore.load()
        guard var cto = persisted?.workspace ?? document.cto else { return false }

        let folder = ctoDirectoryURL()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        cto.conversation.directory = folder.path
        let reconciled = cto.reconcile(against: document, localDirectoryExists: ctoLocalDirectoryExists)
        let normalizedTranscript = hydrateAndNormalizeCTOTranscript(
            for: cto.conversation.id,
            persistedTranscript: persisted?.transcript
        )

        document.cto = cto
        let needsCTOSave = persisted == nil
            || reconciled
            || persisted?.workspace != cto
            || persisted?.transcript != normalizedTranscript
        if needsCTOSave, canSave {
            try? ctoStore.save(CTOPersistedState(workspace: cto, transcript: normalizedTranscript))
        }
        return document.cto != previousDocumentCTO
    }

    /// Persists the unique per-machine CTO state atomically to `cto.json`.
    func saveCTOState(transcript explicitTranscript: ChatableTranscriptDocument? = nil, force: Bool = false) {
        guard force || (canSave && !isShuttingDown), let cto = document.cto else { return }
        let resolvedTranscript: ChatableTranscriptDocument?
        if let explicitTranscript {
            resolvedTranscript = explicitTranscript
        } else if let liveView = chatableViews[cto.conversation.id] {
            resolvedTranscript = liveView.transcript
        } else {
            let transcriptStore = ChatableTranscriptStore(
                url: ChatableTranscriptStore.url(for: cto.conversation.id, workspaceStore: store)
            )
            resolvedTranscript = transcriptStore.exists ? transcriptStore.load() : nil
        }
        // Written in the background; `stopAll` waits for it before the app quits.
        ctoStore.saveLater(CTOPersistedState(workspace: cto, transcript: resolvedTranscript))
    }

    /// Synchronizes live CTO state & normalized workers before quitting Termiable.
    func flushCTOStateOnShutdown() {
        guard canSave, var cto = document.cto else { return }
        if let liveView = chatableViews[cto.conversation.id] {
            cto.conversation = liveView.state
            cto.rememberFolders(besides: document.allCTOProjectTargets)
            document.cto = cto
            saveCTOState(transcript: liveView.transcript, force: true)
        } else {
            saveCTOState(force: true)
        }
    }

    private func hydrateAndNormalizeCTOTranscript(
        for tabID: UUID,
        persistedTranscript: ChatableTranscriptDocument?
    ) -> ChatableTranscriptDocument? {
        let url = ChatableTranscriptStore.url(for: tabID, workspaceStore: store)
        let transcriptStore = ChatableTranscriptStore(url: url)
        let diskExists = transcriptStore.exists
        let diskTranscript = diskExists ? transcriptStore.load() : nil

        let chosen: ChatableTranscriptDocument?
        if let diskTranscript {
            let diskHasContent = !diskTranscript.messages.isEmpty || !(diskTranscript.ctoWorkers ?? []).isEmpty
            if diskHasContent {
                chosen = diskTranscript
            } else if let persistedTranscript,
                      (!persistedTranscript.messages.isEmpty || !(persistedTranscript.ctoWorkers ?? []).isEmpty) {
                chosen = persistedTranscript
            } else {
                chosen = diskTranscript
            }
        } else {
            chosen = persistedTranscript
        }

        guard let chosen else { return nil }
        let normalized = chosen.normalizedForRelaunch(isRemoteTab: false)
        if !diskExists || diskTranscript != normalized {
            try? transcriptStore.save(normalized)
        }
        return normalized
    }

    /// Restores the singleton CTO conversation, or starts it with no project enabled if none was ever saved.
    func ctoChatView() -> ChatableView {
        // A neutral folder: the agent's conversations stay found there whatever the enabled projects.
        let folder = ctoDirectoryURL()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var cto: CTOWorkspace
        var hydratedFromStore = false
        if let existingCTO = document.cto {
            cto = existingCTO
        } else if let persisted = try? ctoStore.load() {
            cto = persisted.workspace
            _ = cto.reconcile(against: document, localDirectoryExists: ctoLocalDirectoryExists)
            _ = hydrateAndNormalizeCTOTranscript(for: cto.conversation.id, persistedTranscript: persisted.transcript)
            hydratedFromStore = true
        } else {
            cto = CTOWorkspace(directory: folder.path)
        }
        if let existing = chatableViews[cto.conversation.id] { return existing }
        let hadCTO = document.cto != nil
        let previousDirectory = cto.conversation.directory
        cto.conversation.directory = folder.path
        document.cto = cto
        if !hadCTO || hydratedFromStore || previousDirectory != folder.path {
            saveCTOState()
            saveChatableState()
        }

        let id = cto.conversation.id
        let view = makeChatableView(for: cto.conversation, connection: nil)
        view.onStateChanged = { [weak self, weak view] updated in
            guard let self, !isShuttingDown, var cto = document.cto, cto.conversation.id == id else { return }
            cto.conversation = updated
            cto.rememberFolders(besides: document.allCTOProjectTargets)
            document.cto = cto
            refreshCTOSidebar()
            refreshSidebarAgents()
            saveCTOState(transcript: view?.transcript)
            saveChatableState()
        }
        view.onTranscriptSaved = { [weak self] savedTranscript in
            guard let self, !isShuttingDown, let cto = document.cto, cto.conversation.id == id else { return }
            saveCTOState(transcript: savedTranscript)
        }
        view.onStatusChanged = { [weak self] _ in
            guard let self, !isShuttingDown else { return }
            refreshSidebarAgents()
        }
        view.onWorkersChanged = { [weak self] _ in
            guard let self, !isShuttingDown else { return }
            refreshSidebarAgents()
        }
        view.onCTOAssistantMessageFinished = { [weak self, weak view] messageID, text in
            guard let self, !isShuttingDown else { return }
            ctoNotifications.notifyCTOMessage(
                tabID: id,
                tabTitle: view?.state.tabTitle ?? "CTO",
                messageID: messageID,
                markdownText: text
            )
        }
        view.onCTOWorkerFinished = { [weak self] worker in
            guard let self, !isShuttingDown else { return }
            ctoNotifications.notifyWorkerFinished(tabID: id, worker: worker)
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
        if !ctoStore.exists {
            saveCTOState(transcript: view.transcript)
        }
        return view
    }

    /// Activates Termiable and navigates to the CTO tab (and optional worker card) from a macOS notification click.
    func handleCTONotificationClick(tabID: UUID, workerID: UUID?) {
        guard !isShuttingDown else { return }
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        if let window = view.window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
        if let workerID {
            openCTOWorker(tabID: tabID, workerID: workerID)
        } else if !selectChatableTab(tabID) {
            openCTO()
        }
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
            .filter({ $0.connectionID == worker.connectionID && RemotePath.contains(parent: $0.path, child: worker.directory) })
            .max(by: { $0.path.count < $1.path.count }) {
            return matchedProject.name
        }
        if let targetID = worker.targetID,
           let target = tab.ctoTargets?.first(where: { $0.id == targetID }) {
            return strippedMachinePrefix(target.label, machine: target.connectionName ?? worker.connectionName)
        }
        let dirName = worker.connectionID != nil
            ? RemotePath.lastComponent(of: worker.directory)
            : URL(fileURLWithPath: worker.directory).lastPathComponent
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
                .filter { $0.connectionID == connectionID && RemotePath.contains(parent: $0.path, child: directory) }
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
        detail.cto.sidebar.update(
            document.ctoSections,
            archivedProjects: document.ctoArchivedProjects,
            conversations: ctoSessionConversations()
        ) { id in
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

    func forgetCTOFolder(_ target: CTOScopeTarget) {
        guard canSave, let cto = document.cto else { return }
        if cto.isEnabled(target) { toggleCTOFolder(target) }
        document.cto?.forgetFolder(target)
        saveCTOState()
        saveChatableState()
        refreshCTOSidebar()
    }

    /// Opens a folder to CTO without turning it into a Termiable project.
    func addCTOFolder(at path: String, on connection: SSHConnection?) {
        let folder = CTOScopeTarget(directory: path, connectionID: connection?.id, connectionName: connection?.name)
        // An existing project keeps its name and identity.
        let target = document.ctoProjectTargets.first { $0.isSameFolder(as: folder) } ?? folder
        detail.cto.sidebar.expandMachine(connection?.id)
        guard document.cto?.isEnabled(target) == false else { return }
        toggleCTOFolder(target)
    }

    func presentQuickNewProjectForCTO(on connectionID: UUID?) {
        let connection = document.connection(withID: connectionID)
        presentQuickNewProjectSheet(in: nil, on: connection, enableInCTO: true)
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
