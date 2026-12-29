import AppKit

extension WorkspaceController {
    func newSession() {
        guard view.window?.attachedSheet == nil else { return }
        leaveTab()
        let projects = document.activeProjects
        if let project = sidebar.selection as? WorkspaceProject {
            newSession(in: project)
        } else if let record = sidebar.selection as? SessionRecord {
            newSession(in: project(containing: record))
        } else if let machine = sidebar.selection as? WorkspaceMachine {
            let machineProjects = projects.filter { $0.connectionID == machine.id }
            if let project = machineProjects.first { newSession(in: project) }
            else { addProject(in: nil, on: machine.connection) }
        } else if let space = sidebar.selection as? WorkspaceSpace {
            let spaceProjects = projects.filter { $0.spaceID == space.id }
            if let project = spaceProjects.first { newSession(in: project) }
            else { addProject(in: space) }
        } else if let connID = activeConnectionID, let connection = document.connection(withID: connID) {
            let machineProjects = projects.filter { $0.connectionID == connID }
            if let project = machineProjects.first { newSession(in: project) }
            else { addProject(in: nil, on: connection) }
        } else {
            let localProjects = projects.filter { effectiveConnectionID($0.connectionID) == nil }
            if localProjects.count == 1, let project = localProjects.first {
                newSession(in: project)
            } else {
                newTerminal()
            }
        }
    }

    func newTerminal() {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab(restoreSelection: false)
        let record = SessionRecord(title: defaultTitle(in: nil))
        record.directory = NSHomeDirectory()
        open(record, in: nil, workspace: nil)
    }

    func newIsolatedSession(in project: WorkspaceProject) {
        guard canSave, view.window?.attachedSheet == nil, !preparingWorktrees.contains(project.id) else { return }
        let id = UUID()
        let path = project.path
        let projectID = project.id
        let root = store.url.deletingLastPathComponent().appendingPathComponent("Worktrees", isDirectory: true)
        let connection = document.connections.first { $0.id == project.connectionID }
        guard project.connectionID == nil || connection != nil else {
            showError("Le terminal isolé n’a pas pu être créé", RemoteFailure("La connexion SSH de ce projet est introuvable."))
            return
        }
        preparingWorktrees.insert(projectID)
        updateSidebar(selecting: sidebar.selection as AnyObject?)
        worktreeQueue.async { [weak self] in
            let result = Result {
                if let connection {
                    return try RemoteExecution.createWorktree(connection, projectPath: path, projectID: projectID, sessionID: id)
                }
                return try GitWorktree.create(projectPath: path, projectID: projectID, sessionID: id, under: root)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                preparingWorktrees.remove(projectID)
                updateSidebar(selecting: sidebar.selection as AnyObject?)
                guard !isShuttingDown else { return }
                switch result {
                case .success(let creation):
                    guard document.projects.contains(where: { $0.id == projectID }) else {
                        showError("La copie isolée a été conservée", GitWorktree.Failure(message: creation.workspace.path))
                        return
                    }
                    newSession(in: project, id: id, workspace: creation.workspace)
                    if creation.sourceHasChanges {
                        runs[id]?.focusedPane?.terminal.showMessage("Cette copie part de \(creation.workspace.baseCommit.prefix(7)). Les fichiers et les modifications sans commit n’ont pas été copiés.")
                    }
                case .failure(let error): showError("Le terminal isolé n’a pas pu être créé", error)
                }
            }
        }
    }

    func newSession(in project: WorkspaceProject?, id: UUID = UUID(), workspace: IsolatedWorkspace? = nil) {
        guard canSave, workspace != nil || view.window?.attachedSheet == nil else { return }
        leaveTab()
        let record = SessionRecord(id: id, title: defaultTitle(in: project, isolated: workspace != nil), workspace: workspace)
        record.connectionID = project?.connectionID
        if project?.connectionID != nil { record.directory = project?.path }
        if project?.connectionID != nil { record.remoteProjectPath = project?.path }
        open(record, in: project, workspace: workspace)
    }

