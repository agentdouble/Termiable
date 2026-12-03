import AppKit
import Foundation
import Network

/// Pure reconnection backoff and classification rules for remote SSH panes.
struct RemoteReconnectPolicy: Equatable, Sendable {
    var delays: [TimeInterval] = [1, 2, 4, 8, 15, 30]
    /// Once an SSH session has stayed up at least this long (or emitted readiness),
    /// a subsequent drop starts from the fastest retry delay again.
    var connectedResetThreshold: TimeInterval = 5

    func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 0, attempt < delays.count else { return nil }
        return delays[attempt]
    }

    /// Clean status 0 means the remote shell/tmux exited intentionally (e.g. `exit` or detach).
    /// Non-zero exits (such as OpenSSH 255 on timeout/broken pipe) or signals indicate a dropped link.
    static func shouldAutoReconnect(exitStatus: Int32) -> Bool {
        exitStatus != 0
    }

    static func isPermanentFailure(_ error: Error) -> Bool {
        isPermanentFailureMessage(error.localizedDescription)
    }

    static func isPermanentFailureMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        let markers = [
            "permission denied",
            "host key verification failed",
            "remote host identification has changed",
            "install tmux on this machine",
            "remote sessions require tmux",
            "enter an ssh hostname",
            "choose an absolute path",
            "enter an absolute remote folder path",
            "no such identity",
            "bad configuration option",
        ]
        return markers.contains { lower.contains($0) }
    }

    static func formatDelay(_ delay: TimeInterval) -> String {
        let seconds = max(1, Int(delay.rounded()))
        return "\(seconds)s"
    }
}

/// Deduplicates concurrent `RemoteExecution.prepare` probes for the same SSH connection
/// so a wake-from-sleep wave with multiple panes only runs one SSH check per host.
final class RemotePrepareCoalescer {
    typealias PrepareHandler = (SSHConnection) throws -> Void

    private let queue = DispatchQueue(label: "Mimpli.SSHReconnect", qos: .userInitiated, attributes: .concurrent)
    private let prepareHandler: PrepareHandler
    private var waiters: [UUID: [(Result<Void, Error>) -> Void]] = [:]

    init(prepare: @escaping PrepareHandler = { try RemoteExecution.prepare($0, timeout: 10) }) {
        self.prepareHandler = prepare
    }

    /// Must be called on the main thread; completion always fires on the main thread.
    func prepare(_ connection: SSHConnection, completion: @escaping (Result<Void, Error>) -> Void) {
        assert(Thread.isMainThread)
        if waiters[connection.id] != nil {
            waiters[connection.id]?.append(completion)
            return
        }
        waiters[connection.id] = [completion]
        let handler = prepareHandler
        queue.async { [weak self] in
            let result = Result { try handler(connection) }
            DispatchQueue.main.async {
                guard let self, let callbacks = self.waiters.removeValue(forKey: connection.id) else { return }
                for callback in callbacks { callback(result) }
            }
        }
    }
}

/// Triggers remote session recovery after macOS wakes from sleep or network connectivity returns/changes.
final class RemoteReconnectMonitor {
    private let onRecover: () -> Void
    private let settleDelay: TimeInterval
    private let monitorQueue = DispatchQueue(label: "Mimpli.NetworkMonitor", qos: .utility)
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var lastNetworkSignature: String?
    private var pendingTrigger: DispatchWorkItem?
    private var stopped = false

    init(settleDelay: TimeInterval = 1.5, onRecover: @escaping () -> Void) {
        self.settleDelay = settleDelay
        self.onRecover = onRecover
    }

    deinit {
        stop()
    }

