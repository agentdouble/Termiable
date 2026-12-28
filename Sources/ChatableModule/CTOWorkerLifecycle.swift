import Foundation

/// Where a worker stands for the user. Only an active one has a CLI process.
public enum CTOWorkerLifecycle: String, Sendable {
    case active
    /// Failed or stopped, and not acknowledged yet.
    case attention
    /// Put away. Its conversation stays resumable on demand.
    case closed
}

extension CTOWorkerRecord {
    /// A finished task is closed on its own, including those saved before `closedAt` existed.
    public var lifecycle: CTOWorkerLifecycle {
        switch status {
        case .running: return .active
        case .done: return .closed
        case .error, .cancelled: return closedAt == nil ? .attention : .closed
        }
    }

    /// What "Relancer" sends when the user adds nothing.
    var defaultRelaunchPrompt: String {
        // Without a conversation to resume, the agent knows nothing: it needs the task itself.
        guard isResumable else { return turns.last?.prompt ?? "" }
        return status == .done
            ? "Reprends cette tâche : vérifie son état actuel et termine ce qui reste à faire."
            : "Reprends cette tâche là où elle s’est arrêtée et termine-la."
    }

    mutating func markInterrupted(at date: Date = Date()) {
        status = .cancelled
        remoteRunID = nil
        liveActivity = nil
        liveOutputPreview = nil
        lastError = lastError ?? "Interrompu lors de la fermeture précédente."
        updatedAt = max(updatedAt, date)
        if !turns.isEmpty, turns[turns.count - 1].finishedAt == nil {
            turns[turns.count - 1].finishedAt = updatedAt
            if turns[turns.count - 1].error == nil {
                turns[turns.count - 1].error = lastError
            }
        }
    }

    /// A local process never survives Termiable; a detached SSH run does, and is picked up again.
    public func restoredFromDisk() -> CTOWorkerRecord {
        guard status == .running, remoteRunID == nil || connectionID == nil else { return self }
        var copy = self
        copy.markInterrupted(at: copy.updatedAt)
        return copy
    }
}

public extension ChatableTranscriptDocument {
    /// Normalizes persisted transcript and CTO workers after a restart:
    /// - Local `.running` workers (or workers without a detached remote run ID) become `.cancelled` (interrupted),
    ///   preserving their conversation ID, summary, turns, and metadata so they can be resumed.
    /// - Removes any trailing empty local assistant placeholder left behind by a hard crash.
    func normalizedForRelaunch(isRemoteTab: Bool = false) -> ChatableTranscriptDocument {
        var copy = self
        if let workers = copy.ctoWorkers {
            copy.ctoWorkers = workers.map { $0.restoredFromDisk() }
        }
        if !isRemoteTab || copy.activeRemoteRun == nil {
            while let last = copy.messages.last,
                  last.role == .assistant,
                  last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  last.activities.isEmpty,
                  last.error == nil,
                  last.promptChoices.isEmpty {
                copy.messages.removeLast()
            }
        }
        return copy
    }
}

extension Sequence where Element == CTOWorkerRecord {
    public func filter(_ lifecycle: CTOWorkerLifecycle) -> [CTOWorkerRecord] {
        filter { $0.lifecycle == lifecycle }
    }

    /// Active workers and those waiting for an acknowledgement, in launch order.
    var open: [CTOWorkerRecord] { filter { $0.lifecycle != .closed } }

    /// Most recently closed first.
    var closedByDate: [CTOWorkerRecord] {
        filter(.closed).sorted { ($0.closedAt ?? $0.updatedAt) > ($1.closedAt ?? $1.updatedAt) }
    }
}
