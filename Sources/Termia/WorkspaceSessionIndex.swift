import Foundation

/// The saved project and display order of each session, including inactive ones.
struct WorkspaceSessionIndex {
    struct Location {
        let project: WorkspaceProject?
        let order: Int
    }

    private var locations: [UUID: Location] = [:]

    init(projects: [WorkspaceProject] = [], sessions: [SessionRecord] = [], spaces: [WorkspaceSpace] = []) {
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
            for project in projects where project.spaceID == space.id { append(project) }
            for record in sessions where record.spaceID == space.id { append(record) }
        }
        let spaceIDs = Set(spaces.map(\.id))
        for project in projects where project.spaceID == nil || !spaceIDs.contains(project.spaceID!) { append(project) }
        for record in sessions where record.spaceID == nil || !spaceIDs.contains(record.spaceID!) { append(record) }
    }

    subscript(id: UUID) -> Location? { locations[id] }
}
