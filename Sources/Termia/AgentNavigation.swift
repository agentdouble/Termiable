import Foundation

/// Shared order for the Agents overview and its numbered keyboard shortcuts.
struct AgentNavigation {
    struct Target {
        let session: WorkspaceSession
        let pane: WorkspacePane
    }

    let targets: [Target]

    init(sessions: [WorkspaceSession], index: WorkspaceSessionIndex,
         visibleSessionIDs: Set<UUID>? = nil, visiblePaneIDs: Set<UUID>? = nil) {
        targets = sessions.compactMap { session -> (Int, WorkspaceSession)? in
            guard session.hasAgents, let location = index[session.record.id],
                  visibleSessionIDs?.contains(session.record.id) != false else { return nil }
            return (location.order, session)
        }.sorted { $0.0 < $1.0 }.flatMap { _, session in
            session.panes.values.filter {
                $0.showsInAgentOverview && visiblePaneIDs?.contains($0.id) != false
            }.sorted { $0.number < $1.number }
                .map { Target(session: session, pane: $0) }
        }
    }

    subscript(number: Int) -> Target? {
        guard number > 0, number <= targets.count else { return nil }
        return targets[number - 1]
    }
}
