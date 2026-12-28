import AppKit

extension WorkspaceController {
    func selectedExplorerID(_ run: WorkspaceSession) -> UUID? {
        run.record.fileExplorerSelected == true && run.record.fileExplorer?.isOpen == true ? run.record.fileExplorer?.id : nil
    }
    func explorerTabItems(_ run: WorkspaceSession) -> [SessionTabBar.Item] {
        run.record.fileExplorer.flatMap { $0.isOpen ? [SessionTabBar.Item(id: $0.id, title: "Explorateur", symbol: "folder")] : nil } ?? []
    }
    func fileExplorerView(in run: WorkspaceSession) -> FileExplorerView {
        if let explorer = fileExplorers[run.record.id] { return explorer }
        let state = run.record.fileExplorer ?? FileExplorerState()
        run.record.fileExplorer = state
        let explorer = FileExplorerView(state: state, session: run.record.id, connection: run.connection)
        explorer.directories = { [weak run] in
            guard let run else { return [] }
            if run.connection != nil { return [run.workingDirectory] }
            return run.panes.values.sorted { $0.number < $1.number }.map {
                $0.terminal.workingDirectory ?? $0.savedDirectory ?? run.workingDirectory
            }
        }
        explorer.remotePaneIDs = { [weak run] in run?.panes.values.sorted { $0.number < $1.number }.map(\.id) ?? [] }
        explorer.onState = { [weak self, weak record = run.record] state in
            guard let self, let record else { return }
            var state = state
            state.isOpen = record.fileExplorer?.isOpen ?? true
            guard record.fileExplorer != state else { return }
            record.fileExplorer = state
            guard canSave, !isShuttingDown else { return }
            explorerCheckpoint?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.saveExplorerState() }
            explorerCheckpoint = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        fileExplorers[run.record.id] = explorer
        return explorer
    }
    func showFileExplorer() {
        guard let run = selectedRun, view.window?.attachedSheet == nil else { return }
        if run.record.fileExplorer == nil { run.record.fileExplorer = FileExplorerState() }
        run.record.fileExplorer?.isOpen = true
        run.record.fileExplorerSelected = true; run.record.gitDiffSelected = nil; run.record.selectedChromeTabID = nil; run.record.selectedChatableTabID = nil
        saveExplorerState(); render(focus: true)
    }
    @discardableResult
    func selectFileExplorer(_ id: UUID) -> Bool {
        guard let record = explorerRecord(id), project(containing: record)?.archivedAt == nil,
              view.window?.attachedSheet == nil else { return false }
        leaveTab(restoreSelection: false); composer = nil
        selectSessionRecord(record, expanding: project(containing: record))
        record.fileExplorerSelected = true; record.gitDiffSelected = nil; record.selectedChromeTabID = nil; record.selectedChatableTabID = nil
        document.selectedSessionID = record.id
        saveExplorerState(); render(focus: true); return true
    }
    @discardableResult
    func closeFileExplorer(_ id: UUID) -> Bool {
        guard let record = explorerRecord(id), view.window?.attachedSheet == nil else { return false }
        let nextTab = prepareNeighborSelection(beforeClosing: id, in: record)
        let wasSelected = record.fileExplorerSelected == true
        // Closing the workspace tab preserves buffers and recovery, like leaving a session.
        fileExplorers[record.id]?.checkpoint()
        record.fileExplorerSelected = nil
        record.fileExplorer?.isOpen = false
        applyNeighborSelection(nextTab, in: record)
        saveExplorerState()
        if isSelected(record) { render(focus: wasSelected) }
        return true
    }
    private func explorerRecord(_ id: UUID) -> SessionRecord? {
        (document.sessions + document.projects.flatMap(\.sessions)).first { $0.fileExplorer?.id == id && $0.fileExplorer?.isOpen == true }
    }
    private func saveExplorerState() {
        guard canSave else { return }
        explorerCheckpoint?.cancel(); explorerCheckpoint = nil
        do { try store.save(document) } catch { showError("L’état de l’explorateur n’a pas pu être enregistré", error) }
    }
}
