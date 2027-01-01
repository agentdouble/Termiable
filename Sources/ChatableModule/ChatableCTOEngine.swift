import AgentsCore
import AppUI
import Foundation
import RemoteSSH

public enum CTOWorkerError: LocalizedError, Equatable {
    case emptyPrompt
    case workerNotFound(UUID)
    case workerAlreadyRunning(String)
    case cannotRemoveRunningWorker(String)
    case cannotCloseRunningWorker(String)
    case targetNotFound(UUID)
    case missingSSHConnection(String)
    case noProjectEnabled
    case projectRequired([String])
    case projectDisabled(String)
    case computerUseUnavailableOnRemote

    public var errorDescription: String? {
        switch self {
        case .emptyPrompt:
            return "Le prompt de l’agent worker ne peut pas être vide."
        case .workerNotFound(let id):
            return "Agent worker introuvable : \(id.uuidString)"
        case .workerAlreadyRunning(let name):
            return "L’agent « \(name) » est déjà en cours d’exécution. Attends sa fin ou arrête-le avant d’envoyer une nouvelle consigne."
        case .cannotRemoveRunningWorker(let name):
            return "Arrête d’abord l’agent « \(name) » avant de le supprimer."
        case .cannotCloseRunningWorker(let name):
            return "Arrête d’abord l’agent « \(name) » avant de le clôturer."
        case .targetNotFound(let id):
            return "Dossier cible CTO introuvable : \(id.uuidString)"
        case .missingSSHConnection(let name):
            return "Connexion SSH introuvable dans Termiable : \(name)"
        case .noProjectEnabled:
            return "Aucun projet n’est activé pour CTO. L’utilisateur peut en activer un dans la barre latérale de CTO."
        case .projectRequired(let labels):
            return "Précise le projet avec `target_id`. Projets possibles : \(labels.joined(separator: ", "))"
        case .projectDisabled(let name):
            return "Le projet de l’agent « \(name) » n’est plus activé pour CTO."
        case .computerUseUnavailableOnRemote:
            return "Les workers computer_use (Peekaboo) ne sont disponibles que localement sur ce Mac."
        }
    }
}

public struct CTOWorkerSpawnOptions: Sendable {
    public let name: String?
    public let path: String?
    public let prompt: String
    public let agent: SessionAgent
    public let model: String?
    public let effort: String?
    /// Told to the user when the request could not be followed as is.
    public let notice: String?
    public let isolated: Bool
    public let targetID: UUID?
    public let connectionID: UUID?
    /// Spawns a fast local macOS computer-use (Peekaboo) worker without requiring a project target.
    public let computerUse: Bool

    public init(
        name: String? = nil,
        path: String? = nil,
        prompt: String,
        agent: SessionAgent = .agy,
        model: String? = nil,
        effort: String? = nil,
        notice: String? = nil,
        isolated: Bool = false,
        targetID: UUID? = nil,
        connectionID: UUID? = nil,
        computerUse: Bool = false
    ) {
        self.name = name
        self.path = path
        self.prompt = prompt
        self.agent = agent
        self.model = model
        self.effort = effort
        self.notice = notice
        self.isolated = isolated
        self.targetID = targetID
        self.connectionID = connectionID
        self.computerUse = computerUse
    }
}

