import AppKit

/// Adding, editing, and removing remote SSH machines cleanly, including offline machines.
extension WorkspaceController {
    func connectionRemovalImpact(for id: UUID) -> ConnectionRemovalImpact {
        let runningTerminalSessions = runs.values.filter { run in
            run.connection?.id == id && run.hasActiveShell
        }.count
        let runningRemoteChats = chatableViews.values.filter { view in
            view.sshConnectionID == id && view.isRunning
        }.count

        var runningWorkers = 0
        var checkedTabIDs = Set<UUID>()
        for (tabID, view) in chatableViews {
            checkedTabIDs.insert(tabID)
            runningWorkers += view.ctoListWorkers().filter {
                $0.connectionID == id && $0.status == .running
            }.count
        }
        for tabID in allCTOTabIDs() where !checkedTabIDs.contains(tabID) {
            let transcriptURL = ChatableTranscriptStore.url(for: tabID, workspaceStore: store)
            guard FileManager.default.fileExists(atPath: transcriptURL.path) else { continue }
            let transcript = ChatableTranscriptStore(url: transcriptURL).load()
            runningWorkers += (transcript.ctoWorkers ?? []).filter {
                $0.connectionID == id && $0.status == .running && $0.remoteRunID != nil
            }.count
        }

        return document.removalImpact(
            forConnectionID: id,
            runningRemoteSessions: runningTerminalSessions + runningRemoteChats,
            runningRemoteWorkers: runningWorkers
        )
    }

    func describeConnectionRemoval(_ connection: SSHConnection) -> String {
        connectionRemovalImpact(for: connection.id).confirmationMessage(appName: AppIdentity.displayName)
    }

    func saveConnection(_ rawConnection: SSHConnection) throws {
        guard canSave else { throw RemoteFailure("L’espace de travail est en lecture seule.") }
        let connection = try rawConnection.validated()
        try connection.validateUniqueness(against: document.connections)

        var updated = document
        var renamedFrom: String?
        var renameRollback: WorkspaceConnectionMutationRollback?

        if let index = updated.connections.firstIndex(where: { $0.id == connection.id }) {
            guard !runs.values.contains(where: { $0.connection?.id == connection.id && $0.hasActiveShell }) else {
                throw RemoteFailure("Déconnectez les terminaux de cette machine avant de modifier sa connexion.")
            }
            let previous = updated.connections[index]
            if previous.host != connection.host || previous.user != connection.user || previous.port != connection.port {
                let impact = document.removalImpact(forConnectionID: connection.id)
                guard !impact.hasAttachedItems else {
                    throw RemoteFailure("Des éléments utilisent cette connexion. Ajoutez une autre connexion pour une machine différente.")
                }
            }
            if previous.name != connection.name {
                renamedFrom = previous.name
                renameRollback = updated.renameConnectionReferences(id: connection.id, to: connection.name)
            }
            if previous.host != connection.host || previous.user != connection.user || previous.port != connection.port || previous.identityFile != connection.identityFile {
                RemoteExecution.clearCachedPlatform(for: previous)
            }
            updated.connections[index] = connection
        } else {
            updated.connections.append(connection)
        }

        do {
            try store.save(updated)
        } catch {
            renameRollback?.rollback()
            throw error
        }

        document = updated
        if renamedFrom != nil {
            for view in chatableViews.values {
                view.renameConnectionReferences(connection.id, newName: connection.name)
            }
            saveCTOState()
        }
        for run in Array(runs.values) where run.connection?.id == connection.id {
            detachSessionForRemovedConnection(run.record)
        }
        for view in chatableViews.values {
            view.refreshWorkerMachineColors()
        }
        sidebar.agentsPanel.refreshMachineColors()
        updateSidebar(selecting: sidebar.selection as AnyObject?)
        detail.settingsPanel.connectionsView.reload()
    }

    /// Removes an SSH connection and every local Termiable reference to it.
    /// Never connects to the remote machine, never deletes remote files or user SSH files,
    /// and never cancels running remote terminals or remote CTO workers.
    func removeConnection(id: UUID) throws {
        guard canSave else { throw RemoteFailure("L’espace de travail est en lecture seule.") }
        guard document.connection(withID: id) != nil else {
            throw RemoteFailure("Cette connexion SSH est introuvable.")
        }

        var updated = document
        let (_, removedSessions, rollback) = updated.removeConnection(id: id)

        do {
            try store.save(updated)
        } catch {
            rollback.rollback()
            throw error
        }

        document = updated

        for record in removedSessions {
            detachSessionForRemovedConnection(record)
        }

        // Remove CTO targets and detach/remove CTO workers targeting the deleted machine without
        // killing remote agent processes.
        var cleanedTabIDs = Set<UUID>()
        for (tabID, view) in Array(chatableViews) {
            cleanedTabIDs.insert(tabID)
            view.removeConnectionReferences(id)
        }
        cleanPersistedCTOWorkers(forConnectionID: id, skippingTabIDs: cleanedTabIDs)
        saveCTOState()

        let wasActiveMachine = (activeConnectionID == id)
        clearMachineMemory(for: id)

        if composerConnection?.id == id {
            composer = nil
            composerConnection = nil
        }
        if remoteFolderPicker != nil, wasActiveMachine {
            remoteFolderPicker?.cancel()
            remoteFolderPicker = nil
        }
        if quickNewProjectSheet?.selectedConnection?.id == id {
            quickNewProjectSheet?.dismiss()
            quickNewProjectSheet = nil
        }

        let removedSessionIDs = Set(removedSessions.map(\.id))
        let previousSelection = sidebar.selection as AnyObject?
        let selectionWasRemoved: Bool
        switch previousSelection {
        case let machine as WorkspaceMachine:
            selectionWasRemoved = (machine.id == id)
        case let space as WorkspaceSpace:
            selectionWasRemoved = !document.spaces.contains { $0 === space }
        case let project as WorkspaceProject:
            selectionWasRemoved = !document.projects.contains { $0 === project }
        case let record as SessionRecord:
            selectionWasRemoved = removedSessionIDs.contains(record.id)
        default:
            selectionWasRemoved = false
        }

        for view in chatableViews.values {
            view.refreshWorkerMachineColors()
        }
        sidebar.agentsPanel.refreshMachineColors()
        let nextSelection: AnyObject? = (wasActiveMachine || selectionWasRemoved)
            ? fallbackSelectionAfterMachineRemoval()
            : previousSelection
        updateSidebar(selecting: nextSelection)
        if let activeTab {
            sidebar.selectTab(activeTab)
        } else {
            render(focus: wasActiveMachine || selectionWasRemoved)
        }
        detail.settingsPanel.connectionsView.reload()
        if activeTab == .settings {
            detail.settingsPanel.archivesView.refresh()
        }
    }

