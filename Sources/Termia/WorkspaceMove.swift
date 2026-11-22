import Foundation

struct WorkspaceDragItem: Codable, Equatable {
    enum Kind: String, Codable {
        case space, project, session
        var order: Int { switch self { case .space: return 0; case .project: return 1; case .session: return 2 } }
    }
    let kind: Kind
    let id: UUID

    init?(_ object: Any) {
        switch object {
        case let space as WorkspaceSpace: kind = .space; id = space.id
        case let project as WorkspaceProject: kind = .project; id = project.id
        case let session as SessionRecord: kind = .session; id = session.id
        default: return nil
        }
    }
}

enum WorkspaceContainer: Equatable {
    case root, space(UUID), project(UUID)

    init?(_ object: Any?) {
        switch object {
        case nil: self = .root
        case let space as WorkspaceSpace: self = .space(space.id)
        case let project as WorkspaceProject: self = .project(project.id)
        default: return nil
        }
    }

    var spaceID: UUID? { if case .space(let id) = self { return id }; return nil }
}

struct WorkspaceDrop {
    let item: WorkspaceDragItem
    let destination: WorkspaceContainer
    /// Index among the visible children, or -1 to append to the container.
    let childIndex: Int
}

/// Mutates only the saved hierarchy. The caller keeps the running terminal objects alive.
enum WorkspaceMove {
    struct Undo {
        fileprivate let restore: (inout WorkspaceDocument) -> Void
        func apply(to document: inout WorkspaceDocument) { restore(&document) }
    }

    struct InvalidMove: LocalizedError {
        var errorDescription: String? { "This item cannot be placed here." }
    }

    static func object(_ item: WorkspaceDragItem, in document: WorkspaceDocument) -> AnyObject? {
        switch item.kind {
        case .space: return document.space(withID: item.id)
        case .project: return document.activeProjects.first { $0.id == item.id }
        case .session:
            return document.sessions.first { $0.id == item.id }
                ?? document.activeProjects.lazy.flatMap(\.sessions).first { $0.id == item.id }
        }
    }

    static func canApply(_ drop: WorkspaceDrop, to document: WorkspaceDocument) -> Bool {
        guard object(drop.item, in: document) != nil else { return false }
        switch drop.destination {
        case .root: return true
        case .space(let id): return drop.item.kind != .space && document.space(withID: id) != nil
        case .project(let id): return drop.item.kind == .session && document.activeProjects.contains { $0.id == id }
        }
    }

    static func children(in container: WorkspaceContainer, of document: WorkspaceDocument) -> [AnyObject] {
        switch container {
        case .project(let id): return document.activeProjects.first { $0.id == id }?.sessions ?? []
        case .space(let id):
            return document.activeProjects.filter { $0.spaceID == id }.map { $0 as AnyObject }
                + document.sessions.filter { $0.spaceID == id }.map { $0 as AnyObject }
        case .root:
            let spaces = Set(document.spaces.map(\.id))
            return document.spaces.map { $0 as AnyObject }
                + document.activeProjects.filter { $0.spaceID == nil || !spaces.contains($0.spaceID!) }.map { $0 as AnyObject }
                + document.sessions.filter { $0.spaceID == nil || !spaces.contains($0.spaceID!) }.map { $0 as AnyObject }
        }
    }

    static func apply(_ drop: WorkspaceDrop, to document: inout WorkspaceDocument) throws -> Undo {
        guard canApply(drop, to: document) else { throw InvalidMove() }
        let children = children(in: drop.destination, of: document)
        let index = drop.childIndex < 0 ? children.count : min(drop.childIndex, children.count)
        let ordinal = children.prefix(index).compactMap(WorkspaceDragItem.init)
            .filter { $0.kind == drop.item.kind && $0.id != drop.item.id }.count

        switch drop.item.kind {
        case .space:
            let previous = document.spaces
            let space = document.spaces.remove(at: document.spaces.firstIndex { $0.id == drop.item.id }!)
            document.spaces.insert(space, at: min(ordinal, document.spaces.count))
            return Undo { $0.spaces = previous }

        case .project:
            let previous = document.projects
            let project = document.projects.remove(at: document.projects.firstIndex { $0.id == drop.item.id }!)
            let oldSpace = project.spaceID
            project.spaceID = drop.destination.spaceID
            let validSpaces = Set(document.spaces.map(\.id))
            let index = insertionIndex(in: document.projects, ordinal: ordinal) {
                guard $0.archivedAt == nil else { return false }
                if let target = drop.destination.spaceID { return $0.spaceID == target }
                return $0.spaceID == nil || !validSpaces.contains($0.spaceID!)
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
                    return $0.spaceID == nil || !validSpaces.contains($0.spaceID!)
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