    func start() {
        guard !stopped, wakeObserver == nil, pathMonitor == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRecovery()
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(for: path)
            let satisfied = path.status == .satisfied
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                let previous = self.lastNetworkSignature
                self.lastNetworkSignature = signature
                // Ignore the initial snapshot; trigger on recovery or interface changes (e.g. Wi-Fi / Tailscale).
                guard let previous, previous != signature, satisfied else { return }
                self.scheduleRecovery()
            }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }

    func stop() {
        stopped = true
        pendingTrigger?.cancel()
        pendingTrigger = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func scheduleRecovery() {
        guard !stopped else { return }
        pendingTrigger?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pendingTrigger = nil
            self.onRecover()
        }
        pendingTrigger = item
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: item)
    }

    private static func signature(for path: NWPath) -> String {
        let interfaces = path.availableInterfaces
            .map { "\($0.name):\($0.type)" }
            .sorted()
            .joined(separator: ",")
        return "\(path.status)|\(interfaces)"
    }
}

extension WorkspaceController {
    func startRemoteReconnectMonitoring() {
        guard remoteReconnectMonitor == nil else { return }
        let monitor = RemoteReconnectMonitor { [weak self] in
            self?.reconnectEligibleRemotePanes()
        }
        monitor.start()
        remoteReconnectMonitor = monitor
    }

    func stopRemoteReconnectMonitoring() {
        remoteReconnectMonitor?.stop()
        remoteReconnectMonitor = nil
    }

    func reconnectEligibleRemotePanes() {
        guard !isShuttingDown else { return }
        for run in Array(runs.values) where run.connection != nil {
            for pane in Array(run.panes.values) {
                guard pane.state == .failed, !pane.remoteReconnectSuppressed, !pane.isRemoteReconnecting else { continue }
                pane.cancelRemoteReconnect()
                pane.remoteReconnectAttempt = 0
                attemptRemoteReconnect(for: pane, in: run)
            }
        }
    }

    func reconnectPausedRemotePaneIfNeeded(_ pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, run.connection != nil, pane.state == .failed,
              !pane.remoteReconnectSuppressed, !pane.isRemoteReconnecting, pane.remoteReconnectWork == nil else { return }
        pane.remoteReconnectAttempt = 0
        attemptRemoteReconnect(for: pane, in: run)
    }

    func startRemoteSSH(_ pane: WorkspacePane, connection: SSHConnection, directory: String, in run: WorkspaceSession) {
        do {
            try launchRemoteTerminal(pane, connection, directory)
            pane.savedDirectory = directory
            pane.remoteSplitSourceID = nil
            pane.remoteLaunchedAt = Date()
        } catch {
            handleRemoteLaunchFailure(error, for: pane, in: run)
        }
    }

    func handleRemoteLaunchFailure(_ error: Error, for pane: WorkspacePane, in run: WorkspaceSession) {
        pane.state = .failed
        pane.program = nil
        if !pane.remoteReconnectSuppressed && !RemoteReconnectPolicy.isPermanentFailure(error) {
            scheduleRemoteReconnect(for: pane, in: run, reason: error.localizedDescription)
        } else {
            if RemoteReconnectPolicy.isPermanentFailure(error) {
                pane.remoteReconnectSuppressed = true
            }
            pane.terminal.showMessage(error.localizedDescription + " Press Return or choose Reconnect from the session menu to retry.")
            installManualReconnectTrigger(for: pane, in: run)
        }
        refreshAgentOverview()
        refresh(run.record)
    }

    func handleRemoteShellExit(_ pane: WorkspacePane, in run: WorkspaceSession, status: Int32) {
        pane.state = .failed
        pane.program = nil
        let wasConnected = pane.remoteConnected
            || pane.remoteLaunchedAt.map { Date().timeIntervalSince($0) >= remoteReconnectPolicy.connectedResetThreshold } == true
        if wasConnected {
            pane.remoteReconnectAttempt = 0
        }
        pane.remoteConnected = false

        if pane.remoteReconnectSuppressed {
            pane.terminal.showMessage("Disconnected. Press Return or choose Reconnect from the session menu to return to this remote terminal.")
            installManualReconnectTrigger(for: pane, in: run)
        } else if !RemoteReconnectPolicy.shouldAutoReconnect(exitStatus: status) {
            pane.remoteReconnectSuppressed = true
            pane.terminal.showMessage("Disconnected. Press Return or choose Reconnect from the session menu to return to this remote terminal.")
            installManualReconnectTrigger(for: pane, in: run)
        } else {
            scheduleRemoteReconnect(for: pane, in: run, reason: nil)
        }
        refreshAgentOverview()
        refresh(run.record)
    }

