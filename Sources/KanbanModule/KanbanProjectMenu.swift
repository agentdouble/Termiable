import AppUI
import AppKit

public struct KanbanProjectOption: Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String

    public init(id: UUID, name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

/// Project popup of the composer and the task editor. A task whose project is not in the
/// workspace keeps its own name and path.
public final class KanbanProjectMenu {
    public let popup: NSPopUpButton = WorkspacePopUpButton()
    private var projects: [KanbanProjectOption] = []

    init(identifier: String) {
        popup.setAccessibilityLabel("Projet")
        popup.setAccessibilityIdentifier(identifier)
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    func update(projects: [KanbanProjectOption], colors: KanbanProjectPaletteResolver, selecting projectID: UUID?) {
        self.projects = projects
        popup.removeAllItems()
        popup.addItem(withTitle: "Aucun projet")
        for project in projects {
            popup.addItem(withTitle: project.name)
            popup.lastItem?.representedObject = project.id
            popup.lastItem?.image = colors.color(for: project).tileImage(size: 8)
        }
        select(projectID)
    }

    func select(_ projectID: UUID?) {
        let index = projectID.flatMap { id in projects.firstIndex { $0.id == id } }
        popup.selectItem(at: index.map { $0 + 1 } ?? 0)
    }

    /// Selects the project of a task, already resolved to `projectID` when the workspace knows it.
    func select(for ticket: KanbanTicket, resolved projectID: UUID?) {
        select(projectID)
        guard projectID == nil, ticket.projectPath != nil || ticket.projectName != nil else { return }
        popup.addItem(withTitle: ticket.displayProjectName ?? ticket.projectPath ?? "Projet externe")
        popup.lastItem?.representedObject = UnlistedKanbanProject(name: ticket.projectName, path: ticket.projectPath)
        popup.select(popup.lastItem)
    }

    var selection: (id: UUID?, name: String?, path: String?) {
        if let id = popup.selectedItem?.representedObject as? UUID, let project = projects.first(where: { $0.id == id }) {
            return (project.id, project.name, project.path)
        }
        if let unlisted = popup.selectedItem?.representedObject as? UnlistedKanbanProject {
            return (nil, unlisted.name, unlisted.path)
        }
        return (nil, nil, nil)
    }
}

private final class UnlistedKanbanProject: NSObject {
    let name: String?
    let path: String?

    init(name: String?, path: String?) {
        self.name = name
        self.path = path
    }
}
