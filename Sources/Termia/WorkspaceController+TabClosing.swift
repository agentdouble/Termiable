import AppKit
import ChromiumBrowser

/// Unified tab closing across all tab types (terminal, Chatable, CTO, browser, files, Git Diff)
/// and split dock views, reusing the sidebar close path and protecting active work.
extension WorkspaceController {
    var activeDockTabID: UUID? {
        guard activeTab == nil, composer == nil, let run = selectedRun else { return nil }
        return activeTabID(in: run)
    }

    func activeTabID(in run: WorkspaceSession) -> UUID {
        selectedGitDiffID(run) ?? selectedExplorerID(run) ?? selectedChatableTabID(run)
            ?? run.record.selectedChromeTabID ?? run.selectedTabID
    }

    @objc func closeActiveTab(_ sender: Any?) {
        guard let tabID = activeDockTabID else { return }
        requestCloseTab(tabID)
    }

    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(closeActiveTab(_:)) {
            return activeDockTabID != nil
        }
        return true
    }

    /// Presents a destructive confirmation sheet, or delegates to `confirmClosePrompt` in tests.
    func presentDestructiveConfirmation(
        title: String,
        message: String,
        confirmTitle: String,
        onConfirm: @escaping () -> Void
    ) {
        if let prompt = confirmClosePrompt {
            prompt(title, message, confirmTitle, onConfirm)
            return
        }
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let confirm = alert.addButton(withTitle: confirmTitle)
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        alert.addCancelButton()
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { onConfirm() }
        }
    }

    func requestCloseTab(_ id: UUID) {
        guard !isShuttingDown, view.window?.attachedSheet == nil else { return }
        guard let run = runContainingTab(id) else {
            _ = closeGitDiff(id) || closeFileExplorer(id) || closeChatableTab(id) || closeChromeTab(id)
            return
        }
        // Closing the sole terminal tab of a session follows the sidebar close path.
        if run.terminalTabs.count == 1, run.terminalTabs[0].id == id {
            if sessionNeedsCloseConfirmation(run) {
                confirmSessionDeletion(run.record)
            } else {
                deleteSession(run.record)
            }
            return
        }
        if let prompt = confirmationCopy(forClosing: [id], in: run) {
            presentDestructiveConfirmation(
                title: prompt.title,
                message: prompt.message,
                confirmTitle: prompt.confirmTitle
            ) { [weak self, weak run] in
                guard let self, let run, runs[run.record.id] === run else { return }
                closeTerminalTab(id)
            }
            return
        }
        closeTerminalTab(id)
    }

    func canCloseBatchTargets(_ candidates: [UUID], keeping anchorID: UUID, in run: WorkspaceSession) -> Bool {
        !closableBatchTargets(from: candidates, keeping: anchorID, in: run).isEmpty
    }

    func closableBatchTargets(from candidates: [UUID], keeping anchorID: UUID, in run: WorkspaceSession) -> [UUID] {
        var unique: [UUID] = []
        var seen = Set<UUID>([anchorID])
        for id in candidates where seen.insert(id).inserted {
            unique.append(id)
        }
        let terminalIDs = Set(run.terminalTabs.map(\.id))
        let candidateSet = Set(unique)
        let survivingTerminals = run.terminalTabs.map(\.id).filter { !candidateSet.contains($0) }
        if survivingTerminals.isEmpty, let preserved = unique.first(where: { terminalIDs.contains($0) }) {
            // Keep at least one terminal tab so the session and the anchor tab remain intact.
            unique.removeAll { $0 == preserved }
        }
        return unique
    }

    func requestCloseTabs(_ candidates: [UUID], keeping anchorID: UUID) {
        guard !isShuttingDown, view.window?.attachedSheet == nil, let run = runContainingTab(anchorID) else { return }
        let targets = closableBatchTargets(from: candidates, keeping: anchorID, in: run)
        guard !targets.isEmpty else { return }
        if let prompt = confirmationCopy(forClosing: targets, in: run) {
            presentDestructiveConfirmation(
                title: prompt.title,
                message: prompt.message,
                confirmTitle: prompt.confirmTitle
            ) { [weak self, weak run] in
                guard let self, let run, runs[run.record.id] === run else { return }
                performCloseBatch(targets, keeping: anchorID, in: run)
            }
            return
        }
        performCloseBatch(targets, keeping: anchorID, in: run)
    }

    private func performCloseBatch(_ targets: [UUID], keeping anchorID: UUID, in run: WorkspaceSession) {
        let terminalTargets = targets.compactMap { id in run.terminalTabs.first { $0.id == id } }
        let remotePaneIDs = terminalTargets.flatMap { Array($0.paneIDs) }
        if let connection = run.connection, !remotePaneIDs.isEmpty {
            endRemotePanes(connection, ids: remotePaneIDs) { [weak self, weak run] in
                guard let self, let run, runs[run.record.id] === run else { return }
                finishClosingBatch(targets, keeping: anchorID, in: run)
            }
            return
        }
        finishClosingBatch(targets, keeping: anchorID, in: run)
    }

    private func finishClosingBatch(_ targets: [UUID], keeping anchorID: UUID, in run: WorkspaceSession) {
        let currentActive = activeTabID(in: run)
        let targetSet = Set(targets)
        let nextActive = targetSet.contains(currentActive)
            ? anchorID
            : dockLayout(for: run).neighboringTab(afterClosing: targetSet, activeTab: currentActive) ?? anchorID

        for id in targets {
            if run.record.gitDiff?.id == id, run.record.gitDiff?.isOpen == true {
                gitDiffs[run.record.id]?.stopMonitoring()
                run.record.gitDiffSelected = nil
                run.record.gitDiff?.isOpen = false
            } else if run.record.fileExplorer?.id == id, run.record.fileExplorer?.isOpen == true {
                fileExplorers[run.record.id]?.checkpoint()
                run.record.fileExplorerSelected = nil
                run.record.fileExplorer?.isOpen = false
            } else if run.record.chatableTabs?.contains(where: { $0.id == id }) == true {
                removeChatableTabStorage(id, from: run.record)
            } else if run.record.chromeTabs?.contains(where: { $0.id == id }) == true {
                ChromiumEngine.shared.close(id)
            } else if run.terminalTabs.contains(where: { $0.id == id }) {
                let removed = run.removeTab(id)
                for pane in removed {
                    AgentBrowserCoordinator.shared.revoke(pane.id)
                    closeChromeTabs(ownedBy: pane.id, in: run.record)
                    pane.cancelIdentityProbe()
                    pane.cancelRemoteReconnect()
                    pane.terminal.onExit = nil
                    pane.terminal.stop()
                }
            }
        }
        selectDockTab(nextActive, in: run)
        _ = dockLayout(for: run)
        _ = run.refreshAgentMetadata()
        persistTerminalState(run, metadataChanged: true)
        if canSave { try? store.save(document) }
        sidebar.refresh(run.record)
        refreshSidebarAgents()
        if isSelected(run.record) { render(focus: true) }
    }

    // MARK: - Neighbor Selection Helpers

    func prepareNeighborSelection(beforeClosing id: UUID, in record: SessionRecord) -> UUID? {
        guard let run = runs[record.id] else { return nil }
        let active = activeTabID(in: run)
        guard active == id else { return nil }
        return dockLayout(for: run).neighboringTab(afterClosing: [id], activeTab: active)
    }

    func applyNeighborSelection(_ nextID: UUID?, in record: SessionRecord) {
        guard let nextID, let run = runs[record.id] else { return }
        selectDockTab(nextID, in: run)
        _ = dockLayout(for: run)
    }

    // MARK: - Active Work Detection

    func sessionNeedsCloseConfirmation(_ run: WorkspaceSession) -> Bool {
        if run.record.workspace != nil { return true }
        if otherOpenTabCount(in: run) > 0 { return true }
        if run.connection != nil && run.hasActiveShell { return true }
        if run.panes.values.contains(where: { paneHasActiveWork($0, in: run) }) { return true }
        if (run.record.chatableTabs ?? []).contains(where: { chatableViews[$0.id]?.hasActiveWork == true }) {
            return true
        }
        return false
    }

    func tabNeedsCloseConfirmation(_ id: UUID, in run: WorkspaceSession) -> Bool {
        if let tab = run.terminalTabs.first(where: { $0.id == id }) {
            return tab.paneIDs.compactMap { run.panes[$0] }.contains { paneHasActiveWork($0, in: run) }
        }
        if run.record.chatableTabs?.contains(where: { $0.id == id }) == true {
            return chatableViews[id]?.hasActiveWork == true
        }
        return false
    }

    func paneHasActiveWork(_ pane: WorkspacePane, in run: WorkspaceSession) -> Bool {
        guard pane.state == .running else { return false }
        if pane.program != nil { return true }
        if run.connection != nil { return pane.remoteConnected || pane.hasLaunched }
        return pane.terminal.isRunning && !pane.terminal.isForegroundShell
    }

    private func otherOpenTabCount(in run: WorkspaceSession) -> Int {
        var count = (run.record.chatableTabs?.count ?? 0) + (run.record.chromeTabs?.count ?? 0)
        if run.record.fileExplorer?.isOpen == true { count += 1 }
        if run.record.gitDiff?.isOpen == true { count += 1 }
        return count
    }

    private func confirmationCopy(
        forClosing ids: [UUID],
        in run: WorkspaceSession
    ) -> (title: String, message: String, confirmTitle: String)? {
        let activeIDs = ids.filter { tabNeedsCloseConfirmation($0, in: run) }
        guard !activeIDs.isEmpty else { return nil }
        if ids.count == 1, let id = ids.first {
            let title = tabTitle(for: id, in: run)
            if let chat = run.record.chatableTabs?.first(where: { $0.id == id }) {
                let message = chat.mode == .cto
                    ? "CTO et ses agents en cours seront arrêtés."
                    : "L’agent en cours dans cet onglet sera arrêté."
                return ("Fermer l’onglet « \(title) » ?", message, "Fermer l’onglet")
            }
            return (
                "Fermer l’onglet « \(title) » ?",
                "Les processus ou agents en cours dans cet onglet seront arrêtés.",
                "Fermer l’onglet"
            )
        }
        return (
            "Fermer \(ids.count) onglets ?",
            "Des processus ou des agents en cours seront arrêtés.",
            "Fermer les onglets"
        )
    }

    private func tabTitle(for id: UUID, in run: WorkspaceSession) -> String {
        if let tab = run.terminalTabs.first(where: { $0.id == id }) { return tab.title }
        if let tab = run.record.chatableTabs?.first(where: { $0.id == id }) { return tab.tabTitle }
        if let tab = run.record.chromeTabs?.first(where: { $0.id == id }) { return tab.title }
        if run.record.fileExplorer?.id == id { return "Explorateur" }
        if run.record.gitDiff?.id == id { return "Git Diff" }
        return "Onglet"
    }

    private func runContainingTab(_ id: UUID) -> WorkspaceSession? {
        if let selected = selectedRun, session(selected, containsTab: id) { return selected }
        return runs.values.first { session($0, containsTab: id) }
    }

    private func session(_ run: WorkspaceSession, containsTab id: UUID) -> Bool {
        run.terminalTabs.contains { $0.id == id }
            || run.record.chatableTabs?.contains { $0.id == id } == true
            || run.record.chromeTabs?.contains { $0.id == id } == true
            || (run.record.fileExplorer?.id == id && run.record.fileExplorer?.isOpen == true)
            || (run.record.gitDiff?.id == id && run.record.gitDiff?.isOpen == true)
    }
}
