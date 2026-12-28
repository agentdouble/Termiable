import AppKit
import Darwin
import ChromiumBrowser

final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var windows: [ObjectIdentifier: TerminalWindow] = [:]
    private var workspaceWindow: WorkspaceWindow?
    private let settings = TermiaSettings()
    private var interfaceAppearanceController: InterfaceAppearanceController?
    private var shortcutItems: [ShortcutAction: NSMenuItem] = [:]
    private var terminationSignal: DispatchSourceSignal?
    private var terminatingFromSignal = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        AgentSkillCoordinator.installBundledSkills()
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let terminationSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminationSignal.setEventHandler { [weak self] in
            self?.terminatingFromSignal = true
            NSApp.terminate(nil)
        }
        terminationSignal.activate()
        self.terminationSignal = terminationSignal
        NSWindow.allowsAutomaticWindowTabbing = false
        interfaceAppearanceController = InterfaceAppearanceController(settings: settings)
        do { try AgentBrowserCoordinator.shared.configure(enabled: settings.agentBrowserEnabled) }
        catch { try? settings.setAgentBrowserEnabled(false) }
        NSApp.mainMenu = makeMenu()
        settings.onShortcutsChanged = { [weak self] in self?.applyShortcuts() }
        applyShortcuts()
        let window = WorkspaceWindow(settings: settings)
        workspaceWindow = window
        window.showWindow(nil)
        do { try MimpliControlCoordinator.shared.start(workspace: window.workspace) }
        catch { NSLog("Mimpli control could not start: %@", error.localizedDescription) }
        window.workspace.loadProjects()
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWorkspace(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminatingFromSignal { return .terminateNow }
        guard workspaceWindow?.workspace.hasActiveSessions == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quitter \(AppIdentity.displayName) et arrêter les sessions en cours ?"
        alert.informativeText = "Les processus locaux s’arrêteront. Les conversations Codex, Claude et AGY reprendront à la réouverture de leurs terminaux. Les sessions distantes restent actives."
        alert.addButton(withTitle: "Quitter")
        alert.addCancelButton()
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        MimpliControlCoordinator.shared.stop()
        workspaceWindow?.workspace.stopAll()
        ChromiumEngine.shared.shutdown()
        AgentBrowserCoordinator.shared.stop()
        for window in windows.values { window.stop() }
    }

    @objc private func showSettings(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.showSettings()
    }

    @objc private func showKanban(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.showKanban()
    }

    @objc private func showWorkspace(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.showProjects()
    }

    @objc private func showAgent(_ sender: NSMenuItem) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.showAgent(number: sender.tag)
    }

    @objc private func addProject(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.leaveTab()
        let activeConn = workspaceWindow?.workspace.activeConnection
        workspaceWindow?.workspace.addProject(on: activeConn)
    }

    @objc private func newSpace(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.leaveTab()
        let activeConn = workspaceWindow?.workspace.activeConnection
        workspaceWindow?.workspace.newSpace(on: activeConn)
    }

    @objc private func newSession(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.newSession()
    }

    @objc private func openCTO(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.openCTO()
    }

    @objc private func newTerminal(_ sender: Any?) {
        workspaceWindow?.showWindow(nil)
        workspaceWindow?.workspace.newTerminal()
    }

    @objc private func newWindow(_ sender: Any?) {
        let controller = TerminalWindow(appearance: settings.terminalAppearance)
        let id = ObjectIdentifier(controller)
        controller.onClose = { [weak self] in self?.windows.removeValue(forKey: id) }
        controller.onCreateProject = { [weak self] terminal in
            guard let window = self?.workspaceWindow else { return }
            window.showWindow(nil)
            window.workspace.createProject(from: terminal)
        }
        windows[id] = controller
        controller.showWindow(nil)
        controller.openShell()
    }

    private func applyShortcuts() {
        for (action, item) in shortcutItems {
            let shortcut = settings.shortcut(for: action)
            item.keyEquivalent = shortcut?.key ?? ""
            item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
        }
    }

    @discardableResult
    private func addShortcut(_ action: ShortcutAction, to menu: NSMenu, selector: Selector, target: AnyObject? = nil) -> NSMenuItem {
        let item = menu.addItem(withTitle: action.title, action: selector, keyEquivalent: "")
        item.target = target
        shortcutItems[action] = item
        return item
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            menu.addItem(item)
            return submenu
        }

        let application = add(AppIdentity.displayName)
        application.addItem(withTitle: "Réglages…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        application.addItem(.separator())
        application.addItem(withTitle: "Masquer \(AppIdentity.displayName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = application.addItem(withTitle: "Masquer les autres", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        application.addItem(withTitle: "Tout afficher", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        application.addItem(.separator())
        application.addItem(withTitle: "Quitter \(AppIdentity.displayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let shell = add("Fichier")
        addShortcut(.openCTO, to: shell, selector: #selector(openCTO(_:)), target: self)
        addShortcut(.newSession, to: shell, selector: #selector(newSession(_:)), target: self)
        addShortcut(.newTerminal, to: shell, selector: #selector(newTerminal(_:)), target: self)
        addShortcut(.addProject, to: shell, selector: #selector(addProject(_:)), target: self)
        shell.addItem(withTitle: "Nouvel espace", action: #selector(newSpace(_:)), keyEquivalent: "").target = self
        addShortcut(.newShell, to: shell, selector: #selector(newWindow(_:)), target: self)
        shell.addItem(.separator())
        addShortcut(.splitRight, to: shell, selector: #selector(TerminalSplitView.splitRight(_:)))
        addShortcut(.splitDown, to: shell, selector: #selector(TerminalSplitView.splitDown(_:)))
        addShortcut(.closePane, to: shell, selector: #selector(TerminalSplitView.closePane(_:)))
        shell.addItem(.separator())
        addShortcut(.closeTab, to: shell, selector: #selector(WorkspaceController.closeActiveTab(_:)))
        addShortcut(.closeWindow, to: shell, selector: #selector(NSWindow.performClose(_:)))

        let edit = add("Édition")
        edit.addItem(withTitle: "Annuler", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Rétablir", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copier", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Coller", action: #selector(TerminalView.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Tout sélectionner", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")

        let window = add("Fenêtre")
        addShortcut(.minimizeWindow, to: window, selector: #selector(NSWindow.performMiniaturize(_:)))
        addShortcut(.showProjects, to: window, selector: #selector(showWorkspace(_:)), target: self)
        window.addItem(withTitle: "Kanban", action: #selector(showKanban(_:)), keyEquivalent: "").target = self
        window.addItem(.separator())
        for action in ShortcutAction.agentActions {
            addShortcut(action, to: window, selector: #selector(showAgent(_:)), target: self).tag = action.agentNumber!
        }
        NSApp.windowsMenu = window
        return menu
    }
}

AgentCommands.configureShellPath()
let app = ChromiumEngine.application()
let delegate = ApplicationDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
withExtendedLifetime(delegate) { app.run() }
