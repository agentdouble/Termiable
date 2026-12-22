import AppKit
import Foundation
import RemoteSSH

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
                    self.refreshSidebarAgents()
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
            pane.terminal.showMessage(error.localizedDescription + " Appuyez sur Entrée ou choisissez Reconnecter dans le menu de la session pour réessayer.")
            installManualReconnectTrigger(for: pane, in: run)
        }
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
            pane.terminal.showMessage("Déconnecté. Appuyez sur Entrée ou choisissez Reconnecter dans le menu de la session pour retrouver ce terminal distant.")
            installManualReconnectTrigger(for: pane, in: run)
        } else if !RemoteReconnectPolicy.shouldAutoReconnect(exitStatus: status) {
            pane.remoteReconnectSuppressed = true
            pane.terminal.showMessage("Déconnecté. Appuyez sur Entrée ou choisissez Reconnecter dans le menu de la session pour retrouver ce terminal distant.")
            installManualReconnectTrigger(for: pane, in: run)
        } else {
            scheduleRemoteReconnect(for: pane, in: run, reason: nil)
        }
        refresh(run.record)
    }

    func scheduleRemoteReconnect(for pane: WorkspacePane, in run: WorkspaceSession, reason: String?) {
        guard !isShuttingDown, let connection = run.connection,
              runs[run.record.id] === run, run.panes[pane.id] === pane,
              !pane.remoteReconnectSuppressed else { return }
        pane.cancelRemoteReconnect()
        installManualReconnectTrigger(for: pane, in: run)

        guard let delay = remoteReconnectPolicy.delay(forAttempt: pane.remoteReconnectAttempt) else {
            pane.terminal.showMessage("Déconnecté. La reconnexion sera automatique au retour du réseau. Appuyez sur Entrée ou choisissez Reconnecter dans le menu de la session pour réessayer maintenant.")
            return
        }

        let delayText = RemoteReconnectPolicy.formatDelay(delay)
        if pane.remoteReconnectAttempt == 0 {
            if let reason, !reason.isEmpty {
                pane.terminal.showMessage("\(reason) Reconnexion à \(connection.name) dans \(delayText)…")
            } else {
                pane.terminal.showMessage("Déconnecté. Reconnexion à \(connection.name) dans \(delayText)…")
            }
        } else {
            pane.terminal.showMessage("Toujours déconnecté. Nouvel essai dans \(delayText)…")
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
                    pane.terminal.showMessage(error.localizedDescription + " Appuyez sur Entrée ou choisissez Reconnecter dans le menu de la session pour réessayer.")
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
