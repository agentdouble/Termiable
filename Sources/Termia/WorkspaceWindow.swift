import AppKit

final class WorkspaceWindow: NSWindowController, NSWindowDelegate {
    let workspace: WorkspaceController

    init(settings: TermiaSettings) {
        workspace = WorkspaceController(settings: settings)
        let size = NSSize(width: 1040, height: 640)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentViewController = workspace
        window.setContentSize(size)
        window.title = AppIdentity.displayName
        window.appearance = nil
        WorkspaceTheme.style(window, titleBar: WorkspaceTheme.skyTop, fullHeight: true)
        window.addTitlebarAccessoryViewController(WorkspaceSidebarControl(workspace: workspace))
        window.contentMinSize = NSSize(width: 640, height: 340)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func windowDidResignKey(_ notification: Notification) {
        workspace.cancelShortcutRecording()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}
