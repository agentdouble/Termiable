import AppKit

extension WorkspaceController {
    func selectedGitDiffID(_ run: WorkspaceSession) -> UUID? {
        run.record.gitDiffSelected == true && run.record.gitDiff?.isOpen == true ? run.record.gitDiff?.id : nil
    }

    func gitDiffTabItems(_ run: WorkspaceSession) -> [SessionTabBar.Item] {
        run.record.gitDiff.flatMap {
            $0.isOpen ? [SessionTabBar.Item(id: $0.id, title: "Git Diff", symbol: "plus.forwardslash.minus")] : nil
        } ?? []
    }

    func gitDiffView(in run: WorkspaceSession) -> GitDiffView {
        if let view = gitDiffs[run.record.id] { return view }
        let state = run.record.gitDiff ?? GitDiffState()
        run.record.gitDiff = state
        let view = GitDiffView(state: state, connection: run.connection)
        view.directories = { [weak run] in
            guard let run else { return [] }
            if run.connection != nil { return [run.workingDirectory] }
            let focused = run.focusedPane.map { $0.terminal.workingDirectory ?? $0.savedDirectory ?? run.workingDirectory }
            let others = run.panes.values.sorted { $0.number < $1.number }.map {
                $0.terminal.workingDirectory ?? $0.savedDirectory ?? run.workingDirectory
            }
            return ([focused].compactMap { $0 }) + others + [run.workingDirectory]
        }
        view.remotePaneIDs = { [weak run] in run?.panes.values.sorted { $0.number < $1.number }.map(\.id) ?? [] }
        view.onState = { [weak self, weak record = run.record] state in
            guard let self, let record else { return }
            var state = state
            state.isOpen = record.gitDiff?.isOpen ?? true
            guard record.gitDiff != state else { return }
            record.gitDiff = state
            guard canSave, !isShuttingDown else { return }
            gitDiffCheckpoint?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.saveGitDiffState() }
            gitDiffCheckpoint = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        view.onOpenFile = { [weak self, weak run] path in
            guard let self, let run, isSelected(run.record) else { return }
            showFileExplorer()
            fileExplorerView(in: run).open(path, pinned: true)
        }
        gitDiffs[run.record.id] = view
        return view
    }

    func showGitDiff() {
        guard let run = selectedRun, view.window?.attachedSheet == nil else { return }
        if run.record.gitDiff == nil { run.record.gitDiff = GitDiffState() }
        run.record.gitDiff?.isOpen = true
        run.record.gitDiffSelected = true
        run.record.fileExplorerSelected = nil
        run.record.selectedChromeTabID = nil
        run.record.selectedChatableTabID = nil
        saveGitDiffState()
        render(focus: true)
        gitDiffs[run.record.id]?.refreshNow()
    }

    @discardableResult
    func selectGitDiff(_ id: UUID) -> Bool {
        guard let record = gitDiffRecord(id), project(containing: record)?.archivedAt == nil,
              view.window?.attachedSheet == nil else { return false }
        leaveTab(restoreSelection: false)
        composer = nil
        selectSessionRecord(record, expanding: project(containing: record))
        record.gitDiffSelected = true
        record.fileExplorerSelected = nil
        record.selectedChromeTabID = nil
        record.selectedChatableTabID = nil
        document.selectedSessionID = record.id
        saveGitDiffState()
        render(focus: true)
        gitDiffs[record.id]?.refreshNow()
        return true
    }

    @discardableResult
    func closeGitDiff(_ id: UUID) -> Bool {
        guard let record = gitDiffRecord(id), view.window?.attachedSheet == nil else { return false }
        let nextTab = prepareNeighborSelection(beforeClosing: id, in: record)
        let wasSelected = record.gitDiffSelected == true
        gitDiffs[record.id]?.stopMonitoring()
        record.gitDiffSelected = nil
        record.gitDiff?.isOpen = false
        applyNeighborSelection(nextTab, in: record)
        saveGitDiffState()
        if isSelected(record) { render(focus: wasSelected) }
        return true
    }

    private func gitDiffRecord(_ id: UUID) -> SessionRecord? {
        (document.sessions + document.projects.flatMap(\.sessions)).first {
            $0.gitDiff?.id == id && $0.gitDiff?.isOpen == true
        }
    }

    private func saveGitDiffState() {
        guard canSave else { return }
        gitDiffCheckpoint?.cancel()
        gitDiffCheckpoint = nil
        do { try store.save(document) }
        catch { showError("L’état de Git Diff n’a pas pu être enregistré", error) }
    }
}
