import AppKit
import Foundation
import Network

/// Pure reconnection backoff and classification rules for remote SSH panes.
struct RemoteReconnectPolicy: Equatable, Sendable {
    var delays: [TimeInterval] = [1, 2, 4, 8, 15, 30]
    /// Once an SSH session has stayed up at least this long (or emitted readiness),
    /// a subsequent drop starts from the fastest retry delay again.
    var connectedResetThreshold: TimeInterval = 5
    /// Minimum system sleep duration before proactively recycling pre-sleep SSH sockets
    /// on wake instead of waiting for ServerAlive timeouts.
    var wakeRecycleMinimumSleep: TimeInterval = 10

    func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 0, attempt < delays.count else { return nil }
        return delays[attempt]
    }

    /// Clean status 0 means the remote shell/tmux exited intentionally (e.g. `exit`).
    /// Non-zero exits (OpenSSH 255 on broken pipe/timeout, session.sh 75 when tmux is still alive,
    /// or signals) indicate a dropped link whose remote tmux session should be reattached.
    static func shouldAutoReconnect(exitStatus: Int32) -> Bool {
        exitStatus != 0
    }

    /// Recognizes Return / Enter in legacy encoding (`\r`, `\n`), Kitty CSI-u (`\x1b[13u`),
    /// and xterm modifyOtherKeys (`\x1b[27;...;13~`) so manual reconnect always responds.
    static func isReconnectKeyInput(_ data: Data) -> Bool {
        if data.contains(0x0D) || data.contains(0x0A) { return true }
        guard let text = String(data: data, encoding: .utf8) else { return false }
        if text == "\u{1b}[13u" || (text.hasPrefix("\u{1b}[13;") && text.hasSuffix("u")) { return true }
        if text.hasPrefix("\u{1b}[27;") && text.hasSuffix(";13~") { return true }
        return false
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

/// Triggers remote session recovery after macOS wakes from sleep, screen wake,
/// app activation, network connectivity changes, or slow periodic retries while online.
final class RemoteReconnectMonitor {
    enum RecoveryTrigger: Equatable, Sendable {
        case wake(wakeDate: Date, sleepDuration: TimeInterval?)
        case screenWake
        case appActivated
        case networkChange
        case periodic
    }

    private let onRecover: (RecoveryTrigger) -> Void
    private let settleDelay: TimeInterval
    private let periodicInterval: TimeInterval
    private let monitorQueue = DispatchQueue(label: "Mimpli.NetworkMonitor", qos: .utility)
    private var pathMonitor: NWPathMonitor?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var appActiveObserver: NSObjectProtocol?
    private var periodicTimer: DispatchSourceTimer?
    private var lastSleepDate: Date?
    private var lastNetworkSignature: String?
    private var isNetworkSatisfied = true
    private var pendingTrigger: DispatchWorkItem?
    private var pendingKind: RecoveryTrigger?
    private var stopped = false

    init(
        settleDelay: TimeInterval = 1.5,
        periodicInterval: TimeInterval = 20,
        onRecover: @escaping (RecoveryTrigger) -> Void
    ) {
        self.settleDelay = settleDelay
        self.periodicInterval = periodicInterval
        self.onRecover = onRecover
    }

    deinit {
        stop()
    }

    func start() {
        guard !stopped, wakeObserver == nil, pathMonitor == nil else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.lastSleepDate = Date()
        }
        wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let now = Date()
            let duration = self.lastSleepDate.map { now.timeIntervalSince($0) }
            self.lastSleepDate = nil
            self.scheduleRecovery(.wake(wakeDate: now, sleepDuration: duration))
        }
        screenWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRecovery(.screenWake)
        }
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRecovery(.appActivated)
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(for: path)
            let satisfied = path.status == .satisfied
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.isNetworkSatisfied = satisfied
                let previous = self.lastNetworkSignature
                self.lastNetworkSignature = signature
                // Ignore the initial snapshot; trigger on recovery or interface changes (e.g. Wi-Fi / Tailscale).
                guard let previous, previous != signature, satisfied else { return }
                self.scheduleRecovery(.networkChange)
            }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor

        if periodicInterval > 0 {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(
                deadline: .now() + periodicInterval,
                repeating: periodicInterval,
                leeway: .seconds(2)
            )
            timer.setEventHandler { [weak self] in
                guard let self, !self.stopped, self.isNetworkSatisfied else { return }
                self.onRecover(.periodic)
            }
            timer.resume()
            periodicTimer = timer
        }
    }

    func stop() {
        stopped = true
        pendingTrigger?.cancel()
        pendingTrigger = nil
        pendingKind = nil
        periodicTimer?.cancel()
        periodicTimer = nil
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let sleepObserver {
            workspaceCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            workspaceCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let screenWakeObserver {
            workspaceCenter.removeObserver(screenWakeObserver)
            self.screenWakeObserver = nil
        }
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func scheduleRecovery(_ trigger: RecoveryTrigger) {
        guard !stopped else { return }
        // Never downgrade a pending `.wake(...)` trigger to a weaker screen/app trigger.
        let effectiveTrigger: RecoveryTrigger
        if case .wake = pendingKind, case .wake = trigger {
            effectiveTrigger = trigger
        } else if case .wake = pendingKind {
            effectiveTrigger = pendingKind!
        } else {
            effectiveTrigger = trigger
        }
        pendingTrigger?.cancel()
        pendingKind = effectiveTrigger
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            let resolved = self.pendingKind ?? effectiveTrigger
            self.pendingTrigger = nil
            self.pendingKind = nil
            self.onRecover(resolved)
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
        let monitor = RemoteReconnectMonitor { [weak self] trigger in
            self?.handleRemoteRecoveryTrigger(trigger)
        }
        monitor.start()
        remoteReconnectMonitor = monitor
    }

    func stopRemoteReconnectMonitoring() {
        remoteReconnectMonitor?.stop()
        remoteReconnectMonitor = nil
    }

    func handleRemoteRecoveryTrigger(_ trigger: RemoteReconnectMonitor.RecoveryTrigger) {
        guard !isShuttingDown else { return }
        switch trigger {
        case .wake(let wakeDate, let sleepDuration):
            reconnectEligibleRemotePanes()
            if sleepDuration == nil || sleepDuration! >= remoteReconnectPolicy.wakeRecycleMinimumSleep {
                recyclePreWakeRunningRemotePanes(wakeDate: wakeDate)
            }
        case .screenWake, .appActivated, .networkChange:
            reconnectEligibleRemotePanes()
        case .periodic:
            reconnectPausedRemotePanes()
        }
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

    func reconnectPausedRemotePanes() {
        guard !isShuttingDown else { return }
        for run in Array(runs.values) where run.connection != nil {
            for pane in Array(run.panes.values) {
                reconnectPausedRemotePaneIfNeeded(pane, in: run)
            }
        }
    }

    /// After macOS wakes from sleep, existing SSH TCP sockets are typically half-open
    /// zombies until ServerAlive times out. Proactively probe each host once and
    /// seamlessly reattach pre-sleep remote tmux panes (or enter immediate retry if offline).
    func recyclePreWakeRunningRemotePanes(wakeDate: Date) {
        guard !isShuttingDown else { return }
        struct Candidate {
            weak var run: WorkspaceSession?
            weak var pane: WorkspacePane?
            let originalLaunchedAt: Date?
        }
        var byConnection: [UUID: (SSHConnection, [Candidate])] = [:]
        for run in Array(runs.values) {
            guard let connection = run.connection else { continue }
            for pane in Array(run.panes.values) {
                guard pane.state == .running,
                      !pane.remoteReconnectSuppressed,
                      !pane.isRemoteReconnecting,
                      let launchedAt = pane.remoteLaunchedAt,
                      launchedAt < wakeDate else { continue }
                let candidate = Candidate(run: run, pane: pane, originalLaunchedAt: pane.remoteLaunchedAt)
                if var entry = byConnection[connection.id] {
                    entry.1.append(candidate)
                    byConnection[connection.id] = entry
                } else {
                    byConnection[connection.id] = (connection, [candidate])
                }
            }
        }
        guard !byConnection.isEmpty else { return }

        for (_, (connection, candidates)) in byConnection {
            remotePrepareCoalescer.prepare(connection) { [weak self] result in
                guard let self, !self.isShuttingDown else { return }
                var recycledAny = false
                for candidate in candidates {
                    guard let run = candidate.run,
                          let pane = candidate.pane,
                          self.runs[run.record.id] === run,
                          run.panes[pane.id] === pane,
                          pane.state == .running,
                          pane.remoteLaunchedAt == candidate.originalLaunchedAt,
                          !pane.remoteReconnectSuppressed else { continue }

                    // Detach local SSH client only; remote tmux session & agent stay alive.
                    pane.cancelIdentityProbe()
                    pane.cancelRemoteReconnect()
                    pane.terminal.onExit = nil
                    pane.terminal.stop()

                    switch result {
                    case .success:
                        let replacement = run.replace(pane, restartedAfterExit: false)
                        replacement.remoteReconnectAttempt = 0
                        self.refresh(run.record, focus: run.layout.activeID == pane.id)
                        self.launch(replacement, in: run, prepared: true)
                        recycledAny = true
                    case .failure(let error):
                        pane.remoteReconnectAttempt = 0
                        self.handleRemoteLaunchFailure(error, for: pane, in: run)
                    }
                }
                if recycledAny {
                    self.refreshAgentOverview()
                }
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
                launch(replacement, in: run, prepared: true)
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
                  RemoteReconnectPolicy.isReconnectKeyInput(data) else { return }
            self.reconnectRemotePane(pane, in: run)
        }
    }
}
