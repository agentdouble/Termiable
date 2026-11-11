import AppKit

final class TerminalWindow: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let pane = TerminalPane()

    init() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 488),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Termia"
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 280, height: 160)
        window.backgroundColor = NSColor(cgColor: TerminalPalette.background) ?? .black
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentView = pane.view
        window.initialFirstResponder = pane.view
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func openShell() {
        pane.onTitle = { [weak self] title in self?.window?.title = title.isEmpty ? "Termia" : title }
        pane.onExit = { [weak self] status in
            if status == 0 { self?.window?.close() }
            else { self?.pane.showMessage("Shell closed (\(ProcessExit.description(status)))") }
        }
        do {
            try pane.launch(shell: TerminalPane.loginShell, directory: NSHomeDirectory())
        } catch {
            pane.showMessage("Unable to open a shell: \(error.localizedDescription)")
        }
    }

    func stop() { pane.stop() }

    func windowWillClose(_ notification: Notification) {
        stop()
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) { pane.view.invalidateCursor() }
    func windowDidResignKey(_ notification: Notification) { pane.view.invalidateCursor() }
}

enum ProcessExit {
    static func description(_ status: Int32) -> String {
        let signal = status & 0x7f
        return signal == 0 ? "exit code \((status >> 8) & 0xff)" : "signal \(signal)"
    }
}
