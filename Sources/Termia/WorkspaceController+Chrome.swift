import AppKit
import ChromiumBrowser
import AgentBrowserCore

extension WorkspaceController {
    func configureChromeTabs() {
        let engine = ChromiumEngine.shared
        engine.attach(to: detail.view)
        engine.ownerSession = { [weak self] owner in
            self?.runs.values.first { $0.connection == nil && $0.panes[owner] != nil }?.record.id
        }
        engine.onCreated = { [weak self] tab in
            guard let self, let record = chromeRecord(tab.sessionID), !isShuttingDown else { return }
            if record.chromeTabs?.contains(where: { $0.id == tab.id }) != true {
                record.chromeTabs = (record.chromeTabs ?? []) + [tab]
                saveChromeTabs()
                if isSelected(record) { render() }
            }
        }
        engine.onChanged = { [weak self] tab in
            guard let self, !isShuttingDown, let record = chromeRecord(tab.sessionID),
                  let index = record.chromeTabs?.firstIndex(where: { $0.id == tab.id }), record.chromeTabs?[index] != tab else { return }
            record.chromeTabs?[index] = tab
            if isSelected(record) { detail.terminalTabs.updateTitle(tab.title, for: tab.id) }
            checkpointChromeTabs()
        }
        engine.onClosed = { [weak self] id in
            guard let self, !isShuttingDown else { return }
            _ = forgetChromeTab(id)
        }
        engine.onShow = { [weak self] id in _ = self?.selectChromeTab(id) }
        engine.onDownload = { url in
            NSLog("Mimpli Chrome download completed: %@", url.lastPathComponent)
        }
    }

    private func chromeRecord(_ id: UUID) -> SessionRecord? {
        document.sessions.first { $0.id == id } ?? document.projects.lazy.flatMap(\.sessions).first { $0.id == id }
    }
    private func checkpointChromeTabs() {
        guard chromeCheckpoint == nil else { return }
        let checkpoint = DispatchWorkItem { [weak self] in
            guard let self, !isShuttingDown else { return }
            chromeCheckpoint = nil
            saveChromeTabs()
        }
        chromeCheckpoint = checkpoint
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: checkpoint)
    }
    private func saveChromeTabs() {
        chromeCheckpoint?.cancel(); chromeCheckpoint = nil
        guard canSave else { return }
        do { try store.save(document) }
        catch { showError("Couldn’t save Chrome tabs", error) }
    }
    func chromeView(for tab: ChromiumTab) -> ChromiumPageView {
        if let view = chromeViews[tab.id] { return view }
        let view = ChromiumEngine.shared.view(for: tab)
        chromeViews[tab.id] = view
        return view
    }
    func newChromeTab() {
        guard canSave, let run = selectedRun, run.connection == nil, let pane = run.focusedPane,
              view.window?.attachedSheet == nil else { return }
        do {
            if !settings.agentBrowserEnabled { try settings.setAgentBrowserEnabled(true) }
            let tab = try ChromiumEngine.shared.create(owner: pane.id, session: run.record.id)
            run.record.selectedChromeTabID = tab.id
            run.record.fileExplorerSelected = nil
            saveChromeTabs()
            render(focus: true)
        } catch { showError("Couldn’t open Chrome", error) }
    }
    func showChrome(owner: UUID, in run: WorkspaceSession) {
        if let tab = run.record.chromeTabs?.first(where: { $0.ownerID == owner }) { _ = selectChromeTab(tab.id) }
        else { newChromeTab() }
    }
    @discardableResult
    func selectChromeTab(_ id: UUID) -> Bool {
        guard let record = (document.sessions + document.projects.flatMap(\.sessions)).first(where: {
            $0.chromeTabs?.contains(where: { $0.id == id }) == true
        }), view.window?.attachedSheet == nil else { return false }
        leaveTab(restoreSelection: false)
        composer = nil
        let project = document.projects.first { $0.sessions.contains { $0 === record } }
        sidebar.select(record, expanding: project)
        record.selectedChromeTabID = id
        record.fileExplorerSelected = nil
        document.selectedSessionID = record.id
        saveChromeTabs()
        render(focus: true)
        return true
    }
    @discardableResult
    func closeChromeTab(_ id: UUID) -> Bool {
        guard (document.sessions + document.projects.flatMap(\.sessions)).contains(where: { $0.chromeTabs?.contains(where: { $0.id == id }) == true }) else { return false }
        ChromiumEngine.shared.close(id)
        return true
    }
    private func forgetChromeTab(_ id: UUID) -> Bool {
        guard let record = (document.sessions + document.projects.flatMap(\.sessions)).first(where: { $0.chromeTabs?.contains(where: { $0.id == id }) == true }) else { return false }
        record.chromeTabs?.removeAll { $0.id == id }
        if record.selectedChromeTabID == id { record.selectedChromeTabID = nil }
        chromeViews.removeValue(forKey: id)?.removeFromSuperview()
        saveChromeTabs()
        if isSelected(record) { render(focus: true) }
        return true
    }
    func closeChromeTabs(in record: SessionRecord) {
        for tab in record.chromeTabs ?? [] { chromeViews.removeValue(forKey: tab.id)?.removeFromSuperview() }
        ChromiumEngine.shared.closeSession(record.id)
    }
}
