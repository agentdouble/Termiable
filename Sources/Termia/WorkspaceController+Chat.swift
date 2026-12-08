import AppKit

extension WorkspaceController {
    func configureChat() {
        detail.chat.onSelectMachine = { [weak self] connectionID in
            self?.selectKanbanMachine(connectionID: connectionID)
        }
        detail.chat.onCreateKanbanTickets = { [weak self] drafts, completion in
            self?.createKanbanTickets(from: drafts, completion: completion)
        }
        detail.chat.onOpenKanban = { [weak self] ticketID in
            self?.openKanbanFromChat(ticketID: ticketID)
        }
        detail.chat.onOpenURL = { [weak self] url in
            guard let self, KanbanTicket.validWebURL(url.absoluteString) != nil else { return }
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
        refreshChatContext()
        showTab(.chat)
        if kanbanTarget.isRemote && remoteKanbanFingerprint == nil {
            reloadRemoteKanban(force: false)
        }
        detail.chat.focusInput()
    }

    func refreshChatContext() {
        let kanbanOptions = kanbanProjectOptions(for: kanbanTarget)
        let resolvedProjects = ChatProjectResolver.resolve(
            document: document,
            target: kanbanTarget,
            kanbanOptions: kanbanOptions
        )
        let activeDoc = displayedKanbanDocument
        detail.chat.updateMachines(document.connections, selected: kanbanTarget)
        detail.chat.updateContext(
            projects: resolvedProjects,
            tickets: activeDoc.tickets,
            projectColors: activeDoc.projectColors
        )
    }

    private func openKanbanFromChat(ticketID: UUID?) {
        showKanban()
        if let ticketID {
            detail.kanban.focusTicket(id: ticketID)
        }
    }
}
