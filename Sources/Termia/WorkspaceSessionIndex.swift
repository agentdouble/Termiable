import Foundation

/// The saved project and display order of each session, including inactive ones.
struct WorkspaceSessionIndex {
    struct Location {
        let project: WorkspaceProject?
        let order: Int
    }

    private var locations: [UUID: Location] = [:]

    init(projects: [WorkspaceProject] = [], sessions: [SessionRecord] = []) {
        var order = 0
        for project in projects {
            for record in project.sessions {
                locations[record.id] = Location(project: project, order: order)
                order += 1
            }
        }
        for record in sessions {
            locations[record.id] = Location(project: nil, order: order)
            order += 1
        }
    }

    subscript(id: UUID) -> Location? { locations[id] }
}
