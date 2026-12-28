import ChatableModule
import Foundation
import RemoteSSH

/// Summary of everything inside Termiable that belongs to an SSH machine and will be removed with it.
public struct ConnectionRemovalImpact: Equatable, Sendable {
    public var spaces: Int = 0
    public var activeProjects: Int = 0
    public var archivedProjects: Int = 0
    public var sessions: Int = 0
    public var archivedWorktrees: Int = 0
    public var ctoTargets: Int = 0
    public var ctoFolders: Int = 0
    public var runningRemoteSessions: Int = 0
    public var runningRemoteWorkers: Int = 0

    public init(
        spaces: Int = 0,
        activeProjects: Int = 0,
        archivedProjects: Int = 0,
        sessions: Int = 0,
        archivedWorktrees: Int = 0,
        ctoTargets: Int = 0,
        ctoFolders: Int = 0,
        runningRemoteSessions: Int = 0,
        runningRemoteWorkers: Int = 0
    ) {
        self.spaces = spaces
        self.activeProjects = activeProjects
        self.archivedProjects = archivedProjects
        self.sessions = sessions
        self.archivedWorktrees = archivedWorktrees
        self.ctoTargets = ctoTargets
        self.ctoFolders = ctoFolders
        self.runningRemoteSessions = runningRemoteSessions
        self.runningRemoteWorkers = runningRemoteWorkers
    }

    public var hasAttachedItems: Bool {
        spaces > 0 || activeProjects > 0 || archivedProjects > 0 || sessions > 0
            || archivedWorktrees > 0 || ctoTargets > 0 || ctoFolders > 0
    }

    public var hasRunningWork: Bool {
        runningRemoteSessions > 0 || runningRemoteWorkers > 0
    }

    public func confirmationMessage(appName: String) -> String {
        var paragraphs: [String] = []

        var items: [String] = []
        if spaces > 0 { items.append(Self.count(spaces, "espace", "espaces")) }
        if activeProjects > 0 { items.append(Self.count(activeProjects, "projet", "projets")) }
        if archivedProjects > 0 { items.append(Self.count(archivedProjects, "projet archivé", "projets archivés")) }
        if sessions > 0 { items.append(Self.count(sessions, "session", "sessions")) }
        if archivedWorktrees > 0 {
            items.append(Self.count(archivedWorktrees, "entrée de worktree archivé", "entrées de worktrees archivés"))
        }
        let ctoCount = max(ctoTargets, ctoFolders)
        if ctoCount > 0 { items.append(Self.count(ctoCount, "dossier CTO", "dossiers CTO")) }

        if !items.isEmpty {
            paragraphs.append("Seront retirés de \(appName) : \(Self.joinList(items)).")
        }

        if hasRunningWork {
            var active: [String] = []
            if runningRemoteSessions > 0 {
                active.append(Self.count(runningRemoteSessions, "session distante", "sessions distantes"))
            }
            if runningRemoteWorkers > 0 {
                active.append(Self.count(runningRemoteWorkers, "worker CTO", "workers CTO"))
            }
            paragraphs.append("Travail en cours (\(Self.joinList(active))) : il sera détaché sans être interrompu sur la machine distante.")
        }

        paragraphs.append("Aucun fichier ne sera supprimé sur la machine distante, et vos clés ainsi que votre configuration SSH ne seront pas modifiées.")
        return paragraphs.joined(separator: "\n\n")
    }

    private static func count(_ value: Int, _ singular: String, _ plural: String) -> String {
        "\(value) \(value == 1 ? singular : plural)"
    }

    private static func joinList(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) et \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + " et " + items.last!
        }
    }
}

/// Captures mutations applied to reference-type `WorkspaceProject` and `SessionRecord` instances so a
/// failed `WorkspaceStore.save` can roll back the in-memory graph without partial state.
public struct WorkspaceConnectionMutationRollback {
    private let restoreAction: () -> Void

    fileprivate init(_ restoreAction: @escaping () -> Void) {
        self.restoreAction = restoreAction
    }

    public func rollback() {
        restoreAction()
    }
}

public extension WorkspaceDocument {
    func removalImpact(
        forConnectionID id: UUID,
        runningRemoteSessions: Int = 0,
        runningRemoteWorkers: Int = 0
    ) -> ConnectionRemovalImpact {
        let matchingSpaces = spaces.filter { $0.connectionID == id }.count
        let matchingProjects = projects.filter { $0.connectionID == id }
        let activeProjectCount = matchingProjects.filter { $0.archivedAt == nil }.count
        let archivedProjectCount = matchingProjects.filter { $0.archivedAt != nil }.count

        let sessionsInRemovedProjects = matchingProjects.flatMap(\.sessions)
        let movedRemoteSessions = projects
            .filter { $0.connectionID != id }
            .flatMap(\.sessions)
            .filter { $0.connectionID == id }
        let rootRemoteSessions = sessions.filter { $0.connectionID == id }
        let totalSessions = sessionsInRemovedProjects.count + movedRemoteSessions.count + rootRemoteSessions.count

        let archivedWorktreeCount = archivedWorktrees.filter { $0.connectionID == id }.count

        var survivingSessions: [SessionRecord] = sessions.filter { $0.connectionID != id }
        for project in projects where project.connectionID != id {
            survivingSessions.append(contentsOf: project.sessions.filter { $0.connectionID != id })
        }

        var sessionCTOTargets = 0
        for record in survivingSessions {
            for tab in record.chatableTabs ?? [] where tab.mode == .cto {
                sessionCTOTargets += (tab.ctoTargets ?? []).filter { $0.connectionID == id }.count
            }
        }

        let dedicatedCTOTargets = (cto?.conversation.ctoTargets ?? []).filter { $0.connectionID == id }.count
        let dedicatedCTOFolders = (cto?.folders ?? []).filter { $0.connectionID == id }.count

        return ConnectionRemovalImpact(
            spaces: matchingSpaces,
            activeProjects: activeProjectCount,
            archivedProjects: archivedProjectCount,
            sessions: totalSessions,
            archivedWorktrees: archivedWorktreeCount,
            ctoTargets: sessionCTOTargets + dedicatedCTOTargets,
            ctoFolders: dedicatedCTOFolders,
            runningRemoteSessions: runningRemoteSessions,
            runningRemoteWorkers: runningRemoteWorkers
        )
    }