/// Manages headless worker agents spawned and resumed by a CTO orchestrator tab.
/// Always accessed on the main thread (matching AppKit / WorkspaceController lifecycle).
public final class CTOWorkerManager: @unchecked Sendable {
    public let tabID: UUID
    public var rootDirectory: String
    public let connection: SSHConnection?
    public var targets: [CTOScopeTarget] = []
    /// Restricts the workers to `targets`, ignoring `rootDirectory`.
    public var projectsOnly = false
    public var connectionResolver: ((UUID) -> SSHConnection?)?
    public var agentClient: ChatableAgentRunning
    /// Current macOS screen access mode of the owning CTO tab (used for `computer_use` workers).
    public var screenAccessModeProvider: (() -> CTOScreenAccessMode)?
    /// Current Peekaboo diagnostic status (overridable in tests).
    public var peekabooStatusProvider: (() -> CTOPeekabooStatus)?
    /// Extra environment (`MIMPLI_CONTROL_CONFIG`, `PATH`, `MIMPLI_CTO_TAB_ID`) injected into local `computer_use` workers so they can call `mimpli call cto_peekaboo`.
    public var workerExtraEnvironmentProvider: (() -> [String: String])?
    /// Replaced in tests, which have no SSH machine to ask.
    var resolveRemoteFolder: (String?, String, SSHConnection) throws -> (directory: String, relativePath: String) = {
        try CTOScopeResolver.resolveRemote(requestedPath: $0, rootDirectory: $1, connection: $2)
    }

    /// Replaced in tests, which have no CLI session to read.
    var usedModelReader: CTOWorkerModelReader.Read = CTOWorkerModelReader.live
    /// When a running worker's session is read for what its output leaves out.
    var usedModelDelays: [TimeInterval] = [2, 12]

    public private(set) var workers: [CTOWorkerRecord] = []

    /// Fired whenever the workers list or a worker's live state changes (UI refresh + persistence).
    public var onWorkersChanged: (([CTOWorkerRecord], Bool) -> Void)?
    /// Fired when a worker finishes a turn (`.done` or `.error`, not manual `.cancelled`) so CTO can report back.
    public var onWorkerFinished: ((CTOWorkerRecord) -> Void)?

    private var activeHandles: [UUID: ChatableTurnHandle] = [:]
    private var activeTurnIDs: [UUID: UUID] = [:]
    private var streamingBuffers: [UUID: String] = [:]
    private var streamingActivities: [UUID: [String]] = [:]
    private var throttledNotifyWork: DispatchWorkItem?

    public init(
        tabID: UUID,
        rootDirectory: String,
        connection: SSHConnection?,
        agentClient: ChatableAgentRunning,
        initialWorkers: [CTOWorkerRecord] = []
    ) {
        self.tabID = tabID
        self.rootDirectory = rootDirectory
        self.connection = connection
        self.agentClient = agentClient
        self.workers = initialWorkers.map { $0.restoredFromDisk() }
    }

    public var runningCount: Int {
        workers.filter { $0.status == .running }.count
    }

    public func worker(id: UUID) -> CTOWorkerRecord? {
        workers.first { $0.id == id }
    }

    public func replaceWorkers(_ restored: [CTOWorkerRecord]) {
        stopAll(silent: true)
        workers = restored.map { $0.restoredFromDisk() }
        notifyChanged(persist: false)
        readMissingUsedModels()
    }

    /// Follows again the SSH runs that kept going while Termiable was closed. Their whole output is read back.
    public func reattachRemoteRuns() {
        for worker in workers where worker.status == .running && activeHandles[worker.id] == nil {
            if let runID = worker.remoteRunID, let turn = worker.turns.last, resolvedConnection(for: worker) != nil {
                launchTurn(for: worker.id, turnID: turn.id, prompt: "", remoteRunID: runID)
            } else if let index = workers.firstIndex(where: { $0.id == worker.id }) {
                workers[index].markInterrupted()
                notifyChanged(persist: true)
            }
        }
    }

    @discardableResult
    public func spawnWorker(_ options: CTOWorkerSpawnOptions) throws -> CTOWorkerRecord {
        let prompt = options.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw CTOWorkerError.emptyPrompt }

        var computerUseMode: CTOScreenAccessMode = .off
        if options.computerUse {
            guard connection == nil else {
                throw CTOWorkerError.computerUseUnavailableOnRemote
            }
            computerUseMode = screenAccessModeProvider?() ?? .off
            guard computerUseMode != .off else {
                throw CTOPeekabooError.accessDisabled
            }
        }

