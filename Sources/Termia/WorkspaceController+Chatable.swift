import AppKit
import MimpliControlCore

extension WorkspaceController {
    func selectedChatableTabID(_ run: WorkspaceSession) -> UUID? {
        guard let id = run.record.selectedChatableTabID,
              run.record.chatableTabs?.contains(where: { $0.id == id }) == true else { return nil }
        return id
    }

    func chatableTabItems(_ run: WorkspaceSession) -> [SessionTabBar.Item] {
        (run.record.chatableTabs ?? []).map { tab in
            let needsAttention = chatableViews[tab.id]?.needsAttention ?? false
            let symbol = tab.mode == .cto ? "point.3.connected.trianglepath.dotted" : "bubble.left.and.bubble.right"
            return SessionTabBar.Item(
                id: tab.id,
                title: tab.tabTitle,
                symbol: symbol,
                needsAttention: needsAttention
            )
        }
    }

    /// A chat view wired to the app, without what depends on where it is shown.
    func makeChatableView(for tab: ChatableTabState, connection: SSHConnection?) -> ChatableView {
        let transcriptStore = ChatableTranscriptStore(
            url: ChatableTranscriptStore.url(for: tab.id, workspaceStore: store)
        )
        let view = ChatableView(state: tab, connection: connection, transcriptStore: transcriptStore)
        view.controlEnvironmentProvider = {
            var env = MimpliControlCoordinator.shared.environment
            if let commands = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands").path {
                env["PATH"] = commands
            }
            return env
        }
        view.ctoStrategyMemoryProvider = { [weak self] in self?.ctoStrategyMemory }
        view.ctoFactoryStudioProvider = { [weak self] in self?.ctoFactoryStudio }
        view.availableConnectionsProvider = { [weak self] in
            self?.document.connections ?? []
        }
        view.availableProjectsProvider = { [weak self] in
            guard let self else { return [] }
            let connMap = Dictionary(uniqueKeysWithValues: self.document.connections.map { ($0.id, $0.name) })
            return self.document.projects
                .filter { $0.archivedAt == nil }
                .map { project in
                    (
                        name: project.name,
                        path: project.path,
                        connectionID: project.connectionID,
                        connectionName: project.connectionID.flatMap { connMap[$0] }
                    )
                }
        }
        view.onPickRemoteFolder = { [weak self] conn, completion in
            self?.pickRemoteFolder(on: conn, completion: completion)
        }
        view.onOpenURL = { [weak self] url in
            guard let self else { return }
            if TerminalLinks.webURL(url.absoluteString) != nil || url.isFileURL {
                _ = openExternalURL(url)
            }
        }
        return view
    }

    func pickRemoteFolder(on connection: SSHConnection, completion: @escaping (String) -> Void) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let picker = RemoteFolderPicker(connection: connection)
        remoteFolderPicker = picker
        picker.onChoose = { [weak self] chosenPath in
            self?.remoteFolderPicker = nil
            completion(chosenPath)
        }
        picker.onClose = { [weak self] in
            self?.remoteFolderPicker = nil
        }
        picker.present(on: window)
    }

    func chatableView(for tab: ChatableTabState, in run: WorkspaceSession) -> ChatableView {
        if let existing = chatableViews[tab.id] { return existing }
        let view = makeChatableView(for: tab, connection: run.connection)
        view.onStateChanged = { [weak self, weak run, weak record = run.record] updated in
            guard let self, let record, !isShuttingDown,
                  let idx = record.chatableTabs?.firstIndex(where: { $0.id == updated.id }) else { return }
            record.chatableTabs?[idx] = updated
            if let run, run.refreshAgentMetadata() {
                sidebar.refresh(record)
            }
            refreshSidebarAgents()
            if isSelected(record) {
                detail.dock.updateTitle(updated.tabTitle, for: updated.id)
            }
            saveChatableState()
        }
        view.onStatusChanged = { [weak self, weak run, weak record = run.record] _ in
            guard let self, let record, !isShuttingDown else { return }
            _ = run?.refreshAgentMetadata()
            sidebar.refresh(record)
            refreshSidebarAgents()
            if isSelected(record), activeTab == nil, composer == nil, let run {
                showDock(in: run, focus: false)
            }
        }
        view.onWorkersChanged = { [weak self] _ in
            guard let self, !isShuttingDown else { return }
            refreshSidebarAgents()
        }
        view.onCTOAssistantMessageFinished = { [weak self, weak view] messageID, text in
            guard let self, !isShuttingDown else { return }
            ctoNotifications.notifyCTOMessage(
                tabID: tab.id,
                tabTitle: view?.state.tabTitle ?? tab.tabTitle,
                messageID: messageID,
                markdownText: text
            )
        }
        view.onCTOWorkerFinished = { [weak self] worker in
            guard let self, !isShuttingDown else { return }
            ctoNotifications.notifyWorkerFinished(tabID: tab.id, worker: worker)
        }
        view.onOpenInTerminal = { [weak self, weak run] currentState in
            guard let self, let run else { return }
            openTerminalFromChatable(currentState, in: run)
        }
        view.onOpenWorkerInChatable = { [weak self, weak run] worker in
            guard let self, let run else { return }
            openChatableFromCTOWorker(worker, in: run)
        }
        view.onOpenWorkerInTerminal = { [weak self, weak run] worker in
            guard let self, let run else { return }
            openTerminalFromCTOWorker(worker, in: run)
        }
        view.onFocusTabWindow = { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.view.window?.makeKeyAndOrderFront(nil)
            _ = self.selectChatableTab(tab.id)
        }
        chatableViews[tab.id] = view
        if tab.mode == .cto, !view.ctoListWorkers().isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, !isShuttingDown else { return }
                refreshSidebarAgents()
            }
        }
        return view
    }

    func newChatableTab(
        directory: String? = nil,
        agent: SessionAgent? = nil,
        mode: ChatableMode = .direct,
        initialPrompt: String? = nil,
        split: Bool = false
    ) {
        guard let run = selectedRun, view.window?.attachedSheet == nil else { return }
        let resolvedDir = directory ?? focusedDirectory(in: run)
        _ = openChatable(
            in: run,
            directory: resolvedDir,
            agent: agent ?? .agy,
            mode: mode,
            initialPrompt: initialPrompt,
            sourcePaneID: run.focusedPane?.id,
            split: split
        )
    }

    @discardableResult
    func openChatable(
        in run: WorkspaceSession,
        directory: String,
        agent: SessionAgent = .agy,
        mode: ChatableMode = .direct,
        initialPrompt: String? = nil,
        sourcePaneID: UUID? = nil,
        split: Bool = false
    ) -> ChatableTabState {
        leaveTab(restoreSelection: false)
        composer = nil

        let tab = ChatableTabState(directory: directory, agent: agent, mode: mode)
        run.record.chatableTabs = (run.record.chatableTabs ?? []) + [tab]
        run.record.selectedChatableTabID = tab.id
        run.record.selectedChromeTabID = nil
        run.record.fileExplorerSelected = nil
        run.record.gitDiffSelected = nil

        if split {
            var layout = dockLayout(for: run)
            let sourceTabID = sourcePaneID.flatMap { run.tab(containing: $0)?.id } ?? run.selectedTabID
            let targetGroup = layout.root.groups.first(where: { $0.tabs.contains(sourceTabID) })
                ?? layout.root.groups.first(where: { $0.id == layout.activeGroup })
                ?? layout.root.groups.first
            if let targetGroup {
                _ = layout.move(tab.id, to: targetGroup.id, edge: .right)
                run.record.dockLayout = layout
            }
        }

        if !isSelected(run.record) {
            selectSessionRecord(run.record, expanding: run.project)
            document.selectedSessionID = run.record.id
        }
        _ = run.refreshAgentMetadata()
        sidebar.refresh(run.record)
        refreshSidebarAgents()
        saveChatableState()
        render(focus: true)

        let chatView = chatableView(for: tab, in: run)
        chatView.acknowledgeStatus()
        chatView.focus()
        if let initialPrompt, !initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chatView.submit(prompt: initialPrompt)
        }
        return tab
    }

    @discardableResult
    func selectChatableTab(_ id: UUID) -> Bool {
        if id == document.cto?.conversation.id {
            openCTO()
            return isShowingCTO
        }
        guard let record = chatableRecord(id),
              project(containing: record)?.archivedAt == nil,
              view.window?.attachedSheet == nil else { return false }
        leaveTab(restoreSelection: false)
        composer = nil
        selectSessionRecord(record, expanding: project(containing: record))
        record.selectedChatableTabID = id
        record.selectedChromeTabID = nil
        record.fileExplorerSelected = nil
        record.gitDiffSelected = nil
        document.selectedSessionID = record.id
        record.dockLayout?.select(id)
        chatableViews[id]?.acknowledgeStatus()
        sidebar.refresh(record)
        refreshSidebarAgents()
        saveChatableState()
        render(focus: true)
        return true
    }

    @discardableResult
    func closeChatableTab(_ id: UUID) -> Bool {
        guard let record = chatableRecord(id), view.window?.attachedSheet == nil else { return false }
        let nextTab = prepareNeighborSelection(beforeClosing: id, in: record)
        let wasSelected = record.selectedChatableTabID == id
        removeChatableTabStorage(id, from: record)
        applyNeighborSelection(nextTab, in: record)
        if let run = runs[record.id] {
            _ = run.refreshAgentMetadata()
        }
        sidebar.refresh(record)
        refreshSidebarAgents()
        saveChatableState()
        if isSelected(record) { render(focus: wasSelected) }
        return true
    }

    func removeChatableTabStorage(_ id: UUID, from record: SessionRecord) {
        if let view = chatableViews.removeValue(forKey: id) {
            view.stopCurrentTurn()
            view.stopAllWorkers()
            view.removeFromSuperview()
        }
        chatableIdleSince.removeValue(forKey: id)
        let closedTab = record.chatableTabs?.first(where: { $0.id == id })
        let transcriptStore = ChatableTranscriptStore(url: ChatableTranscriptStore.url(for: id, workspaceStore: store))
        let archive = closedTab.map {
            transcriptStore.conversationArchive(for: $0.directory, connectionID: runs[record.id]?.connection?.id ?? record.connectionID)
        }
        transcriptStore.remove(preservingAttachmentsIn: archive)
        record.chatableTabs?.removeAll { $0.id == id }
        if record.chatableTabs?.isEmpty == true { record.chatableTabs = nil }
        if record.selectedChatableTabID == id { record.selectedChatableTabID = nil }
    }

    func closeChatableTabs(in record: SessionRecord) {
        for tab in record.chatableTabs ?? [] {
            chatableIdleSince.removeValue(forKey: tab.id)
            if let view = chatableViews.removeValue(forKey: tab.id) {
                view.stopCurrentTurn()
                view.stopAllWorkers()
                view.removeFromSuperview()
            }
        }
    }

    func stopAllChatableTurns() {
        for view in chatableViews.values {
            view.detachCurrentTurn()
        }
    }

    func handleChatableOSC(_ rawJSON: String, from pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, view.window?.attachedSheet == nil else { return }
        let payload = ChatableCommandPayload.decode(from: rawJSON)
        let directory = payload?.resolvedDirectory
            ?? (run.connection == nil ? (pane.terminal.workingDirectory ?? pane.savedDirectory ?? run.workingDirectory) : run.workingDirectory)
        let agent = payload?.resolvedAgent ?? .agy
        let mode = payload?.resolvedMode ?? .direct
        _ = openChatable(
            in: run,
            directory: directory,
            agent: agent,
            mode: mode,
            initialPrompt: payload?.resolvedPrompt,
            sourcePaneID: pane.id,
            split: payload?.split ?? false
        )
    }

    func controlOpenChatable(_ args: [String: Any]) throws -> [String: Any] {
        let run: WorkspaceSession
        var sourcePaneID: UUID?
        var fallbackDirectory: String?

        if let paneID = controlID(args, "pane_id") {
            let (matchedRun, pane) = try controlPane(paneID)
            run = matchedRun
            sourcePaneID = pane.id
            fallbackDirectory = matchedRun.connection == nil
                ? (pane.terminal.workingDirectory ?? pane.savedDirectory ?? matchedRun.workingDirectory)
                : matchedRun.workingDirectory
        } else if let sessionID = controlID(args, "session_id") {
            guard let matchedRun = runs[sessionID] else {
                throw ControlFailure("Select the session to open it first.")
            }
            run = matchedRun
            sourcePaneID = matchedRun.focusedPane?.id
            fallbackDirectory = focusedDirectory(in: matchedRun)
        } else if let current = selectedRun {
            run = current
            sourcePaneID = current.focusedPane?.id
            fallbackDirectory = focusedDirectory(in: current)
        } else {
            throw ControlFailure("Open a terminal session before launching Chatable.")
        }

        let directory = (args["directory"] as? String)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? fallbackDirectory
            ?? run.workingDirectory
        let agent = (args["agent"] as? String).flatMap(SessionAgent.init(rawValue:)) ?? .agy
        let mode = (args["mode"] as? String).flatMap(ChatableMode.init(rawValue:)) ?? .direct
        let prompt = args["prompt"] as? String
        let split = (args["split"] as? Bool) ?? false

        let tab = openChatable(
            in: run,
            directory: directory,
            agent: agent,
            mode: mode,
            initialPrompt: prompt,
            sourcePaneID: sourcePaneID,
            split: split
        )

        return [
            "session_id": run.record.id.uuidString,
            "tab_id": tab.id.uuidString,
            "agent": tab.agent.rawValue,
            "mode": tab.mode.rawValue,
            "directory": tab.directory,
        ]
    }

    private func resolveCTOTab(args: [String: Any]) throws -> (UUID, ChatableView) {
        guard let tabID = controlID(args, "tab_id") else {
            throw ControlFailure("Missing tab_id.")
        }
        let chatView: ChatableView
        if let existing = chatableViews[tabID] {
            chatView = existing
        } else if let record = chatableRecord(tabID),
                  let run = runs[record.id],
                  let tab = record.chatableTabs?.first(where: { $0.id == tabID }) {
            chatView = chatableView(for: tab, in: run)
        } else if tabID == document.cto?.conversation.id {
            chatView = ctoChatView()
        } else {
            throw ControlFailure("Unknown or closed CTO tab ID. Refresh mimpli_state.")
        }
        guard chatView.state.mode == .cto else {
            throw ControlFailure("Tab \(tabID.uuidString) is not a CTO orchestrator tab.")
        }
        return (tabID, chatView)
    }

    func controlCTOPeekaboo(args: [String: Any]) async throws -> [String: Any] {
        let (tabID, chatView) = try resolveCTOTab(args: args)
        guard !chatView.isRemoteTab else {
            throw ControlFailure("L’accès à l’écran macOS via Peekaboo n’est disponible que pour un onglet CTO local.")
        }
        let peekabooArgs = (args["args"] as? [String]) ?? []
        let mode = chatView.state.screenAccessMode
        let directory = chatView.state.directory
        let runner = ctoPeekabooRunner
        return try await controlBackground {
            let execution = try runner(peekabooArgs, mode, directory)
            return execution.toControlDictionary(tabID: tabID)
        }
    }

    func controlCTOWorker(_ tool: String, args: [String: Any]) throws -> [String: Any] {
        let (tabID, chatView) = try resolveCTOTab(args: args)

        switch tool {
        case "mimpli_cto_worker_list":
            let workers = chatView.ctoListWorkers()
            return [
                "tab_id": tabID.uuidString,
                "directory": chatView.state.directory,
                "running_count": workers.filter { $0.status == .running }.count,
                "workers": workers.map { $0.toControlDictionary(includeTranscript: false) },
            ]

        case "mimpli_cto_worker_read":
            guard let workerID = controlID(args, "worker_id") else {
                throw ControlFailure("Missing worker_id.")
            }
            let maxChars = (args["max_chars"] as? Int) ?? 8000
            let worker = try chatView.ctoReadWorker(id: workerID)
            var result = worker.toControlDictionary(includeTranscript: true, maxChars: maxChars)
            result["tab_id"] = tabID.uuidString
            return result

        case "mimpli_cto_worker_spawn":
            let prompt = (args["prompt"] as? String) ?? ""
            let isComputerUse = (args["computer_use"] as? Bool) ?? false
            if isComputerUse {
                guard !chatView.isRemoteTab else {
                    throw CTOWorkerError.computerUseUnavailableOnRemote
                }
                guard chatView.state.screenAccessMode != .off else {
                    throw CTOPeekabooError.accessDisabled
                }
            }
            let launch = isComputerUse
                ? chatView.ctoComputerUseLaunch()
                : chatView.ctoWorkerLaunch(
                    agent: (args["agent"] as? String).flatMap(SessionAgent.init(rawValue:)),
                    model: args["model"] as? String,
                    effort: args["effort"] as? String
                )
            let options = CTOWorkerSpawnOptions(
                name: args["name"] as? String,
                path: args["path"] as? String,
                prompt: prompt,
                agent: launch.agent,
                model: launch.model,
                effort: launch.effort,
                notice: launch.notice,
                isolated: (args["isolated"] as? Bool) ?? false,
                targetID: controlID(args, "target_id"),
                connectionID: controlID(args, "connection_id"),
                computerUse: isComputerUse
            )
            let worker = try chatView.ctoSpawnWorker(options)
            var result = worker.toControlDictionary(includeTranscript: false)
            result["tab_id"] = tabID.uuidString
            return result

        case "mimpli_cto_worker_send":
            guard let workerID = controlID(args, "worker_id") else {
                throw ControlFailure("Missing worker_id.")
            }
            let prompt = (args["prompt"] as? String) ?? ""
            let worker = try chatView.ctoSendToWorker(
                id: workerID,
                prompt: prompt,
                agent: (args["agent"] as? String).flatMap(SessionAgent.init(rawValue:)),
                model: args["model"] as? String,
                effort: args["effort"] as? String
            )
            var result = worker.toControlDictionary(includeTranscript: false)
            result["tab_id"] = tabID.uuidString
            return result

        case "mimpli_cto_worker_stop":
            guard let workerID = controlID(args, "worker_id") else {
                throw ControlFailure("Missing worker_id.")
            }
            let worker = try chatView.ctoStopWorker(id: workerID)
            var result = worker.toControlDictionary(includeTranscript: false)
            result["tab_id"] = tabID.uuidString
            return result

        case "mimpli_cto_worker_remove":
            guard let workerID = controlID(args, "worker_id") else {
                throw ControlFailure("Missing worker_id.")
            }
            try chatView.ctoRemoveWorker(id: workerID)
            return [
                "tab_id": tabID.uuidString,
                "removed_worker_id": workerID.uuidString,
            ]

        default:
            throw ControlFailure("Unsupported CTO control tool.")
        }
    }

    func openChatableFromCTOWorker(_ worker: CTOWorkerRecord, in run: WorkspaceSession) {
        guard view.window?.attachedSheet == nil else { return }
        leaveTab(restoreSelection: false)
        composer = nil

        var conversationIDs: [String: String] = [:]
        if let cid = worker.conversationID, !cid.isEmpty {
            conversationIDs[worker.agent.rawValue] = cid
        }
        var modelOverrides: [String: String] = [:]
        if let model = worker.model, !model.isEmpty {
            modelOverrides[worker.agent.rawValue] = model
        }
        var effortOverrides: [String: String] = [:]
        if let effort = worker.effort, !effort.isEmpty {
            effortOverrides[worker.agent.rawValue] = effort
        }

        let tab = ChatableTabState(
            directory: worker.effectiveDirectory,
            agent: worker.agent,
            mode: .direct,
            title: worker.name,
            conversationIDs: conversationIDs,
            modelOverrides: modelOverrides,
            effortOverrides: effortOverrides
        )

        // Seed the new tab's transcript with the worker's turns so the conversation carries over seamlessly.
        var seededMessages: [ChatableMessage] = []
        for turn in worker.turns {
            seededMessages.append(ChatableMessage(role: .user, agent: worker.agent, text: turn.prompt, createdAt: turn.startedAt))
            if !turn.response.isEmpty || turn.error != nil {
                seededMessages.append(ChatableMessage(
                    role: .assistant,
                    agent: worker.agent,
                    text: turn.response,
                    activities: turn.activities,
                    error: turn.error,
                    createdAt: turn.finishedAt ?? turn.startedAt
                ))
            }
        }
        let transcriptStore = ChatableTranscriptStore(url: ChatableTranscriptStore.url(for: tab.id, workspaceStore: store))
        if !seededMessages.isEmpty {
            var doc = ChatableTranscriptDocument(messages: seededMessages)
            if let usage = worker.usage {
                doc.mergeUsage(usage, for: worker.agent)
            }
            try? transcriptStore.save(doc)
        }

        run.record.chatableTabs = (run.record.chatableTabs ?? []) + [tab]
        run.record.selectedChatableTabID = tab.id
        run.record.selectedChromeTabID = nil
        run.record.fileExplorerSelected = nil
        run.record.gitDiffSelected = nil

        if !isSelected(run.record) {
            selectSessionRecord(run.record, expanding: run.project)
            document.selectedSessionID = run.record.id
        }
        _ = run.refreshAgentMetadata()
        sidebar.refresh(run.record)
        refreshSidebarAgents()
        saveChatableState()
        render(focus: true)
        let opened = chatableView(for: tab, in: run)
        opened.acknowledgeStatus()
        opened.focus()
    }

    func openTerminalFromCTOWorker(_ worker: CTOWorkerRecord, in run: WorkspaceSession) {
        var state = ChatableTabState(directory: worker.effectiveDirectory, agent: worker.agent)
        if let cid = worker.conversationID {
            state.setConversationID(cid, for: worker.agent)
        }
        openTerminalFromChatable(state, in: run)
    }

    func openTerminalFromChatable(_ state: ChatableTabState, in run: WorkspaceSession) {
        guard view.window?.attachedSheet == nil else { return }
        if activeTab != nil {
            leaveTab(restoreSelection: false)
        }
        updateSidebar(selecting: run.record, expanding: run.project)
        document.selectedSessionID = run.record.id
        let pane = run.addTerminalTab()
        pane.savedDirectory = state.directory
        if run.connection == nil,
           let rawID = state.conversationID(for: state.agent),
           let uuid = UUID(uuidString: rawID) {
            pane.resumeConversation = SavedAgentConversation(agent: state.agent, id: uuid)
        }
        configureLayout(run.layout, in: run)
        persistTerminalState(run)
        saveChatableState()
        render(focus: true)
        launch(pane, in: run)
    }

    private func focusedDirectory(in run: WorkspaceSession) -> String {
        if run.connection != nil { return run.workingDirectory }
        return run.focusedPane.map { $0.terminal.workingDirectory ?? $0.savedDirectory ?? run.workingDirectory }
            ?? run.workingDirectory
    }

    private func chatableRecord(_ id: UUID) -> SessionRecord? {
        (document.sessions + document.projects.flatMap(\.sessions)).first {
            $0.chatableTabs?.contains(where: { $0.id == id }) == true
        }
    }

    func saveChatableState() {
        guard canSave else { return }
        do { try store.save(document) }
        catch { showError("L’état de Chatable n’a pas pu être enregistré", error) }
    }
}

extension ChatableTranscriptStore {
    static func directoryURL(for workspaceStore: WorkspaceStore) -> URL {
        directoryURL(workspaceFileURL: workspaceStore.url)
    }

    static func url(for tabID: UUID, workspaceStore: WorkspaceStore) -> URL {
        url(for: tabID, workspaceFileURL: workspaceStore.url)
    }
}
