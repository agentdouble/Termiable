import ChatableModule
import Foundation
import RemoteSSH

/// State of the dedicated CTO view: one conversation for the whole app, outside any session.
public struct CTOWorkspace: Codable, Equatable {
    /// Its `ctoTargets` are the projects switched on in the sidebar.
    public var conversation: ChatableTabState
    /// Folders added from the CTO sidebar without being Termiable projects. They stay listed once switched off.
    public private(set) var folders: [CTOScopeTarget]

    public init(directory: String, folders: [CTOScopeTarget] = []) {
        conversation = ChatableTabState(directory: directory, mode: .cto, ctoProjectsOnly: true)
        self.folders = folders
    }

    public func isEnabled(_ target: CTOScopeTarget) -> Bool {
        conversation.ctoTargets?.contains { $0.isSameFolder(as: target) } == true
    }

    /// Keeps the enabled folders that no project already lists.
    public mutating func rememberFolders(besides projects: [CTOScopeTarget]) {
        for target in conversation.ctoTargets ?? [] where !(projects + folders).contains(where: { $0.isSameFolder(as: target) }) {
            folders.append(target)
        }
    }

    public mutating func forgetFolder(_ target: CTOScopeTarget) {
        folders.removeAll { $0.isSameFolder(as: target) }
    }

    /// Removes references to a project that was deleted from Termiable.
    public mutating func removeProject(_ project: WorkspaceProject, connectionName: String? = nil) {
        let target = CTOScopeTarget(
            id: project.id,
            projectName: project.name,
            path: project.path,
            connectionID: project.connectionID,
            connectionName: connectionName
        )
        folders.removeAll { $0.id == project.id || $0.isSameFolder(as: target) }
        _ = conversation.removeCTOTargets { $0.id == project.id || $0.isSameFolder(as: target) }
    }

    public mutating func removeReferences(toConnectionID id: UUID) {
        folders.removeAll { $0.connectionID == id }
        _ = conversation.removeCTOTargets { $0.connectionID == id }
    }

    public mutating func renameConnection(id: UUID, to newName: String) {
        func update(_ targets: inout [CTOScopeTarget]) {
            for index in targets.indices where targets[index].connectionID == id {
                let suffix = targets[index].nameWithoutMachine
                targets[index].connectionName = newName
                targets[index].label = "\(newName):\(suffix)"
            }
        }
        update(&folders)
        if var ctoTargets = conversation.ctoTargets {
            update(&ctoTargets)
            conversation.ctoTargets = ctoTargets
        }
    }

    public static func defaultLocalDirectoryExists(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir = ObjCBool(false)
        return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
    }

    /// Reconciles enabled projects and extra folders against the current workspace:
    /// - Ignores deleted Termiable projects (not in `document.projects` and not an explicit extra folder).
    /// - Ignores targets referencing deleted SSH machines or local folders removed from disk.
    /// - Refreshes labels and connection names when projects or machines were renamed.
    @discardableResult
    public mutating func reconcile(
        against document: WorkspaceDocument,
        localDirectoryExists: (String) -> Bool = CTOWorkspace.defaultLocalDirectoryExists
    ) -> Bool {
        let before = self
        let allProjectTargets = document.allCTOProjectTargets

        func matchingProject(for target: CTOScopeTarget) -> CTOScopeTarget? {
            if let exactID = allProjectTargets.first(where: { $0.id == target.id && $0.connectionID == target.connectionID }) {
                return exactID
            }
            return allProjectTargets.first(where: { $0.isSameFolder(as: target) })
        }

        func isValidLocation(_ target: CTOScopeTarget) -> Bool {
            if let connID = target.connectionID {
                return document.connection(withID: connID) != nil
            }
            return localDirectoryExists(target.directory)
        }

        func refreshedExtraFolder(_ target: CTOScopeTarget) -> CTOScopeTarget {
            guard let connID = target.connectionID, let conn = document.connection(withID: connID) else {
                return target
            }
            var copy = target
            if copy.connectionName != conn.name || copy.label != "\(conn.name):\(copy.nameWithoutMachine)" {
                let suffix = copy.nameWithoutMachine
                copy.connectionName = conn.name
                copy.label = "\(conn.name):\(suffix)"
            }
            return copy
        }

        var cleanedFolders: [CTOScopeTarget] = []
        for folder in folders {
            guard isValidLocation(folder) else { continue }
            guard matchingProject(for: folder) == nil else { continue }
            let refreshed = refreshedExtraFolder(folder)
            guard !cleanedFolders.contains(where: { $0.isSameFolder(as: refreshed) }) else { continue }
            cleanedFolders.append(refreshed)
        }
        folders = cleanedFolders

        if let existingTargets = conversation.ctoTargets {
            var keptTargets: [CTOScopeTarget] = []
            for target in existingTargets {
                let resolved: CTOScopeTarget
                if let projectTarget = matchingProject(for: target) {
                    guard isValidLocation(projectTarget) else { continue }
                    resolved = projectTarget
                } else if let extra = cleanedFolders.first(where: { $0.isSameFolder(as: target) }) {
                    resolved = extra
                } else {
                    // Deleted project (no longer in workspace projects and not an explicit extra folder).
                    continue
                }
                guard !keptTargets.contains(where: { $0.isSameFolder(as: resolved) }) else { continue }
                keptTargets.append(resolved)
            }
            conversation.ctoTargets = keptTargets.isEmpty ? nil : keptTargets
        }

        return self != before
    }
}