    /// A session on an SSH machine, in a folder that is not a project.
    func newSession(at directory: String, on connection: SSHConnection) {
        guard canSave, view.window?.attachedSheet == nil else { return }
        leaveTab()
        let record = SessionRecord(title: RemotePath.lastComponent(of: directory))
        record.connectionID = connection.id
        record.directory = directory
        record.remoteProjectPath = directory
        open(record, in: nil, workspace: nil)
    }

    private func open(_ record: SessionRecord, in project: WorkspaceProject?, workspace: IsolatedWorkspace?) {
        let previousSelectedSessionID = document.selectedSessionID
        if let project { project.sessions.append(record) }
        else { document.sessions.append(record) }
        document.selectedSessionID = record.id
        do {
            try store.save(document)
        } catch {
            if let project { project.sessions.removeLast() }
            else { document.sessions.removeLast() }
            document.selectedSessionID = previousSelectedSessionID
            if let workspace {
                showError("La session n’a pas pu être enregistrée", GitWorktree.Failure(message: "\(error.localizedDescription)\nLa copie isolée est conservée dans \(workspace.path)."))
            } else { showError("La session n’a pas pu être enregistrée", error) }
            return
        }
        composer = nil
        updateSidebar(selecting: record, expanding: project)
        render(focus: true)
    }

    func confirmSessionDeletion(_ record: SessionRecord) {
        guard canSave else { return }
        let message = record.workspace == nil
            ? "Ses terminaux et ses agents seront arrêtés. Les fichiers du projet restent sur le disque."
            : "Ses terminaux et ses agents seront arrêtés, et sa copie isolée sera archivée."
        presentDestructiveConfirmation(
            title: "Supprimer la session « \(record.displayTitle) » ?",
            message: message,
            confirmTitle: "Supprimer la session"
        ) { [weak self] in
            self?.deleteSession(record)
        }
    }

    func deleteSession(_ record: SessionRecord, remoteStopped: Bool = false, detachedOffline: Bool = false) {
        guard canSave, let location = sessionIndex[record.id] else { return }
        if !remoteStopped, endRemoteSessions([record], in: location.project, then: { [weak self] offline in
            self?.deleteSession(record, remoteStopped: true, detachedOffline: offline)
        }) { return }
        let project = location.project
        let siblings = project?.sessions ?? document.sessions
        guard let index = siblings.firstIndex(where: { $0.id == record.id }) else { return }
        let scopeConnectionID = effectiveConnectionID(record.connectionID)
        let visibleSiblings = project?.sessions ?? document.sessions.filter {
            $0.spaceID == record.spaceID && effectiveConnectionID($0.connectionID) == scopeConnectionID
        }
        let selectionIndex = visibleSiblings.firstIndex { $0.id == record.id } ?? 0
        let wasSelected = isSelected(record)
        let previousSelection = sidebar.selection as AnyObject?
        let previousSelectedSessionID = document.selectedSessionID
        let previousArchives = document.archivedWorktrees
        if let project { project.sessions.remove(at: index) }
        else { document.sessions.remove(at: index) }
        if document.selectedSessionID == record.id {
            document.selectedSessionID = nil
        }
        if !detachedOffline {
            retainWorktreeArchives([record], project: project, in: &document)
        }
        do {
            try store.save(document)
        } catch {
            if let project { project.sessions.insert(record, at: index) }
            else { document.sessions.insert(record, at: index) }
            document.selectedSessionID = previousSelectedSessionID
            document.archivedWorktrees = previousArchives
            showError("La session n’a pas pu être supprimée", error)
            return
        }

        if detachedOffline {
            detachSessionForRemovedConnection(record)
        } else {
            discardSession(record)
            refreshWorktreeArchives(for: [record])
        }
        let selection: AnyObject?
        if wasSelected {
            let remaining = project?.sessions ?? document.sessions.filter {
                $0.spaceID == record.spaceID && effectiveConnectionID($0.connectionID) == scopeConnectionID
            }
            selection = remaining.isEmpty
                ? project.map { $0 as AnyObject } ?? document.space(withID: record.spaceID)
                : remaining[min(selectionIndex, remaining.count - 1)]
        } else {
            selection = previousSelection
        }
        updateSidebar(selecting: selection)
        render(focus: wasSelected)
    }

