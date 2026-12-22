import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

public struct WorkspaceDragItem: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case space, project, session
        public var order: Int { switch self { case .space: return 0; case .project: return 1; case .session: return 2 } }
    }
    public let kind: Kind
    public let id: UUID

    public init(kind: Kind, id: UUID) {
        self.kind = kind
        self.id = id
    }

    public init?(_ object: Any) {
        switch object {
        case let space as WorkspaceSpace: kind = .space; id = space.id
        case let project as WorkspaceProject: kind = .project; id = project.id
        case let session as SessionRecord: kind = .session; id = session.id
        default: return nil
        }
    }
}

public enum WorkspaceContainer: Equatable, Sendable {
    case root, machine(UUID), space(UUID), project(UUID)

    public init?(_ object: Any?) {
        switch object {
        case nil: self = .root
        case let machine as WorkspaceMachine: self = .machine(machine.id)
        case let space as WorkspaceSpace: self = .space(space.id)
        case let project as WorkspaceProject: self = .project(project.id)
        default: return nil
        }
    }

    public var spaceID: UUID? { if case .space(let id) = self { return id }; return nil }
    public var machineID: UUID? { if case .machine(let id) = self { return id }; return nil }
}

public struct WorkspaceDrop: Sendable {
    public let item: WorkspaceDragItem
    public let destination: WorkspaceContainer
    /// Index among the visible children, or -1 to append to the container.
    public let childIndex: Int

    public init(item: WorkspaceDragItem, destination: WorkspaceContainer, childIndex: Int) {
        self.item = item
        self.destination = destination
        self.childIndex = childIndex
    }
}

/// Mutates only the saved hierarchy. The caller keeps the running terminal objects alive.
public enum WorkspaceMove {
    public struct Undo {
        fileprivate let restore: (inout WorkspaceDocument) -> Void
        public func apply(to document: inout WorkspaceDocument) { restore(&document) }
    }

    public struct InvalidMove: LocalizedError {
        public var errorDescription: String? { "Cet élément ne peut pas être placé ici." }
    }

    public static func object(_ item: WorkspaceDragItem, in document: WorkspaceDocument) -> AnyObject? {
        switch item.kind {
        case .space: return document.space(withID: item.id)
        case .project: return document.activeProjects.first { $0.id == item.id }
        case .session:
            return document.sessions.first { $0.id == item.id }
                ?? document.activeProjects.lazy.flatMap(\.sessions).first { $0.id == item.id }
        }
    }

    public static func canApply(_ drop: WorkspaceDrop, to document: WorkspaceDocument) -> Bool {
        guard let item = object(drop.item, in: document) else { return false }
        let connectionIDs = Set(document.connections.map(\.id))
        func resolvedConnection(_ id: UUID?) -> UUID? {
            guard let id, connectionIDs.contains(id) else { return nil }
            return id
        }
        func sessionConnection(_ record: SessionRecord) -> UUID? {
            let source = document.projects.first { $0.sessions.contains { $0.id == record.id } }
            return resolvedConnection(record.connectionID ?? (record.directory == nil ? source?.connectionID : nil))
        }
        switch drop.destination {
        case .root:
            switch item {
            case let space as WorkspaceSpace:
                if resolvedConnection(space.connectionID) == nil { return true }
                let projects = document.projects.filter { $0.spaceID == space.id }
                let sessions = document.sessions.filter { $0.spaceID == space.id }
                return projects.allSatisfy { resolvedConnection($0.connectionID) == nil }
                    && sessions.allSatisfy { sessionConnection($0) == nil }
            case let project as WorkspaceProject:
                return resolvedConnection(project.connectionID) == nil
            case let record as SessionRecord:
                return sessionConnection(record) == nil
            default:
                return false
            }
        case .machine(let id):
            guard connectionIDs.contains(id) else { return false }
            switch item {
            case let space as WorkspaceSpace:
                if space.connectionID == id { return true }
                let projects = document.projects.filter { $0.spaceID == space.id }
                let sessions = document.sessions.filter { $0.spaceID == space.id }
                return projects.allSatisfy { resolvedConnection($0.connectionID) == id }
                    && sessions.allSatisfy { sessionConnection($0) == id }
            case let project as WorkspaceProject:
                return resolvedConnection(project.connectionID) == id
            case let record as SessionRecord:
                return sessionConnection(record) == id
            default:
                return false
            }
        case .space(let id):
            guard let space = document.space(withID: id) else { return false }
            let targetConnection = resolvedConnection(space.connectionID)
            switch item {
            case is WorkspaceSpace:
                return false
            case let project as WorkspaceProject:
                return resolvedConnection(project.connectionID) == targetConnection
            case let record as SessionRecord:
                return sessionConnection(record) == targetConnection
            default:
                return false
            }
        case .project(let id):
            return drop.item.kind == .session && document.activeProjects.contains { $0.id == id }
        }
    }