/// One machine of the CTO sidebar with the folders that can be opened to CTO.
public struct CTOProjectSection: Equatable {
    public struct Row: Equatable {
        public let target: CTOScopeTarget
        public let isEnabled: Bool
        /// Extra folders can be removed from the list; projects belong to Termiable.
        public let isProject: Bool
    }

    public let connectionID: UUID?
    public let title: String
    /// False for a machine that was removed while one of its folders was still enabled.
    public let isAvailable: Bool
    public let rows: [Row]
}

/// An archived Termiable project shown in the collapsible Archived section of the CTO sidebar.
public struct CTOArchivedProject: Equatable {
    public let id: UUID
    public let name: String
    public let path: String
    public let connectionID: UUID?
    public let machineName: String?
    public let archivedAt: Date

    public init(id: UUID, name: String, path: String, connectionID: UUID?, machineName: String?, archivedAt: Date) {
        self.id = id
        self.name = name
        self.path = path
        self.connectionID = connectionID
        self.machineName = machineName
        self.archivedAt = archivedAt
    }

    public var subtitle: String {
        [machineName, path].compactMap { $0 }.joined(separator: " · ")
    }
}

public extension WorkspaceDocument {
    func ctoTarget(for project: WorkspaceProject) -> CTOScopeTarget {
        CTOScopeTarget(id: project.id, projectName: project.name, path: project.path, connectionID: project.connectionID,
                       connectionName: connection(withID: project.connectionID)?.name)
    }

    var ctoProjectTargets: [CTOScopeTarget] { activeProjects.map(ctoTarget(for:)) }
    var allCTOProjectTargets: [CTOScopeTarget] { projects.map(ctoTarget(for:)) }

    /// Archived Termiable projects ordered from most recently archived to oldest.
    var ctoArchivedProjects: [CTOArchivedProject] {
        projects.compactMap { project in
            guard let archivedAt = project.archivedAt else { return nil }
            return CTOArchivedProject(
                id: project.id,
                name: project.name,
                path: project.path,
                connectionID: project.connectionID,
                machineName: connection(withID: project.connectionID)?.name,
                archivedAt: archivedAt
            )
        }
        .sorted { $0.archivedAt > $1.archivedAt }
    }

    /// Everything CTO can reach is listed, including folders whose project was archived or whose machine is gone.
    var ctoSections: [CTOProjectSection] {
        let projects = ctoProjectTargets
        var extras: [CTOScopeTarget] = []
        for target in (cto?.folders ?? []) + (cto?.conversation.ctoTargets ?? [])
        where !(projects + extras).contains(where: { $0.isSameFolder(as: target) }) {
            extras.append(target)
        }
        func section(_ connectionID: UUID?, title: String, isAvailable: Bool) -> CTOProjectSection {
            func rows(_ targets: [CTOScopeTarget], isProject: Bool) -> [CTOProjectSection.Row] {
                targets.filter { $0.connectionID == connectionID }
                    .map { .init(target: $0, isEnabled: cto?.isEnabled($0) == true, isProject: isProject) }
            }
            return CTOProjectSection(connectionID: connectionID, title: title, isAvailable: isAvailable,
                                     rows: rows(projects, isProject: true) + rows(extras, isProject: false))
        }
        var orphans: [UUID: String] = [:]
        for target in extras {
            guard let id = target.connectionID, connection(withID: id) == nil else { continue }
            orphans[id] = target.connectionName ?? "Machine supprimée"
        }
        return [section(nil, title: MachinePresentation.localName, isAvailable: true)]
            + connections.map { section($0.id, title: $0.name, isAvailable: true) }
            + orphans.sorted { $0.value < $1.value }.map { section($0.key, title: $0.value, isAvailable: false) }
    }
}
