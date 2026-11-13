import AppKit
import Darwin
import TerminalCore
import TerminalSession

final class TerminalPane {
    private let terminal = Terminal()
    private let appearance: TerminalAppearance
    private var session: PTYSession?
    private(set) var hasUserInput = false
    lazy var view = TerminalView(terminal: terminal, appearance: appearance)
    var workingDirectory: String? { session?.workingDirectory }
    var foregroundFilePaths: [String] { session?.foregroundFilePaths ?? [] }
    var isRunning: Bool { session != nil }

    var onTitle: ((String) -> Void)?
    var onProgramUpdate: ((TerminalProgramStatus?, String?) -> Void)?
    var onExit: ((Int32) -> Void)?

    init(appearance: TerminalAppearance) {
        self.appearance = appearance
    }

    func launch(shell: String, directory: String, environment: [String: String] = [:], arguments: [String]? = nil) throws {
        let environment = AgentCommands.shellEnvironment(shell: shell).merging(environment) { _, supplied in supplied }
        let session = try PTYSession(shell: shell, directory: directory, columns: terminal.columns,
                                     rows: terminal.rows, environment: environment, arguments: arguments)
        self.session = session
        view.onInput = { [weak self, weak session] data in
            if session?.send(data) == true { self?.hasUserInput = true }
        }
        view.onResize = { [weak session] columns, rows in
            session?.resize(columns: columns, rows: rows)
        }
        session.onOutput = { [weak self] data in
            guard let self else { return }
            receive(data)
        }
        session.onExit = { [weak self] status in
            guard let self else { return }
            self.session = nil
            onProgramUpdate?(nil, nil)
            onExit?(status)
        }
    }

    func showMessage(_ message: String) {
        receive(Data("\r\n[\(message)]\r\n".utf8))
    }

    func stop() { session?.stop() }

    /// Same PTY as keyboard input; no clipboard, shell quoting or extra process.
    func sendInput(_ text: String) -> Bool {
        guard session?.send(Data(text.utf8)) == true else { return false }
        hasUserInput = true
        return true
    }

    func readText(lines limit: Int) -> String {
        let total = terminal.historyCount + terminal.rows
        return (max(0, total - limit)..<total).map { index in
            let cells = index < terminal.historyCount
                ? terminal.line(at: 0, scrollback: terminal.historyCount - index)
                : terminal.line(at: index - terminal.historyCount)
            return cells.filter { $0.width != 0 }.map { $0.text.isEmpty ? " " : $0.text }.joined()
                .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }

    private func receive(_ data: Data) {
        let previousTitle = terminal.title
        let previousStatus = terminal.programStatus
        let replies = data.withUnsafeBytes { bytes in
            terminal.feed(bytes.bindMemory(to: UInt8.self))
        }
        if !replies.isEmpty { session?.send(Data(replies)) }
        let titleChanged = terminal.title != previousTitle
        let status = terminal.programStatus
        if titleChanged { onTitle?(terminal.title) }
        if titleChanged || status != previousStatus {
            let includeTitle = titleChanged || status?.application != previousStatus?.application
            onProgramUpdate?(status, includeTitle ? terminal.title : nil)
        }
        let damage = terminal.consumeDamage()
        if view.window != nil { view.refresh(damage: damage) }
    }

    static var loginShell: String {
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } }
        if let shell, shell.hasPrefix("/"), access(shell, X_OK) == 0 { return shell }
        return "/bin/zsh"
    }
}
