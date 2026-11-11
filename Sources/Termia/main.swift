import AppKit

final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var windows: [ObjectIdentifier: TerminalWindow] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = makeMenu()
        newWindow(nil)
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        for window in windows.values { window.stop() }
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

        let shell = add("Shell")
        shell.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n").target = self
        shell.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = add("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(TerminalView.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")

        let window = add("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = window
        return menu
    }
}

let app = NSApplication.shared
let delegate = ApplicationDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
withExtendedLifetime(delegate) { app.run() }
