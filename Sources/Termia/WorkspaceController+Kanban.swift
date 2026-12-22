import AppKit
import MimpliControlCore

extension WorkspaceController {
    func configureKanban() {
        detail.kanban.onCreateTicket = { [weak self] draft in
            self?.createKanbanTicket(from: draft)
        }
        detail.kanban.onUpdateTicket = { [weak self] id, draft in
            self?.updateKanbanTicket(id: id, draft: draft)
        }
        detail.kanban.onMoveTicket = { [weak self] id, status, index in
            self?.moveKanbanTicket(id: id, to: status, index: index)
        }
        detail.kanban.onDeleteTicket = { [weak self] id in
            self?.deleteKanbanTicket(id: id)
        }
        detail.kanban.onDeleteTickets = { [weak self] ids in
            self?.deleteKanbanTickets(ids: ids)
        }
        detail.kanban.onOpenURL = { [weak self] url in
            guard let self, KanbanTicket.validWebURL(url.absoluteString) != nil else { return }
            _ = openExternalURL(url)
        }
        detail.kanban.onToggleProjectPause = { [weak self] name, path, paused in
            self?.setKanbanProjectPaused(paused, name: name, path: path)
        }
        detail.kanban.onToggleAllPause = { [weak self] paused, clearProjects in
            self?.setKanbanAllPaused(paused, clearProjects: clearProjects)
        }
        detail.kanban.onToggleTicketPause = { [weak self] id, paused in
            self?.setKanbanTicketPaused(id: id, paused: paused)
        }
        detail.kanban.onResumeTicket = { [weak self] id in
            self?.resumeKanbanTicket(id: id)
        }
        detail.kanban.onOpenSFSettings = { [weak self] projectName in
            self?.showSoftwareFactorySettings(projectName: projectName)
        }
        detail.kanban.onSelectProjectColor = { [weak self] projectKey, color in
            self?.setKanbanProjectColor(color, projectKey: projectKey)
        }
        detail.kanban.onSelectMachine = { [weak self] connectionID in
            self?.selectKanbanMachine(connectionID: connectionID)
        }
        detail.kanban.onRefreshRemote = { [weak self] in
            self?.reloadRemoteKanban(force: true)
        }
        detail.kanban.onVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            let becameVisible = visible && !self.kanbanViewVisible
            self.kanbanViewVisible = visible
            self.reconcileRemoteKanbanPolling()
            if becameVisible && self.kanbanTarget.isRemote && self.activeTab == .kanban {
                self.reloadRemoteKanban(force: false)
            }
        }
        detail.settingsPanel.onSelectSoftwareFactoryMachine = { [weak self] connectionID in
            self?.selectKanbanMachine(connectionID: connectionID)
        }
        kanbanWatcher.onChange = { [weak self] in
            self?.reloadKanbanFromDisk()
        }
    }

    func loadKanban() {
        detail.kanban.remoteBridge = remoteKanbanBridge
        reloadKanbanFromDisk(allowRetry: false)
        kanbanWatcher.watch(fileURL: kanbanStore.url)
        if let savedID = settings.kanbanConnectionID,
           let conn = document.connections.first(where: { $0.id == savedID }) {
            kanbanTarget = .remote(conn)
        } else {
            kanbanTarget = .local
        }
        syncKanbanConnections()
        refreshKanbanUI()
    }

    func stopKanban() {
        kanbanRetryWork?.cancel()
        kanbanRetryWork = nil
        kanbanWatcher.stop()
        invalidateRemoteKanbanPollTimer()
    }

    func showKanban() {
        detail.kanban.defaultCreateProjectID = activeSidebarProjectID()
        syncKanbanConnections()
        if kanbanTarget.isRemote {
            showTab(.kanban)
            refreshKanbanUI()
            if !remoteKanbanInFlight {
                reloadRemoteKanban(force: false)
            }
        } else {
            reloadKanbanFromDisk(allowRetry: false)
            showTab(.kanban)
            refreshKanbanUI()
        }
        detail.kanban.focusBoard()
    }

    var displayedKanbanDocument: KanbanBoardDocument {
        kanbanTarget.isRemote ? remoteKanbanDocument : kanbanDocument
    }

    func syncKanbanConnections() {
        if case .remote(let current) = kanbanTarget {
            if let updated = document.connections.first(where: { $0.id == current.id }) {
                kanbanTarget = .remote(updated)
            } else {
                kanbanTarget = .local
                settings.kanbanConnectionID = nil
                remoteKanbanGeneration += 1
                remoteKanbanDocument = KanbanBoardDocument()
                remoteKanbanProjects = []
                remoteKanbanFingerprint = nil
                invalidateRemoteKanbanPollTimer()
                detail.kanban.setRemoteSyncState(.idle)
            }
        }
        detail.kanban.remoteBridge = remoteKanbanBridge
        detail.softwareFactory.remoteBridge = remoteKanbanBridge
        detail.settingsPanel.sfSettingsStore.remoteBridge = remoteKanbanBridge
        detail.kanban.updateMachines(document.connections, selected: kanbanTarget)
        detail.softwareFactory.updateMachines(document.connections, selected: kanbanTarget)
        detail.settingsPanel.updateSoftwareFactoryMachines(document.connections, selected: kanbanTarget)
    }

    func selectKanbanMachine(connectionID: UUID?) {
        let nextTarget: KanbanMachineTarget
        if let connectionID, let conn = document.connections.first(where: { $0.id == connectionID }) {
            nextTarget = .remote(conn)
        } else {
            nextTarget = .local
        }
        guard nextTarget != kanbanTarget else { return }

        kanbanTarget = nextTarget
        settings.kanbanConnectionID = nextTarget.connectionID
        remoteKanbanGeneration += 1
        remoteKanbanInFlight = false
        remoteKanbanPendingPoll = false
        remoteKanbanFingerprint = nil
        remoteKanbanDocument = KanbanBoardDocument()
        remoteKanbanProjects = []

        detail.kanban.updateMachines(document.connections, selected: kanbanTarget)
        detail.softwareFactory.updateMachines(document.connections, selected: kanbanTarget)
        detail.settingsPanel.updateSoftwareFactoryMachines(document.connections, selected: kanbanTarget)

        switch kanbanTarget {
        case .local:
            invalidateRemoteKanbanPollTimer()
            detail.kanban.setRemoteSyncState(.idle)
            reloadKanbanFromDisk(allowRetry: false)
            refreshKanbanUI()
        case .remote:
            detail.kanban.setRemoteSyncState(.loading)
            refreshKanbanUI()
            reloadRemoteKanban(force: true)
            reconcileRemoteKanbanPolling()
        }
    }

    func reconcileRemoteKanbanPolling() {
        let shouldPoll = kanbanTarget.isRemote && activeTab == .kanban && kanbanViewVisible
        if shouldPoll {
            guard remoteKanbanPollTimer == nil else { return }
            let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
                self?.reloadRemoteKanban(force: false)
            }
            RunLoop.main.add(timer, forMode: .common)
            remoteKanbanPollTimer = timer
        } else {
            invalidateRemoteKanbanPollTimer()
        }
    }

    private func invalidateRemoteKanbanPollTimer() {
        remoteKanbanPollTimer?.invalidate()
        remoteKanbanPollTimer = nil
    }

    func reloadRemoteKanban(force: Bool) {
        guard case .remote(let connection) = kanbanTarget else { return }
        if remoteKanbanInFlight {
            remoteKanbanPendingPoll = true
            return
        }
        remoteKanbanInFlight = true
        let generation = remoteKanbanGeneration
        let previousFingerprint = force ? nil : remoteKanbanFingerprint
        let bridge = remoteKanbanBridge
        if force || remoteKanbanFingerprint == nil {
            detail.kanban.setRemoteSyncState(.loading)
        }

        remoteQueue.async { [weak self] in
            let outcome: Result<RemoteKanbanLoadResult, Error>
            do {
                let loaded = try bridge.loadBoard(connection, previousFingerprint: previousFingerprint)
                outcome = .success(loaded)
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.remoteKanbanGeneration == generation else { return }
                self.remoteKanbanInFlight = false
                switch outcome {
                case .success(let loaded):
                    self.remoteKanbanFingerprint = loaded.fingerprint
                    let projectsChanged = self.remoteKanbanProjects != loaded.projects
                    self.remoteKanbanProjects = loaded.projects
                    var boardChanged = false
                    if !loaded.unchanged, let doc = loaded.document {
                        if self.remoteKanbanDocument != doc {
                            self.remoteKanbanDocument = doc
                            boardChanged = true
                        }
                    }
                    self.detail.kanban.setRemoteSyncState(.idle)
                    if boardChanged || projectsChanged || force {
                        self.refreshKanbanUI()
                    }
                case .failure(let error):
                    self.detail.kanban.setRemoteSyncState(.error(error.localizedDescription))
                }
                if self.remoteKanbanPendingPoll {
                    self.remoteKanbanPendingPoll = false
                    self.reloadRemoteKanban(force: false)
                }
            }
        }
    }

    func kanbanProjectOptions(for target: KanbanMachineTarget) -> [KanbanProjectOption] {
        switch target {
        case .local:
            return document.activeProjects
                .filter { $0.connectionID == nil }
                .map { KanbanProjectOption(id: $0.id, name: $0.name, path: $0.path) }
        case .remote(let connection):
            var result: [KanbanProjectOption] = []
            var seenPaths = Set<String>()
            for project in document.activeProjects where project.connectionID == connection.id {
                let norm = KanbanTicket.standardizedPath(project.path)
                if seenPaths.insert(norm).inserted {
                    result.append(KanbanProjectOption(id: project.id, name: project.name, path: project.path))
                }
            }
            for remote in remoteKanbanProjects {
                let norm = KanbanTicket.standardizedPath(remote.path)
                guard seenPaths.insert(norm).inserted else { continue }
                let id = remote.id.flatMap(UUID.init(uuidString:))
                    ?? RemoteKanbanBridge.stableProjectUUID(connectionID: connection.id, path: remote.path)
                result.append(KanbanProjectOption(id: id, name: remote.name, path: remote.path))
            }
            return result
        }
    }

    func refreshKanbanUI() {
        let options = kanbanProjectOptions(for: kanbanTarget)
        let activeDoc = displayedKanbanDocument
        detail.kanban.update(
            tickets: activeDoc.tickets,
            projects: options,
            pauseState: activeDoc.effectivePause,
            projectColors: activeDoc.projectColors
        )
    }

    func reloadKanbanFromDisk(allowRetry: Bool = true) {
        kanbanRetryWork?.cancel()
        kanbanRetryWork = nil
        do {
            let loaded = try kanbanStore.load()
            if loaded.rawData == kanbanLastRawData && loaded.document == kanbanDocument {
                return
            }
            kanbanLastRawData = loaded.rawData
            if kanbanDocument != loaded.document {
                kanbanDocument = loaded.document
                if !kanbanTarget.isRemote {
                    refreshKanbanUI()
                }
            }
        } catch {
            // An external writer may still be flushing a non-atomic write; retry briefly before giving up.
            guard allowRetry else { return }
            let retry = DispatchWorkItem { [weak self] in
                self?.reloadKanbanFromDisk(allowRetry: false)
            }
            kanbanRetryWork = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: retry)
        }
    }

    private func activeSidebarProjectID() -> UUID? {
        if let project = sidebar.selection as? WorkspaceProject {
            guard project.archivedAt == nil, project.connectionID == kanbanTarget.connectionID else { return nil }
            return project.id
        }
        if let session = sidebar.selection as? SessionRecord,
           let project = project(containing: session),
           project.archivedAt == nil,
           project.connectionID == kanbanTarget.connectionID {
            return project.id
        }
        return nil
    }

    func applyKanbanMutation(_ transform: (inout KanbanBoardDocument) throws -> Void) throws {
        let result = try kanbanStore.mutate(transform)
        kanbanDocument = result.document
        kanbanLastRawData = result.rawData
        if !kanbanTarget.isRemote {
            refreshKanbanUI()
        }
    }

    private func runRemoteKanbanMutation(
        errorTitle: String,
        operation: @escaping @Sendable (SSHConnection, RemoteKanbanBridge) throws -> RemoteKanbanMutateResult,
        onSuccess: @escaping () -> Void = {}
    ) {
        guard case .remote(let connection) = kanbanTarget else { return }
        let generation = remoteKanbanGeneration
        let bridge = remoteKanbanBridge
        detail.kanban.setRemoteSyncState(.loading)
        remoteQueue.async { [weak self] in
            let outcome: Result<RemoteKanbanMutateResult, Error>
            do {
                outcome = .success(try operation(connection, bridge))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.remoteKanbanGeneration == generation else { return }
                switch outcome {
                case .success(let result):
                    self.remoteKanbanDocument = result.document
                    self.remoteKanbanFingerprint = result.fingerprint
                    self.detail.kanban.setRemoteSyncState(.idle)
                    self.refreshKanbanUI()
                    onSuccess()
                case .failure(let error):
                    self.detail.kanban.setRemoteSyncState(.error(error.localizedDescription))
                    self.showError(errorTitle, error)
                }
            }
        }
    }

    func createKanbanTicket(from draft: KanbanTicketDraft) {
        let content = KanbanTicket.splitRequest(draft.request)
        guard !content.title.isEmpty else { return }
        let now = Date()
        let ticket = KanbanTicket(
            title: content.title,
            description: content.description,
            status: draft.status,
            projectID: draft.projectID,
            projectName: draft.projectName,
            projectPath: draft.projectPath,
            progress: draft.progress,
            prURL: draft.prURL,
            branch: draft.branch,
            jobID: draft.jobID,
            paused: draft.paused,
            needsAttention: draft.needsAttention,
            error: draft.error,
            reviewFeedback: draft.reviewFeedback,
            replies: draft.addedReply.map { [$0] } ?? [],
            createdAt: now,
            updatedAt: now
        )
        if kanbanTarget.isRemote {
            runRemoteKanbanMutation(errorTitle: "La tâche n’a pas pu être enregistrée") { connection, bridge in
                try bridge.createTicket(connection, ticket: ticket)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketCreated(ticket)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                doc.tickets.append(ticket)
            }
            detail.kanban.handleTicketCreated(ticket)
        } catch {
            showError("La tâche n’a pas pu être enregistrée", error)
        }
    }

    func createKanbanTickets(
        from drafts: [KanbanTicketDraft],
        target explicitTarget: KanbanMachineTarget? = nil,
        completion: @escaping ([KanbanTicket]) -> Void
    ) {
        let activeTarget = explicitTarget ?? kanbanTarget
        let now = Date()
        let tickets: [KanbanTicket] = drafts.compactMap { draft in
            let content = KanbanTicket.splitRequest(draft.request)
            guard !content.title.isEmpty else { return nil }
            return KanbanTicket(
                title: content.title,
                description: content.description,
                status: draft.status,
                projectID: draft.projectID,
                projectName: draft.projectName,
                projectPath: draft.projectPath,
                progress: draft.progress,
                prURL: draft.prURL,
                branch: draft.branch,
                jobID: draft.jobID,
                paused: draft.paused,
                needsAttention: draft.needsAttention,
                error: draft.error,
                reviewFeedback: draft.reviewFeedback,
                replies: draft.addedReply.map { [$0] } ?? [],
                createdAt: now,
                updatedAt: now
            )
        }
        guard !tickets.isEmpty else {
            completion([])
            return
        }
        if case .remote(let connection) = activeTarget {
            let generation = remoteKanbanGeneration
            let matchesCurrentRemote = (kanbanTarget == activeTarget)
            let bridge = remoteKanbanBridge
            if matchesCurrentRemote {
                detail.kanban.setRemoteSyncState(.loading)
            }
            remoteQueue.async { [weak self] in
                var created: [KanbanTicket] = []
                var lastResult: RemoteKanbanMutateResult?
                var firstError: Error?
                for ticket in tickets {
                    do {
                        lastResult = try bridge.createTicket(connection, ticket: ticket)
                        created.append(ticket)
                    } catch {
                        if firstError == nil { firstError = error }
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        completion(created)
                        return
                    }
                    if matchesCurrentRemote && self.remoteKanbanGeneration == generation {
                        if let lastResult {
                            self.remoteKanbanDocument = lastResult.document
                            self.remoteKanbanFingerprint = lastResult.fingerprint
                        }
                        if let firstError {
                            self.detail.kanban.setRemoteSyncState(.error(firstError.localizedDescription))
                            self.showError("La tâche n’a pas pu être enregistrée", firstError)
                        } else {
                            self.detail.kanban.setRemoteSyncState(.idle)
                        }
                        self.refreshKanbanUI()
                        if let last = created.last {
                            self.detail.kanban.handleTicketCreated(last)
                        }
                    } else if let firstError {
                        self.showError("La tâche n’a pas pu être enregistrée", firstError)
                    }
                    completion(created)
                }
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                doc.tickets.append(contentsOf: tickets)
            }
            if let last = tickets.last {
                detail.kanban.handleTicketCreated(last)
            }
            completion(tickets)
        } catch {
            showError("La tâche n’a pas pu être enregistrée", error)
            completion([])
        }
    }

    func updateKanbanTicket(id: UUID, draft: KanbanTicketDraft) {
        let content = KanbanTicket.splitRequest(draft.request)
        guard !content.title.isEmpty else { return }
        if kanbanTarget.isRemote {
            let now = Date()
            runRemoteKanbanMutation(errorTitle: "La tâche n’a pas pu être modifiée") { connection, bridge in
                try bridge.updateTicket(connection, id: id, title: content.title, description: content.description, draft: draft, updatedAt: now)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketUpdated(id: id)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                guard let index = doc.tickets.firstIndex(where: { $0.id == id }) else { return }
                var ticket = doc.tickets[index]
                let changed = draft.changedFields
                func shouldApply(_ field: String) -> Bool {
                    changed == nil || changed!.contains(field)
                }
                ticket.title = content.title
                ticket.description = content.description
                if shouldApply("status") {
                    ticket.status = draft.status
                }
                ticket.projectID = draft.projectID
                ticket.projectName = KanbanTicket.cleanedOptional(draft.projectName)
                ticket.projectPath = KanbanTicket.cleanedOptional(draft.projectPath)
                if shouldApply("progress") {
                    ticket.progress = KanbanTicket.cleanedOptional(draft.progress)
                }
                if shouldApply("pr_url") {
                    let previousPrimary = ticket.prURL ?? ticket.prURLs.first
                    let cleanedPR = KanbanTicket.cleanedOptional(draft.prURL)
                    var remaining = ticket.prURLs.filter { $0 != previousPrimary }
                    if let cleanedPR {
                        remaining = KanbanTicket.normalizedURLs(remaining, primary: cleanedPR)
                    }
                    ticket.prURL = cleanedPR ?? remaining.first
                    ticket.prURLs = remaining
                }
                if shouldApply("branch") {
                    ticket.branch = KanbanTicket.cleanedOptional(draft.branch)
                }
                if let draftJobID = KanbanTicket.cleanedOptional(draft.jobID) {
                    ticket.jobID = draftJobID
                }
                if shouldApply("paused") {
                    ticket.paused = draft.paused
                }
                if shouldApply("needs_attention") {
                    ticket.needsAttention = draft.needsAttention
                }
                if shouldApply("error") {
                    ticket.error = KanbanTicket.cleanedOptional(draft.error)
                }
                if let addedReply = draft.addedReply {
                    ticket.replies.append(addedReply)
                    if ticket.jobID != nil && ticket.status != .done && ticket.status != .rejected {
                        ticket.reviewFeedback = KanbanTicket.mergedFeedback(ticket.reviewFeedback, appending: addedReply.text)
                    }
                } else if let reviewFeedback = KanbanTicket.cleanedOptional(draft.reviewFeedback) {
                    ticket.reviewFeedback = reviewFeedback
                }
                ticket.updatedAt = Date()
                doc.tickets[index] = ticket
            }
            detail.kanban.handleTicketUpdated(id: id)
        } catch {
            showError("La tâche n’a pas pu être modifiée", error)
        }
    }

    func moveKanbanTicket(id: UUID, to status: KanbanStatus, index targetIndex: Int?) {
        if kanbanTarget.isRemote {
            let visibleIDs = detail.kanban.filteredTickets.map(\.id)
            let now = Date()
            runRemoteKanbanMutation(errorTitle: "La tâche n’a pas pu être déplacée") { connection, bridge in
                try bridge.moveTicket(connection, id: id, to: status, targetIndex: targetIndex, visibleIDs: visibleIDs, updatedAt: now)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketMoved(id: id, to: status)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                guard let sourceIndex = doc.tickets.firstIndex(where: { $0.id == id }) else { return }
                var ticket = doc.tickets.remove(at: sourceIndex)
                ticket.status = status
                ticket.updatedAt = Date()

                if let targetIndex {
                    let visibleIDs = Set(detail.kanban.filteredTickets.map(\.id))
                    let columnIndices = doc.tickets.enumerated().compactMap { offset, item in
                        item.status == status && (visibleIDs.isEmpty || visibleIDs.contains(item.id)) ? offset : nil
                    }
                    if targetIndex < columnIndices.count {
                        doc.tickets.insert(ticket, at: columnIndices[targetIndex])
                    } else if let last = columnIndices.last {
                        doc.tickets.insert(ticket, at: last + 1)
                    } else {
                        doc.tickets.append(ticket)
                    }
                } else {
                    doc.tickets.append(ticket)
                }
            }
            detail.kanban.handleTicketMoved(id: id, to: status)
        } catch {
            showError("La tâche n’a pas pu être déplacée", error)
        }
    }

    func deleteKanbanTicket(id: UUID) {
        if kanbanTarget.isRemote {
            runRemoteKanbanMutation(errorTitle: "La tâche n’a pas pu être supprimée") { connection, bridge in
                try bridge.deleteTicket(connection, id: id)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketDeleted()
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                doc.tickets.removeAll { $0.id == id }
            }
            detail.kanban.handleTicketDeleted()
        } catch {
            showError("La tâche n’a pas pu être supprimée", error)
        }
    }

    func deleteKanbanTickets(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        if kanbanTarget.isRemote {
            runRemoteKanbanMutation(errorTitle: "Les tâches n’ont pas pu être supprimées") { connection, bridge in
                try bridge.deleteTickets(connection, ids: ids)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketDeleted()
            }
            return
        }
        let idSet = Set(ids)
        do {
            try applyKanbanMutation { doc in
                doc.tickets.removeAll { idSet.contains($0.id) }
            }
            detail.kanban.handleTicketDeleted()
        } catch {
            showError("Les tâches n’ont pas pu être supprimées", error)
        }
    }

    func setKanbanProjectPaused(_ paused: Bool, name: String, path: String?) {
        if kanbanTarget.isRemote {
            let now = Date()
            runRemoteKanbanMutation(errorTitle: "La pause n’a pas pu être modifiée") { connection, bridge in
                try bridge.setProjectPaused(connection, paused: paused, name: name, path: path, updatedAt: now)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                var state = doc.effectivePause
                state.setProjectPaused(paused, name: name, path: path)
                doc.pause = state
            }
        } catch {
            showError("La pause n’a pas pu être modifiée", error)
        }
    }

    func setKanbanAllPaused(_ paused: Bool, clearProjects: Bool = false) {
        if kanbanTarget.isRemote {
            let now = Date()
            runRemoteKanbanMutation(errorTitle: "La pause n’a pas pu être modifiée") { connection, bridge in
                try bridge.setAllPaused(connection, paused: paused, clearProjects: clearProjects, updatedAt: now)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                var state = doc.effectivePause
                state.setAllPaused(paused, clearProjects: clearProjects)
                doc.pause = state
            }
        } catch {
            showError("La pause n’a pas pu être modifiée", error)
        }
    }

    func setKanbanTicketPaused(id: UUID, paused: Bool) {
        if kanbanTarget.isRemote {
            let now = Date()
            runRemoteKanbanMutation(errorTitle: "La pause de la tâche n’a pas pu être modifiée") { connection, bridge in
                try bridge.setTicketPaused(connection, id: id, paused: paused, updatedAt: now)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketUpdated(id: id)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                guard let index = doc.tickets.firstIndex(where: { $0.id == id }) else { return }
                var ticket = doc.tickets[index]
                guard ticket.paused != paused else { return }
                ticket.paused = paused
                if paused {
                    ticket.progress = ticket.status == .merge ? "En pause · Fusion" : "En pause"
                } else if ticket.progress == "En pause"
                    || ticket.progress == "En pause · Fusion"
                    || ticket.progress == "En pause · Échec" {
                    ticket.progress = nil
                }
                ticket.updatedAt = Date()
                doc.tickets[index] = ticket
            }
            detail.kanban.handleTicketUpdated(id: id)
        } catch {
            showError("La pause de la tâche n’a pas pu être modifiée", error)
        }
    }

    func resumeKanbanTicket(id: UUID) {
        if kanbanTarget.isRemote {
            let now = Date()
            runRemoteKanbanMutation(errorTitle: "La tâche n’a pas pu être reprise") { connection, bridge in
                try bridge.resumeTicket(connection, id: id, updatedAt: now)
            } onSuccess: { [weak self] in
                self?.detail.kanban.handleTicketUpdated(id: id)
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                guard let index = doc.tickets.firstIndex(where: { $0.id == id }) else { return }
                var ticket = doc.tickets[index]
                ticket.resumeRequested = true
                ticket.paused = false
                ticket.needsAttention = false
                ticket.error = nil
                ticket.progress = ticket.status == .merge ? "Reprise fusion…" : "Reprise…"
                ticket.updatedAt = Date()
                doc.tickets[index] = ticket
            }
            detail.kanban.handleTicketUpdated(id: id)
        } catch {
            showError("La tâche n’a pas pu être reprise", error)
        }
    }

    func kanbanProjectColorInfo(for project: WorkspaceProject) -> (effective: KanbanProjectColor, custom: KanbanProjectColor?) {
        let target: KanbanMachineTarget
        let doc: KanbanBoardDocument
        if let connID = project.connectionID {
            if connID == kanbanTarget.connectionID {
                target = kanbanTarget
                doc = remoteKanbanDocument
            } else if let conn = document.connections.first(where: { $0.id == connID }) {
                target = .remote(conn)
                doc = KanbanBoardDocument()
            } else {
                target = .local
                doc = KanbanBoardDocument()
            }
        } else {
            target = .local
            doc = kanbanDocument
        }
        let options = kanbanProjectOptions(for: target)
        let resolver = KanbanProjectPaletteResolver(
            projects: options,
            tickets: doc.tickets,
            overrides: doc.projectColors
        )
        let key = KanbanProjectPaletteResolver.projectKey(forPath: project.path)
        return (resolver.color(forKey: key), resolver.customColor(forKey: key))
    }

    func setKanbanProjectColor(_ color: KanbanProjectColor?, for project: WorkspaceProject) {
        let key = KanbanProjectPaletteResolver.projectKey(forPath: project.path)
        let target: KanbanMachineTarget
        if let connID = project.connectionID, let conn = document.connections.first(where: { $0.id == connID }) {
            target = .remote(conn)
        } else {
            target = .local
        }
        setKanbanProjectColor(color, projectKey: key, target: target)
    }

    func setKanbanProjectColor(_ color: KanbanProjectColor?, projectKey: String, target explicitTarget: KanbanMachineTarget? = nil) {
        let activeTarget = explicitTarget ?? kanbanTarget
        guard let normalizedKey = KanbanProjectPaletteResolver.normalizeStorageKey(projectKey) else { return }
        var removeKeys: [String] = []
        if let match = kanbanProjectOptions(for: activeTarget).first(where: { KanbanProjectPaletteResolver.projectKey(forPath: $0.path) == normalizedKey }) {
            removeKeys.append("name:\(match.name.lowercased())")
        } else if normalizedKey.hasPrefix("/") {
            let fallbackName = URL(fileURLWithPath: normalizedKey).lastPathComponent.lowercased()
            if !fallbackName.isEmpty {
                removeKeys.append("name:\(fallbackName)")
            }
        }
        if case .remote(let connection) = activeTarget {
            let keysToRemove = removeKeys
            if activeTarget == kanbanTarget {
                runRemoteKanbanMutation(errorTitle: "La couleur du projet n’a pas pu être modifiée") { conn, bridge in
                    try bridge.setProjectColor(conn, color: color, projectKey: normalizedKey, removeKeys: keysToRemove)
                }
            } else {
                let bridge = remoteKanbanBridge
                remoteQueue.async { [weak self] in
                    do {
                        _ = try bridge.setProjectColor(connection, color: color, projectKey: normalizedKey, removeKeys: keysToRemove)
                    } catch {
                        DispatchQueue.main.async {
                            self?.showError("La couleur du projet n’a pas pu être modifiée", error)
                        }
                    }
                }
            }
            return
        }
        do {
            try applyKanbanMutation { doc in
                var colors = doc.projectColors
                for rk in removeKeys {
                    colors.removeValue(forKey: rk)
                }
                if let color {
                    colors[normalizedKey] = color
                } else {
                    colors.removeValue(forKey: normalizedKey)
                }
                doc.projectColors = colors
            }
        } catch {
            showError("La couleur du projet n’a pas pu être modifiée", error)
        }
    }

}
