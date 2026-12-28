import AgentsCore
import Foundation
import RemoteSSH

public enum CTOWorkerError: LocalizedError, Equatable {
    case emptyPrompt
    case workerNotFound(UUID)
    case workerAlreadyRunning(String)
    case cannotRemoveRunningWorker(String)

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
    public let isolated: Bool

    public init(
        name: String? = nil,
        path: String? = nil,
        prompt: String,
        agent: SessionAgent = .agy,
        model: String? = nil,
        effort: String? = nil,
        isolated: Bool = false
    ) {
        self.name = name
        self.path = path
        self.prompt = prompt
        self.agent = agent
        self.model = model
        self.effort = effort
        self.isolated = isolated
    }
}

/// Manages headless worker agents spawned and resumed by a CTO orchestrator tab.
/// Always accessed on the main thread (matching AppKit / WorkspaceController lifecycle).
public final class CTOWorkerManager: @unchecked Sendable {
    public let tabID: UUID
    public let rootDirectory: String
    public let connection: SSHConnection?
    public var agentClient: ChatableAgentRunning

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
        self.workers = initialWorkers.map { worker in
            var copy = worker
            if copy.status == .running {
                copy.status = .cancelled
                copy.liveActivity = nil
                copy.liveOutputPreview = nil
                copy.lastError = copy.lastError ?? "Interrompu lors de la fermeture précédente."
            }
            return copy
        }
    }

    public var runningCount: Int {
        workers.filter { $0.status == .running }.count
    }

    public func worker(id: UUID) -> CTOWorkerRecord? {
        workers.first { $0.id == id }
    }

    public func replaceWorkers(_ restored: [CTOWorkerRecord]) {
        stopAll(silent: true)
        workers = restored.map { worker in
            var copy = worker
            if copy.status == .running {
                copy.status = .cancelled
                copy.liveActivity = nil
                copy.liveOutputPreview = nil
            }
            return copy
        }
        notifyChanged(persist: false)
    }

    @discardableResult
    public func spawnWorker(_ options: CTOWorkerSpawnOptions) throws -> CTOWorkerRecord {
        let prompt = options.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw CTOWorkerError.emptyPrompt }

        let resolved: (directory: String, relativePath: String)
        if let connection {
            resolved = try CTOScopeResolver.resolveRemote(
                requestedPath: options.path,
                rootDirectory: rootDirectory,
                connection: connection
            )
        } else {
            resolved = try CTOScopeResolver.resolveLocal(
                requestedPath: options.path,
                rootDirectory: rootDirectory
            )
        }

        let workerID = UUID()
        let cleanedName = options.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName = resolved.relativePath == "."
            ? URL(fileURLWithPath: resolved.directory).lastPathComponent
            : resolved.relativePath
        let displayName = (cleanedName?.isEmpty == false) ? cleanedName! : defaultName

        var worktreePath: String?
        var worktreeBranch: String?
        if options.isolated {
            let wt: CTOWorktreeInfo
            if let connection {
                wt = try CTOScopeResolver.createRemoteWorktree(
                    targetDirectory: resolved.directory,
                    tabID: tabID,
                    workerID: workerID,
                    slug: displayName,
                    connection: connection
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
            relativePath: resolved.relativePath,
            directory: resolved.directory,
            worktreePath: worktreePath,
            worktreeBranch: worktreeBranch,
            conversationID: nil,
            status: .running,
            liveActivity: "Démarrage…",
            liveOutputPreview: nil,
            lastSummary: "",
            lastError: nil,
            usage: nil,
            turns: [turn]
        )
        workers.append(record)
        notifyChanged(persist: true)
        launchTurn(for: workerID, turnID: turn.id, prompt: prompt)
        return record
    }

    /// Resumes an existing worker using its preserved CLI conversation ID and working directory/worktree.
    @discardableResult
    public func sendToWorker(id: UUID, prompt rawPrompt: String) throws -> CTOWorkerRecord {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw CTOWorkerError.emptyPrompt }
        guard let index = workers.firstIndex(where: { $0.id == id }) else {
            throw CTOWorkerError.workerNotFound(id)
        }
        guard workers[index].status != .running else {
            throw CTOWorkerError.workerAlreadyRunning(workers[index].name)
        }

        let turn = CTOWorkerTurn(prompt: prompt)
        workers[index].status = .running
        workers[index].liveActivity = workers[index].isResumable ? "Reprise…" : "Démarrage…"
        workers[index].liveOutputPreview = nil
        workers[index].lastError = nil
        workers[index].turns.append(turn)
        workers[index].updatedAt = Date()
        let updated = workers[index]
        notifyChanged(persist: true)
        launchTurn(for: id, turnID: turn.id, prompt: prompt)
        return updated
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

    public func stopAll(silent: Bool = false) {
        let ids = Array(activeHandles.keys)
        for id in ids {
            cancelHandle(for: id, silent: silent)
        }
        throttledNotifyWork?.cancel()
        throttledNotifyWork = nil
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

    private func launchTurn(for workerID: UUID, turnID: UUID, prompt: String) {
        guard let worker = worker(id: workerID) else { return }
        activeTurnIDs[workerID] = turnID
        streamingBuffers[workerID] = ""
        streamingActivities[workerID] = []

        let request = ChatableTurnRequest(
            agent: worker.agent,
            prompt: prompt,
            conversationID: worker.conversationID,
            directory: worker.effectiveDirectory,
            connection: connection,
            model: worker.model,
            effort: worker.effort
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
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = streamingBuffers[workerID] ?? ""
            }
            workers[index].lastSummary = streamingBuffers[workerID] ?? ""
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
        case .questionPrompts, .remoteRunStarted, .remoteRunProgress:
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
            let finalText = result.responseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? bufferedText
                : result.responseText
            workers[index].status = .done
            workers[index].lastSummary = finalText
            workers[index].lastError = nil
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = finalText
                workers[index].turns[turnIdx].activities = bufferedActivities
                workers[index].turns[turnIdx].error = nil
                workers[index].turns[turnIdx].finishedAt = now
            }
            shouldNotifyCompletion = true

        case .failure(let message):
            workers[index].status = .error
            workers[index].lastSummary = bufferedText
            workers[index].lastError = message
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = bufferedText
                workers[index].turns[turnIdx].activities = bufferedActivities
                workers[index].turns[turnIdx].error = message
                workers[index].turns[turnIdx].finishedAt = now
            }
            shouldNotifyCompletion = true

        case .cancelled:
            workers[index].status = .cancelled
            if !bufferedText.isEmpty {
                workers[index].lastSummary = bufferedText
            }
            if let turnIdx = workers[index].turns.lastIndex(where: { $0.id == turnID }) {
                workers[index].turns[turnIdx].response = bufferedText
                workers[index].turns[turnIdx].activities = bufferedActivities
                workers[index].turns[turnIdx].finishedAt = now
            }
        }

        let finishedWorker = workers[index]
        notifyChanged(persist: true)
        if shouldNotifyCompletion {
            onWorkerFinished?(finishedWorker)
        }
    }

    private func cancelHandle(for workerID: UUID, silent: Bool) {
        let activeTurn = activeTurnIDs.removeValue(forKey: workerID)
        let handle = activeHandles.removeValue(forKey: workerID)
        let buffered = streamingBuffers.removeValue(forKey: workerID) ?? ""
        let logs = streamingActivities.removeValue(forKey: workerID) ?? []
        handle?.cancel()

        if let index = workers.firstIndex(where: { $0.id == workerID }), workers[index].status == .running {
            workers[index].status = .cancelled
            workers[index].liveActivity = nil
            workers[index].liveOutputPreview = nil
            workers[index].updatedAt = Date()
            if !buffered.isEmpty {
                workers[index].lastSummary = buffered
            }
            if let activeTurn, let turnIdx = workers[index].turns.lastIndex(where: { $0.id == activeTurn }) {
                workers[index].turns[turnIdx].response = buffered
                workers[index].turns[turnIdx].activities = logs
                workers[index].turns[turnIdx].finishedAt = Date()
            }
            if !silent {
                notifyChanged(persist: true)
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

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