    func editConnectionFromRail(_ connection: SSHConnection) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        guard let latest = document.connection(withID: connection.id) else { return }
        let editor = SSHConnectionEditor(
            connection: latest,
            editing: true,
            probe: detail.settingsPanel.connectionsView.probe
        ) { [weak self] updated in
            try self?.saveConnection(updated)
        }
        connectionEditor = editor
        editor.begin(for: window) { [weak self] wantsRemoval in
            guard let self else { return }
            self.connectionEditor = nil
            guard wantsRemoval else { return }
            self.scheduleConnectionRemovalConfirmation(for: latest, on: window)
        }
    }

    func confirmConnectionRemoval(_ connection: SSHConnection) {
        guard canSave, let window = view.window, window.attachedSheet == nil else { return }
        guard let latest = document.connection(withID: connection.id) else { return }
        let alert = NSAlert()
        alert.messageText = "Supprimer la machine « \(latest.name) » ?"
        alert.informativeText = describeConnectionRemoval(latest)
        let remove = alert.addButton(withTitle: "Supprimer la machine")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addCancelButton()
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do {
                try self.removeConnection(id: latest.id)
            } catch {
                self.showError("La machine n’a pas pu être supprimée", error)
            }
        }
    }

    private func scheduleConnectionRemovalConfirmation(for connection: SSHConnection, on window: NSWindow) {
        if let observer = pendingConnectionRemovalObserver {
            NotificationCenter.default.removeObserver(observer)
            pendingConnectionRemovalObserver = nil
        }
        if window.attachedSheet == nil {
            DispatchQueue.main.async { [weak self] in
                self?.confirmConnectionRemoval(connection)
            }
            return
        }
        pendingConnectionRemovalObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let observer = self.pendingConnectionRemovalObserver {
                NotificationCenter.default.removeObserver(observer)
                self.pendingConnectionRemovalObserver = nil
            }
            DispatchQueue.main.async { [weak self] in
                self?.confirmConnectionRemoval(connection)
            }
        }
    }

    /// Detaches local SSH clients and Chatable/CTO viewers for a session whose machine is being removed,
    /// without killing remote tmux sessions or remote agent processes.
    func detachSessionForRemovedConnection(_ record: SessionRecord) {
        fileExplorers.removeValue(forKey: record.id)
        gitDiffs.removeValue(forKey: record.id)?.stopMonitoring()
        for tab in record.chatableTabs ?? [] {
            chatableIdleSince.removeValue(forKey: tab.id)
            if let view = chatableViews.removeValue(forKey: tab.id) {
                view.detachForRemovedConnection()
                view.removeFromSuperview()
            }
        }
        closeChromeTabs(in: record)
        guard let run = runs.removeValue(forKey: record.id) else { return }
        for pane in run.panes.values {
            AgentBrowserCoordinator.shared.revoke(pane.id)
            pane.cancelIdentityProbe()
            pane.cancelRemoteReconnect()
            pane.terminal.onExit = nil
            pane.terminal.stop()
        }
        refreshSidebarAgents()
    }

    private func allCTOTabIDs() -> [UUID] {
        var ids: [UUID] = []
        if let dedicatedID = document.cto?.conversation.id {
            ids.append(dedicatedID)
        }
        for record in document.sessions + document.projects.flatMap(\.sessions) {
            for tab in record.chatableTabs ?? [] where tab.mode == .cto {
                ids.append(tab.id)
            }
        }
        return ids
    }

    private func cleanPersistedCTOWorkers(forConnectionID connectionID: UUID, skippingTabIDs: Set<UUID>) {
        for tabID in allCTOTabIDs() where !skippingTabIDs.contains(tabID) {
            let url = ChatableTranscriptStore.url(for: tabID, workspaceStore: store)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let transcriptStore = ChatableTranscriptStore(url: url)
            var transcript = transcriptStore.load()
            guard var workers = transcript.ctoWorkers,
                  workers.contains(where: { $0.connectionID == connectionID }) else { continue }
            workers.removeAll { $0.connectionID == connectionID }
            transcript.ctoWorkers = workers.isEmpty ? nil : workers
            try? transcriptStore.save(transcript)
        }
    }
}
