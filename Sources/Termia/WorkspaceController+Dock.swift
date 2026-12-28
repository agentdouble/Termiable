import AppKit
import ChromiumBrowser
import MimpliControlCore

extension WorkspaceController {
    func controlMoveTab(_ arguments: [String: Any]) throws -> [String: Any] {
        guard view.window?.attachedSheet == nil else { throw ControlFailure("Close the current dialog before arranging tabs.") }
        let tab = controlID(arguments, "tab_id")!, target = controlID(arguments, "target_tab_id")!
        let edge = DockEdge(rawValue: arguments["position"] as! String)!
        guard let run = runs.values.first(where: { run in
            run.terminalTabs.contains { $0.id == tab } || run.record.chromeTabs?.contains { $0.id == tab } == true
                || run.record.chatableTabs?.contains { $0.id == tab } == true
                || (run.record.fileExplorer?.id == tab && run.record.fileExplorer?.isOpen == true)
                || (run.record.gitDiff?.id == tab && run.record.gitDiff?.isOpen == true)
        }) else { throw ControlFailure("Open this session before arranging its tabs.") }
        var layout = dockLayout(for: run)
        guard let group = layout.root.groups.first(where: { $0.tabs.contains(target) }),
              layout.move(tab, to: group.id, edge: edge) else {
            throw ControlFailure("Use two tabs from the same session, or merge a tab into its existing group.")
        }
        run.record.dockLayout = layout
        selectDockTab(tab, in: run)
        if isSelected(run.record) { render(focus: true) }
        saveDockLayout(run)
        return controlSnapshot()
    }