    func scheduleRemoteReconnect(for pane: WorkspacePane, in run: WorkspaceSession, reason: String?) {
        guard !isShuttingDown, let connection = run.connection,
              runs[run.record.id] === run, run.panes[pane.id] === pane,
              !pane.remoteReconnectSuppressed else { return }
        pane.cancelRemoteReconnect()
        installManualReconnectTrigger(for: pane, in: run)

        guard let delay = remoteReconnectPolicy.delay(forAttempt: pane.remoteReconnectAttempt) else {
            pane.terminal.showMessage("Disconnected. Will reconnect automatically when the network returns. Press Return or choose Reconnect from the session menu to retry now.")
            return
        }

        let delayText = RemoteReconnectPolicy.formatDelay(delay)
        if pane.remoteReconnectAttempt == 0 {
            if let reason, !reason.isEmpty {
                pane.terminal.showMessage("\(reason) Reconnecting to \(connection.name) in \(delayText)…")
            } else {
                pane.terminal.showMessage("Disconnected. Reconnecting to \(connection.name) in \(delayText)…")
            }
        } else {
            pane.terminal.showMessage("Still disconnected. Retrying in \(delayText)…")
        }

        let work = DispatchWorkItem { [weak self, weak run, weak pane] in
            guard let self, let run, let pane else { return }
            self.attemptRemoteReconnect(for: pane, in: run)
        }
        pane.remoteReconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func attemptRemoteReconnect(for pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, let connection = run.connection,
              runs[run.record.id] === run, run.panes[pane.id] === pane,
              pane.state == .failed, !pane.remoteReconnectSuppressed, !pane.isRemoteReconnecting else { return }
        pane.remoteReconnectWork?.cancel()
        pane.remoteReconnectWork = nil
        pane.isRemoteReconnecting = true

        remotePrepareCoalescer.prepare(connection) { [weak self, weak run, weak pane] result in
            guard let self, let run, let pane, !isShuttingDown,
                  runs[run.record.id] === run, run.panes[pane.id] === pane,
                  pane.state == .failed, !pane.remoteReconnectSuppressed else {
                pane?.isRemoteReconnecting = false
                return
            }
            pane.isRemoteReconnecting = false
            switch result {
            case .success:
                let nextAttempt = pane.remoteReconnectAttempt + 1
                let replacement = run.replace(pane, restartedAfterExit: false)
                replacement.remoteReconnectAttempt = nextAttempt
                refresh(run.record, focus: run.layout.activeID == pane.id)
                launch(replacement, in: run, prepared: replacement.remoteSplitSourceID == nil)
            case .failure(let error):
                if RemoteReconnectPolicy.isPermanentFailure(error) {
                    pane.remoteReconnectSuppressed = true
                    pane.terminal.showMessage(error.localizedDescription + " Press Return or choose Reconnect from the session menu to retry.")
                    installManualReconnectTrigger(for: pane, in: run)
                    refresh(run.record)
                } else {
                    pane.remoteReconnectAttempt += 1
                    scheduleRemoteReconnect(for: pane, in: run, reason: error.localizedDescription)
                }
            }
        }
    }

    func reconnectRemotePane(_ pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, run.connection != nil,
              runs[run.record.id] === run, run.panes[pane.id] === pane,
              pane.state == .failed, !pane.isRemoteReconnecting else { return }
        pane.cancelRemoteReconnect()
        pane.remoteReconnectSuppressed = false
        pane.remoteReconnectAttempt = 0
        restartPane(pane, in: run)
    }

    func installManualReconnectTrigger(for pane: WorkspacePane, in run: WorkspaceSession) {
        pane.terminal.view.onInput = { [weak self, weak run, weak pane] data in
            guard let self, let run, let pane,
                  data.contains(0x0D) || data.contains(0x0A) else { return }
            self.reconnectRemotePane(pane, in: run)
        }
    }
}