        let targetResolution = try resolveTargetAndPath(options)
        let activeConnection = targetResolution.connection
        if options.computerUse, activeConnection != nil {
            throw CTOWorkerError.computerUseUnavailableOnRemote
        }
        let activeRoot = targetResolution.rootDirectory
        let requestedSubpath = targetResolution.subpath

        let resolved: (directory: String, relativePath: String)
        if let activeConnection {
            resolved = try resolveRemoteFolder(requestedSubpath, activeRoot, activeConnection)
        } else {
            resolved = try CTOScopeResolver.resolveLocal(
                requestedPath: requestedSubpath,
                rootDirectory: activeRoot
            )
        }

        let workerID = UUID()
        let cleanedName = options.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayRelative: String
        if let target = targetResolution.target {
            displayRelative = resolved.relativePath == "." ? target.label : "\(target.label)/\(resolved.relativePath)"
        } else if options.computerUse && resolved.relativePath == "." {
            displayRelative = "Écran"
        } else {
            displayRelative = resolved.relativePath
        }
        let defaultName: String
        if options.computerUse && displayRelative == "Écran" {
            defaultName = "Écran"
        } else if displayRelative == "." {
            defaultName = activeConnection != nil
                ? RemotePath.lastComponent(of: resolved.directory)
                : URL(fileURLWithPath: resolved.directory).lastPathComponent
        } else {
            defaultName = displayRelative
        }
        let displayName = (cleanedName?.isEmpty == false) ? cleanedName! : defaultName

        var worktreePath: String?
        var worktreeBranch: String?
        if options.isolated {
            let wt: CTOWorktreeInfo
            if let activeConnection {
                wt = try CTOScopeResolver.createRemoteWorktree(
                    targetDirectory: resolved.directory,
                    tabID: tabID,
                    workerID: workerID,
                    slug: displayName,
                    connection: activeConnection
                )
            } else {
                wt = try CTOScopeResolver.createLocalWorktree(
                    targetDirectory: resolved.directory,
                    tabID: tabID,
                    workerID: workerID,
                    slug: displayName
                )
            }
            worktreePath = wt.path
            worktreeBranch = wt.branch
        }