    func configureDock() {
        detail.dock.onSelect = { [weak self] id in self?.selectTerminalTab(id) }
        detail.dock.onClose = { [weak self] id in self?.requestCloseTab(id) }
        detail.dock.onCloseOthers = { [weak self] anchor, candidates in
            self?.requestCloseTabs(candidates, keeping: anchor)
        }
        detail.dock.onCloseToRight = { [weak self] anchor, candidates in
            self?.requestCloseTabs(candidates, keeping: anchor)
        }
        detail.dock.canCloseBatch = { [weak self] candidates, anchor in
            guard let self, let run = selectedRun else { return false }
            return canCloseBatchTargets(candidates, keeping: anchor, in: run)
        }
        detail.dock.onOpenInFinder = { [weak self] id in
            guard let self, let run = selectedRun else { return }
            openInFinder(tabID: id, in: run)
        }
        detail.dock.onNewTerminal = { [weak self] group in
            self?.activateDockGroup(group)
            self?.newTerminalTab()
        }
        detail.dock.onNewChatable = { [weak self] group in
            self?.activateDockGroup(group)
            self?.newChatableTab()
        }
        detail.dock.onNewCTO = { [weak self] group in
            self?.activateDockGroup(group)
            self?.newChatableTab(mode: .cto)
        }
        detail.dock.onNewChrome = { [weak self] group in
            self?.activateDockGroup(group)
            self?.newChromeTab()
        }
        detail.dock.onFileExplorer = { [weak self] group in
            self?.activateDockGroup(group)
            self?.showFileExplorer()
        }
        detail.dock.onGitDiff = { [weak self] group in
            self?.activateDockGroup(group)
            self?.showGitDiff()
        }
        detail.dock.onDrop = { [weak self] tab, group, edge, index in
            guard let self, let run = selectedRun, view.window?.attachedSheet == nil else { return }
            var layout = dockLayout(for: run)
            guard layout.move(tab, to: group, edge: edge, index: index) else { return }
            run.record.dockLayout = layout
            selectDockTab(tab, in: run)
            render(focus: true)
            saveDockLayout(run)
        }
        detail.dock.onResize = { [weak self] id, fraction in
            guard let self, let run = selectedRun, var layout = run.record.dockLayout else { return }
            layout.resize(id, fraction: fraction)
            guard run.record.dockLayout != layout else { return }
            run.record.dockLayout = layout
            dockCheckpoint?.cancel()
            let checkpoint = DispatchWorkItem { [weak self, weak run] in
                guard let self, let run, !isShuttingDown else { return }
                dockCheckpoint = nil
                saveDockLayout(run)
            }
            dockCheckpoint = checkpoint
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: checkpoint)
        }
    }

    func dockLayout(for run: WorkspaceSession) -> SessionDockLayout {
        let tabs = run.terminalTabs.map(\.id) + (run.record.chatableTabs ?? []).map(\.id) + (run.record.chromeTabs ?? []).map(\.id) + explorerTabItems(run).map(\.id) + gitDiffTabItems(run).map(\.id)
        let selected = selectedGitDiffID(run) ?? selectedExplorerID(run) ?? selectedChatableTabID(run) ?? run.record.selectedChromeTabID ?? run.selectedTabID
        var layout = run.record.dockLayout ?? SessionDockLayout(tabs: tabs, selected: selected)
        layout.reconcile(tabs: tabs, selected: selected)
        run.record.dockLayout = layout
        return layout
    }

    func selectDockTab(_ tab: UUID, in run: WorkspaceSession) {
        if run.record.gitDiff?.id == tab, run.record.gitDiff?.isOpen == true {
            run.record.gitDiffSelected = true
            run.record.fileExplorerSelected = nil
            run.record.selectedChromeTabID = nil
            run.record.selectedChatableTabID = nil
        } else if run.record.fileExplorer?.id == tab, run.record.fileExplorer?.isOpen == true {
            run.record.fileExplorerSelected = true
            run.record.gitDiffSelected = nil
            run.record.selectedChromeTabID = nil
            run.record.selectedChatableTabID = nil
        } else if run.record.chatableTabs?.contains(where: { $0.id == tab }) == true {
            run.record.selectedChatableTabID = tab
            run.record.selectedChromeTabID = nil
            run.record.fileExplorerSelected = nil
            run.record.gitDiffSelected = nil
        } else if !run.selectTab(tab), run.record.chromeTabs?.contains(where: { $0.id == tab }) == true {
            run.record.selectedChromeTabID = tab
            run.record.selectedChatableTabID = nil
            run.record.fileExplorerSelected = nil
            run.record.gitDiffSelected = nil
        }
        run.record.dockLayout?.select(tab)
    }

    private func activateDockGroup(_ id: UUID) {
        guard let run = selectedRun, let group = run.record.dockLayout?.root.groups.first(where: { $0.id == id }) else { return }
        selectDockTab(group.selected, in: run)
    }

    private func saveDockLayout(_ run: WorkspaceSession) {
        guard canSave else { return }
        if run.connection == nil { run.saveLocalState(inspectForeground: false) }
        else { run.saveRemoteLayout() }
        do { try store.save(document) }
        catch { showError("La disposition des onglets n’a pas pu être enregistrée", error) }
    }

    func showDock(in run: WorkspaceSession, focus: Bool) {
        let layout = dockLayout(for: run)
        let terminals = run.terminalTabs.map { SessionTabBar.Item(id: $0.id, title: $0.title, canClose: true) }
        let browsers = (run.record.chromeTabs ?? []).map {
            SessionTabBar.Item(id: $0.id, title: $0.title, symbol: "globe",
                               needsAttention: ChromiumEngine.shared.needsAttention($0.id))
        }
        detail.show(docked: true)
        let resolvePaneView: (UUID) -> NSView? = { [weak self] id in
            guard let self else { return nil }
            if let tab = run.terminalTabs.first(where: { $0.id == id }) { return tab.layout }
            if let tab = run.record.chatableTabs?.first(where: { $0.id == id }) { return chatableView(for: tab, in: run) }
            if let tab = run.record.chromeTabs?.first(where: { $0.id == id }) { return chromeView(for: tab) }
            if run.record.fileExplorer?.id == id, run.record.fileExplorer?.isOpen == true { return fileExplorerView(in: run) }
            if run.record.gitDiff?.id == id, run.record.gitDiff?.isOpen == true { return gitDiffView(in: run) }
            return nil
        }
        detail.dock.update(session: run.record.id, layout: layout, items: terminals + chatableTabItems(run) + browsers + explorerTabItems(run) + gitDiffTabItems(run),
                           browserAvailable: run.connection == nil, content: resolvePaneView)
        if focus {
            let activeDockTabID = selectedGitDiffID(run) ?? selectedExplorerID(run) ?? selectedChatableTabID(run) ?? run.record.selectedChromeTabID ?? run.selectedTabID
            if let focusable = resolvePaneView(activeDockTabID) as? DockFocusablePane {
                focusable.focus()
            } else {
                run.layout.focus()
            }
        }
    }
}
