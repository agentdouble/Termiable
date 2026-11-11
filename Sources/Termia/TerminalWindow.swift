import AppKit
import Darwin
import TerminalCore
import TerminalSession

final class TerminalWindow: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let terminal = Terminal()
    private lazy var terminalView = TerminalView(terminal: terminal)
    private var session: PTYSession?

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
        window.contentView = terminalView
        window.initialFirstResponder = terminalView
        terminalView.onInput = { [weak self] data in self?.session?.send(data) }
        terminalView.onResize = { [weak self] columns, rows in self?.session?.resize(columns: columns, rows: rows) }
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func openShell() {
        let loginShell = getpwuid(getuid()).flatMap { entry in
            entry.pointee.pw_shell.map { String(cString: $0) }
        }
        let shell = loginShell.flatMap { $0.hasPrefix("/") && access($0, X_OK) == 0 ? $0 : nil } ?? "/bin/zsh"
        do {
            let session = try PTYSession(shell: shell, directory: NSHomeDirectory(),
                                         columns: terminal.columns, rows: terminal.rows)
            session.onOutput = { [weak self] data in self?.receive(data) }
            session.onExit = { [weak self] status in self?.shellExited(status) }
            self.session = session
        } catch {
            receive(Data("Unable to open a shell: \(error.localizedDescription)\r\n".utf8))
        }
    }

    private func receive(_ data: Data) {
        let replies = terminal.feed(data)
        if !replies.isEmpty { session?.send(Data(replies)) }
        let title = terminal.title.isEmpty ? "Termia" : terminal.title
        if window?.title != title { window?.title = title }
        terminalView.refresh()
    }

    private func shellExited(_ status: Int32) {
        session = nil
        if status == 0 {
            window?.close()
            return
        }
        let signal = status & 0x7f
        let message = signal == 0 ? "exit code \((status >> 8) & 0xff)" : "signal \(signal)"
        receive(Data("\r\n[Shell closed: \(message)]\r\n".utf8))
    }

    func stop() {
        session?.stop()
        session = nil
    }

    func windowWillClose(_ notification: Notification) {
        stop()
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) { terminalView.invalidateCursor() }
    func windowDidResignKey(_ notification: Notification) { terminalView.invalidateCursor() }
}
