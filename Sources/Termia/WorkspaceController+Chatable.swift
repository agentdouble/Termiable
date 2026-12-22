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
            return SessionTabBar.Item(
                id: tab.id,
                title: tab.tabTitle,
                symbol: "bubble.left.and.bubble.right",
                needsAttention: needsAttention
            )
        }
    }

    func chatableView(for tab: ChatableTabState, in run: WorkspaceSession) -> ChatableView {
        if let existing = chatableViews[tab.id] { return existing }
        let transcriptStore = ChatableTranscriptStore(
            url: ChatableTranscriptStore.url(for: tab.id, workspaceStore: store)
        )
        let view = ChatableView(state: tab, connection: run.connection, transcriptStore: transcriptStore)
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
        view.onOpenInTerminal = { [weak self, weak run] currentState in
            guard let self, let run else { return }
            openTerminalFromChatable(currentState, in: run)
        }
        view.onOpenURL = { [weak self] url in
            guard let self else { return }
            if TerminalLinks.webURL(url.absoluteString) != nil || url.isFileURL {
                _ = openExternalURL(url)
            }
        }
        chatableViews[tab.id] = view
        return view
    }

    func newChatableTab(
        directory: String? = nil,
        agent: SessionAgent? = nil,
        initialPrompt: String? = nil,
        split: Bool = false
    ) {
        guard let run = selectedRun, view.window?.attachedSheet == nil else { return }
        let resolvedDir = directory ?? focusedDirectory(in: run)
        _ = openChatable(
            in: run,
            directory: resolvedDir,
            agent: agent ?? .agy,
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
        initialPrompt: String? = nil,
        sourcePaneID: UUID? = nil,
        split: Bool = false
    ) -> ChatableTabState {
        leaveTab(restoreSelection: false)
        composer = nil

        let tab = ChatableTabState(directory: directory, agent: agent)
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
        if let view = chatableViews.removeValue(forKey: id) {
            view.stopCurrentTurn()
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
        let wasSelected = record.selectedChatableTabID == id
        if wasSelected { record.selectedChatableTabID = nil }
        if let run = runs[record.id] {
            _ = run.refreshAgentMetadata()
        }
        sidebar.refresh(record)
        refreshSidebarAgents()
        saveChatableState()
        if isSelected(record) { render(focus: wasSelected) }
        return true
    }

    func closeChatableTabs(in record: SessionRecord) {
        for tab in record.chatableTabs ?? [] {
            chatableIdleSince.removeValue(forKey: tab.id)
            if let view = chatableViews.removeValue(forKey: tab.id) {
                view.stopCurrentTurn()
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
        _ = openChatable(
            in: run,
            directory: directory,
            agent: agent,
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
        let prompt = args["prompt"] as? String
        let split = (args["split"] as? Bool) ?? false

        let tab = openChatable(
            in: run,
            directory: directory,
            agent: agent,
            initialPrompt: prompt,
            sourcePaneID: sourcePaneID,
            split: split
        )

        return [
            "session_id": run.record.id.uuidString,
            "tab_id": tab.id.uuidString,
            "agent": tab.agent.rawValue,
            "directory": tab.directory,
        ]
    }

    private func openTerminalFromChatable(_ state: ChatableTabState, in run: WorkspaceSession) {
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

    private func saveChatableState() {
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
