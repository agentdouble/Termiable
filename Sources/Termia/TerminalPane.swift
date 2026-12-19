import AppKit
import Darwin
import TerminalCore
import TerminalSession

final class TerminalPane {
    private let terminal = Terminal()
    private let appearance: TerminalAppearance
    private var session: PTYSession?
    private var syncFlushWorkItem: DispatchWorkItem?
    private(set) var hasUserInput = false
    lazy var view: TerminalView = {
        let view = TerminalView(terminal: terminal, appearance: appearance)
        view.onPaletteChanged = { [weak self] palette in
            self?.handlePaletteChange(palette)
        }
        return view
    }()
    var workingDirectory: String? { session?.workingDirectory }
    var foregroundFilePaths: [String] { session?.foregroundFilePaths ?? [] }
    var foregroundProcessIDs: [pid_t] { session?.foregroundProcessIDs ?? [] }
    var isForegroundShell: Bool { session?.isForegroundShell ?? false }
    var isRunning: Bool { session != nil }

    var onTitle: ((String) -> Void)?
    var onProgramUpdate: ((TerminalProgramStatus?, String?) -> Void)?
    var onChatableOpen: ((String) -> Void)?
    var onExit: ((Int32) -> Void)?

    init(appearance: TerminalAppearance) {
        self.appearance = appearance
        terminal.themeColors = appearance.palette.themeRGB
        terminal.onClipboardCopy = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        terminal.onChatableOpen = { [weak self] payload in
            self?.onChatableOpen?(payload)
        }
    }

    deinit {
        syncFlushWorkItem?.cancel()
    }

    func launch(shell: String, directory: String, environment: [String: String] = [:], arguments: [String]? = nil) throws {
        let environment = AgentCommands.shellEnvironment(shell: shell).merging(environment) { _, supplied in supplied }
        let session = try PTYSession(shell: shell, directory: directory, columns: terminal.columns,
                                     rows: terminal.rows, environment: environment, arguments: arguments)
        self.session = session
        terminal.themeColors = appearance.palette.themeRGB
        view.onInput = { [weak self, weak session] data in
            if session?.send(data) == true { self?.hasUserInput = true }
        }
        view.onTerminalEvent = { [weak session] data in
            _ = session?.send(data)
        }
        view.onResize = { [weak self, weak session] columns, rows in
            guard let self else { return }
            session?.resize(columns: columns, rows: rows,
                            pixelWidth: columns * terminal.cellPixelWidth,
                            pixelHeight: rows * terminal.cellPixelHeight)
        }
        session.onOutput = { [weak self] data in
            guard let self else { return }
            receive(data)
        }
        session.onExit = { [weak self] status in
            guard let self else { return }
            cancelSyncFlush()
            self.session = nil
            terminal.resetInputModes()
            onProgramUpdate?(nil, nil)
            onExit?(status)
        }
    }

    func showMessage(_ message: String) {
        receive(Data("\r\n[\(message)]\r\n".utf8))
    }

    func stop() {
        cancelSyncFlush()
        session?.stop()
    }

    /// Same PTY as keyboard input; no clipboard, shell quoting or extra process.
    func sendInput(_ text: String) -> Bool {
        guard session?.send(Data(text.utf8)) == true else { return false }
        hasUserInput = true
        return true
    }

    func readText(lines limit: Int) -> String {
        terminal.text(lastLines: limit)
    }

    private func handlePaletteChange(_ palette: TerminalPalette) {
        let wasLight = terminal.themeColors.background.isLight
        terminal.themeColors = palette.themeRGB
        if wasLight != palette.themeRGB.background.isLight {
            let notification = terminal.colorSchemeNotification()
            if !notification.isEmpty { _ = session?.send(Data(notification)) }
        }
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
        if terminal.synchronizedOutput {
            scheduleSyncFlush()
            return
        }
        flushDamage()
    }

    private func scheduleSyncFlush() {
        guard syncFlushWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.syncFlushWorkItem = nil
            self?.flushDamage()
        }
        syncFlushWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: item)
    }

    private func cancelSyncFlush() {
        syncFlushWorkItem?.cancel()
        syncFlushWorkItem = nil
    }

    private func flushDamage() {
        cancelSyncFlush()
        let damage = terminal.consumeDamage()
        if view.window != nil { view.refresh(damage: damage) }
    }

    static var loginShell: String {
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } }
        if let shell, shell.hasPrefix("/"), access(shell, X_OK) == 0 { return shell }
        return "/bin/zsh"
    }
}
