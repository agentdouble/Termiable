import Foundation

/// The dedicated CTO view shows its enabled projects where other chats show their folder.
extension ChatableView {
    static let noProjectHint = "Active un projet dans la barre latérale pour que CTO puisse y intervenir."

    /// Local projects the orchestrator reads itself. A CTO with its own folder keeps to it and dispatches the rest.
    var ctoReadableDirectories: [String] {
        state.ctoProjectsOnly ? (state.ctoTargets ?? []).localDirectories : []
    }

    var ctoAutocompleteProjects: [ChatableProjectMention] {
        ChatableProjectMentionCatalog.projects(
            targets: state.ctoTargets ?? [],
            discoveredProjects: ctoProjects,
            projectsOnly: state.ctoProjectsOnly
        )
    }

    var ctoProjectsTitle: String {
        let targets = state.ctoTargets ?? []
        switch targets.count {
        case 0: return "Aucun projet"
        case 1: return targets[0].label
        default: return "\(targets.count) projets"
        }
    }

    var ctoProjectsTooltip: String {
        let targets = state.ctoTargets ?? []
        return targets.isEmpty ? Self.noProjectHint : targets.map(\.label).joined(separator: "\n")
    }
}
