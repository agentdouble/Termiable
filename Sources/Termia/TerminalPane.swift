import AppKit
import Darwin
import TerminalCore
import TerminalSession

final class TerminalPane {
    private let terminal = Terminal()
    private var session: PTYSession?
    private weak var preview: TerminalView?
    private(set) var hasUserInput = false
    lazy var view = TerminalView(terminal: terminal)

    var onTitle: ((String) -> Void)?
    var onProgramUpdate: ((TerminalProgramStatus?, String) -> Void)?
    var onExit: ((Int32) -> Void)?

    func launch(shell: String, directory: String) throws {
        let session = try PTYSession(shell: shell, directory: directory, columns: terminal.columns,
                                     rows: terminal.rows)
        self.session = session
        view.onInput = { [weak self, weak session] data in
            if session?.send(data) == true { self?.hasUserInput = true }
        }
        view.onResize = { [weak self, weak session] columns, rows in
            session?.resize(columns: columns, rows: rows)
            self?.preview?.needsDisplay = true
        }
        session.onOutput = { [weak self] data in
            guard let self else { return }
            receive(data)
        }
        session.onExit = { [weak self] status in
            guard let self else { return }
            self.session = nil
            onExit?(status)
        }
    }

    func showMessage(_ message: String) {
        receive(Data("\r\n[\(message)]\r\n".utf8))
    }

    func stop() { session?.stop() }

    func makePreview() -> TerminalView {
        if let preview { return preview }
        let preview = TerminalView(terminal: terminal, isPreview: true)
        self.preview = preview
        return preview
    }

    private func receive(_ data: Data) {
        let previousTitle = terminal.title
        let previousStatus = terminal.programStatus
        let replies = terminal.feed(data)
        if !replies.isEmpty { session?.send(Data(replies)) }
        if terminal.title != previousTitle { onTitle?(terminal.title) }
        if terminal.title != previousTitle || terminal.programStatus != previousStatus {
            onProgramUpdate?(terminal.programStatus, terminal.title)
        }
        let damage = terminal.consumeDamage()
        if view.window != nil { view.refresh(damage: damage) }
        if let preview, preview.window?.isVisible == true, !preview.visibleRect.isEmpty {
            preview.refresh(damage: damage)
        }
    }

    static var loginShell: String {
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } }
        if let shell, shell.hasPrefix("/"), access(shell, X_OK) == 0 { return shell }
        return "/bin/zsh"
    }
}