    /// Removes a remote machine and every Termiable reference to it.
    /// Returns the removed connection, every removed session record, and a rollback handle for
    /// surviving reference-type projects/sessions in case persisting to disk fails.
    mutating func removeConnection(id: UUID) -> (
        removedConnection: SSHConnection?,
        removedSessions: [SessionRecord],
        rollback: WorkspaceConnectionMutationRollback
    ) {
        let removedConnection = connections.first { $0.id == id }
        connections.removeAll { $0.id == id }
        spaces.removeAll { $0.connectionID == id }

        var removedSessions: [SessionRecord] = []
        var projectSessionBackups: [(WorkspaceProject, [SessionRecord])] = []
        var sessionChatableBackups: [(SessionRecord, [ChatableTabState]?)] = []

        var keptProjects: [WorkspaceProject] = []
        for project in projects {
            if project.connectionID == id {
                removedSessions.append(contentsOf: project.sessions)
            } else {
                let remoteInLocalProject = project.sessions.filter { $0.connectionID == id }
                if !remoteInLocalProject.isEmpty {
                    projectSessionBackups.append((project, project.sessions))
                    removedSessions.append(contentsOf: remoteInLocalProject)
                    project.sessions.removeAll { $0.connectionID == id }
                }
                keptProjects.append(project)
            }
        }
        projects = keptProjects

        let rootRemote = sessions.filter { $0.connectionID == id }
        removedSessions.append(contentsOf: rootRemote)
        sessions.removeAll { $0.connectionID == id }

        archivedWorktrees.removeAll { $0.connectionID == id }
        cto?.removeReferences(toConnectionID: id)

        let survivingSessions = sessions + projects.flatMap(\.sessions)
        for record in survivingSessions {
            guard var tabs = record.chatableTabs else { continue }
            var changed = false
            for index in tabs.indices where tabs[index].mode == .cto {
                if tabs[index].removeCTOTargets(where: { $0.connectionID == id }) {
                    changed = true
                }
            }
            if changed {
                sessionChatableBackups.append((record, record.chatableTabs))
                record.chatableTabs = tabs
            }
        }

        let removedSessionIDs = Set(removedSessions.map(\.id))
        if let selected = selectedSessionID, removedSessionIDs.contains(selected) {
            selectedSessionID = nil
        }

        let rollback = WorkspaceConnectionMutationRollback {
            for (project, previousSessions) in projectSessionBackups {
                project.sessions = previousSessions
            }
            for (record, previousTabs) in sessionChatableBackups {
                record.chatableTabs = previousTabs
            }
        }
        return (removedConnection, removedSessions, rollback)
    }

    /// Updates cached machine names on CTO targets/folders after renaming an SSH connection.
    mutating func renameConnectionReferences(id: UUID, to newName: String) -> WorkspaceConnectionMutationRollback {
        cto?.renameConnection(id: id, to: newName)
        var sessionChatableBackups: [(SessionRecord, [ChatableTabState]?)] = []
        let allSessions = sessions + projects.flatMap(\.sessions)
        for record in allSessions {
            guard var tabs = record.chatableTabs else { continue }
            var changed = false
            for tabIndex in tabs.indices where tabs[tabIndex].mode == .cto {
                guard var targets = tabs[tabIndex].ctoTargets else { continue }
                var targetsChanged = false
                for idx in targets.indices where targets[idx].connectionID == id {
                    let suffix = targets[idx].nameWithoutMachine
                    if targets[idx].connectionName != newName || targets[idx].label != "\(newName):\(suffix)" {
                        targets[idx].connectionName = newName
                        targets[idx].label = "\(newName):\(suffix)"
                        targetsChanged = true
                    }
                }
                if targetsChanged {
                    tabs[tabIndex].ctoTargets = targets
                    changed = true
                }
            }
            if changed {
                sessionChatableBackups.append((record, record.chatableTabs))
                record.chatableTabs = tabs
            }
        }
        return WorkspaceConnectionMutationRollback {
            for (record, previousTabs) in sessionChatableBackups {
                record.chatableTabs = previousTabs
            }
        }
    }
}
