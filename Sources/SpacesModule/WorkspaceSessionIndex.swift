import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

/// The saved project and display order of each session, including inactive ones.
public struct WorkspaceSessionIndex {
    public struct Location {
        public let project: WorkspaceProject?
        public let order: Int
    }

    private var locations: [UUID: Location] = [:]

    public init(projects: [WorkspaceProject] = [], sessions: [SessionRecord] = [],
         spaces: [WorkspaceSpace] = [], connections: [SSHConnection] = []) {
        locations.reserveCapacity(projects.reduce(sessions.count) { $0 + $1.sessions.count })
        let projectsBySpace = Dictionary(grouping: projects, by: \.spaceID)
        let sessionsBySpace = Dictionary(grouping: sessions, by: \.spaceID)
        let spaceIDs = Set(spaces.map(\.id))
        let connectionIDs = Set(connections.map(\.id))
        func resolvedConnection(_ id: UUID?) -> UUID? {
            guard let id, connectionIDs.contains(id) else { return nil }
            return id
        }
        var order = 0
        func append(_ project: WorkspaceProject) {
            for record in project.sessions {
                locations[record.id] = Location(project: project, order: order)
                order += 1
            }
        }
        func append(_ record: SessionRecord) {
            locations[record.id] = Location(project: nil, order: order)
            order += 1
        }
        func appendSpace(_ space: WorkspaceSpace) {
            for project in projectsBySpace[space.id] ?? [] { append(project) }
            for record in sessionsBySpace[space.id] ?? [] { append(record) }
        }
        for space in spaces where resolvedConnection(space.connectionID) == nil { appendSpace(space) }
        for project in projects where (project.spaceID == nil || !spaceIDs.contains(project.spaceID!)) && resolvedConnection(project.connectionID) == nil { append(project) }
        for record in sessions where (record.spaceID == nil || !spaceIDs.contains(record.spaceID!)) && resolvedConnection(record.connectionID) == nil { append(record) }
        for connection in connections {
            for space in spaces where space.connectionID == connection.id { appendSpace(space) }
            for project in projects where (project.spaceID == nil || !spaceIDs.contains(project.spaceID!)) && project.connectionID == connection.id { append(project) }
            for record in sessions where (record.spaceID == nil || !spaceIDs.contains(record.spaceID!)) && record.connectionID == connection.id { append(record) }
        }
    }

    public subscript(id: UUID) -> Location? { locations[id] }
}
