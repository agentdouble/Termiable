import Foundation

/// The saved project and display order of each session, including inactive ones.
struct WorkspaceSessionIndex {
    struct Location {
        let project: WorkspaceProject?
        let order: Int
    }

    private var locations: [UUID: Location] = [:]

    init(projects: [WorkspaceProject] = [], sessions: [SessionRecord] = [], spaces: [WorkspaceSpace] = []) {
        locations.reserveCapacity(projects.reduce(sessions.count) { $0 + $1.sessions.count })
        let projectsBySpace = Dictionary(grouping: projects, by: \.spaceID)
        let sessionsBySpace = Dictionary(grouping: sessions, by: \.spaceID)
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
        for space in spaces {
            for project in projectsBySpace[space.id] ?? [] { append(project) }
            for record in sessionsBySpace[space.id] ?? [] { append(record) }
        }
        let spaceIDs = Set(spaces.map(\.id))
        for project in projects where project.spaceID == nil || !spaceIDs.contains(project.spaceID!) { append(project) }
        for record in sessions where record.spaceID == nil || !spaceIDs.contains(record.spaceID!) { append(record) }
    }

    subscript(id: UUID) -> Location? { locations[id] }
}
