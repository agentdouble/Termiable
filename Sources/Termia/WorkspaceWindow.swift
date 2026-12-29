import AppKit

final class WorkspaceWindow: NSWindowController, NSWindowDelegate {
    let workspace: WorkspaceController
    private var pendingCloseAfterFullScreenExit = false
    /// Test hooks for verifying fullscreen exit behavior without triggering a real Mission Control animation.
    var isWindowFullScreenForTesting: ((NSWindow) -> Bool)?
    var exitFullScreenForTesting: ((NSWindow) -> Void)?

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
        window.contentMinSize = NSSize(width: 640, height: 340)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        pendingCloseAfterFullScreenExit = false
        super.showWindow(sender)
    }

    func windowDidResignKey(_ notification: Notification) {
        workspace.cancelShortcutRecording()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let isFullScreen = isWindowFullScreenForTesting?(sender) ?? sender.styleMask.contains(.fullScreen)
        if isFullScreen {
            if !pendingCloseAfterFullScreenExit {
                pendingCloseAfterFullScreenExit = true
                if let exitFullScreenForTesting {
                    exitFullScreenForTesting(sender)
                } else {
                    sender.toggleFullScreen(nil)
                }
            }
            return false
        }
        return true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard pendingCloseAfterFullScreenExit else { return }
        pendingCloseAfterFullScreenExit = false
        (notification.object as? NSWindow ?? window)?.close()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        guard pendingCloseAfterFullScreenExit else { return }
        pendingCloseAfterFullScreenExit = false
        window.close()
    }
}
