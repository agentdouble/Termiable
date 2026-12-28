import AppKit

final class TerminalWindow: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    var onCreateProject: ((TerminalPane) -> Void)?
    var openFolderInFinder: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    private let layout: TerminalSplitView
    private let appearance: TerminalAppearance
    private var panes: [UUID: TerminalPane]
    private var nextNumber = 2

    init(appearance: TerminalAppearance) {
        self.appearance = appearance
        let id = UUID()
        let pane = TerminalPane(appearance: appearance)
        panes = [id: pane]
        layout = TerminalSplitView(id: id, terminal: pane.view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 488),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = AppIdentity.displayName
        window.appearance = nil
        window.minSize = NSSize(width: 280, height: 160)
        WorkspaceTheme.style(window, titleBar: WorkspaceTheme.canvas)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentView = layout
        window.initialFirstResponder = pane.view
        layout.onSplit = { [weak self] id, direction in self?.split(id, direction: direction) }
        layout.onClosePane = { [weak self] id in self?.closePane(id) }
        layout.onActivePaneChanged = { [weak self] id in self?.updateTitle(for: id) }
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func openShell() {
        let id = layout.activeID
        if let pane = panes[id] { launch(pane, id: id) }
    }

    private func split(_ source: UUID, direction: TerminalSplitDirection) {
        let directory = panes[source]?.workingDirectory ?? NSHomeDirectory()
        let id = UUID()
        let pane = TerminalPane(appearance: appearance)
        panes[id] = pane
        guard layout.split(source, direction: direction, adding: id, number: nextNumber, terminal: pane.view) else {
            panes.removeValue(forKey: id)
            return
        }
        nextNumber += 1
        launch(pane, id: id, directory: directory)
    }

    private func launch(_ pane: TerminalPane, id: UUID, directory: String = NSHomeDirectory()) {
        if onCreateProject != nil {
            pane.view.onCreateProject = { [weak self, weak pane] in
                if let pane { self?.onCreateProject?(pane) }
            }
        }
        pane.view.onOpenInFinder = { [weak self, weak pane] in
            guard let self, let pane else { return }
            let path = pane.workingDirectory ?? directory
            if let url = try? ProjectDirectories.existing(path) {
                _ = openFolderInFinder(url)
            }
        }
        pane.onTitle = { [weak self] _ in
            guard let self, layout.activeID == id else { return }
            updateTitle(for: id)
        }
        pane.onExit = { [weak self] status in
            guard let self else { return }
            if panes.count > 1 { closePane(id) }
            else if status == 0 { window?.close() }
            else { panes[id]?.showMessage("Shell fermé (\(ProcessExit.description(status)))") }
        }
        do {
            let environment = try AgentBrowserCoordinator.shared.environment(session: id, label: "Shell")
            try pane.launch(shell: TerminalPane.loginShell, directory: directory, environment: environment)
        } catch {
            pane.showMessage("Le shell n’a pas pu être ouvert : \(error.localizedDescription)")
        }
    }

    private func closePane(_ id: UUID) {
        guard panes.count > 1, let pane = panes.removeValue(forKey: id) else { return }
        AgentBrowserCoordinator.shared.revoke(id)
        pane.onExit = nil
        pane.stop()
        layout.removePane(id)
    }

    private func updateTitle(for id: UUID) {
        let title = panes[id]?.view.terminal.title ?? ""
        window?.title = title.isEmpty ? AppIdentity.displayName : title
    }

    func stop() {
        panes.keys.forEach { AgentBrowserCoordinator.shared.revoke($0) }
        for pane in panes.values {
            pane.onExit = nil
            pane.stop()
        }
    }

    @objc func closeActiveTab(_ sender: Any?) {
        window?.performClose(sender)
    }

    func windowWillClose(_ notification: Notification) {
        stop()
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) { panes[layout.activeID]?.view.invalidateCursor() }
    func windowDidResignKey(_ notification: Notification) { panes[layout.activeID]?.view.invalidateCursor() }
}

enum ProcessExit {
    static func description(_ status: Int32) -> String {
        let signal = status & 0x7f
        return signal == 0 ? "code de sortie \((status >> 8) & 0xff)" : "signal \(signal)"
    }
}