    func discardSession(_ record: SessionRecord) {
        fileExplorers.removeValue(forKey: record.id)?.checkpoint()
        gitDiffs.removeValue(forKey: record.id)?.stopMonitoring()
        closeChatableTabs(in: record)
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

    func defaultTitle(in project: WorkspaceProject?, isolated: Bool = false) -> String {
        let titles = Set((project?.sessions ?? document.sessions).map(\.title))
        let base = isolated ? "Terminal isolé" : "Terminal"
        if !titles.contains(base) { return base }
        var index = 2
        while titles.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    func openShell(_ record: SessionRecord, in project: WorkspaceProject?) {
        guard !isShuttingDown, runs[record.id] == nil else { return }
        let connectionID = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
        let connection = document.connections.first { $0.id == connectionID }
        guard connectionID == nil || connection != nil else {
            showError("Le terminal distant n’a pas pu être ouvert", RemoteFailure("La connexion SSH de cette session est introuvable."))
            return
        }
        let run = WorkspaceSession(record: record, project: project, appearance: settings.terminalAppearance, connection: connection)
        runs[record.id] = run
        if run.refreshAgentMetadata() { sidebar.refresh(record) }
        for tab in run.terminalTabs { configureLayout(tab.layout, in: run) }
        refresh(record, focus: true)
        if connection != nil {
            for pane in run.panes.values { launch(pane, in: run) }
        } else if selectedExplorerID(run) == nil, selectedGitDiffID(run) == nil, selectedChatableTabID(run) == nil, record.selectedChromeTabID == nil, let pane = run.focusedPane {
            launch(pane, in: run)
        }
    }

    func configureLayout(_ layout: TerminalSplitView, in run: WorkspaceSession) {
        layout.onActivePaneChanged = { [weak self, weak run] id in
            guard let self, let run, let pane = run.panes[id] else { return }
            if pane.state == .saved { launch(pane, in: run) }
            else { reconnectPausedRemotePaneIfNeeded(pane, in: run) }
            persistTerminalState(run)
            refreshSidebarAgents()
        }
        layout.onPaneFocused = { [weak self, weak run] id in
            guard let self, let run, let pane = run.panes[id] else { return }
            reconnectPausedRemotePaneIfNeeded(pane, in: run)
        }
        layout.onSplit = { [weak self, weak run] id, direction in
            guard let self, let run, let pane = run.addPane(beside: id, direction: direction) else { return }
            launch(pane, in: run)
            refresh(run.record)
        }
        layout.onClosePane = { [weak self, weak run] id in
            guard let self, let run, let pane = run.panes[id] else { return }
            removePane(pane, from: run)
        }
    }

    var selectedRun: WorkspaceSession? {
        guard activeTab == nil, composer == nil, let record = sidebar.selection as? SessionRecord else { return nil }
        return runs[record.id]
    }

    func newTerminalTab() {
        guard view.window?.attachedSheet == nil, let run = selectedRun else { return }
        let pane = run.addTerminalTab()
        configureLayout(run.layout, in: run)
        render(focus: true)
        launch(pane, in: run)
    }

    func selectTerminalTab(_ id: UUID) {
        if selectGitDiff(id) { return }
        if selectFileExplorer(id) { return }
        if selectChatableTab(id) { return }
        if selectChromeTab(id) { return }
        guard view.window?.attachedSheet == nil, let run = selectedRun, run.selectTab(id) else { return }
        render(focus: true)
        if let pane = run.focusedPane { reconnectPausedRemotePaneIfNeeded(pane, in: run) }
        persistTerminalState(run)
        refreshSidebarAgents()
    }

    func closeTerminalTab(_ id: UUID, remoteStopped: Bool = false) {
        if closeGitDiff(id) { return }
        if closeFileExplorer(id) { return }
        if closeChatableTab(id) { return }
        if closeChromeTab(id) { return }
        guard view.window?.attachedSheet == nil, let run = selectedRun else { return }
        if !remoteStopped, let connection = run.connection,
           let tab = run.terminalTabs.first(where: { $0.id == id }), run.terminalTabs.count > 1 {
            endRemotePanes(connection, ids: Array(tab.paneIDs)) { [weak self] in
                guard let self, runs[run.record.id] === run else { return }
                finishClosingTab(id, in: run)
            }
            return
        }
        finishClosingTab(id, in: run)
    }

    func finishClosingTab(_ id: UUID, in run: WorkspaceSession) {
        let nextTab = prepareNeighborSelection(beforeClosing: id, in: run.record)
        let removed = run.removeTab(id)
        guard !removed.isEmpty else { return }
        for pane in removed {
            AgentBrowserCoordinator.shared.revoke(pane.id)
            closeChromeTabs(ownedBy: pane.id, in: run.record)
            pane.cancelIdentityProbe()
            pane.cancelRemoteReconnect()
            pane.terminal.onExit = nil
            pane.terminal.stop()
        }
        applyNeighborSelection(nextTab, in: run.record)
        refresh(run.record, focus: true)
    }

    func launch(_ pane: WorkspacePane, in run: WorkspaceSession, prepared: Bool = false) {
        guard !isShuttingDown, !pane.hasLaunched else { return }
        pane.hasLaunched = true
        pane.state = .running
        pane.remoteReconnectSuppressed = false
        pane.remoteConnected = false
        pane.remoteLaunchedAt = nil
        pane.terminal.view.onCreateProject = { [weak self, weak run, weak pane] in
            guard let self, let run, let pane else { return }
            createProject(from: pane, in: run)
        }
        pane.terminal.view.onOpenInFinder = run.connection == nil ? { [weak self, weak run, weak pane] in
            guard let self, let run, let pane else { return }
            openInFinder(pane: pane, in: run)
        } : nil
        pane.terminal.onTitle = run.connection != nil ? { [weak self, weak run, weak pane] title in
            guard let self, let run, let pane, !isShuttingDown,
                  runs[run.record.id] === run, run.panes[pane.id] === pane, pane.state == .running else { return }
            if title == "Mimpli remote ready" {
                pane.remoteConnected = true
                pane.remoteReconnectAttempt = 0
            }
        } : nil
        pane.terminal.onProgramUpdate = { [weak self, weak run, weak pane] program, title in
            guard let self, let run, let pane else { return }
            updateProgram(program, title: title, for: pane, in: run)
        }
        pane.terminal.onChatableOpen = { [weak self, weak run, weak pane] payload in
            guard let self, let run, let pane else { return }
            handleChatableOSC(payload, from: pane, in: run)
        }
        pane.terminal.onExit = { [weak self, weak run, weak pane] status in
            guard let self, let run, let pane else { return }
            shellExited(pane, in: run, status: status)
        }

        if let connection = run.connection {
            let startingDirectory = pane.savedDirectory ?? run.workingDirectory
            let sourceID = pane.remoteSplitSourceID
            let resolveAndStart: () -> Void = { [weak self, weak run, weak pane] in
                guard let self, let run, let pane, !isShuttingDown,
                      runs[run.record.id] === run, run.panes[pane.id] === pane, pane.state == .running else { return }
                guard let sourceID else {
                    startRemoteSSH(pane, connection: connection, directory: startingDirectory, in: run)
                    return
                }
                remoteQueue.async { [weak self, weak run, weak pane] in
                    let dirResult = Result { try RemoteExecution.terminalDirectory(connection, paneID: sourceID) }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let run, let pane, !isShuttingDown,
                              runs[run.record.id] === run, run.panes[pane.id] === pane, pane.state == .running else { return }
                        switch dirResult {
                        case .success(let directory):
                            startRemoteSSH(pane, connection: connection, directory: directory, in: run)
                        case .failure:
                            // The split source tmux pane may already have exited; fall back to startingDirectory cleanly.
                            pane.remoteSplitSourceID = nil
                            startRemoteSSH(pane, connection: connection, directory: startingDirectory, in: run)
                        }
                    }
                }
            }
            if prepared {
                resolveAndStart()
                return
            }
            pane.terminal.showMessage("Connexion à \(connection.name)…")
            remotePrepareCoalescer.prepare(connection) { [weak self, weak run, weak pane] prepareResult in
                guard let self, let run, let pane, !isShuttingDown,
                      runs[run.record.id] === run, run.panes[pane.id] === pane, pane.state == .running else { return }
                switch prepareResult {
                case .failure(let error):
                    handleRemoteLaunchFailure(error, for: pane, in: run)
                case .success:
                    resolveAndStart()
                }
            }
            return
        }
        do {
            let directory = pane.savedDirectory ?? run.workingDirectory
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
                  isDirectory.boolValue else { throw CocoaError(.fileNoSuchFile) }
            let environment = try AgentBrowserCoordinator.shared.environment(session: pane.id, label: run.agentTitle(for: pane), workspace: run.record.id)
                .merging(MimpliControlCoordinator.shared.environment) { _, control in control }
                .merging(["MIMPLI_PANE_ID": pane.id.uuidString]) { _, value in value }
            let shell = TerminalPane.loginShell
            let resumeConversation: SavedAgentConversation?
            if let saved = pane.resumeConversation {
                switch saved.agent {
                case .codex:
                    resumeConversation = saved
                case .claude:
                    let projectsDir = claudeIdentity.resolvedHome.appendingPathComponent("projects", isDirectory: true)
                    if FileManager.default.fileExists(atPath: projectsDir.path)
                        && !claudeIdentity.hasTranscript(for: saved.id, cwd: directory) {
                        pane.resumeConversation = nil
                        resumeConversation = nil
                    } else {
                        resumeConversation = saved
                    }
                case .agy:
                    let conversationsDir = agyTitles.resolvedHome.appendingPathComponent("conversations", isDirectory: true)
                    if FileManager.default.fileExists(atPath: conversationsDir.path)
                        && !agyTitles.hasConversation(saved.id) {
                        pane.resumeConversation = nil
                        resumeConversation = nil
                    } else {
                        resumeConversation = saved
                    }
                case .opencode, .pi:
                    resumeConversation = saved
                }
            } else {
                resumeConversation = nil
            }
            let arguments = resumeConversation.map {
                AgentCommands.resumeArguments(conversation: $0, directory: directory, shell: shell)
            }
            try pane.terminal.launch(shell: shell, directory: directory, environment: environment, arguments: arguments)
        } catch {
            pane.state = .failed
            pane.terminal.showMessage("Le shell n’a pas pu être ouvert : \(error.localizedDescription)")
            refresh(run.record)
        }
    }

    func shellExited(_ pane: WorkspacePane, in run: WorkspaceSession, status: Int32) {
        guard !isShuttingDown, runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
        if run.connection != nil {
            handleRemoteShellExit(pane, in: run, status: status)
            return
        }
        AgentBrowserCoordinator.shared.revoke(pane.id)
        if pane.restartRequested {
            restartPane(pane, in: run)
            return
        }
        if run.panes.count > 1 {
            removePane(pane, from: run)
            return
        }

        if composer == nil, isSelected(run.record) {
            let stopped = pane.state == .stopping
            if stopped || !pane.restartedAfterExit || pane.terminal.hasUserInput {
                restartPane(pane, in: run, restartedAfterExit: !stopped)
                return
            }
            pane.state = .failed
            pane.terminal.showMessage("Le shell s’est encore arrêté avant toute saisie (\(ProcessExit.description(status))). Choisissez Ouvrir le shell dans le menu de la session pour réessayer.")
        } else if run.record.chatableTabs?.isEmpty == false {
            pane.cancelIdentityProbe()
            pane.state = .saved
            pane.program = nil
        } else {
            fileExplorers.removeValue(forKey: run.record.id)?.checkpoint()
            gitDiffs.removeValue(forKey: run.record.id)?.stopMonitoring()
            runs.removeValue(forKey: run.record.id)
        }
        refresh(run.record)
    }

    func restartPane(_ pane: WorkspacePane, in run: WorkspaceSession, restartedAfterExit: Bool = false) {
        let replacement = run.replace(pane, restartedAfterExit: restartedAfterExit)
        refresh(run.record, focus: run.layout.activeID == pane.id)
        launch(replacement, in: run)
    }

    func removePane(_ pane: WorkspacePane, from run: WorkspaceSession, remoteStopped: Bool = false) {
        guard !isShuttingDown, runs[run.record.id] === run, run.panes[pane.id] === pane, run.panes.count > 1 else { return }
        if !remoteStopped, let connection = run.connection {
            endRemotePanes(connection, ids: [pane.id]) { [weak self] in
                self?.removePane(pane, from: run, remoteStopped: true)
            }
            return
        }
        let wasActive = run.focusedPane?.id == pane.id
        AgentBrowserCoordinator.shared.revoke(pane.id)
        closeChromeTabs(ownedBy: pane.id, in: run.record)
        pane.cancelIdentityProbe()
        pane.cancelRemoteReconnect()
        pane.terminal.onExit = nil
        pane.terminal.stop()
        run.removePane(pane)
        refresh(run.record, focus: isSelected(run.record) && wasActive)
    }

    func sessionActionLabel(_ record: SessionRecord) -> String? {
        if record.connectionID != nil {
            guard let run = runs[record.id] else { return "Reconnecter" }
            if isSelected(record), composer == nil, run.focusedPane?.state == .failed { return "Reconnecter" }
            return run.hasActiveShell ? "Déconnecter" : "Reconnecter"
        }
        guard let run = runs[record.id] else { return "Ouvrir le shell" }
        if isSelected(record), composer == nil, let pane = run.focusedPane {
            switch pane.state {
            case .running: return run.panes.count > 1 ? "Relancer le panneau" : "Relancer le shell"
            case .stopping: return nil
            case .failed: return "Ouvrir le shell"
            case .saved: return "Ouvrir le shell"
            }
        }
        if run.panes.values.contains(where: { $0.state == .running }) {
            return run.panes.count > 1 ? "Arrêter la session" : "Arrêter le shell"
        }
        return run.hasActiveShell ? nil : "Ouvrir le shell"
    }

    func performSessionAction(_ record: SessionRecord) {
        guard let run = runs[record.id] else {
            if let location = sessionIndex[record.id] { openShell(record, in: location.project) }
            return
        }
        if run.connection != nil {
            if isSelected(record), composer == nil, run.focusedPane?.state == .failed {
                for pane in Array(run.panes.values) where pane.state == .failed {
                    reconnectRemotePane(pane, in: run)
                }
            } else if run.hasActiveShell {
                stopPanes(Array(run.panes.values), in: run)
            } else {
                for pane in Array(run.panes.values) where pane.state != .running {
                    reconnectRemotePane(pane, in: run)
                }
            }
            return
        }
        if isSelected(record), composer == nil, let pane = run.focusedPane {
            switch pane.state {
            case .running:
                pane.restartRequested = true
                stopPanes([pane], in: run)
            case .failed: restartPane(pane, in: run)
            case .saved: launch(pane, in: run)
            case .stopping: break
            }
        } else if run.hasActiveShell {
            stopPanes(Array(run.panes.values), in: run)
        } else if let pane = run.focusedPane {
            if pane.state == .saved {
                launch(pane, in: run)
            } else {
                restartPane(pane, in: run)
            }
        }
    }

    func stopPanes(_ panes: [WorkspacePane], in run: WorkspaceSession) {
        if run.connection != nil {
            for pane in panes {
                pane.cancelRemoteReconnect()
                pane.remoteReconnectSuppressed = true
                if pane.state == .running {
                    AgentBrowserCoordinator.shared.revoke(pane.id)
                    pane.cancelIdentityProbe()
                    pane.state = .stopping
                    pane.terminal.onExit = nil
                    pane.terminal.stop()
                    pane.state = .failed
                    pane.program = nil
                    pane.terminal.showMessage("Déconnecté. Appuyez sur Entrée ou choisissez Reconnecter dans le menu de la session pour retrouver ce terminal distant.")
                    installManualReconnectTrigger(for: pane, in: run)
                }
            }
            refresh(run.record)
            return
        }
        for pane in panes where pane.state == .running {
            AgentBrowserCoordinator.shared.revoke(pane.id)
            pane.cancelIdentityProbe()
            pane.state = .stopping
            pane.terminal.stop()
        }
        refresh(run.record)
    }
}
