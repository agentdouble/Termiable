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

    mutating func markInterrupted() {
        status = .cancelled
        remoteRunID = nil
        liveActivity = nil
        liveOutputPreview = nil
        lastError = lastError ?? "Interrompu lors de la fermeture précédente."
    }

    /// A local process never survives Termiable; a detached SSH run does, and is picked up again.
    func restoredFromDisk() -> CTOWorkerRecord {
        guard status == .running, remoteRunID == nil || connectionID == nil else { return self }
        var copy = self
        copy.markInterrupted()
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
