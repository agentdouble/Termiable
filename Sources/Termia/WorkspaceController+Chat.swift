import AppKit

extension WorkspaceController {
    /// Machine targeted by Chat: follows the active connected machine (`activeConnectionID`)
    /// unless overridden inside Chat via `@machine` or the Chat machine selector.
    var effectiveChatTarget: KanbanMachineTarget {
        if let overrideID = chatMachineOverride {
            if let id = overrideID, let conn = document.connection(withID: id) {
                return .remote(conn)
            }
            return .local
        }
        if let id = activeConnectionID, let conn = document.connection(withID: id) {
            return .remote(conn)
        }
        return .local
    }

    func configureChat() {
        detail.chat.onSelectMachine = { [weak self] connectionID in
            self?.selectChatMachine(connectionID: connectionID)
        }
        detail.chat.onCreateKanbanTickets = { [weak self] drafts, target, completion in
            self?.createKanbanTickets(from: drafts, target: target, completion: completion)
        }
        detail.chat.onOpenKanban = { [weak self] ticketID, target in
            self?.openKanbanFromChat(ticketID: ticketID, target: target)
        }
        detail.chat.onOpenURL = { [weak self] url in
            guard let self, KanbanTicket.validWebURL(url.absoluteString) != nil || url.isFileURL else { return }
            _ = openExternalURL(url)
        }
    }

    func loadChat() {
        detail.chat.load(store: ChatStore(url: ChatStore.defaultURL(for: store)))
        refreshChatContext()
    }

    func stopChat() {
        detail.chat.stopCurrentTurn()
    }

    func showChat() {
        syncKanbanConnections()
        let target = effectiveChatTarget
        if kanbanTarget != target {
            selectKanbanMachine(connectionID: target.connectionID)
        } else if target.isRemote && remoteKanbanFingerprint == nil {
            reloadRemoteKanban(force: false)
        }
        refreshChatContext()
        showTab(.chat)
        detail.chat.focusInput()
    }

    func selectChatMachine(connectionID: UUID?) {
        let validID = connectionID.flatMap { id in
            document.connections.contains(where: { $0.id == id }) ? id : nil
        }
        chatMachineOverride = .some(validID)
        if kanbanTarget.connectionID != validID {
            selectKanbanMachine(connectionID: validID)
        }
        refreshChatContext()
    }

    func refreshChatContext() {
        // Clear stale override if its SSH connection was removed.
        if case .some(.some(let overrideID)) = chatMachineOverride,
           !document.connections.contains(where: { $0.id == overrideID }) {
            chatMachineOverride = nil
        }
        let target = effectiveChatTarget
        let kanbanOptions = kanbanProjectOptions(for: target)
        let resolvedScope = ChatProjectResolver.resolveScope(
            document: document,
            target: target,
            kanbanOptions: kanbanOptions
        )
        let activeDoc: KanbanBoardDocument
        switch target {
        case .local:
            activeDoc = kanbanDocument
        case .remote:
            activeDoc = (kanbanTarget == target) ? remoteKanbanDocument : KanbanBoardDocument()
        }
        detail.chat.updateMachines(document.connections, selected: target)
        detail.chat.updateContext(
            scope: resolvedScope,
            tickets: activeDoc.tickets,
            projectColors: activeDoc.projectColors
        )
    }

    private func openKanbanFromChat(ticketID: UUID?, target: KanbanMachineTarget) {
        if kanbanTarget != target {
            selectKanbanMachine(connectionID: target.connectionID)
        }
        showKanban()
        if let ticketID {
            detail.kanban.focusTicket(id: ticketID)
        }
    }
}
