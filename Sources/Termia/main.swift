import AppKit

final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var windows: [ObjectIdentifier: TerminalWindow] = [:]
    private var workspaceWindow: WorkspaceWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = makeMenu()
        let window = WorkspaceWindow()
        workspaceWindow = window
        window.showWindow(nil)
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
        guard workspaceWindow?.workspace.hasActiveSessions == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Termia and stop running sessions?"
        alert.informativeText = "Open shells will exit. Projects and session names are saved."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        workspaceWindow?.workspace.stopAll()
        for window in windows.values { window.stop() }
    }

    @objc private func showWorkspace(_ sender: Any?) { workspaceWindow?.showWindow(nil) }

    @objc private func addProject(_ sender: Any?) {
        showWorkspace(nil)
        workspaceWindow?.workspace.addProject()
    }

    @objc private func newSession(_ sender: Any?) {
        showWorkspace(nil)
        workspaceWindow?.workspace.newSession()
    }

    @objc private func newWindow(_ sender: Any?) {
        let controller = TerminalWindow()
        let id = ObjectIdentifier(controller)
        controller.onClose = { [weak self] in self?.windows.removeValue(forKey: id) }
        windows[id] = controller
        controller.showWindow(nil)
        controller.openShell()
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

        let application = add("Termia")
        application.addItem(withTitle: "Quit Termia", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let shell = add("File")
        shell.addItem(withTitle: "New Session", action: #selector(newSession(_:)), keyEquivalent: "n").target = self
        shell.addItem(withTitle: "Add Project…", action: #selector(addProject(_:)), keyEquivalent: "o").target = self
        let newShell = shell.addItem(withTitle: "New Shell Window", action: #selector(newWindow(_:)), keyEquivalent: "n")
        newShell.keyEquivalentModifierMask = [.command, .shift]
        newShell.target = self
        shell.addItem(.separator())
        shell.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = add("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(TerminalView.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")

        let window = add("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Projects", action: #selector(showWorkspace(_:)), keyEquivalent: "1").target = self
        NSApp.windowsMenu = window
        return menu
    }
}

let app = NSApplication.shared
let delegate = ApplicationDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
withExtendedLifetime(delegate) { app.run() }
