import AppKit

final class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let settingsController: SettingsController

    init(settings: TermiaSettings) {
        settingsController = SettingsController(settings: settings)
        let size = NSSize(width: 560, height: 432)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentViewController = FramedWorkspace(content: settingsController, size: size, title: "Settings")
        window.title = "Settings"
        FramedWorkspace.style(window)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        if window?.isVisible != true { settingsController.prepareToShow() }
        super.showWindow(sender)
    }

    func windowDidResignKey(_ notification: Notification) { settingsController.cancelRecording() }
}
