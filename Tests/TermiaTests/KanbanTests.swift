import AppKit
import XCTest
import MimpliControlCore
@testable import Termia

final class KanbanTests: XCTestCase {
    func testLenientDecodingAndURLHelpers() throws {
        let externalJSON = """
        {
          "version": 1,
          "tickets": [
            {
              "title": "  Ship Kanban  ",
              "status": "pr_opened",
              "project_path": "/tmp/demo-repo",
              "progress": "Waiting review",
              "pr_url": "https://github.com/agentdouble/termia/pull/42",
              "job_id": "d8695b62268f4a26a7fbc04a8dcc56a6",
              "created_at": "2026-11-27T18:30:00.123Z"
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(externalJSON.utf8))
        XCTAssertEqual(decoded.tickets.count, 1)
        let ticket = try XCTUnwrap(decoded.tickets.first)
        XCTAssertEqual(ticket.title, "Ship Kanban")
        XCTAssertEqual(ticket.status, .review)
        XCTAssertEqual(ticket.displayProjectName, "demo-repo")
        XCTAssertEqual(ticket.effectivePRURLs, ["https://github.com/agentdouble/termia/pull/42"])
        XCTAssertEqual(ticket.jobID, "d8695b62268f4a26a7fbc04a8dcc56a6")

        XCTAssertEqual(KanbanTicket.shortPRLabel(for: "https://github.com/agentdouble/termia/pull/42"), "PR #42")
        XCTAssertEqual(KanbanTicket.shortPRLabel(for: "https://gitlab.com/team/app/-/merge_requests/9"), "MR !9")
        XCTAssertNotNil(KanbanTicket.validWebURL("https://github.com/agentdouble/termia/pull/42"))
        XCTAssertNil(KanbanTicket.validWebURL("file:///etc/passwd"))
        XCTAssertNil(KanbanTicket.validWebURL("javascript:alert(1)"))

        // Array-only fallback also decodes cleanly.
        let bareArray = #"[{"title":"Quick task","status":"running"}]"#
        let fromArray = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(bareArray.utf8))
        XCTAssertEqual(fromArray.tickets.first?.status, .inProgress)
    }

    func testStoreMutatePreservesConcurrentExternalEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let first = KanbanTicket(title: "First", status: .todo)
        try store.save(KanbanBoardDocument(tickets: [first]))

        // Simulate sf updating the first ticket directly on disk.
        let external = KanbanTicket(
            id: first.id,
            title: "First",
            status: .inProgress,
            progress: "Worker · coding",
            jobID: "sf123",
            createdAt: first.createdAt
        )
        try store.save(KanbanBoardDocument(tickets: [external]))

        // Termia adds a second ticket via mutate; the external progress on `first` must survive.
        let second = KanbanTicket(title: "Second", status: .todo)
        let result = try store.mutate { doc in
            doc.tickets.append(second)
        }
        XCTAssertEqual(result.document.tickets.count, 2)
        XCTAssertEqual(result.document.tickets.first?.status, .inProgress)
        XCTAssertEqual(result.document.tickets.first?.progress, "Worker · coding")
        XCTAssertEqual(result.document.tickets.last?.title, "Second")
    }

    @MainActor func testControlAPICreatesUpdatesFiltersDeletesAndWatchesExternalEdits() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.KanbanTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        let project = try await controller.performControl("mimpli_project_create", arguments: ["name": "Alpha"])
        let projectID = try XCTUnwrap(project["id"] as? String)
        let projectPath = try XCTUnwrap(project["path"] as? String)

        // Switch to Kanban mode
        _ = try await controller.performControl("mimpli_view", arguments: ["view": "kanban"])
        XCTAssertEqual(controller.controlView, "kanban")

        // Create ticket linked by project_id
        let created = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Add Kanban",
            "description": "Support sf integration",
            "project_id": projectID,
        ])
        let ticketID = try XCTUnwrap(created["id"] as? String)
        XCTAssertEqual(created["kanban_file"] as? String, kanbanStore.url.path)

        // Create second ticket linked by project_path
        let second = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Other task",
            "project_path": "/tmp/external-repo",
            "status": "todo",
        ])
        let secondID = try XCTUnwrap(second["id"] as? String)

        // AI / sf updates progress, PR link, branch, job_id, attention and status
        let updated = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": ticketID,
            "status": "review",
            "progress": "PR ready",
            "pr_url": "https://github.com/agentdouble/termia/pull/77",
            "branch": "sf-task/abc/kanban",
            "job_id": "d8695b62268f4a26a7fbc04a8dcc56a6",
            "needs_attention": true,
            "error": "Confirm label",
        ])
        let updatedTicket = try XCTUnwrap(updated["ticket"] as? [String: Any])
        XCTAssertEqual(updatedTicket["status"] as? String, "review")
        XCTAssertEqual(updatedTicket["progress"] as? String, "PR ready")
        XCTAssertEqual(updatedTicket["pr_url"] as? String, "https://github.com/agentdouble/termia/pull/77")
        XCTAssertEqual(updatedTicket["pr_urls"] as? [String], ["https://github.com/agentdouble/termia/pull/77"])
        XCTAssertEqual(updatedTicket["branch"] as? String, "sf-task/abc/kanban")
        XCTAssertEqual(updatedTicket["job_id"] as? String, "d8695b62268f4a26a7fbc04a8dcc56a6")
        XCTAssertEqual(updatedTicket["needs_attention"] as? Bool, true)
        XCTAssertEqual(updatedTicket["error"] as? String, "Confirm label")
        XCTAssertEqual(updatedTicket["project_path"] as? String, projectPath)

        // Filtering via mimpli_kanban_list
        let reviewOnly = try await controller.performControl("mimpli_kanban_list", arguments: ["status": "review"])
        XCTAssertEqual((reviewOnly["tickets"] as? [[String: Any]])?.count, 1)
        let byProject = try await controller.performControl("mimpli_kanban_list", arguments: ["project_id": projectID])
        XCTAssertEqual((byProject["tickets"] as? [[String: Any]])?.count, 1)

        // Clearing optional fields with empty string
        let cleared = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": ticketID,
            "status": "done",
            "progress": "",
            "error": "",
            "needs_attention": false,
        ])
        let clearedTicket = try XCTUnwrap(cleared["ticket"] as? [String: Any])
        XCTAssertEqual(clearedTicket["status"] as? String, "done")
        XCTAssertTrue(clearedTicket["progress"] is NSNull)
        XCTAssertTrue(clearedTicket["error"] is NSNull)
        XCTAssertEqual(clearedTicket["needs_attention"] as? Bool, false)

        // Snapshot exposes kanban_file and kanban_count
        let state = try await controller.performControl("mimpli_state", arguments: [:])
        XCTAssertEqual(state["kanban_file"] as? String, kanbanStore.url.path)
        XCTAssertEqual(state["kanban_count"] as? Int, 2)

        // Project filter on KanbanController
        controller.detail.kanban.setProjectFilter(UUID(uuidString: projectID))
        XCTAssertEqual(controller.detail.kanban.filteredTickets.count, 1)
        XCTAssertEqual(controller.detail.kanban.cards(in: .done).count, 1)
        controller.detail.kanban.setProjectFilter(nil)
        XCTAssertEqual(controller.detail.kanban.filteredTickets.count, 2)

        // External write to kanban.json is detected live by FSEvents watcher
        let externalReloaded = expectation(description: "Watcher reloads external edit")
        var doc = try kanbanStore.load().document
        let idx = try XCTUnwrap(doc.tickets.firstIndex { $0.id.uuidString == secondID })
        doc.tickets[idx].status = .inProgress
        doc.tickets[idx].progress = "Coordinator · planning"
        try kanbanStore.save(doc)

        let pollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            if controller.kanbanDocument.tickets.first(where: { $0.id.uuidString == secondID })?.progress == "Coordinator · planning" {
                timer.invalidate()
                externalReloaded.fulfill()
            }
        }
        await fulfillment(of: [externalReloaded], timeout: 3.0)
        pollTimer.invalidate()
        XCTAssertEqual(controller.detail.kanban.cards(in: .inProgress).count, 1)

        // Delete ticket
        let deleted = try await controller.performControl("mimpli_kanban_delete", arguments: ["id": secondID])
        XCTAssertEqual(deleted["deleted"] as? Bool, true)
        XCTAssertEqual(controller.kanbanDocument.tickets.count, 1)
    }

    @MainActor func testMoveTicketUpdatesStatusAndPersists() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = TermiaSettings()
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        controller.createKanbanTicket(from: KanbanTicketDraft(
            title: "Move me",
            description: "",
            status: .todo,
            projectID: nil,
            projectName: "termia",
            projectPath: "/Users/jeremy/Projects/termia",
            progress: nil,
            prURL: nil,
            branch: nil,
            jobID: nil,
            needsAttention: false,
            error: nil
        ))
        let id = try XCTUnwrap(controller.kanbanDocument.tickets.first?.id)
        controller.moveKanbanTicket(id: id, to: .review, index: 0)

        let reloaded = try kanbanStore.load().document
        XCTAssertEqual(reloaded.tickets.first?.status, .review)
    }
}
