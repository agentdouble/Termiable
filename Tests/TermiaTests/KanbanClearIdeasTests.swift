import AppKit
import XCTest
@testable import Termia
@testable import KanbanModule
@testable import SoftwareFactoryModule

final class KanbanClearIdeasTests: XCTestCase {
    func testIdeasColumnShowsClearAllButtonAndDeletesAllIdeasLocally() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.KanbanClearIdeas.\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.KanbanClearIdeas.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let projectA = WorkspaceProject(path: root.appendingPathComponent("alpha").path)
        let projectB = WorkspaceProject(path: root.appendingPathComponent("beta").path)
        var document = WorkspaceDocument()
        document.projects = [projectA, projectB]
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try workspaceStore.save(document)

        let ideaA = KanbanTicket(title: "Idea Alpha", status: .ideas, projectID: projectA.id, projectName: projectA.name, projectPath: projectA.path)
        let ideaB = KanbanTicket(title: "Idea Beta", status: .ideas, projectID: projectB.id, projectName: projectB.name, projectPath: projectB.path)
        let todoA = KanbanTicket(title: "Todo Alpha", status: .todo, projectID: projectA.id, projectName: projectA.name, projectPath: projectA.path)
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        try kanbanStore.save(KanbanBoardDocument(tickets: [ideaA, ideaB, todoA]))

        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }
        controller.showKanban()

        let clearButton = try XCTUnwrap(controller.detail.kanban.clearAllButton(for: .ideas))
        XCTAssertTrue(clearButton.isEnabled)
        XCTAssertNil(controller.detail.kanban.clearAllButton(for: .todo))
        XCTAssertNil(controller.detail.kanban.clearAllButton(for: .rejected))

        // Delete all ideas via clearColumn
        controller.detail.kanban.clearColumn(.ideas)

        let saved = try kanbanStore.load().document
        XCTAssertEqual(saved.tickets.map(\.id), [todoA.id], "Only Idées agent tickets are deleted; Todo stays intact")
        XCTAssertFalse(clearButton.isEnabled, "Clear button disables once Idées agent is empty")
    }

    func testClearIdeasRespectsActiveProjectFilter() throws {
        _ = NSApplication.shared
        let kanban = KanbanController()
        _ = kanban.view

        let projectA = KanbanProjectOption(id: UUID(), name: "alpha", path: "/tmp/alpha")
        let projectB = KanbanProjectOption(id: UUID(), name: "beta", path: "/tmp/beta")
        let ideaA = KanbanTicket(title: "Idea Alpha", status: .ideas, projectID: projectA.id, projectName: projectA.name, projectPath: projectA.path)
        let ideaB = KanbanTicket(title: "Idea Beta", status: .ideas, projectID: projectB.id, projectName: projectB.name, projectPath: projectB.path)

        kanban.update(tickets: [ideaA, ideaB], projects: [projectA, projectB])

        var deletedIDs: [UUID] = []
        kanban.onDeleteTickets = { deletedIDs = $0 }

        kanban.setProjectFilter(projectA.id)

        kanban.clearColumn(.ideas)
        XCTAssertEqual(deletedIDs, [ideaA.id], "Only the filtered project's idea tickets should be requested for deletion")
    }
}