    public static func children(in container: WorkspaceContainer, of document: WorkspaceDocument) -> [AnyObject] {
        let spaceIDs = Set(document.spaces.map(\.id))
        let connectionIDs = Set(document.connections.map(\.id))
        func resolvedConnection(_ id: UUID?) -> UUID? {
            guard let id, connectionIDs.contains(id) else { return nil }
            return id
        }
        switch container {
        case .project(let id): return document.activeProjects.first { $0.id == id }?.sessions ?? []
        case .space(let id):
            let targetConnection = resolvedConnection(document.space(withID: id)?.connectionID)
            return document.activeProjects.filter { $0.spaceID == id && resolvedConnection($0.connectionID) == targetConnection }.map { $0 as AnyObject }
                + document.sessions.filter { $0.spaceID == id && resolvedConnection($0.connectionID) == targetConnection }.map { $0 as AnyObject }
        case .machine(let id):
            return document.spaces.filter { $0.connectionID == id }.map { $0 as AnyObject }
                + document.activeProjects.filter { ($0.spaceID == nil || !spaceIDs.contains($0.spaceID!)) && resolvedConnection($0.connectionID) == id }.map { $0 as AnyObject }
                + document.sessions.filter { ($0.spaceID == nil || !spaceIDs.contains($0.spaceID!)) && resolvedConnection($0.connectionID) == id }.map { $0 as AnyObject }
        case .root:
            return document.spaces.filter { resolvedConnection($0.connectionID) == nil }.map { $0 as AnyObject }
                + document.activeProjects.filter { ($0.spaceID == nil || !spaceIDs.contains($0.spaceID!)) && resolvedConnection($0.connectionID) == nil }.map { $0 as AnyObject }
                + document.sessions.filter { ($0.spaceID == nil || !spaceIDs.contains($0.spaceID!)) && resolvedConnection($0.connectionID) == nil }.map { $0 as AnyObject }
        }
    }

    public static func apply(_ drop: WorkspaceDrop, to document: inout WorkspaceDocument) throws -> Undo {
        guard canApply(drop, to: document) else { throw InvalidMove() }
        let children = children(in: drop.destination, of: document)
        let index = drop.childIndex < 0 ? children.count : min(drop.childIndex, children.count)
        let ordinal = children.prefix(index).compactMap(WorkspaceDragItem.init)
            .filter { $0.kind == drop.item.kind && $0.id != drop.item.id }.count
        let connectionIDs = Set(document.connections.map(\.id))
        func resolvedConnection(_ id: UUID?) -> UUID? {
            guard let id, connectionIDs.contains(id) else { return nil }
            return id
        }

        switch drop.item.kind {
        case .space:
            let previous = document.spaces
            let space = document.spaces.remove(at: document.spaces.firstIndex { $0.id == drop.item.id }!)
            let oldConnection = space.connectionID
            space.connectionID = drop.destination.machineID
            let index = insertionIndex(in: document.spaces, ordinal: ordinal) {
                resolvedConnection($0.connectionID) == drop.destination.machineID
            }
            document.spaces.insert(space, at: index)
            return Undo { document in
                space.connectionID = oldConnection
                document.spaces = previous
            }

        case .project:
            let previous = document.projects
            let project = document.projects.remove(at: document.projects.firstIndex { $0.id == drop.item.id }!)
            let oldSpace = project.spaceID
            project.spaceID = drop.destination.spaceID
            let validSpaces = Set(document.spaces.map(\.id))
            let index = insertionIndex(in: document.projects, ordinal: ordinal) {
                guard $0.archivedAt == nil else { return false }
                if let target = drop.destination.spaceID { return $0.spaceID == target }
                let unspaced = $0.spaceID == nil || !validSpaces.contains($0.spaceID!)
                return unspaced && resolvedConnection($0.connectionID) == drop.destination.machineID
            }
            document.projects.insert(project, at: index)
            return Undo { document in project.spaceID = oldSpace; document.projects = previous }

        case .session:
            let record = object(drop.item, in: document) as! SessionRecord
            let source = document.projects.first { $0.sessions.contains { $0.id == record.id } }
            let target: WorkspaceProject?
            if case .project(let id) = drop.destination { target = document.projects.first { $0.id == id } }
            else { target = nil }
            let oldLoose = document.sessions
            let oldSource = source?.sessions
            let oldTarget = target?.sessions
            let oldSpace = record.spaceID
            let oldDirectory = record.directory
            let oldConnection = record.connectionID
            let directory = record.workingDirectory(in: source)
            if let source { source.sessions.removeAll { $0.id == record.id } }
            else { document.sessions.removeAll { $0.id == record.id } }
            record.spaceID = drop.destination.spaceID
            if source?.id != target?.id {
                record.directory = directory
                // A populated directory marks a session whose execution target is pinned.
                if oldDirectory == nil { record.connectionID = source?.connectionID }
            }
            if let target {
                target.sessions.insert(record, at: min(ordinal, target.sessions.count))
            } else {
                let validSpaces = Set(document.spaces.map(\.id))
                let index = insertionIndex(in: document.sessions, ordinal: ordinal) {
                    if let target = drop.destination.spaceID { return $0.spaceID == target }
                    let unspaced = $0.spaceID == nil || !validSpaces.contains($0.spaceID!)
                    return unspaced && resolvedConnection($0.connectionID) == drop.destination.machineID
                }
                document.sessions.insert(record, at: index)
            }
            return Undo { document in
                record.spaceID = oldSpace
                record.directory = oldDirectory
                record.connectionID = oldConnection
                document.sessions = oldLoose
                if let source, let oldSource { source.sessions = oldSource }
                if let target, let oldTarget { target.sessions = oldTarget }
            }
        }
    }

    private static func insertionIndex<T>(in items: [T], ordinal: Int,
                                          belongs: (T) -> Bool) -> Int {
        let siblings = items.enumerated().filter { belongs($0.element) }
        if ordinal < siblings.count { return siblings[ordinal].offset }
        return siblings.last.map { $0.offset + 1 } ?? items.count
    }
}