        let turn = CTOWorkerTurn(prompt: prompt)
        let record = CTOWorkerRecord(
            id: workerID,
            name: displayName,
            agent: options.agent,
            model: options.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            effort: options.effort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            launchNotice: options.notice,
            relativePath: displayRelative,
            directory: resolved.directory,
            targetID: targetResolution.target?.id,
            connectionID: activeConnection?.id,
            connectionName: activeConnection?.name,
            worktreePath: worktreePath,
            worktreeBranch: worktreeBranch,
            conversationID: nil,
            status: .running,
            liveActivity: "Démarrage…",
            liveOutputPreview: nil,
            lastSummary: "",
            lastError: nil,
            usage: nil,
            turns: [turn],
            isComputerUse: options.computerUse
        )
        let effectivePrompt = options.computerUse
            ? CTOPromptBuilder.computerUseWorkerPrompt(
                prompt,
                tabID: tabID,
                mode: computerUseMode,
                peekabooStatus: peekabooStatusProvider?()
            )
            : prompt
        workers.append(record)
        notifyChanged(persist: true)
        launchTurn(for: workerID, turnID: turn.id, prompt: effectivePrompt)
        return record
    }

    private func resolveTargetAndPath(_ options: CTOWorkerSpawnOptions) throws -> (
        target: CTOScopeTarget?,
        rootDirectory: String,
        subpath: String?,
        connection: SSHConnection?
    ) {
        if options.computerUse {
            let trimmedPath = options.path?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasExplicitPath = trimmedPath != nil && !trimmedPath!.isEmpty && trimmedPath != "."
            if options.targetID == nil && options.connectionID == nil && !hasExplicitPath {
                return (nil, rootDirectory, ".", nil)
            }
        }

        if projectsOnly {
            let match = try CTOProjectScope.resolve(path: options.path, targetID: options.targetID,
                                                    connectionID: options.connectionID, targets: targets)
            return (match.target, match.target.directory, match.subpath, try resolveConnection(for: match.target))
        }

        // 1. Explicit target_id
        if let targetID = options.targetID {
            guard let target = targets.first(where: { $0.id == targetID }) else {
                throw CTOWorkerError.targetNotFound(targetID)
            }
            let conn = try resolveConnection(for: target)
            return (target, target.directory, options.path, conn)
        }

        // 2. Explicit connection_id matching one of the configured targets
        if let connID = options.connectionID {
            let matching = targets.filter { $0.connectionID == connID }
            if let req = options.path?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
                if let exact = matching.first(where: {
                    RemotePath.contains(parent: $0.directory, child: req)
                        || req.caseInsensitiveCompare($0.label) == .orderedSame
                        || req.lowercased().hasPrefix($0.label.lowercased() + "/")
                        || req.lowercased().hasPrefix($0.label.lowercased() + "\\")
                }) {
                    let sub = stripLabelPrefix(req, label: exact.label)
                    let conn = try resolveConnection(for: exact)
                    return (exact, exact.directory, sub, conn)
                }
            }
            if let first = matching.first {
                let conn = try resolveConnection(for: first)
                return (first, first.directory, options.path, conn)
            }
        }

        // 3. Path matches a configured target's label or directory prefix
        if let req = options.path?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
            for target in targets {
                if req.caseInsensitiveCompare(target.label) == .orderedSame {
                    let conn = try resolveConnection(for: target)
                    return (target, target.directory, ".", conn)
                }
                if req.lowercased().hasPrefix(target.label.lowercased() + "/")
                    || req.lowercased().hasPrefix(target.label.lowercased() + "\\") {
                    let sub = String(req.dropFirst(target.label.count + 1))
                    let conn = try resolveConnection(for: target)
                    return (target, target.directory, sub, conn)
                }
                if RemotePath.contains(parent: target.directory, child: req) {
                    let conn = try resolveConnection(for: target)
                    return (target, target.directory, req, conn)
                }
            }
        }

        // 4. Default: primary CTO folder
        return (nil, rootDirectory, options.path, connection)
    }

    private func resolveConnection(for target: CTOScopeTarget) throws -> SSHConnection? {
        guard let connID = target.connectionID else { return nil }
        if let conn = connection, conn.id == connID { return conn }
        guard let resolved = connectionResolver?(connID) else {
            throw CTOWorkerError.missingSSHConnection(target.connectionName ?? connID.uuidString)
        }
        return resolved
    }

    private func stripLabelPrefix(_ path: String, label: String) -> String {
        if path.caseInsensitiveCompare(label) == .orderedSame { return "." }
        if path.lowercased().hasPrefix(label.lowercased() + "/")
            || path.lowercased().hasPrefix(label.lowercased() + "\\") {
            return String(path.dropFirst(label.count + 1))
        }
        return path
    }

    /// Resumes an existing worker using its preserved CLI conversation ID and working directory/worktree.
    @discardableResult
    public func sendToWorker(
        id: UUID,
        prompt rawPrompt: String,
        launch: CTOWorkerLaunch? = nil
    ) throws -> CTOWorkerRecord {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw CTOWorkerError.emptyPrompt }
        guard let index = workers.firstIndex(where: { $0.id == id }) else {
            throw CTOWorkerError.workerNotFound(id)
        }
        guard workers[index].status != .running else {
            throw CTOWorkerError.workerAlreadyRunning(workers[index].name)
        }
        var computerUseMode: CTOScreenAccessMode = .off
        if workers[index].isComputerUse {
            guard connection == nil && workers[index].connectionID == nil else {
                throw CTOWorkerError.computerUseUnavailableOnRemote
            }
            computerUseMode = screenAccessModeProvider?() ?? .off
            guard computerUseMode != .off else {
                throw CTOPeekabooError.accessDisabled
            }
        }
        let allowNeutralComputerUse = workers[index].isComputerUse && workers[index].targetID == nil
        if projectsOnly, !allowNeutralComputerUse, !CTOProjectScope.covers(workers[index], targets: targets) {
            throw CTOWorkerError.projectDisabled(workers[index].name)
        }
        // Never fall back to another machine: the folder and the conversation only exist on this one.
        if workers[index].connectionID != nil, resolvedConnection(for: workers[index]) == nil {
            throw CTOWorkerError.missingSSHConnection(workers[index].connectionName ?? workers[index].name)
        }

        if let launch {
            let agentChanged = !workers[index].isResumable && launch.agent != workers[index].agent
            let modelChanged = launch.model != workers[index].model
                || (workers[index].usedModel != nil && workers[index].usedModel != launch.model)
            let effortChanged = launch.effort != workers[index].effort
                || (workers[index].usedEffort != nil && workers[index].usedEffort != launch.effort)
            if agentChanged {
                workers[index].agent = launch.agent
            }
            if agentChanged || modelChanged || effortChanged {
                workers[index].model = launch.model
                workers[index].effort = launch.effort
                workers[index].usedModel = nil
                workers[index].usedEffort = nil
            }
            workers[index].launchNotice = launch.notice
        }

        let turn = CTOWorkerTurn(prompt: prompt)
        workers[index].status = .running
        workers[index].closedAt = nil
        workers[index].liveActivity = workers[index].isResumable ? "Reprise…" : "Démarrage…"
        workers[index].liveOutputPreview = nil
        workers[index].lastError = nil
        workers[index].turns.append(turn)
        workers[index].updatedAt = Date()
        let updated = workers[index]
        let effectivePrompt = updated.isComputerUse
            ? CTOPromptBuilder.computerUseWorkerPrompt(
                prompt,
                tabID: tabID,
                mode: computerUseMode,
                peekabooStatus: peekabooStatusProvider?()
            )
            : prompt
        notifyChanged(persist: true)
        launchTurn(for: id, turnID: turn.id, prompt: effectivePrompt)
        return updated
    }

    /// Puts the worker back to work, on the user's follow-up or simply on its own task.
    @discardableResult
    public func relaunchWorker(id: UUID, followUp: String = "") throws -> CTOWorkerRecord {
        guard let worker = worker(id: id) else { throw CTOWorkerError.workerNotFound(id) }
        let followUp = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        return try sendToWorker(id: id, prompt: followUp.isEmpty ? worker.defaultRelaunchPrompt : followUp)
    }

    /// Acknowledges a failed or stopped worker. It stays resumable.
    @discardableResult
    public func closeWorker(id: UUID) throws -> CTOWorkerRecord {
        guard let index = workers.firstIndex(where: { $0.id == id }) else {
            throw CTOWorkerError.workerNotFound(id)
        }
        if workers[index].status == .running {
            throw CTOWorkerError.cannotCloseRunningWorker(workers[index].name)
        }
        if workers[index].closedAt == nil {
            workers[index].closedAt = Date()
            notifyChanged(persist: true)
        }
        return workers[index]
    }

    /// Permanently forgets every closed worker.
    public func removeClosedWorkers() {
        guard !workers.filter(.closed).isEmpty else { return }
        workers.removeAll { $0.lifecycle == .closed }
        notifyChanged(persist: true)
    }

    @discardableResult
    public func stopWorker(id: UUID) throws -> CTOWorkerRecord {
        guard let index = workers.firstIndex(where: { $0.id == id }) else {
            throw CTOWorkerError.workerNotFound(id)
        }
        cancelHandle(for: id, silent: false)
        return workers[index]
    }

    public func removeWorker(id: UUID) throws {
        guard let index = workers.firstIndex(where: { $0.id == id }) else {
            throw CTOWorkerError.workerNotFound(id)
        }
        if workers[index].status == .running {
            throw CTOWorkerError.cannotRemoveRunningWorker(workers[index].name)
        }
        workers.remove(at: index)
        notifyChanged(persist: true)
    }

    /// Detaches any running handle targeting `connectionID` without cancelling work on the remote host,
    /// then removes those workers from this tab's local list.
    @discardableResult
    public func detachAndRemoveWorkers(forConnectionID connectionID: UUID) -> Int {
        let matchingIDs = workers.filter { $0.connectionID == connectionID }.map(\.id)
        guard !matchingIDs.isEmpty else { return 0 }
        for id in matchingIDs {
            activeTurnIDs.removeValue(forKey: id)
            streamingBuffers.removeValue(forKey: id)
            streamingActivities.removeValue(forKey: id)
            activeHandles.removeValue(forKey: id)?.detach()
        }
        workers.removeAll { $0.connectionID == connectionID }
        notifyChanged(persist: true)
        return matchingIDs.count
    }

    public func stopAll(silent: Bool = false) {
        let ids = Array(activeHandles.keys)
        for id in ids {
            cancelHandle(for: id, silent: silent)
        }
        throttledNotifyWork?.cancel()
        throttledNotifyWork = nil
    }

    /// Before Termiable quits: local processes are stopped, SSH runs keep going and are reattached next time.
    public func suspendAll() {
        for id in Array(activeHandles.keys) where worker(id: id)?.connectionID == nil {
            cancelHandle(for: id, silent: true, interruptedByShutdown: true)
        }
        detachAll()
    }

    public func detachAll() {
        for (_, handle) in activeHandles {
            handle.detach()
        }
        activeHandles.removeAll()
        activeTurnIDs.removeAll()
        streamingBuffers.removeAll()
        streamingActivities.removeAll()
        throttledNotifyWork?.cancel()
        throttledNotifyWork = nil
    }

    // MARK: - Execution

    private func resolvedConnection(for worker: CTOWorkerRecord) -> SSHConnection? {
        guard let id = worker.connectionID else { return nil }
        return connection?.id == id ? connection : connectionResolver?(id)
    }

    private func launchTurn(for workerID: UUID, turnID: UUID, prompt: String, remoteRunID: String? = nil) {
        guard let worker = worker(id: workerID) else { return }
        activeTurnIDs[workerID] = turnID
        streamingBuffers[workerID] = ""
        streamingActivities[workerID] = []

        let extraEnv: [String: String] = (worker.isComputerUse && worker.connectionID == nil)
            ? (workerExtraEnvironmentProvider?() ?? [:])
            : [:]

        let request = ChatableTurnRequest(
            agent: worker.agent,
            prompt: prompt,
            conversationID: worker.conversationID,
            directory: worker.effectiveDirectory,
            connection: resolvedConnection(for: worker),
            model: worker.model,
            effort: worker.effort,
            runID: remoteRunID,
            extraEnvironment: extraEnv
        )

        let handle = agentClient.runTurn(
            request,
            onUpdate: { [weak self] update in
                DispatchQueue.main.async {
                    self?.handleUpdate(update, workerID: workerID, turnID: turnID)
                }
            },
            onComplete: { [weak self] outcome in
                DispatchQueue.main.async {
                    self?.handleOutcome(outcome, workerID: workerID, turnID: turnID)
                }
            }
        )
        activeHandles[workerID] = handle
        for delay in usedModelDelays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, activeTurnIDs[workerID] == turnID, self.worker(id: workerID)?.lacksUsedModel == true else { return }
                readUsedModels(of: [workerID])
            }
        }
    }

    // MARK: - Models really used

    /// Completes the workers launched before their model was recorded, or while Termiable was closed.
    public func readMissingUsedModels() {
        readUsedModels(of: workers.filter { $0.usedModel == nil }.map(\.id))
    }

    /// Reads the sessions in the background. A worker still running only gets what is missing: its session
    /// may still describe the previous turn.
    private func readUsedModels(of ids: [UUID]) {
        let wanted = workers.filter { ids.contains($0.id) && $0.isResumable }
        for (connectionID, group) in Dictionary(grouping: wanted, by: \.connectionID) {
            let connection = group.first.flatMap(resolvedConnection)
            guard connectionID == nil || connection != nil else { continue }
            let read = usedModelReader
            let asked = group.map { (id: $0.id, turnID: $0.turns.last?.id, conversation: $0.conversation) }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let uses = read(asked.map(\.conversation), connection)
                guard !uses.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    var changed = false
                    for item in asked {
                        guard let use = uses[item.conversation],
                              let index = workers.firstIndex(where: { $0.id == item.id && $0.turns.last?.id == item.turnID }) else { continue }
                        let before = workers[index]
                        workers[index].record(use)
                        changed = changed || workers[index] != before
                    }
                    if changed { notifyChanged(persist: true) }
                }
            }
        }
    }

    private func handleUpdate(_ update: ChatableStreamUpdate, workerID: UUID, turnID: UUID) {
        guard activeTurnIDs[workerID] == turnID,
              let index = workers.firstIndex(where: { $0.id == workerID }) else { return }

        switch update {
        case .conversationID(let cid):
            if workers[index].conversationID != cid {
                workers[index].conversationID = cid
                workers[index].updatedAt = Date()
                notifyChanged(persist: true)
            }
        case .textDelta(let delta):
            streamingBuffers[workerID, default: ""].append(delta)
            let cleanedBuffer = KanbanMarkdownRenderer.strippingInternalGoalComments(from: streamingBuffers[workerID] ?? "")
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = cleanedBuffer
            }
            workers[index].lastSummary = cleanedBuffer
            workers[index].updatedAt = Date()
            scheduleThrottledNotify()
        case .activity(let label):
            workers[index].liveActivity = label
            workers[index].updatedAt = Date()
            scheduleThrottledNotify()
        case .liveOutput(let output):
            workers[index].liveOutputPreview = output
            scheduleThrottledNotify()
        case .activityLog(let entry):
            var logs = streamingActivities[workerID] ?? []
            if logs.last != entry {
                logs.append(entry)
                streamingActivities[workerID] = logs
                if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                    workers[index].turns[turnIdx].activities = logs
                }
                scheduleThrottledNotify()
            }
        case .usage(let usage):
            workers[index].usage = workers[index].usage?.merged(with: usage) ?? usage
            scheduleThrottledNotify()
        case .model(let model):
            if workers[index].usedModel != model {
                workers[index].usedModel = model
                workers[index].usedEffort = nil
                notifyChanged(persist: true)
            }
        case .remoteRunStarted(let runID):
            workers[index].remoteRunID = runID
            notifyChanged(persist: true)
        case .questionPrompts, .remoteRunProgress:
            break
        }
    }

    private func handleOutcome(_ outcome: ChatableTurnOutcome, workerID: UUID, turnID: UUID) {
        guard activeTurnIDs[workerID] == turnID else { return }
        activeTurnIDs.removeValue(forKey: workerID)
        activeHandles.removeValue(forKey: workerID)
        let bufferedText = streamingBuffers.removeValue(forKey: workerID) ?? ""
        let bufferedActivities = streamingActivities.removeValue(forKey: workerID) ?? []

        guard let index = workers.firstIndex(where: { $0.id == workerID }) else { return }
        let now = Date()
        workers[index].liveActivity = nil
        workers[index].liveOutputPreview = nil
        workers[index].remoteRunID = nil
        workers[index].updatedAt = now

        var shouldNotifyCompletion = false
        switch outcome {
        case .success(let result):
            if let cid = result.conversationID, !cid.isEmpty {
                workers[index].conversationID = cid
            }
            if let usage = result.usage {
                workers[index].usage = workers[index].usage?.merged(with: usage) ?? usage
            }
            let rawFinalText = result.responseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? bufferedText
                : result.responseText
            let finalText = KanbanMarkdownRenderer.strippingInternalGoalComments(from: rawFinalText)
            workers[index].status = .done
            workers[index].closedAt = now
            workers[index].lastSummary = finalText
            workers[index].lastError = nil
            let extracted = CTOWorkerArtifactsExtractor.extract(
                from: finalText,
                workingDirectory: workers[index].connectionID == nil ? workers[index].effectiveDirectory : nil
            )
            workers[index].mergeTestArtifacts(extracted)
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = finalText
                workers[index].turns[turnIdx].activities = bufferedActivities
                workers[index].turns[turnIdx].error = nil
                workers[index].turns[turnIdx].finishedAt = now
            }
            shouldNotifyCompletion = true

        case .failure(let message):
            let cleanedBuffered = KanbanMarkdownRenderer.strippingInternalGoalComments(from: bufferedText)
            workers[index].status = .error
            workers[index].lastSummary = cleanedBuffered
            workers[index].lastError = message
            if !cleanedBuffered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let extracted = CTOWorkerArtifactsExtractor.extract(
                    from: cleanedBuffered,
                    workingDirectory: workers[index].connectionID == nil ? workers[index].effectiveDirectory : nil
                )
                workers[index].mergeTestArtifacts(extracted)
            }
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = cleanedBuffered
                workers[index].turns[turnIdx].activities = bufferedActivities
                workers[index].turns[turnIdx].error = message
                workers[index].turns[turnIdx].finishedAt = now
            }
            shouldNotifyCompletion = true

        case .cancelled:
            let cleanedBuffered = KanbanMarkdownRenderer.strippingInternalGoalComments(from: bufferedText)
            workers[index].status = .cancelled
            if !cleanedBuffered.isEmpty {
                workers[index].lastSummary = cleanedBuffered
            }
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = cleanedBuffered
                workers[index].turns[turnIdx].activities = bufferedActivities
                workers[index].turns[turnIdx].finishedAt = now
            }
        }

        let finishedWorker = workers[index]
        notifyChanged(persist: true)
        readUsedModels(of: [workerID])
        if shouldNotifyCompletion {
            onWorkerFinished?(finishedWorker)
        }
    }

    private func cancelHandle(for workerID: UUID, silent: Bool, interruptedByShutdown: Bool = false) {
        let activeTurn = activeTurnIDs.removeValue(forKey: workerID)
        let handle = activeHandles.removeValue(forKey: workerID)
        let buffered = streamingBuffers.removeValue(forKey: workerID) ?? ""
        let logs = streamingActivities.removeValue(forKey: workerID) ?? []
        handle?.cancel()

        if let index = workers.firstIndex(where: { $0.id == workerID }), workers[index].status == .running {
            let now = Date()
            workers[index].status = .cancelled
            workers[index].liveActivity = nil
            workers[index].liveOutputPreview = nil
            workers[index].remoteRunID = nil
            workers[index].updatedAt = now
            if interruptedByShutdown {
                workers[index].lastError = workers[index].lastError ?? "Interrompu lors de la fermeture précédente."
            }
            let cleanedBuffered = KanbanMarkdownRenderer.strippingInternalGoalComments(from: buffered)
            if !cleanedBuffered.isEmpty {
                workers[index].lastSummary = cleanedBuffered
            }
            if let activeTurn, let turnIdx = workers[index].turns.lastIndex(where: { $0.id == activeTurn }) {
                workers[index].turns[turnIdx].response = cleanedBuffered
                workers[index].turns[turnIdx].activities = logs
                workers[index].turns[turnIdx].finishedAt = now
                if interruptedByShutdown, workers[index].turns[turnIdx].error == nil {
                    workers[index].turns[turnIdx].error = workers[index].lastError
                }
            }
            if !silent {
                notifyChanged(persist: true)
                readUsedModels(of: [workerID])
            }
        }
    }

    private func scheduleThrottledNotify() {
        guard throttledNotifyWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.throttledNotifyWork = nil
            self.onWorkersChanged?(self.workers, false)
        }
        throttledNotifyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func notifyChanged(persist: Bool) {
        throttledNotifyWork?.cancel()
        throttledNotifyWork = nil
        onWorkersChanged?(workers, persist)
    }
}
