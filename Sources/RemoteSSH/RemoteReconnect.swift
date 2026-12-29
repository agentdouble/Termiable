import AppUI
import AppKit
import Foundation
import Network

/// Pure reconnection backoff and classification rules for remote SSH panes.
public struct RemoteReconnectPolicy: Equatable, Sendable {
    public var delays: [TimeInterval]
    /// Once an SSH session has stayed up at least this long (or emitted readiness),
    /// a subsequent drop starts from the fastest retry delay again.
    public var connectedResetThreshold: TimeInterval
    /// Minimum system sleep duration before proactively recycling pre-sleep SSH sockets
    /// on wake instead of waiting for ServerAlive timeouts.
    public var wakeRecycleMinimumSleep: TimeInterval

    public init(
        delays: [TimeInterval] = [1, 2, 4, 8, 15, 30],
        connectedResetThreshold: TimeInterval = 5,
        wakeRecycleMinimumSleep: TimeInterval = 10
    ) {
        self.delays = delays
        self.connectedResetThreshold = connectedResetThreshold
        self.wakeRecycleMinimumSleep = wakeRecycleMinimumSleep
    }

    public func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 0, attempt < delays.count else { return nil }
        return delays[attempt]
    }

    /// Clean status 0 means the remote shell/tmux exited intentionally (e.g. `exit`).
    /// Non-zero exits (OpenSSH 255 on broken pipe/timeout, session.sh 75 when tmux is still alive,
    /// or signals) indicate a dropped link whose remote tmux session should be reattached.
    public static func shouldAutoReconnect(exitStatus: Int32) -> Bool {
        exitStatus != 0
    }

    /// Recognizes Return / Enter in legacy encoding (`\r`, `\n`), Kitty CSI-u (`\x1b[13u`),
    /// and xterm modifyOtherKeys (`\x1b[27;...;13~`) so manual reconnect always responds.
    public static func isReconnectKeyInput(_ data: Data) -> Bool {
        if data.contains(0x0D) || data.contains(0x0A) { return true }
        guard let text = String(data: data, encoding: .utf8) else { return false }
        if text == "\u{1b}[13u" || (text.hasPrefix("\u{1b}[13;") && text.hasSuffix("u")) { return true }
        if text.hasPrefix("\u{1b}[27;") && text.hasSuffix(";13~") { return true }
        return false
    }

    public static func isPermanentFailure(_ error: Error) -> Bool {
        isPermanentFailureMessage(error.localizedDescription)
    }

    public static func isPermanentFailureMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        let markers = [
            "permission denied",
            "host key verification failed",
            "remote host identification has changed",
            "clé d’hôte de cette machine a changé",
            "clé d’hôte inconnue",
            "authentification ssh refusée",
            "clé ssh introuvable",
            "install tmux on this machine",
            "remote sessions require tmux",
            "enter an ssh hostname",
            "choose an absolute path",
            "enter an absolute remote folder path",
            "installez tmux sur cette machine",
            "sessions distantes nécessitent tmux",
            "saisissez un chemin distant absolu",
            "no such identity",
            "bad configuration option",
            "exec request failed",
        ]
        return markers.contains { lower.contains($0) }
    }

    public static func formatDelay(_ delay: TimeInterval) -> String {
        let seconds = max(1, Int(delay.rounded()))
        return "\(seconds)s"
    }
}

/// Deduplicates concurrent `RemoteExecution.prepare` probes for the same SSH connection
/// so a wake-from-sleep wave with multiple panes only runs one SSH check per host.
public final class RemotePrepareCoalescer {
    public typealias PrepareHandler = (SSHConnection) throws -> Void

    private let queue = DispatchQueue(label: "Mimpli.SSHReconnect", qos: .userInitiated, attributes: .concurrent)
    private let prepareHandler: PrepareHandler
    private var waiters: [UUID: [(Result<Void, Error>) -> Void]] = [:]

    public init(prepare: @escaping PrepareHandler = { try RemoteExecution.prepare($0, timeout: 10) }) {
        self.prepareHandler = prepare
    }

    /// Must be called on the main thread; completion always fires on the main thread.
    public func prepare(_ connection: SSHConnection, completion: @escaping (Result<Void, Error>) -> Void) {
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
public final class RemoteReconnectMonitor {
    public enum RecoveryTrigger: Equatable, Sendable {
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

    public init(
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

    public func start() {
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

    public func stop() {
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

