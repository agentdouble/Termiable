import AppKit

/// Attaches the sidebar's projects to the folders of the open CTO.
extension WorkspaceController {
    func configureCTOScope() {
        sidebar.ctoMembership = { [weak self] project in self?.ctoMembership(of: project) }
        sidebar.onToggleCTO = { [weak self] project in self?.toggleCTOScope(of: project) }
    }

    /// The CTO shown on screen, otherwise the last one shown, otherwise the one with the latest conversation.
    func targetCTOTab() -> (record: SessionRecord, tab: ChatableTabState)? {
        let open = document.activeSessions.flatMap { record in
            (record.chatableTabs ?? []).filter { $0.mode == .cto }.map { (record: record, tab: $0) }
        }
        guard !open.isEmpty else { return nil }
        let selectedID = selectedRun.flatMap { selectedChatableTabID($0) }
        let target = open.first { $0.tab.id == selectedID }
            ?? open.first { $0.tab.id == lastCTOTabID }
            ?? (open.count == 1 ? open[0] : open.map { (date: ctoActivityDate($0.tab), entry: $0) }
                .max { $0.date < $1.date }?.entry)
        lastCTOTabID = target?.tab.id
        return target
    }

    private func ctoActivityDate(_ tab: ChatableTabState) -> Date {
        let url = ChatableTranscriptStore.url(for: tab.id, workspaceStore: store)
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    /// `nil` when no CTO can receive the project.
    func ctoMembership(of project: WorkspaceProject) -> CTOScopeMembership? {
        guard project.connectionID == nil || document.connection(withID: project.connectionID) != nil,
              let (record, tab) = targetCTOTab() else { return nil }
        return tab.ctoMembership(directory: project.path, connectionID: project.connectionID,
                                 primaryConnectionID: connectionID(for: record))
    }

    func toggleCTOScope(of project: WorkspaceProject) {
        guard canSave, ctoMembership(of: project) != nil, let (record, tab) = targetCTOTab() else { return }
        let target = CTOScopeTarget(projectName: project.name, path: project.path, connectionID: project.connectionID,
                                    connectionName: document.connection(withID: project.connectionID)?.name)
        if let chat = chatableViews[tab.id] {
            // Updates the header and the running agents' scope, then saves through `onStateChanged`.
            chat.toggleCTOTarget(target)
        } else if let index = record.chatableTabs?.firstIndex(where: { $0.id == tab.id }),
                  record.chatableTabs?[index].toggleCTOTarget(target, primaryConnectionID: connectionID(for: record)) == true {
            saveChatableState()
        }
        sidebar.refreshCTOMembership()
    }
}
