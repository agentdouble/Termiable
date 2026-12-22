import AppKit
import SQLite3
import XCTest
import MimpliControlCore
@testable import Termia
@testable import KanbanModule
@testable import SoftwareFactoryModule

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
            request: "Move me",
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

    func testSingleRequestSplittingAndRoundTrip() throws {
        let single = KanbanTicket.splitRequest("  Add CSV export  ")
        XCTAssertEqual(single.title, "Add CSV export")
        XCTAssertEqual(single.description, "")

        let multiline = KanbanTicket.splitRequest("Fix PTY resize\r\n\r\nVerify split view and fullscreen\nCheck dark mode")
        XCTAssertEqual(multiline.title, "Fix PTY resize")
        XCTAssertEqual(multiline.description, "Verify split view and fullscreen\nCheck dark mode")

        let ticket = KanbanTicket(title: multiline.title, description: multiline.description)
        XCTAssertEqual(ticket.requestText, "Fix PTY resize\nVerify split view and fullscreen\nCheck dark mode")

        let requestJSON = #"[{"request":"Single field payload\nSecond line","status":"todo"}]"#
        let decoded = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(requestJSON.utf8))
        XCTAssertEqual(decoded.tickets.first?.title, "Single field payload")
        XCTAssertEqual(decoded.tickets.first?.description, "Second line")
        XCTAssertEqual(decoded.tickets.first?.requestText, "Single field payload\nSecond line")
    }

    @MainActor func testComposerCreatesTaskInlineAndKeepsDraftAcrossColumns() throws {
        _ = NSApplication.shared
        let project = KanbanProjectOption(id: UUID(), name: "mimpli", path: "/tmp/mimpli")
        let other = KanbanProjectOption(id: UUID(), name: "notes", path: "/tmp/notes")
        let kanban = KanbanController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = kanban
        defer { window.close() }
        kanban.update(tickets: [], projects: [project, other])
        kanban.setProjectFilter(project.id)

        kanban.newButton.performClick(nil)
        let composer = try XCTUnwrap(kanban.composer)
        XCTAssertEqual(composer.status, .todo)
        XCTAssertTrue(window.firstResponder === composer.requestView)
        XCTAssertEqual(composer.project.popup.titleOfSelectedItem, "mimpli")
        XCTAssertFalse(composer.createButton.isEnabled)

        // A board refresh while typing keeps the text and the keyboard.
        composer.requestView.string = "Exporter en CSV\nAvec un séparateur point-virgule"
        XCTAssertTrue(composer.createButton.isEnabled)
        kanban.update(tickets: [KanbanTicket(title: "Arrivée", status: .todo, projectID: project.id)], projects: [project, other])
        XCTAssertTrue(window.firstResponder === composer.requestView)
        XCTAssertTrue(composer.isDescendant(of: try XCTUnwrap(kanban.columnView(for: .todo))))

        // Composing in another column carries the draft over.
        kanban.compose(in: .ideas)
        let moved = try XCTUnwrap(kanban.composer)
        XCTAssertEqual(moved.requestView.string, "Exporter en CSV\nAvec un séparateur point-virgule")
        XCTAssertFalse(kanban.isNarrow(.ideas))

        var created: KanbanTicketDraft?
        kanban.onCreateTicket = { created = $0 }
        moved.requestView.insertNewline(nil)
        let draft = try XCTUnwrap(created)
        XCTAssertEqual(draft.request, "Exporter en CSV\nAvec un séparateur point-virgule")
        XCTAssertEqual(draft.status, .ideas)
        XCTAssertEqual(draft.projectID, project.id)
        XCTAssertNil(kanban.composer)
        XCTAssertTrue(kanban.isNarrow(.ideas))

        // The text survives until the board confirms the creation; Escape discards it.
        kanban.compose()
        XCTAssertEqual(kanban.composer?.requestView.string, draft.request)
        kanban.composer?.requestView.cancelOperation(nil)
        XCTAssertNil(kanban.composer)
        kanban.compose()
        XCTAssertEqual(kanban.composer?.requestView.string, "")
    }

    @MainActor func testPanelFollowsTaskAppliesActionsAtOnceAndKeepsUnsentText() throws {
        _ = NSApplication.shared
        let project = KanbanProjectOption(id: UUID(), name: "mimpli", path: "/tmp/mimpli")
        var first = KanbanTicket(title: "Corriger le redimensionnement", description: "Voir la vue scindée", status: .inProgress,
                                 projectID: project.id, projectName: project.name, projectPath: project.path, jobID: "job-1")
        let second = KanbanTicket(title: "Ajouter un export", status: .done, projectID: project.id,
                                  projectName: project.name, projectPath: project.path)
        let kanban = KanbanController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = kanban
        window.setContentSize(NSSize(width: 900, height: 600))
        defer { window.close() }
        kanban.update(tickets: [first, second], projects: [project])
        window.layoutIfNeeded()
        let columnWidth = try XCTUnwrap(kanban.columnView(for: .inProgress)).frame.width

        kanban.openTicket(second)
        window.layoutIfNeeded()
        let secondPanel = try XCTUnwrap(kanban.panel)
        XCTAssertEqual(secondPanel.frame.width, KanbanTicketPanel.width, accuracy: 1)
        XCTAssertEqual(window.frame.width, 900, accuracy: 1)
        XCTAssertFalse(secondPanel.hasAmbiguousLayout)
        XCTAssertTrue(secondPanel.tabPicker.isHidden, "no activity without a job")
        XCTAssertTrue(secondPanel.pauseButton.isHidden, "a finished task cannot be paused")
        XCTAssertEqual(try XCTUnwrap(kanban.columnView(for: .inProgress)).frame.width, columnWidth, accuracy: 1,
                       "opening a task must not move the board")
        // The opened card stays reachable beside the panel.
        let card = try XCTUnwrap(kanban.cardViews(in: .done).first)
        XCTAssertTrue(card.isSelected)
        XCTAssertLessThanOrEqual(card.convert(card.bounds, to: kanban.view).maxX, secondPanel.frame.minX + 1)

        // An unsent reply waits for the task to be opened again.
        secondPanel.replyView.string = "Ne pas oublier les accents"
        kanban.openTicket(first)
        kanban.openTicket(second)
        XCTAssertEqual(kanban.panel?.replyView.string, "Ne pas oublier les accents")

        kanban.openTicket(first)
        let panel = try XCTUnwrap(kanban.panel)
        XCTAssertFalse(panel.tabPicker.isHidden)
        var moves: [KanbanStatus] = []
        kanban.onMoveTicket = { _, status, _ in moves.append(status) }
        panel.statusPopup.selectItem(withTitle: "Relecture")
        _ = panel.statusPopup.sendAction(panel.statusPopup.action, to: panel.statusPopup.target)
        XCTAssertEqual(moves, [.review])

        // SoftwareFactory updates the task while a reply is being typed.
        window.makeFirstResponder(panel.replyView)
        panel.replyView.string = "Raccourci"
        first.needsAttention = true
        first.error = "Quel raccourci faut-il utiliser ?"
        first.replies = [KanbanReply(text: "Commencer par le terminal")]
        kanban.update(tickets: [first, second], projects: [project])
        XCTAssertTrue(kanban.panel === panel)
        XCTAssertEqual(panel.replyView.string, "Raccourci")
        XCTAssertTrue(window.firstResponder === panel.replyView)
        XCTAssertEqual(panel.messages, [KanbanMessage(author: "Vous", text: "Commencer par le terminal"),
                                        KanbanMessage(author: "Agent", text: "Quel raccourci faut-il utiliser ?")])

        // Closing the panel saves an edit in progress; Escape in the editor drops it.
        var saved: [KanbanTicketDraft] = []
        kanban.onUpdateTicket = { _, draft in saved.append(draft) }
        panel.beginEditing()
        panel.requestView.string = "Titre abandonné"
        panel.requestView.cancelOperation(nil)
        XCTAssertFalse(panel.isEditing)
        panel.beginEditing()
        panel.requestView.string = "Titre corrigé"
        panel.closeButton.performClick(nil)
        XCTAssertNil(kanban.panel)
        XCTAssertEqual(saved.map(\.request), ["Titre corrigé"])
        XCTAssertEqual(kanban.boardScroll.trailingRoom, 0)

        // The panel leaves with its task.
        kanban.openTicket(first)
        kanban.update(tickets: [second], projects: [project])
        XCTAssertNil(kanban.panel)
    }

    @MainActor func testFilterListShowsWaitingProjectsAndDrivesTheBoard() throws {
        _ = NSApplication.shared
        let alpha = KanbanProjectOption(id: UUID(), name: "alpha", path: "/tmp/alpha")
        let beta = KanbanProjectOption(id: UUID(), name: "beta", path: "/tmp/beta")
        let gamma = KanbanProjectOption(id: UUID(), name: "gamma", path: "/tmp/gamma")
        var question = KanbanTicket(title: "Question", status: .inProgress, projectPath: alpha.path, jobID: "job")
        question.needsAttention = true
        var finished = KanbanTicket(title: "Ancienne erreur", status: .done, projectPath: gamma.path)
        finished.error = "Échec déjà traité"
        let kanban = KanbanController()
        _ = kanban.view
        kanban.update(tickets: [question, finished, KanbanTicket(title: "Libre", status: .todo, projectID: beta.id)],
                      projects: [alpha, beta, gamma],
                      pauseState: KanbanPauseState(all: false, projects: [KanbanPausedProject(name: "beta", path: beta.path)]))

        let rows = kanban.filterView.rowButtons
        XCTAssertEqual(rows.map(\.title), ["Tous les projets", "alpha", "beta", "gamma"])
        XCTAssertEqual(rows.map(\.signView.sign), [.none, .waiting, .paused, .none])
        XCTAssertTrue(rows[0].isSelected)
        XCTAssertEqual(kanban.titleLabel.stringValue, "Tous les projets")
        XCTAssertNotNil(kanban.cardViews(in: .inProgress).first?.projectLabel)

        rows[1].performClick(nil)
        XCTAssertEqual(kanban.selectedProjectID, alpha.id)
        XCTAssertEqual(kanban.titleLabel.stringValue, "alpha")
        XCTAssertTrue(kanban.filterView.rowButtons[1].isSelected)
        XCTAssertEqual(kanban.cards(in: .inProgress).map(\.title), ["Question"])
        XCTAssertNil(kanban.cardViews(in: .inProgress).first?.projectLabel, "the project is implied by the filter")

        // Without the sidebar, the bar offers the same choice.
        kanban.setSidebarCollapsed(true)
        XCTAssertTrue(kanban.titleLabel.isHidden)
        XCTAssertFalse(kanban.barProjectFilter.isHidden)
        XCTAssertEqual(kanban.barProjectFilter.titleOfSelectedItem, "alpha")
    }

    @MainActor func testDoubleClickInColumnCreatesNewTaskAndIgnoresCards() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let kanban = KanbanController()
        window.contentViewController = kanban
        _ = kanban.view
        window.setContentSize(NSSize(width: 960, height: 600))
        let existing = KanbanTicket(title: "Existing task", status: .todo)
        kanban.update(tickets: [existing], projects: [])
        window.layoutIfNeeded()

        func composingStatus() -> KanbanStatus? {
            defer { kanban.composer?.cancelButton.performClick(nil) }
            return kanban.composer?.status
        }

        func doubleClick(at locationInWindow: NSPoint, on target: NSView) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: locationInWindow,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))
            target.mouseDown(with: event)
        }

        // Empty columns are strips; an opened one composes on double-click.
        kanban.openColumn(.review)
        window.layoutIfNeeded()
        let reviewBody = try XCTUnwrap(kanban.columnBodyView(for: .review))
        let reviewPoint = reviewBody.convert(NSPoint(x: reviewBody.bounds.midX, y: reviewBody.bounds.midY), to: nil)
        try doubleClick(at: reviewPoint, on: reviewBody)
        XCTAssertEqual(composingStatus(), .review)
        window.layoutIfNeeded()

        let todoBody = try XCTUnwrap(kanban.columnBodyView(for: .todo))
        let card = try XCTUnwrap(kanban.cardViews(in: .todo).first)
        XCTAssertGreaterThan(todoBody.bounds.height, card.bounds.height + 100)
        let todoEmptyPoint = todoBody.convert(NSPoint(x: todoBody.bounds.midX, y: todoBody.bounds.maxY - 12), to: nil)
        try doubleClick(at: todoEmptyPoint, on: todoBody)
        XCTAssertEqual(composingStatus(), .todo)
        window.layoutIfNeeded()

        // A double-click on a card never composes.
        let cardPoint = card.convert(NSPoint(x: card.bounds.midX, y: card.bounds.midY), to: nil)
        try doubleClick(at: cardPoint, on: todoBody)
        XCTAssertNil(composingStatus())

        // The header composes too.
        let todoColumn = try XCTUnwrap(kanban.columnView(for: .todo))
        let headerPoint = todoColumn.convert(NSPoint(x: todoColumn.bounds.midX, y: todoColumn.bounds.maxY - 12), to: nil)
        try doubleClick(at: headerPoint, on: todoColumn)
        XCTAssertEqual(composingStatus(), .todo)
    }

    @MainActor func testKanbanKeyboardNavigationMoveAndAccessibilityMetadata() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = TermiaSettings()
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: kanbanStore)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        _ = controller.view
        controller.loadProjects()
        controller.showKanban()
        defer { controller.stopAll(); window.close() }

        controller.createKanbanTicket(from: KanbanTicketDraft(
            request: "First task", status: .todo, projectID: nil, projectName: "mimpli", projectPath: "/tmp/mimpli",
            progress: nil, prURL: "https://github.com/agentdouble/termia/pull/42", branch: nil, jobID: nil, needsAttention: true, error: "Confirm label"
        ))
        controller.createKanbanTicket(from: KanbanTicketDraft(
            request: "Second task", status: .todo, projectID: nil, projectName: "mimpli", projectPath: "/tmp/mimpli",
            progress: nil, prURL: nil, branch: nil, jobID: nil, needsAttention: false, error: nil
        ))
        controller.createKanbanTicket(from: KanbanTicketDraft(
            request: "Third task", status: .review, projectID: nil, projectName: "mimpli", projectPath: "/tmp/mimpli",
            progress: nil, prURL: nil, branch: nil, jobID: nil, needsAttention: false, error: nil
        ))
        window.layoutIfNeeded()

        let todoColumn = try XCTUnwrap(controller.detail.kanban.columnView(for: .todo))
        XCTAssertEqual(todoColumn.accessibilityRole(), .group)
        XCTAssertEqual(todoColumn.accessibilityLabel(), "À faire, 2 tâches")
        XCTAssertTrue((todoColumn.accessibilityCustomActions() ?? []).contains { $0.name == "Nouvelle tâche dans À faire" })

        let todoCards = controller.detail.kanban.cardViews(in: .todo)
        XCTAssertEqual(todoCards.count, 2)
        let firstCard = todoCards[0]
        XCTAssertTrue(firstCard.acceptsFirstResponder)
        XCTAssertTrue(firstCard.canBecomeKeyView)
        XCTAssertEqual(firstCard.accessibilityRole(), .button)
        XCTAssertEqual(firstCard.accessibilityRoleDescription(), "Tâche")
        XCTAssertEqual(firstCard.accessibilityLabel(), "First task")
        let summary = try XCTUnwrap(firstCard.accessibilityValue() as? String)
        XCTAssertTrue(summary.contains("en attente de réponse : Confirm label"))
        XCTAssertTrue(summary.contains("PR #42"))
        let actionNames = (firstCard.accessibilityCustomActions() ?? []).map(\.name)
        XCTAssertTrue(actionNames.contains("Répondre"))
        XCTAssertTrue(actionNames.contains("Déplacer vers En cours"))
        XCTAssertTrue(actionNames.contains("Descendre"))
        XCTAssertTrue(actionNames.contains("Ouvrir PR #42"))
        XCTAssertTrue(actionNames.contains("Supprimer"))

        func keyEvent(_ keyCode: UInt16, chars: String = "", modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        // Arrow navigation: down moves focus to second card, right jumps to Review column's card.
        window.makeFirstResponder(firstCard)
        XCTAssertTrue(window.firstResponder === firstCard)
        firstCard.keyDown(with: try keyEvent(125)) // Down arrow
        XCTAssertEqual((window.firstResponder as? KanbanCardView)?.ticket.title, "Second task")

        let secondCard = try XCTUnwrap(window.firstResponder as? KanbanCardView)
        secondCard.keyDown(with: try keyEvent(124)) // Right arrow -> Review
        XCTAssertEqual((window.firstResponder as? KanbanCardView)?.ticket.title, "Third task")

        // Option+Up reorders Second task above First task and preserves focus on Second task.
        window.makeFirstResponder(secondCard)
        secondCard.keyDown(with: try keyEvent(126, modifiers: [.option]))
        XCTAssertEqual(controller.detail.kanban.cards(in: .todo).map(\.title), ["Second task", "First task"])
        XCTAssertEqual((window.firstResponder as? KanbanCardView)?.ticket.title, "Second task")

        // Option+Right moves focused Second task from Todo to In Progress and keeps focus on it.
        let movedUpCard = try XCTUnwrap(window.firstResponder as? KanbanCardView)
        movedUpCard.keyDown(with: try keyEvent(124, modifiers: [.option]))
        XCTAssertEqual(controller.detail.kanban.cards(in: .inProgress).map(\.title), ["Second task"])
        XCTAssertEqual((window.firstResponder as? KanbanCardView)?.ticket.title, "Second task")

        // 'n' on a focused card composes in its column.
        let currentCard = try XCTUnwrap(window.firstResponder as? KanbanCardView)
        currentCard.keyDown(with: try keyEvent(45, chars: "n"))
        let composer = try XCTUnwrap(controller.detail.kanban.composer)
        XCTAssertEqual(composer.status, .inProgress)
        composer.requestView.cancelOperation(nil)

        // Return opens the task ready for a reply; closing it gives the keyboard back to the card.
        currentCard.keyDown(with: try keyEvent(36))
        let panel = try XCTUnwrap(controller.detail.kanban.panel)
        XCTAssertEqual(panel.titleLabel.stringValue, "Second task")
        XCTAssertTrue(window.firstResponder === panel.replyView)
        panel.replyView.cancelOperation(nil)
        XCTAssertNil(controller.detail.kanban.panel)
        XCTAssertEqual((window.firstResponder as? KanbanCardView)?.ticket.title, "Second task")

        // Deleting asks first.
        currentCard.keyDown(with: try keyEvent(51, modifiers: [.command]))
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(controller.detail.kanban.tickets.count, 3)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        XCTAssertEqual(controller.detail.kanban.tickets.map(\.title), ["First task", "Third task"])
    }

    @MainActor func testReviewAndAttentionRepliesAndControlAPI() async throws {
        _ = NSApplication.shared
        let project = KanbanProjectOption(id: UUID(), name: "demo", path: "/tmp/demo")

        // 1. Review card linked to a SoftwareFactory job shows Request changes field and sends revision cleanly
        let reviewTicket = KanbanTicket(
            title: "Add export button",
            description: "CSV export in toolbar",
            status: .review,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path,
            progress: "Vérifié · 1 PR",
            prURL: "https://github.com/org/demo/pull/12",
            branch: "sf-task/job1/export",
            jobID: "job1"
        )
        XCTAssertTrue(reviewTicket.canSendFeedback)

        let reviewPanel = KanbanTicketPanel(ticket: reviewTicket, projects: [project])
        XCTAssertEqual(reviewPanel.replyView.placeholder, "Demander des modifications")
        XCTAssertTrue(reviewPanel.messages.isEmpty)
        XCTAssertFalse(reviewPanel.sendButton.isEnabled)

        var submitted: KanbanTicketDraft?
        reviewPanel.onSubmit = { submitted = $0 }
        reviewPanel.replyView.string = "Align button to the right"
        XCTAssertTrue(reviewPanel.sendButton.isEnabled)
        reviewPanel.sendReply()
        XCTAssertEqual(reviewPanel.replyView.string, "")

        let draft = try XCTUnwrap(submitted)
        XCTAssertEqual(draft.request, "Add export button\nCSV export in toolbar")
        XCTAssertEqual(draft.status, .inProgress)
        XCTAssertEqual(draft.progress, "Modifications demandées…")
        XCTAssertEqual(draft.reviewFeedback, "Align button to the right")
        XCTAssertFalse(draft.needsAttention)
        XCTAssertNil(draft.error)

        // Nothing is submitted without a reply or an actual edit.
        submitted = nil
        reviewPanel.sendReply()
        reviewPanel.beginEditing()
        reviewPanel.saveEditing()
        XCTAssertNil(submitted)

        // 2. Attention card (question/issue waiting for reply) shows full readable agent message + multiline Reply + card Reply pill
        let longQuestion = "Ce dépôt ne contient que trois agents : coordinateur, workers et vérificateur.\nFaut-il créer un chasseur de bug ou seulement désactiver le vérificateur ?"
        let clarifyTicket = KanbanTicket(
            title: "Choose theme",
            status: .inProgress,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path,
            jobID: "job2",
            needsAttention: true,
            error: longQuestion
        )
        XCTAssertTrue(clarifyTicket.canSendFeedback)

        // The card shows one sign; replying lives in its menu.
        let clarifyCard = KanbanCardView(ticket: clarifyTicket, showProject: true)
        XCTAssertEqual(clarifyCard.signView.sign, .waiting)
        var repliedFromCard = false
        clarifyCard.actions.reply = { ticket in repliedFromCard = (ticket.id == clarifyTicket.id) }
        (clarifyCard.makeContextMenu().item(withTitle: "Répondre") as? ActionMenuItem)?.run()
        XCTAssertTrue(repliedFromCard)
        XCTAssertTrue((clarifyCard.accessibilityCustomActions() ?? []).contains { $0.name == "Répondre" })

        let replyPanel = KanbanTicketPanel(ticket: clarifyTicket, projects: [project])
        XCTAssertEqual(replyPanel.messages, [KanbanMessage(author: "Agent", text: longQuestion)])
        XCTAssertEqual(replyPanel.replyView.placeholder, "Répondre à l’agent")

        // Editing the text without replying preserves the agent message
        var replyDraft: KanbanTicketDraft?
        replyPanel.onSubmit = { replyDraft = $0 }
        replyPanel.beginEditing()
        replyPanel.requestView.string = "Choose a theme"
        replyPanel.saveEditing()
        XCTAssertEqual(replyDraft?.error, longQuestion)
        XCTAssertEqual(replyDraft?.needsAttention, true)
        XCTAssertNil(replyDraft?.reviewFeedback)
        XCTAssertEqual(replyDraft?.changedFields, [])

        // Return sends the multiline reply and clears attention
        replyPanel.replyView.string = "Désactiver uniquement le vérificateur\nPar projet via sfactory init"
        replyPanel.replyView.insertNewline(nil)
        XCTAssertEqual(replyDraft?.reviewFeedback, "Désactiver uniquement le vérificateur\nPar projet via sfactory init")
        XCTAssertEqual(replyDraft?.progress, "Réponse envoyée…")
        XCTAssertEqual(replyDraft?.status, .inProgress)
        XCTAssertFalse(replyDraft?.needsAttention ?? true)
        XCTAssertNil(replyDraft?.error)

        // 3. A task without a job accepts a note but has no agent to answer
        let plainReview = KanbanTicket(title: "Manual review", status: .review)
        XCTAssertFalse(plainReview.canSendFeedback)
        XCTAssertEqual(KanbanCardView(ticket: plainReview, showProject: true).signView.sign, .none)
        let plainPanel = KanbanTicketPanel(ticket: plainReview, projects: [project])
        XCTAssertEqual(plainPanel.replyView.placeholder, "Ajouter une précision")
        XCTAssertTrue(plainPanel.messages.isEmpty)

        // 4. JSON round-trip & Control API support review_feedback and reply/replies
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = TermiaSettings()
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        let created = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "PR ticket",
            "status": "review",
            "job_id": "job99",
        ])
        let id = try XCTUnwrap(created["id"] as? String)
        let updated = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": id,
            "review_feedback": "Fix padding",
        ])
        let updatedTicket = try XCTUnwrap(updated["ticket"] as? [String: Any])
        XCTAssertEqual(updatedTicket["review_feedback"] as? String, "Fix padding")

        let reloaded = try kanbanStore.load().document
        XCTAssertEqual(reloaded.tickets.first?.reviewFeedback, "Fix padding")

        let cleared = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": id,
            "review_feedback": "",
        ])
        let clearedTicket = try XCTUnwrap(cleared["ticket"] as? [String: Any])
        XCTAssertTrue(clearedTicket["review_feedback"] is NSNull)
    }

    @MainActor func testReplyOnIdeasAndEveryTaskColumnBeforeAndDuringExecution() async throws {
        _ = NSApplication.shared
        let project = KanbanProjectOption(id: UUID(), name: "ProjetB", path: "/tmp/projetb")

        // 1. Lenient decoding of replies (objects + bare strings, ignoring empty items)
        let rawJSON = """
        {
          "version": 1,
          "tickets": [
            {
              "title": "Ajouter export CSV",
              "description": "Exporter les données du tableau",
              "status": "ideas",
              "replies": [
                {"author": "user", "text": "Uniquement pour les admins"},
                "Séparateur point-virgule",
                ""
              ]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(rawJSON.utf8))
        let decodedIdea = try XCTUnwrap(decoded.tickets.first)
        XCTAssertEqual(decodedIdea.replies.map(\.text), ["Uniquement pour les admins", "Séparateur point-virgule"])

        // 2. The panel lists the replies in order
        let ideaPanelWithReplies = KanbanTicketPanel(ticket: decodedIdea)
        XCTAssertEqual(ideaPanelWithReplies.messages.map(\.text), ["Uniquement pour les admins", "Séparateur point-virgule"])

        // 3. Replying to an idea keeps it in place
        let freshIdea = KanbanTicket(
            title: "Ajouter cache Redis",
            description: "Mettre en cache les sessions",
            status: .ideas,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path
        )
        let ideaPanel = KanbanTicketPanel(ticket: freshIdea, projects: [project])
        var ideaDraft: KanbanTicketDraft?
        ideaPanel.onSubmit = { ideaDraft = $0 }
        ideaPanel.replyView.string = "Prévoir un fallback mémoire en dev"
        ideaPanel.sendReply()

        let submittedIdea = try XCTUnwrap(ideaDraft)
        XCTAssertEqual(submittedIdea.status, .ideas)
        XCTAssertNil(submittedIdea.reviewFeedback)
        XCTAssertEqual(submittedIdea.addedReply?.text, "Prévoir un fallback mémoire en dev")

        // 4. Persisting via WorkspaceController appends replies atomically & merges review_feedback for active jobs
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let controller = WorkspaceController(
            settings: TermiaSettings(),
            store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")),
            kanbanStore: kanbanStore
        )
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // Create idea via control API and append reply before launch
        let createdIdea = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Audit API",
            "status": "ideas",
            "project_path": project.path,
            "reply": "Commencer par les endpoints auth",
        ])
        let ideaID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(createdIdea["id"] as? String)))
        let afterFirstReply = try XCTUnwrap(controller.kanbanDocument.tickets.first { $0.id == ideaID })
        XCTAssertEqual(afterFirstReply.status, .ideas)
        XCTAssertEqual(afterFirstReply.replies.map(\.text), ["Commencer par les endpoints auth"])
        XCTAssertNil(afterFirstReply.reviewFeedback)

        // Second reply from the panel preserves the first one
        let secondPanel = KanbanTicketPanel(ticket: afterFirstReply, projects: [project])
        XCTAssertEqual(secondPanel.messages.map(\.text), ["Commencer par les endpoints auth"])
        secondPanel.onSubmit = { controller.updateKanbanTicket(id: ideaID, draft: $0) }
        secondPanel.replyView.string = "Ajouter un test d'intégration"
        secondPanel.sendReply()

        let reloadedIdea = try XCTUnwrap(try kanbanStore.load().document.tickets.first { $0.id == ideaID })
        XCTAssertEqual(reloadedIdea.status, .ideas)
        XCTAssertEqual(reloadedIdea.replies.map(\.text), ["Commencer par les endpoints auth", "Ajouter un test d'intégration"])
        XCTAssertNil(reloadedIdea.reviewFeedback)

        // Live running job: sending two replies queues both into reviewFeedback without overwriting
        let runningCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Refactor exporter",
            "status": "in_progress",
            "project_path": project.path,
            "job_id": "job-live-1",
            "progress": "Worker · coding",
        ])
        let runningID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(runningCreated["id"] as? String)))
        _ = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": runningID.uuidString,
            "reply": "Garder la compatibilité ZIP64",
        ])
        _ = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": runningID.uuidString,
            "reply": "Limiter le buffer à 16 Mo",
        ])
        let reloadedRunning = try XCTUnwrap(try kanbanStore.load().document.tickets.first { $0.id == runningID })
        XCTAssertEqual(reloadedRunning.status, .inProgress)
        XCTAssertEqual(reloadedRunning.replies.map(\.text), ["Garder la compatibilité ZIP64", "Limiter le buffer à 16 Mo"])
        XCTAssertEqual(reloadedRunning.reviewFeedback, "Garder la compatibilité ZIP64\n\nLimiter le buffer à 16 Mo")
    }

    @MainActor func testIdeasRejectedAndMergeColumnsAndCollapsibleBehavior() async throws {
        _ = NSApplication.shared
        let json = """
        [
          {"title": "Old rejected idea", "status": "rejected"},
          {"title": "Fresh agent idea", "status": "ideas"},
          {"title": "Ready to merge", "status": "merge", "pr_url": "https://github.com/agentdouble/termia/pull/9"}
        ]
        """
        let doc = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(json.utf8))
        XCTAssertEqual(doc.tickets.map(\.status), [.rejected, .ideas, .merge])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 640),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let kanban = KanbanController()
        window.contentViewController = kanban
        _ = kanban.view
        kanban.update(tickets: doc.tickets, projects: [])
        window.layoutIfNeeded()

        XCTAssertEqual(KanbanStatus.allCases, [.rejected, .ideas, .todo, .inProgress, .review, .merge, .done])
        // Refused ideas stay out of the way until asked for; empty columns shrink to strips.
        let rejectedCol = try XCTUnwrap(kanban.columnView(for: .rejected))
        XCTAssertNil(rejectedCol.superview)
        XCTAssertFalse(kanban.isNarrow(.ideas))
        XCTAssertTrue(kanban.isNarrow(.todo))
        let todoCol = try XCTUnwrap(kanban.columnView(for: .todo))
        XCTAssertEqual(todoCol.frame.width, 34, accuracy: 1)

        (kanban.makeOptionsMenu().item(withTitle: "Afficher les idées refusées") as? ActionMenuItem)?.run()
        window.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(rejectedCol.frame.width, 184)
        XCTAssertEqual(rejectedCol.accessibilityLabel(), "Idées refusées, 1 tâche")
        (kanban.makeOptionsMenu().item(withTitle: "Masquer les idées refusées") as? ActionMenuItem)?.run()
        XCTAssertNil(rejectedCol.superview)

        // A strip opens on click.
        let strip = try XCTUnwrap(todoCol.subviews.compactMap { $0 as? KanbanColumnStrip }.first)
        strip.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertFalse(kanban.isNarrow(.todo))
        XCTAssertGreaterThanOrEqual(todoCol.frame.width, 184)

        // An empty board still offers one full column.
        kanban.update(tickets: [], projects: [])
        kanban.setProjectFilter(nil)
        XCTAssertFalse(kanban.isNarrow(.todo))

        // Control API accepts rejected, ideas, and merge statuses
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        let controller = WorkspaceController(
            settings: TermiaSettings(),
            store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")),
            kanbanStore: kanbanStore
        )
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        let idea = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Audit auth tokens",
            "status": "ideas",
        ])
        let ideaID = try XCTUnwrap(idea["id"] as? String)
        let movedRejected = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": ideaID,
            "status": "rejected",
        ])
        XCTAssertEqual((movedRejected["ticket"] as? [String: Any])?["status"] as? String, "rejected")
        let movedMerge = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": ideaID,
            "status": "merge",
        ])
        XCTAssertEqual((movedMerge["ticket"] as? [String: Any])?["status"] as? String, "merge")
        let mergeList = try await controller.performControl("mimpli_kanban_list", arguments: ["status": "merge"])
        XCTAssertEqual((mergeList["tickets"] as? [[String: Any]])?.count, 1)
    }

    func testMarkdownRendererFormatsRichTicketAndPreservesIdentifiers() throws {
        let sample = """
        Streamer les exports ZIP sans buffer RAM

        Dans `deploy/codein/dev/deployment.yaml`, `handleExport` construit `token_hash` et `demo_requests` avec `created_at` (voir also raw_snake_case).

        ## Plan technique
        1. **Preflight dans `backend/internal/exporter/`** :
           - Introduire *Prepare* et ~~ancien_flux~~
           - [Spec PR](https://github.com/agentdouble/termia/pull/42) et [bad](javascript:alert(1))
        2. **Validation** :
           - [x] Streaming vérifié
           - [ ] Test mémoire 512Mi

        > Note : ne pas bloquer les flux SSE actifs (https://example.com/sse).

        ```go
        func Stream(w io.Writer) error {
            return nil // **not bold**
        }
        ```

        ---
        """

        let rendered = KanbanMarkdownRenderer.render(sample)
        let plain = rendered.string
        XCTAssertTrue(plain.contains("Streamer les exports ZIP sans buffer RAM"))
        XCTAssertTrue(plain.contains("Plan technique"))
        XCTAssertTrue(plain.contains("Preflight dans backend/internal/exporter/"))
        XCTAssertTrue(plain.contains("raw_snake_case"))
        XCTAssertFalse(plain.contains("**Preflight"))
        XCTAssertFalse(plain.contains("```"))
        XCTAssertTrue(plain.contains("return nil // **not bold**"))
        XCTAssertTrue(plain.contains("☑\tStreaming vérifié"))
        XCTAssertTrue(plain.contains("☐\tTest mémoire 512Mi"))

        // Verify title line uses larger semibold font than body text.
        let titleFont = try XCTUnwrap(rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertGreaterThan(titleFont.pointSize, 15)

        // Verify inline code attribute & mono font on `backend/internal/exporter/`.
        let codeRange = (plain as NSString).range(of: "backend/internal/exporter/")
        XCTAssertNotEqual(codeRange.location, NSNotFound)
        XCTAssertNotNil(rendered.attribute(.kanbanInlineCode, at: codeRange.location, effectiveRange: nil))
        let codeFont = try XCTUnwrap(rendered.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(codeFont.fontDescriptor.symbolicTraits.contains(.monoSpace))

        // Verify snake_case outside backticks is NOT turned into italic.
        let snakeRange = (plain as NSString).range(of: "raw_snake_case")
        XCTAssertNotEqual(snakeRange.location, NSNotFound)
        let snakeFont = try XCTUnwrap(rendered.attribute(.font, at: snakeRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertFalse(snakeFont.fontDescriptor.symbolicTraits.contains(.italic))

        // Verify nested list item has deeper hanging indent than top-level ordered item.
        let orderedRange = (plain as NSString).range(of: "Preflight dans")
        let nestedRange = (plain as NSString).range(of: "Introduire Prepare")
        let orderedPara = try XCTUnwrap(rendered.attribute(.paragraphStyle, at: orderedRange.location, effectiveRange: nil) as? NSParagraphStyle)
        let nestedPara = try XCTUnwrap(rendered.attribute(.paragraphStyle, at: nestedRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertGreaterThan(orderedPara.headIndent, orderedPara.firstLineHeadIndent)
        XCTAssertGreaterThan(nestedPara.firstLineHeadIndent, orderedPara.firstLineHeadIndent)

        // Verify safe link works and unsafe javascript: link has no .link attribute.
        let safeLinkRange = (plain as NSString).range(of: "Spec PR")
        XCTAssertEqual((rendered.attribute(.link, at: safeLinkRange.location, effectiveRange: nil) as? URL)?.absoluteString,
                       "https://github.com/agentdouble/termia/pull/42")
        let autoLinkRange = (plain as NSString).range(of: "https://example.com/sse")
        XCTAssertEqual((rendered.attribute(.link, at: autoLinkRange.location, effectiveRange: nil) as? URL)?.absoluteString,
                       "https://example.com/sse")
        let unsafeLinkRange = (plain as NSString).range(of: "bad")
        XCTAssertNotEqual(unsafeLinkRange.location, NSNotFound)
        XCTAssertNil(rendered.attribute(.link, at: unsafeLinkRange.location, effectiveRange: nil))

        // Verify code block, blockquote, and horizontal rule custom attributes exist.
        let blockCodeRange = (plain as NSString).range(of: "func Stream")
        XCTAssertNotNil(rendered.attribute(.kanbanCodeBlock, at: blockCodeRange.location, effectiveRange: nil))
        let quoteRange = (plain as NSString).range(of: "Note : ne pas bloquer")
        XCTAssertNotNil(rendered.attribute(.kanbanBlockquote, at: quoteRange.location, effectiveRange: nil))

        var foundRule = false
        rendered.enumerateAttribute(.kanbanRule, in: NSRange(location: 0, length: rendered.length), options: []) { value, _, _ in
            if value != nil { foundRule = true }
        }
        XCTAssertTrue(foundRule)
    }

    @MainActor func testPanelRendersMarkdownOpensLinksAndEdits() throws {
        _ = NSApplication.shared
        let project = KanbanProjectOption(id: UUID(), name: "formable", path: "/tmp/formable")
        let richDescription = """
        Dans `deploy/codein/dev/deployment.yaml`, le pod backend Go dispose d'une limite mémoire stricte de `512Mi` (`GOMEMLIMIT=384MiB`). Or `handleExport` (`backend/internal/api/server.go`) et `handleExportBrand` (`backend/internal/api/brands.go`) construisent l'intégralité des archives ZIP dans un `bytes.Buffer` en mémoire avant d'écrire le premier octet dans `http.ResponseWriter`.

        Refactoriser les exports en streaming direct à mémoire bornée :
        1. **Preflight + streaming dans `backend/internal/exporter/`** :
           - Introduire une phase de validation/préparation (`Prepare(format, workspaceDir, fallbackTitle)`) vérifiant la présence des artefacts (`module/index.html`, `module/video/*.mp4`, `travail/quiz.json`) sans lire les gros fichiers en mémoire.
           - Exposer `Stream(format, workspaceDir, fallbackTitle, w io.Writer) error` qui écrit le flux `zip.NewWriter(w)` directement vers `http.ResponseWriter` (voir [la PR de référence](https://github.com/agentdouble/termia/pull/42)).
        2. **API backend** (`backend/internal/api/`) :
           - Route publique `POST /api/contact/demo` avec validation serveur (`full_name`, `email`, `company`) et rate-limiting en mémoire par IP.
           - Routes admin : `GET /api/admin/demo-requests`, `PATCH /api/admin/demo-requests/{id}` et `DELETE /api/admin/demo-requests/{id}`.

        > Objectif : garantir une empreinte RAM bornée sous `128Mi` même pour des formations de 350 Mo.

        ```go
        func StreamExport(w io.Writer, plan ExportPlan) error {
            zw := zip.NewWriter(w)
            defer zw.Close()
            return plan.CopyFiles(zw)
        }
        ```
        """
        let ticket = KanbanTicket(
            title: "Streamer les exports ZIP (SCORM, HTML5, vidéos) sans buffer RAM",
            description: richDescription,
            status: .ideas,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path,
            progress: "Spec prête",
            prURL: "https://github.com/agentdouble/termia/pull/42",
            branch: "sf-task/zip-stream",
            replies: [
                KanbanReply(author: "user", text: "Prévoir aussi un test de régression sur `handleExportBrand`."),
            ]
        )

        let kanban = KanbanController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = kanban
        window.setContentSize(NSSize(width: 980, height: 700))
        defer { window.close() }
        kanban.update(tickets: [ticket], projects: [project])
        kanban.openTicket(ticket)
        window.layoutIfNeeded()
        let panel = try XCTUnwrap(kanban.panel)
        XCTAssertEqual(panel.titleLabel.stringValue, ticket.title)
        XCTAssertGreaterThan(panel.descriptionView.frame.height, 400, "the whole description is laid out and scrolls")
        XCTAssertLessThanOrEqual(panel.descriptionView.frame.width, KanbanTicketPanel.width)
        XCTAssertEqual(window.frame.width, 980, accuracy: 1)

        // Only web links leave the panel
        var openedURLs: [URL] = []
        kanban.onOpenURL = { openedURLs.append($0) }
        let validURL = try XCTUnwrap(URL(string: "https://github.com/agentdouble/termia/pull/42"))
        panel.descriptionView.onOpenURL?(validURL)
        panel.descriptionView.onOpenURL?(try XCTUnwrap(URL(string: "javascript:alert(1)")))
        XCTAssertEqual(openedURLs, [validURL])

        // Editing covers the text, the project and the links, and reports only what changed
        var saved: KanbanTicketDraft?
        kanban.onUpdateTicket = { _, draft in saved = draft }
        panel.editButton.performClick(nil)
        XCTAssertTrue(panel.isEditing)
        XCTAssertTrue(window.firstResponder === panel.requestView)
        window.layoutIfNeeded()
        XCTAssertGreaterThan(panel.requestView.enclosingScrollView?.frame.height ?? 0, 300)
        panel.requestView.string += "\n- Vérifier les en-têtes `Content-Disposition`"
        panel.branchField.stringValue = "sf-task/zip-stream-2"
        panel.saveButton.performClick(nil)
        XCTAssertFalse(panel.isEditing)
        XCTAssertTrue(try XCTUnwrap(saved).request.hasSuffix("`Content-Disposition`"))
        XCTAssertEqual(saved?.branch, "sf-task/zip-stream-2")
        XCTAssertEqual(saved?.prURL, "https://github.com/agentdouble/termia/pull/42")
        XCTAssertEqual(saved?.changedFields, ["branch"])
    }

    @MainActor func testKanbanPauseButtonMenuAndPersistence() async throws {
        _ = NSApplication.shared

        // Lenient pause JSON decoding (object + bare string)
        let rawJSON = """
        {
          "version": 1,
          "pause": {
            "all": false,
            "projects": [
              {"name": "ProjetB", "path": "/tmp/ProjetB"},
              "LegacyProj"
            ],
            "updated_at": "2026-11-30T01:00:00Z"
          },
          "tickets": []
        }
        """
        let decoded = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(rawJSON.utf8))
        let decodedPause = try XCTUnwrap(decoded.pause)
        XCTAssertFalse(decodedPause.all)
        XCTAssertEqual(decodedPause.projects.count, 2)
        XCTAssertTrue(decodedPause.isProjectPaused(name: "projetb", path: nil))
        XCTAssertTrue(decodedPause.isProjectPaused(name: nil, path: "/tmp/ProjetB"))
        XCTAssertTrue(decodedPause.isProjectPaused(name: "LegacyProj", path: nil))

        // End-to-end WorkspaceController + KanbanController UI + persistence
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.KanbanPauseTests.\(UUID())"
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

        let projB = try await controller.performControl("mimpli_project_create", arguments: ["name": "ProjetB"])
        let projBID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(projB["id"] as? String)))
        _ = try await controller.performControl("mimpli_project_create", arguments: ["name": "SoftwareFactory"])
        controller.showKanban()

        let kanban = controller.detail.kanban
        func choose(_ title: String, in menu: NSMenu?) throws {
            try XCTUnwrap(menu?.item(withTitle: title) as? ActionMenuItem, "missing \(title)").run()
        }
        XCTAssertEqual(kanban.stateSign.sign, .none)

        // Filtered on a project, the options pause it and the bar says so
        kanban.setProjectFilter(projBID)
        try choose("Mettre ProjetB en pause", in: kanban.makeOptionsMenu())
        XCTAssertEqual(kanban.stateSign.sign, .paused)
        let savedAfterPause = try kanbanStore.load().document
        XCTAssertTrue(savedAfterPause.effectivePause.isProjectPaused(name: "ProjetB", path: nil))
        XCTAssertFalse(savedAfterPause.effectivePause.all)

        // On all projects, the list carries the sign and offers the same action
        kanban.setProjectFilter(nil)
        XCTAssertEqual(kanban.stateSign.sign, .none)
        let row = try XCTUnwrap(kanban.filterView.rowButtons.first { $0.projectID == projBID })
        XCTAssertEqual(row.signView.sign, .paused)
        XCTAssertNotNil(kanban.makeProjectMenu(for: projBID)?.item(withTitle: "Reprendre ProjetB"))
        try choose("Reprendre tous les projets", in: kanban.makeOptionsMenu())
        XCTAssertTrue(controller.kanbanDocument.effectivePause.projects.isEmpty)
        XCTAssertNil(kanban.makeOptionsMenu().item(withTitle: "Reprendre tous les projets"))

        // Pausing SoftwareFactory shows everywhere, and resuming it keeps a project's own pause
        controller.setKanbanProjectPaused(true, name: "SoftwareFactory", path: nil)
        try choose("Mettre SoftwareFactory en pause", in: kanban.makeOptionsMenu())
        XCTAssertEqual(kanban.stateSign.sign, .paused)
        try choose("Reprendre SoftwareFactory", in: kanban.makeOptionsMenu())
        XCTAssertEqual(kanban.stateSign.sign, .none)
        XCTAssertEqual(controller.kanbanDocument.effectivePause.projects.map(\.name), ["SoftwareFactory"])
        controller.setKanbanAllPaused(false, clearProjects: true)

        let listed = try controller.controlKanbanList([:])
        let pauseDict = try XCTUnwrap(listed["pause"] as? [String: Any])
        XCTAssertEqual(pauseDict["all"] as? Bool, false)
        XCTAssertEqual((pauseDict["projects"] as? [[String: Any]])?.count, 0)
    }

    @MainActor func testKanbanAgentActivityParserStoreAndSheetTab() throws {
        _ = NSApplication.shared

        // 1. Parser handles AGY stream-json, Claude stream-json, Codex JSONL, and plain text
        let agyLog = """
        {"event":"init","conversation_id":"c1","init":{"model":"gemini-4-neon-high","cwd":"/tmp/work/attempt-4/worker-api"}}
        {"event":"step_update","step_update":{"step_index":0,"state":"DONE","step_type":"user_input"}}
        {"event":"step_update","step_index":1,"step_update":{"step_index":1,"state":"DONE","step_type":"agent_response","duration_seconds":4.2,"usage":{"output_tokens":320}}}
        {"event":"step_update","step_update":{"step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"/tmp/work/attempt-4/worker-api/backend/cors.go","StartLine":1,"EndLine":80}}}}
        {"event":"step_update","step_update":{"step_index":2,"state":"DONE","step_type":"tool","tool_name":"read_file","duration_seconds":0.25,"tool_info":{"name":"read_file","parameters":{"Path":"/tmp/work/attempt-4/worker-api/backend/cors.go","StartLine":1,"EndLine":80},"output":"80 lines"}}}
        {"event":"step_update","step_update":{"step_index":3,"state":"DONE","step_type":"tool","tool_name":"edit_file","duration_seconds":0.4,"tool_info":{"name":"edit_file","parameters":{"Path":"/tmp/work/attempt-4/worker-api/backend/cors.go"}}}}
        {"event":"step_update","step_update":{"step_index":4,"state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"go test ./internal/api/..."}}}}
        """
        let parsedAgy = KanbanAgentLogParser.parse(raw: agyLog, isLiveHint: true)
        XCTAssertEqual(parsedAgy.model, "gemini-4-neon-high")
        XCTAssertEqual(parsedAgy.statusBadge, "En cours")
        XCTAssertFalse(parsedAgy.isFinished)
        XCTAssertTrue(parsedAgy.markdown.contains("backend/cors.go"))
        XCTAssertTrue(parsedAgy.markdown.contains("L1–L80"))
        XCTAssertTrue(parsedAgy.markdown.contains("Édition"))
        XCTAssertTrue(parsedAgy.markdown.contains("go test ./internal/api/..."))
        XCTAssertTrue(parsedAgy.markdown.contains("En cours…"))

        let claudeLog = """
        {"type":"system","model":"claude-sonnet-4-5"}
        {"type":"assistant","message":{"content":[{"type":"text","text":"Je vérifie les tests CORS."},{"type":"tool_use","name":"Bash","input":{"command":"pytest -q"}}]}}
        {"type":"result","is_error":false,"result":"{\\"summary\\":\\"CORS corrigé et vérifié.\\"}"}
        """
        let parsedClaude = KanbanAgentLogParser.parse(raw: claudeLog, isLiveHint: false)
        XCTAssertEqual(parsedClaude.model, "claude-sonnet-4-5")
        XCTAssertTrue(parsedClaude.isFinished)
        XCTAssertTrue(parsedClaude.markdown.contains("pytest -q"))
        XCTAssertTrue(parsedClaude.markdown.contains("CORS corrigé"))

        let codexLog = """
        {"type":"item.completed","item":{"type":"command_execution","command":"swift test","aggregated_output":"Test Suite passed"}}
        {"type":"turn.completed"}
        """
        let parsedCodex = KanbanAgentLogParser.parse(raw: codexLog, isLiveHint: false)
        XCTAssertTrue(parsedCodex.isFinished)
        XCTAssertTrue(parsedCodex.markdown.contains("swift test"))
        XCTAssertTrue(parsedCodex.markdown.contains("Test Suite passed"))

        // 2. Store reads real SQLite DB + run logs + unblocker logs + active lock
        let sfHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: sfHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sfHome) }

        let jobID = "job-activity-test-123"
        let dbURL = sfHome.appendingPathComponent("factory.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schemaSQL = """
        CREATE TABLE jobs(id TEXT PRIMARY KEY, project TEXT, source TEXT, request TEXT, profile TEXT, base TEXT, state TEXT, attempt INTEGER, plan TEXT, candidate TEXT, feedback TEXT, elapsed REAL);
        CREATE TABLE events(seq INTEGER PRIMARY KEY, job TEXT, time TEXT, kind TEXT, detail TEXT);
        CREATE TABLE task_outputs(seq INTEGER PRIMARY KEY, job TEXT, task TEXT, wave TEXT, source TEXT, head TEXT, base_sha TEXT, base_ref TEXT, slug TEXT, state TEXT, url TEXT, error TEXT);
        CREATE TABLE unblock_runs(id TEXT PRIMARY KEY, job_id TEXT, project TEXT, fingerprint TEXT, category TEXT, action TEXT, state TEXT, summary TEXT, sf_commit TEXT, sf_branch TEXT, resumed_jobs TEXT, error TEXT, report_path TEXT, created_at TEXT);
        INSERT INTO jobs VALUES ('\(jobID)','ProjetB','mimpli:1','Durcir CORS','{"github_origin":"org/app"}','abc','running',4,'{"criteria":["Strict allowlist"],"tasks":[{"id":"cors-api","instructions":"Durcir le middleware CORS"}]}',NULL,'',12.0);
        INSERT INTO events VALUES (1,'\(jobID)','2026-11-30T09:10:00Z','running','4');
        INSERT INTO events VALUES (2,'\(jobID)','2026-11-30T09:10:05Z','coordinator_started','');
        INSERT INTO events VALUES (3,'\(jobID)','2026-11-30T09:10:30Z','worker_started','cors-api');
        INSERT INTO unblock_runs VALUES ('unblock-demo1','\(jobID)','ProjetB','fp1','sf_bug','fix_sf','fixed_sf','Correction Playwright','deadbeef1234','sf-unblock/unblock-demo1','[]','','','2026-11-30T09:08:00Z');
        """
        XCTAssertEqual(sqlite3_exec(db, schemaSQL, nil, nil, nil), SQLITE_OK)

        let workerDir = sfHome.appendingPathComponent("runs/\(jobID)/attempt-4-1000/worker-cors-api", isDirectory: true)
        let coordDir = sfHome.appendingPathComponent("runs/\(jobID)/attempt-4-1000/coordinator", isDirectory: true)
        let unblockDir = sfHome.appendingPathComponent("unblock/unblock-demo1/fixer-agent", isDirectory: true)
        try FileManager.default.createDirectory(at: workerDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: coordDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unblockDir, withIntermediateDirectories: true)
        try Data(agyLog.utf8).write(to: workerDir.appendingPathComponent("agent.log"))
        try Data("{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":\"{\\\"summary\\\":\\\"Plan validé\\\"}\"}}\n".utf8)
            .write(to: coordDir.appendingPathComponent("agent.log"))
        try Data("{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":\"{\\\"summary\\\":\\\"Fix browser.py appliqué\\\"}\"}}\n".utf8)
            .write(to: unblockDir.appendingPathComponent("agent.log"))

        // Hold controller lock to simulate live running job
        let lockURL = sfHome.appendingPathComponent("runs/\(jobID)/lock")
        FileManager.default.createFile(atPath: lockURL.path, contents: Data())
        let lockFD = open(lockURL.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
        defer {
            flock(lockFD, LOCK_UN)
            close(lockFD)
        }

        let store = KanbanAgentActivityStore(sfHomeURL: sfHome)
        let snapshot = store.loadSnapshot(jobID: jobID)
        XCTAssertTrue(snapshot.isControllerLive)
        XCTAssertTrue(snapshot.hasLiveAgent)
        XCTAssertEqual(snapshot.sources.first?.id, "timeline")
        XCTAssertTrue(snapshot.sources.contains(where: { $0.title == "Worker · cors-api" && $0.isLive }))
        XCTAssertTrue(snapshot.sources.contains(where: { $0.title == "Débloqueur · Fix SF" }))
        XCTAssertTrue(snapshot.sources.contains(where: { $0.title == "Coordinateur" }))

        // 3. Sheet renders Activité tab cleanly, switches between Lisible/Brut and Tâche/Activité
        let project = KanbanProjectOption(id: UUID(), name: "ProjetB", path: "/tmp/ProjetB")
        let ticket = KanbanTicket(
            title: "Durcir CORS et limiter le bruteforce",
            description: "Appliquer une allowlist stricte en production.",
            status: .inProgress,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path,
            progress: "Worker · cors-api",
            jobID: jobID
        )
        let panel = KanbanTicketPanel(ticket: ticket, projects: [project], sfHomeURL: sfHome)
        XCTAssertNil(panel.activityView, "the log is read only when asked for")
        panel.select(.activity)

        let activity = try XCTUnwrap(panel.activityView)
        activity.reloadSynchronously()
        XCTAssertEqual(panel.selectedTab, .activity)
        XCTAssertTrue(panel.editButton.isHidden)
        XCTAssertTrue(activity.sourceTitles.contains("Worker · cors-api"))
        XCTAssertTrue(activity.markdownView.string.contains("backend/cors.go"))

        // Toggle raw mode (loads asynchronously on ioQueue)
        activity.toggleRawMode()
        XCTAssertTrue(activity.isRawMode)
        let rawLoaded = waitUntilMain(timeout: 2.0) {
            activity.rawTextView.string.contains("gemini-4-neon-high")
        }
        XCTAssertTrue(rawLoaded, "Expected rawTextView to populate asynchronously after toggleRawMode()")
        activity.toggleRawMode()
        XCTAssertFalse(activity.isRawMode)
        let markdownRestored = waitUntilMain(timeout: 2.0) {
            activity.markdownView.string.contains("backend/cors.go")
        }
        XCTAssertTrue(markdownRestored, "Expected markdownView to repopulate asynchronously after toggling back from raw mode")

        // Back to the task, polling stops with the hidden log
        panel.select(.task)
        XCTAssertTrue(activity.isHidden)
        XCTAssertFalse(activity.isPollingActive)
    }

    @MainActor func testCardAndPanelPauseTasksAndPersist() async throws {
        _ = NSApplication.shared

        // 1. JSON serialization omits `paused` when false and encodes `true` when paused
        let activeTicket = KanbanTicket(title: "Active task", status: .todo)
        let activeData = try JSONEncoder().encode(activeTicket)
        let activeJSON = try XCTUnwrap(String(data: activeData, encoding: .utf8))
        XCTAssertFalse(activeJSON.contains("\"paused\""))

        let pausedTicket = KanbanTicket(title: "Low priority task", status: .todo, paused: true)
        let pausedData = try JSONEncoder().encode(pausedTicket)
        let pausedDecoded = try JSONDecoder().decode(KanbanTicket.self, from: pausedData)
        XCTAssertTrue(pausedDecoded.paused)

        // 2. End-to-end WorkspaceController + card button + sheet toggle + Control API
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.KanbanCardPauseTests.\(UUID())"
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

        let proj = try await controller.performControl("mimpli_project_create", arguments: ["name": "ProjetA"])
        let projID = try XCTUnwrap(proj["id"] as? String)
        controller.showKanban()

        let runningCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Refondre la navigation mobile",
            "status": "in_progress",
            "project_id": projID,
            "job_id": "job-running-1",
            "progress": "Worker · nav · en cours",
        ])
        let runningID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(runningCreated["id"] as? String)))

        let todoCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Nettoyer les anciens scripts de migration",
            "status": "todo",
            "project_id": projID,
            "paused": true,
        ])
        let todoID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(todoCreated["id"] as? String)))

        let doneCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Corriger le build CI",
            "status": "done",
            "project_id": projID,
        ])
        let doneID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(doneCreated["id"] as? String)))

        let mergeCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Fusionner PR #42",
            "status": "merge",
            "project_id": projID,
            "pr_url": "https://github.com/org/app/pull/42",
            "job_id": "job-merge-1",
            "progress": "Fusion en cours · PR #42",
        ])
        let mergeID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(mergeCreated["id"] as? String)))

        let kanban = controller.detail.kanban
        func card(_ id: UUID, _ status: KanbanStatus) throws -> KanbanCardView {
            try XCTUnwrap(kanban.cardViews(in: status).first { $0.ticket.id == id })
        }
        func choose(_ title: String, on card: KanbanCardView) throws {
            try XCTUnwrap(card.makeContextMenu().item(withTitle: title) as? ActionMenuItem, "missing \(title)").run()
        }

        // One sign per card, and only active tasks can be paused
        let doneMenu = try card(doneID, .done).makeContextMenu()
        XCTAssertNil(doneMenu.item(withTitle: "Mettre en pause"))
        XCTAssertEqual(try card(doneID, .done).signView.sign, .none)
        XCTAssertEqual(try card(runningID, .inProgress).signView.sign, .working)
        XCTAssertEqual(try card(todoID, .todo).signView.sign, .paused)
        XCTAssertNotNil(try card(todoID, .todo).makeContextMenu().item(withTitle: "Reprendre"))

        try choose("Mettre en pause", on: card(runningID, .inProgress))
        let savedRunning = try XCTUnwrap(try kanbanStore.load().document.tickets.first(where: { $0.id == runningID }))
        XCTAssertTrue(savedRunning.paused)
        XCTAssertEqual(savedRunning.progress, "En pause")
        XCTAssertEqual(try card(runningID, .inProgress).signView.sign, .paused)

        try choose("Mettre en pause", on: card(mergeID, .merge))
        let savedMerge = try XCTUnwrap(try kanbanStore.load().document.tickets.first(where: { $0.id == mergeID }))
        XCTAssertTrue(savedMerge.paused)
        XCTAssertEqual(savedMerge.progress, "En pause · Fusion")

        // The panel resumes the task and follows its new state
        kanban.openTicket(savedRunning)
        let panel = try XCTUnwrap(kanban.panel)
        XCTAssertEqual(panel.pauseButton.title, "Reprendre")
        panel.pauseButton.performClick(nil)
        XCTAssertEqual(panel.pauseButton.title, "Mettre en pause")
        let savedResumed = try XCTUnwrap(try kanbanStore.load().document.tickets.first(where: { $0.id == runningID }))
        XCTAssertFalse(savedResumed.paused)
        XCTAssertNil(savedResumed.progress)

        // Nothing spins while SoftwareFactory is paused
        controller.setKanbanAllPaused(true)
        XCTAssertEqual(try card(runningID, .inProgress).signView.sign, .none)
        controller.setKanbanAllPaused(false)

        // Control API update can toggle paused back on
        let updated = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": runningID.uuidString,
            "paused": true,
        ])
        let ticketDict = try XCTUnwrap(updated["ticket"] as? [String: Any])
        XCTAssertEqual(ticketDict["paused"] as? Bool, true)
        XCTAssertEqual(ticketDict["progress"] as? String, "En pause")
    }

    @MainActor func testExistingTicketWithoutProjectIDKeepsOwnProjectDespiteSidebarDefault() throws {
        _ = NSApplication.shared

        let sfProject = KanbanProjectOption(id: UUID(), name: "SoftwareFactory", path: "/Users/example/Projects/SoftwareFactory")
        let projB = KanbanProjectOption(id: UUID(), name: "ProjetB", path: "/Users/example/Projects/ProjetB")

        let kanban = KanbanController()
        _ = kanban.view
        kanban.defaultCreateProjectID = sfProject.id
        kanban.update(tickets: [], projects: [sfProject, projB])

        // 1. Existing SF-generated ticket (projectID == nil, projectPath == ProjetB) must select ProjetB, NOT sidebar default SoftwareFactory
        let sfIdea = KanbanTicket(
            title: "Bloquer l’évasion par liens symboliques",
            status: .ideas,
            projectID: nil,
            projectName: "ProjetB",
            projectPath: projB.path
        )
        kanban.update(tickets: [sfIdea], projects: [sfProject, projB])
        kanban.openTicket(sfIdea)
        let ideaPanel = try XCTUnwrap(kanban.panel)
        var savedDraft: KanbanTicketDraft?
        ideaPanel.onSubmit = { savedDraft = $0 }
        ideaPanel.beginEditing()
        XCTAssertEqual(ideaPanel.project.popup.titleOfSelectedItem, "ProjetB")
        ideaPanel.requestView.string = "Bloquer les liens symboliques"
        ideaPanel.saveEditing()
        XCTAssertEqual(savedDraft?.projectID, projB.id)
        XCTAssertEqual(savedDraft?.projectName, "ProjetB")
        XCTAssertEqual(savedDraft?.projectPath, projB.path)

        // 2. Existing ticket from an unlisted/archived external project preserves its original name & path
        let externalTicket = KanbanTicket(
            title: "Tâche sur un projet externe",
            status: .todo,
            projectID: nil,
            projectName: "LegacyRepo",
            projectPath: "/Users/example/Projects/LegacyRepo"
        )
        kanban.update(tickets: [externalTicket], projects: [sfProject, projB])
        kanban.openTicket(externalTicket)
        let externalPanel = try XCTUnwrap(kanban.panel)
        var externalDraft: KanbanTicketDraft?
        externalPanel.onSubmit = { externalDraft = $0 }
        externalPanel.beginEditing()
        XCTAssertEqual(externalPanel.project.popup.titleOfSelectedItem, "LegacyRepo")
        externalPanel.requestView.string = "Tâche externe"
        externalPanel.saveEditing()
        XCTAssertNil(externalDraft?.projectID)
        XCTAssertEqual(externalDraft?.projectName, "LegacyRepo")
        XCTAssertEqual(externalDraft?.projectPath, "/Users/example/Projects/LegacyRepo")

        // 3. A new task still defaults to the sidebar project when all projects are shown
        kanban.compose()
        XCTAssertEqual(kanban.composer?.project.popup.titleOfSelectedItem, "SoftwareFactory")
    }

    func testKanbanStoreMutateSerializesWithExternalSiblingLock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KanbanStore(url: dir.appendingPathComponent("kanban.json"))
        XCTAssertEqual(store.lockURL.lastPathComponent, ".kanban.json.lock")

        let card1 = KanbanTicket(title: "Card 1", status: .review)
        let card2 = KanbanTicket(title: "Card 2", status: .review)
        try store.save(KanbanBoardDocument(tickets: [card1, card2]))

        // External writer holds `.kanban.json.lock`, updates card1 -> .merge, then releases lock
        let fd = open(store.lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)

        let externalFinished = expectation(description: "External writer released lock")
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) {
            do {
                var doc = try store.load().document
                if let idx = doc.tickets.firstIndex(where: { $0.id == card1.id }) {
                    doc.tickets[idx].status = .merge
                }
                try store.save(doc)
            } catch {
                XCTFail("External save failed: \(error)")
            }
            flock(fd, LOCK_UN)
            close(fd)
            externalFinished.fulfill()
        }

        // Meanwhile Mimpli mutates card2 -> .merge; it must wait for the sibling lock and preserve card1 == .merge
        let result = try store.mutate { doc in
            if let idx = doc.tickets.firstIndex(where: { $0.id == card2.id }) {
                doc.tickets[idx].status = .merge
            }
        }
        wait(for: [externalFinished], timeout: 2.0)

        let byID = Dictionary(uniqueKeysWithValues: result.document.tickets.map { ($0.id, $0) })
        XCTAssertEqual(byID[card1.id]?.status, .merge)
        XCTAssertEqual(byID[card2.id]?.status, .merge)
    }

    func testKanbanStoreMutateLockIsNotInheritedByChildProcess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KanbanStore(url: dir.appendingPathComponent("kanban.json"))

        // Control FD opened WITHOUT O_CLOEXEC and flock-locked to prove our raw posix_spawn
        // harness inherits non-CLOEXEC descriptors (unlike Foundation.Process which sets
        // POSIX_SPAWN_CLOEXEC_DEFAULT on Darwin).
        let controlURL = dir.appendingPathComponent("control.lock")
        var controlFD = open(controlURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(controlFD, 0)
        defer { if controlFD >= 0 { close(controlFD) } }
        let controlFlags = fcntl(controlFD, F_GETFD)
        XCTAssertGreaterThanOrEqual(controlFlags, 0)
        XCTAssertEqual(controlFlags & FD_CLOEXEC, 0, "Control fd must not have FD_CLOEXEC set")
        XCTAssertEqual(flock(controlFD, LOCK_EX), 0)

        let readyURL = dir.appendingPathComponent("child-ready")
        let script = """
        if [ -e "/dev/fd/$1" ]; then printf 'inherited\\n' > "$2.tmp"; else printf 'closed\\n' > "$2.tmp"; fi
        mv "$2.tmp" "$2"
        exec /bin/sleep 30
        """

        var childPID: pid_t = 0
        defer {
            if childPID > 0 {
                _ = kill(childPID, SIGKILL)
                var status: Int32 = 0
                _ = waitpid(childPID, &status, 0)
            }
        }

        _ = try store.mutate { doc in
            XCTAssertTrue(KanbanAgentActivityStore.isLockHeld(at: store.lockURL))

            let args = ["/bin/sh", "-c", script, "sh", "\(controlFD)", readyURL.path]
            let cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
            defer { cArgs.forEach { free($0) } }
            let env = ["PATH=/usr/bin:/bin"]
            let cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) } + [nil]
            defer { cEnv.forEach { free($0) } }

            // Raw posix_spawn with attrp == nil (no POSIX_SPAWN_CLOEXEC_DEFAULT)
            let rc = posix_spawn(&childPID, "/bin/sh", nil, nil, cArgs, cEnv)
            XCTAssertEqual(rc, 0, "posix_spawn failed with errno \(rc)")
            XCTAssertGreaterThan(childPID, 0)

            // Wait until the child has exec'd and recorded /dev/fd/<controlFD> while store.mutate holds .lock
            let deadline = Date().addingTimeInterval(5.0)
            while !FileManager.default.fileExists(atPath: readyURL.path), Date() < deadline {
                usleep(10_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: readyURL.path), "Child did not signal readiness before timeout")
            let report = try String(contentsOf: readyURL, encoding: .utf8)
            XCTAssertEqual(report, "inherited\n", "Spawned child must inherit non-CLOEXEC control fd to validate the test harness")

            doc.tickets.append(KanbanTicket(title: "Initial ticket", status: .todo))
        }

        // Child must still be alive after mutate returns.
        XCTAssertEqual(kill(childPID, 0), 0, "Spawned child should still be running")

        // Control check: close parent's controlFD and verify the live child still holds its flock.
        close(controlFD)
        controlFD = -1
        let controlProbeFD = open(controlURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(controlProbeFD, 0)
        defer { if controlProbeFD >= 0 { close(controlProbeFD) } }
        XCTAssertEqual(flock(controlProbeFD, LOCK_EX | LOCK_NB), -1, "Control flock should remain held by the live child")
        XCTAssertEqual(errno, EWOULDBLOCK)

        // Lock assertion: KanbanStore's .lock must NOT be held by the live child because it was opened with O_CLOEXEC.
        XCTAssertFalse(KanbanAgentActivityStore.isLockHeld(at: store.lockURL))
        let probeFD = open(store.lockURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(probeFD, 0)
        defer { if probeFD >= 0 { close(probeFD) } }
        XCTAssertEqual(flock(probeFD, LOCK_EX | LOCK_NB), 0, "Child process must not inherit or retain the .lock flock")
        XCTAssertEqual(flock(probeFD, LOCK_UN), 0)

        // Subsequent mutations must also proceed without blocking while the child is still running.
        let second = try store.mutate { doc in
            doc.tickets.append(KanbanTicket(title: "Second ticket", status: .done))
        }
        XCTAssertEqual(second.document.tickets.count, 2)
        XCTAssertEqual(kill(childPID, 0), 0)
    }

    func testKanbanStoreMutateThrowsWhenLockOpenFailsWithoutRunningTransformOrWriting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KanbanStore(url: dir.appendingPathComponent("kanban.json"))
        // Creating a directory at lockURL makes open(..., O_CREAT | O_RDWR | O_CLOEXEC) fail with EISDIR.
        try FileManager.default.createDirectory(at: store.lockURL, withIntermediateDirectories: true)

        var transformCalled = false
        XCTAssertThrowsError(try store.mutate { doc in
            transformCalled = true
            doc.tickets.append(KanbanTicket(title: "Should not be written", status: .todo))
        }) { error in
            let posixError = error as? POSIXError
            XCTAssertEqual(posixError?.code, .EISDIR)
        }
        XCTAssertFalse(transformCalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
    }

    func testKanbanStoreMutateThrowsOnNonEINTRFlockFailureAndRetriesEINTR() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let boardURL = dir.appendingPathComponent("kanban.json")

        // 1. Non-EINTR flock error must throw, never call transform, never write kanban.json, and never call LOCK_UN.
        var failedOps: [Int32] = []
        var sawCloexec = false
        let failingStore = KanbanStore(url: boardURL) { fd, op in
            failedOps.append(op)
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0, (flags & FD_CLOEXEC) != 0 {
                sawCloexec = true
            }
            errno = EBADF
            return -1
        }

        var transformCalled = false
        XCTAssertThrowsError(try failingStore.mutate { doc in
            transformCalled = true
            doc.tickets.append(KanbanTicket(title: "Must not write", status: .todo))
        }) { error in
            let posixError = error as? POSIXError
            XCTAssertEqual(posixError?.code, .EBADF)
        }
        XCTAssertTrue(sawCloexec, "KanbanStore must open its lock file with O_CLOEXEC")
        XCTAssertFalse(transformCalled)
        XCTAssertEqual(failedOps, [LOCK_EX], "LOCK_UN must not be called when LOCK_EX fails")
        XCTAssertFalse(FileManager.default.fileExists(atPath: boardURL.path))

        // 2. EINTR on LOCK_EX must be retried until lock acquisition succeeds, then unlocked cleanly.
        var retryOps: [Int32] = []
        var simulatedEINTR = false
        let retryingStore = KanbanStore(url: boardURL) { fd, op in
            retryOps.append(op)
            if op == LOCK_EX, !simulatedEINTR {
                simulatedEINTR = true
                errno = EINTR
                return -1
            }
            return flock(fd, op)
        }

        let result = try retryingStore.mutate { doc in
            doc.tickets.append(KanbanTicket(title: "Retried write", status: .todo))
        }
        XCTAssertEqual(result.document.tickets.map(\.title), ["Retried write"])
        XCTAssertEqual(retryOps, [LOCK_EX, LOCK_EX, LOCK_UN])
        XCTAssertTrue(FileManager.default.fileExists(atPath: boardURL.path))
    }

    func testKanbanAgentActivityStoreIsLockHeldUsesCLOEXECAndRetriesEINTR() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockURL = dir.appendingPathComponent("job.lock")

        // Missing file -> not held
        XCTAssertFalse(KanbanAgentActivityStore.isLockHeld(at: lockURL))

        // Existing unlocked file -> not held
        try Data().write(to: lockURL)
        XCTAssertFalse(KanbanAgentActivityStore.isLockHeld(at: lockURL))

        // Held by an exclusive flock -> true, then false after release
        let holderFD = open(lockURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(holderFD, 0)
        defer { if holderFD >= 0 { close(holderFD) } }
        XCTAssertEqual(flock(holderFD, LOCK_EX), 0)
        XCTAssertTrue(KanbanAgentActivityStore.isLockHeld(at: lockURL))
        XCTAssertEqual(flock(holderFD, LOCK_UN), 0)
        XCTAssertFalse(KanbanAgentActivityStore.isLockHeld(at: lockURL))

        // Verify O_CLOEXEC is set on the descriptor and EINTR is retried before returning unlocked
        var unlockedOps: [Int32] = []
        var sawCloexec = false
        var injectedEINTR = false
        let heldAfterRetry = KanbanAgentActivityStore.isLockHeld(at: lockURL) { fd, op in
            unlockedOps.append(op)
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0, (flags & FD_CLOEXEC) != 0 {
                sawCloexec = true
            }
            if op == (LOCK_SH | LOCK_NB), !injectedEINTR {
                injectedEINTR = true
                errno = EINTR
                return -1
            }
            return flock(fd, op)
        }
        XCTAssertTrue(sawCloexec, "isLockHeld(at:) must open lock files with O_CLOEXEC")
        XCTAssertFalse(heldAfterRetry)
        XCTAssertEqual(unlockedOps, [LOCK_SH | LOCK_NB, LOCK_SH | LOCK_NB, LOCK_UN])

        // Verify EINTR followed by EWOULDBLOCK reports held without calling LOCK_UN
        var blockedOps: [Int32] = []
        var injectedEINTRBlocked = false
        let heldWhenBlocked = KanbanAgentActivityStore.isLockHeld(at: lockURL) { _, op in
            blockedOps.append(op)
            if !injectedEINTRBlocked {
                injectedEINTRBlocked = true
                errno = EINTR
                return -1
            }
            errno = EWOULDBLOCK
            return -1
        }
        XCTAssertTrue(heldWhenBlocked)
        XCTAssertEqual(blockedOps, [LOCK_SH | LOCK_NB, LOCK_SH | LOCK_NB])

        // Verify non-EWOULDBLOCK error reports false without calling LOCK_UN
        var errorOps: [Int32] = []
        let heldOnError = KanbanAgentActivityStore.isLockHeld(at: lockURL) { _, op in
            errorOps.append(op)
            errno = EIO
            return -1
        }
        XCTAssertFalse(heldOnError)
        XCTAssertEqual(errorOps, [LOCK_SH | LOCK_NB])
    }

    @MainActor func testKanbanBoardScrollsAllTheWayRightToDone() throws {
        _ = NSApplication.shared

        let projB = KanbanProjectOption(id: UUID(), name: "ProjetB", path: "/Users/example/Projects/ProjetB")
        let mergeCard1 = KanbanTicket(
            title: "Persister les demandes de démo /contact en base avec suivi admin",
            status: .merge,
            projectID: projB.id,
            projectName: projB.name,
            projectPath: projB.path,
            progress: "Fusion en cours · PR #3",
            prURLs: [
                "https://github.com/agentdouble/formable/pull/3",
                "https://github.com/agentdouble/formable/pull/4",
            ],
            jobID: "job-merge-34"
        )
        let mergeCard2 = KanbanTicket(
            title: "Sélecteur d’avatar et gestion des documents sources dans le Studio",
            status: .merge,
            projectID: projB.id,
            projectName: projB.name,
            projectPath: projB.path,
            progress: "Fusion en file · PR #7",
            prURLs: [
                "https://github.com/agentdouble/formable/pull/7",
                "https://github.com/agentdouble/formable/pull/8",
                "https://github.com/agentdouble/formable/pull/9",
            ],
            jobID: "job-merge-78"
        )
        let doneCard = KanbanTicket(
            title: "Corriger le build CI et déployer sur dev",
            status: .done,
            projectID: projB.id,
            projectName: projB.name,
            projectPath: projB.path,
            progress: "Fusionnée",
            jobID: "job-done-1"
        )

        let kanban = KanbanController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = kanban
        defer { window.close() }

        kanban.update(tickets: [mergeCard1, mergeCard2, doneCard], projects: [projB])
        for status in KanbanStatus.allCases { kanban.openColumn(status) }
        window.setContentSize(NSSize(width: 920, height: 600))
        window.layoutIfNeeded()
        kanban.view.layoutSubtreeIfNeeded()

        // 1. Multi-PR cards must NOT inflate board width past the sum of its columns
        let docView = try XCTUnwrap(kanban.boardScroll.documentView)
        let clipView = kanban.boardScroll.contentView
        XCTAssertEqual(kanban.minimumBoardWidth(), 1206, accuracy: 1)
        XCTAssertEqual(docView.frame.width, 1206, accuracy: 1)
        XCTAssertEqual(docView.frame.origin, .zero)
        XCTAssertGreaterThan(docView.frame.width, clipView.bounds.width)

        // 2. Scroll all the way to the right edge -> clipView.bounds.origin.x moves AND stays put after layout!
        let maxScrollX = docView.frame.width - clipView.bounds.width
        clipView.scroll(to: NSPoint(x: maxScrollX, y: 0))
        kanban.boardScroll.reflectScrolledClipView(clipView)
        window.layoutIfNeeded()
        kanban.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(clipView.bounds.origin.x, maxScrollX, accuracy: 1)
        XCTAssertEqual(docView.frame.origin, .zero)
        let doneColumn = try XCTUnwrap(kanban.columnView(for: .done))
        let doneInScroll = kanban.boardScroll.convert(doneColumn.bounds, from: doneColumn)
        XCTAssertGreaterThanOrEqual(doneInScroll.minX, 0)
        XCTAssertLessThanOrEqual(doneInScroll.maxX, kanban.boardScroll.bounds.width + 1)
    }

    @MainActor
    func testBlockedCardResumeButtonPersistsResumeRequestedAndHidesForClarify() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.KanbanBlockedResumeTests.\(UUID())"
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

        let proj = try await controller.performControl("mimpli_project_create", arguments: ["name": "Formable"])
        let projID = try XCTUnwrap(proj["id"] as? String)
        controller.showKanban()

        let failedCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Journal d'audit bloqué",
            "status": "in_progress",
            "project_id": projID,
            "job_id": "job-failed-1",
            "needs_attention": true,
            "error": "sandbox-exec a quitté avec le code 1",
        ])
        let failedID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(failedCreated["id"] as? String)))

        let mergeBlockedCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "PR bloquée en fusion",
            "status": "merge",
            "project_id": projID,
            "job_id": "job-merge-1",
            "pr_url": "https://github.com/agentdouble/formable/pull/22",
            "progress": "Fusion bloquée",
            "needs_attention": true,
            "error": "Conflit sur server.go",
        ])
        let mergeBlockedID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(mergeBlockedCreated["id"] as? String)))

        let clarifyCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Question en attente",
            "status": "in_progress",
            "project_id": projID,
            "job_id": "job-clarify-1",
            "progress": "Question en attente",
            "needs_attention": true,
            "error": "Quel format d'export privilégier ?",
        ])
        let clarifyID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(clarifyCreated["id"] as? String)))

        // 1. A blocked card offers Reprendre instead of a pause
        let failedCard = try XCTUnwrap(controller.detail.kanban.cardViews(in: .inProgress).first(where: { $0.ticket.id == failedID }))
        let resume = try XCTUnwrap(failedCard.makeContextMenu().item(withTitle: "Reprendre") as? ActionMenuItem)
        XCTAssertEqual(failedCard.signView.sign, .waiting)
        XCTAssertNil(failedCard.makeContextMenu().item(withTitle: "Mettre en pause"))
        XCTAssertTrue((failedCard.accessibilityCustomActions() ?? []).contains { $0.name == "Reprendre" })

        // 2. A pending question is answered, not resumed
        let clarifyCard = try XCTUnwrap(controller.detail.kanban.cardViews(in: .inProgress).first(where: { $0.ticket.id == clarifyID }))
        XCTAssertNil(clarifyCard.makeContextMenu().item(withTitle: "Reprendre"))

        // 3. Resuming persists resume_requested=true, clears attention/error, sets Reprise…
        resume.run()
        let savedAfterFailedResume = try kanbanStore.load().document
        let resumedFailed = try XCTUnwrap(savedAfterFailedResume.tickets.first(where: { $0.id == failedID }))
        XCTAssertTrue(resumedFailed.resumeRequested)
        XCTAssertFalse(resumedFailed.needsAttention)
        XCTAssertNil(resumedFailed.error)
        XCTAssertFalse(resumedFailed.paused)
        XCTAssertEqual(resumedFailed.status, .inProgress)
        XCTAssertEqual(resumedFailed.progress, "Reprise…")

        let refreshedFailedCard = try XCTUnwrap(controller.detail.kanban.cardViews(in: .inProgress).first(where: { $0.ticket.id == failedID }))
        XCTAssertNotNil(refreshedFailedCard.makeContextMenu().item(withTitle: "Mettre en pause"))

        // 4. The panel resumes a blocked merge too, setting "Reprise fusion…"
        let mergeCard = try XCTUnwrap(controller.detail.kanban.cardViews(in: .merge).first(where: { $0.ticket.id == mergeBlockedID }))
        controller.detail.kanban.openTicket(mergeCard.ticket)
        let panel = try XCTUnwrap(controller.detail.kanban.panel)
        XCTAssertEqual(panel.pauseButton.title, "Reprendre")
        panel.pauseButton.performClick(nil)
        let savedMerge = try XCTUnwrap(try kanbanStore.load().document.tickets.first(where: { $0.id == mergeBlockedID }))
        XCTAssertTrue(savedMerge.resumeRequested)
        XCTAssertFalse(savedMerge.needsAttention)
        XCTAssertNil(savedMerge.error)
        XCTAssertEqual(savedMerge.status, .merge)
        XCTAssertEqual(savedMerge.progress, "Reprise fusion…")
    }

    // MARK: - KanbanAgentActivityView polling, visibility, coalescing & async raw toggle tests

    private final class MockActivityVisibilityWindow: NSWindow {
        var simulatedOcclusionState: NSWindow.OcclusionState
        var simulatedMiniaturized: Bool

        override var occlusionState: NSWindow.OcclusionState {
            simulatedOcclusionState
        }

        override var isMiniaturized: Bool {
            simulatedMiniaturized
        }

        init(
            occlusionState: NSWindow.OcclusionState = .visible,
            isMiniaturized: Bool = false
        ) {
            self.simulatedOcclusionState = occlusionState
            self.simulatedMiniaturized = isMiniaturized
            super.init(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            isReleasedWhenClosed = false
        }
    }

    @MainActor
    private func waitUntilMain(timeout: TimeInterval = 2.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeTestActivitySnapshot(
        jobID: String = "job-test",
        isControllerLive: Bool,
        hasLiveAgent: Bool,
        fingerprint: String,
        sourceID: String = "worker-1"
    ) -> KanbanTaskActivitySnapshot {
        let source = KanbanActivitySource(
            id: sourceID,
            title: "Worker · api",
            subtitle: hasLiveAgent ? "En cours" : "Terminé",
            kind: .agent,
            fileURL: nil,
            messageURL: nil,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            isLive: hasLiveAgent
        )
        return KanbanTaskActivitySnapshot(
            jobID: jobID,
            state: isControllerLive ? "running" : "done",
            attempt: 1,
            isControllerLive: isControllerLive,
            feedback: nil,
            planTasks: [],
            planCriteria: [],
            timeline: [],
            unblockRuns: [],
            sources: [source],
            fingerprint: fingerprint
        )
    }

    @MainActor func testKanbanAgentActivityVisibilitySuspendsResumesAndRefreshesOnForeground() {
        _ = NSApplication.shared

        let lock = NSLock()
        var loadCount = 0
        let window = MockActivityVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        let view = KanbanAgentActivityView(
            jobID: "job-vis",
            loadSnapshot: { [self] jobID, _ in
                lock.lock()
                loadCount += 1
                let count = loadCount
                lock.unlock()
                return makeTestActivitySnapshot(
                    jobID: jobID,
                    isControllerLive: true,
                    hasLiveAgent: true,
                    fingerprint: "fp-\(count)"
                )
            },
            loadSourceContent: { _, snap in
                KanbanParsedLog(
                    model: "test-model",
                    statusBadge: "En cours",
                    isFinished: false,
                    markdown: "Body \(snap.fingerprint)",
                    rawText: "Raw \(snap.fingerprint)"
                )
            }
        )
        defer {
            view.stopPolling()
            view.removeFromSuperview()
            window.close()
        }

        window.contentView?.addSubview(view)
        view.startPolling()

        XCTAssertTrue(waitUntilMain {
            lock.lock(); defer { lock.unlock() }
            return loadCount == 1
        })
        XCTAssertTrue(view.isPollingActive)

        // Occlude window -> timer suspends
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(view.isPollingActive)

        // Duplicate occlusion and miniaturize/deminiaturize while still occluded -> no refresh, stays suspended
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(view.isPollingActive)
        lock.lock()
        XCTAssertEqual(loadCount, 1)
        lock.unlock()

        // Return to foreground -> immediate refresh + timer resumes
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(view.isPollingActive)
        XCTAssertTrue(waitUntilMain {
            lock.lock(); defer { lock.unlock() }
            return loadCount == 2
        })

        // Duplicate visible notification while already visible -> no redundant refresh
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        lock.lock()
        XCTAssertEqual(loadCount, 2)
        lock.unlock()

        // Miniaturize -> timer suspends; Deminiaturize -> immediate refresh + timer resumes
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(view.isPollingActive)

        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertTrue(view.isPollingActive)
        XCTAssertTrue(waitUntilMain {
            lock.lock(); defer { lock.unlock() }
            return loadCount == 3
        })

        // Hidden view does not poll and does not refresh on foreground return
        view.isHidden = true
        XCTAssertFalse(view.isPollingActive)
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(view.isPollingActive)
        lock.lock()
        XCTAssertEqual(loadCount, 3)
        lock.unlock()

        // Unhide -> resumes polling and refreshes
        view.isHidden = false
        XCTAssertTrue(view.isPollingActive)
        XCTAssertTrue(waitUntilMain {
            lock.lock(); defer { lock.unlock() }
            return loadCount == 4
        })

        // Detach from window -> suspends timer and ignores subsequent window notifications
        view.removeFromSuperview()
        XCTAssertFalse(view.isPollingActive)
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(view.isPollingActive)
        lock.lock()
        XCTAssertEqual(loadCount, 4)
        lock.unlock()
    }

    @MainActor func testKanbanAgentActivityStopsPollingWhenIdleAndResumesWhenLive() {
        _ = NSApplication.shared

        let lock = NSLock()
        var isLive = false
        var version = 0
        let window = MockActivityVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        let view = KanbanAgentActivityView(
            jobID: "job-idle",
            loadSnapshot: { [self] jobID, _ in
                lock.lock()
                version += 1
                let live = isLive
                let v = version
                lock.unlock()
                return makeTestActivitySnapshot(
                    jobID: jobID,
                    isControllerLive: live,
                    hasLiveAgent: live,
                    fingerprint: "idle-\(live)-\(v)"
                )
            },
            loadSourceContent: { _, snap in
                KanbanParsedLog(
                    model: "test-model",
                    statusBadge: snap.isControllerLive ? "En cours" : "Terminé",
                    isFinished: !snap.isControllerLive,
                    markdown: "Snap \(snap.fingerprint)",
                    rawText: "Raw \(snap.fingerprint)"
                )
            }
        )
        defer {
            view.stopPolling()
            view.removeFromSuperview()
            window.close()
        }

        window.contentView?.addSubview(view)
        view.startPolling()

        // Initial snapshot is idle -> timer stops once snapshot loads
        XCTAssertTrue(waitUntilMain { view.snapshot != nil && !view.isPollingActive })
        XCTAssertFalse(view.isPollingActive)
        XCTAssertEqual(view.snapshot?.isControllerLive, false)
        XCTAssertEqual(view.snapshot?.hasLiveAgent, false)

        // Window goes background then returns while job becomes live -> foreground refresh resumes polling
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        lock.lock()
        isLive = true
        lock.unlock()
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)

        XCTAssertTrue(waitUntilMain { view.snapshot?.isControllerLive == true && view.isPollingActive })
        XCTAssertTrue(view.isPollingActive)

        // Job finishes again -> polling stops on next refresh
        lock.lock()
        isLive = false
        lock.unlock()
        view.reloadAsync()
        XCTAssertTrue(waitUntilMain { view.snapshot?.isControllerLive == false && !view.isPollingActive })
        XCTAssertFalse(view.isPollingActive)
    }

    @MainActor func testKanbanAgentActivityCoalescesConcurrentLoadsAndNeverStallsOnUnchangedFingerprint() {
        _ = NSApplication.shared

        let lock = NSLock()
        let firstLoadEntered = DispatchSemaphore(value: 0)
        let allowFirstLoadToFinish = DispatchSemaphore(value: 0)
        let unchangedLoadEntered = DispatchSemaphore(value: 0)
        let allowUnchangedLoadToFinish = DispatchSemaphore(value: 0)

        var activeLoads = 0
        var maxConcurrentLoads = 0
        var totalLoads = 0
        var calledOnMainThread = false
        var fingerprints = ["fp-1", "fp-2", "fp-2", "fp-3", "fp-4"]

        let view = KanbanAgentActivityView(
            jobID: "job-coalesce",
            loadSnapshot: { [self] jobID, _ in
                if Thread.isMainThread {
                    lock.lock()
                    calledOnMainThread = true
                    lock.unlock()
                }
                lock.lock()
                totalLoads += 1
                let callIndex = totalLoads
                activeLoads += 1
                maxConcurrentLoads = max(maxConcurrentLoads, activeLoads)
                let fp = fingerprints.isEmpty ? "fp-last" : fingerprints.removeFirst()
                lock.unlock()

                if callIndex == 1 {
                    firstLoadEntered.signal()
                    allowFirstLoadToFinish.wait()
                } else if callIndex == 3 {
                    unchangedLoadEntered.signal()
                    allowUnchangedLoadToFinish.wait()
                }

                lock.lock()
                activeLoads -= 1
                lock.unlock()

                return makeTestActivitySnapshot(
                    jobID: jobID,
                    isControllerLive: true,
                    hasLiveAgent: true,
                    fingerprint: fp
                )
            },
            loadSourceContent: { _, snap in
                KanbanParsedLog(
                    model: "m",
                    statusBadge: "En cours",
                    isFinished: false,
                    markdown: "Content \(snap.fingerprint)",
                    rawText: "Raw \(snap.fingerprint)"
                )
            }
        )

        // 1. Overlapping reloadAsync calls while load #1 is in flight coalesce into a single follow-up load (#2)
        view.reloadAsync()
        XCTAssertEqual(firstLoadEntered.wait(timeout: .now() + 2.0), .success)

        view.reloadAsync()
        view.reloadAsync()
        view.reloadAsync()

        allowFirstLoadToFinish.signal()

        XCTAssertTrue(waitUntilMain { view.snapshot?.fingerprint == "fp-2" })
        // Give any spurious extra loads a chance to run if coalescing were broken
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        lock.lock()
        XCTAssertEqual(totalLoads, 2, "4 overlapping reloadAsync calls should coalesce into 2 sequential loads")
        XCTAssertEqual(maxConcurrentLoads, 1, "Snapshot loads must never overlap concurrently")
        XCTAssertFalse(calledOnMainThread)
        lock.unlock()

        // 2. Unchanged-fingerprint early path ("fp-2" again on call #3) must still clear isLoading and flush pendingReload (#4 -> "fp-3")
        view.reloadAsync()
        XCTAssertEqual(unchangedLoadEntered.wait(timeout: .now() + 2.0), .success)
        view.reloadAsync() // queues pendingReload while unchanged load #3 is in flight
        allowUnchangedLoadToFinish.signal()

        XCTAssertTrue(waitUntilMain { view.snapshot?.fingerprint == "fp-3" })
        XCTAssertTrue(view.markdownView.string.contains("Content fp-3"))

        // 3. Subsequent load (#5 -> "fp-4") is not stalled
        view.reloadAsync()
        XCTAssertTrue(waitUntilMain { view.snapshot?.fingerprint == "fp-4" })
        XCTAssertTrue(view.markdownView.string.contains("Content fp-4"))
    }

    @MainActor func testKanbanAgentActivityToggleRawModeLoadsOffMainThread() {
        _ = NSApplication.shared

        let lock = NSLock()
        var contentLoadThreads: [Bool] = []

        let view = KanbanAgentActivityView(
            jobID: "job-raw",
            loadSnapshot: { [self] jobID, _ in
                makeTestActivitySnapshot(
                    jobID: jobID,
                    isControllerLive: false,
                    hasLiveAgent: false,
                    fingerprint: "fp-raw-1"
                )
            },
            loadSourceContent: { _, _ in
                lock.lock()
                contentLoadThreads.append(Thread.isMainThread)
                lock.unlock()
                return KanbanParsedLog(
                    model: "raw-model",
                    statusBadge: "Terminé",
                    isFinished: true,
                    markdown: "Formatted markdown payload",
                    rawText: "{\"event\":\"raw-line-payload\"}"
                )
            }
        )

        // Populate initial snapshot synchronously, then reset recorded threads
        view.reloadSynchronously()
        XCTAssertTrue(view.markdownView.string.contains("Formatted markdown payload"))
        lock.lock()
        contentLoadThreads.removeAll()
        lock.unlock()

        // Toggle to raw mode -> must load on background ioQueue, not main thread
        view.toggleRawMode()
        XCTAssertTrue(view.isRawMode)
        XCTAssertTrue(waitUntilMain {
            view.rawTextView.string.contains("raw-line-payload")
        })
        lock.lock()
        XCTAssertEqual(contentLoadThreads, [false], "toggleRawMode must load source content off the main thread")
        lock.unlock()

        // Toggle back to readable mode -> also off the main thread
        view.toggleRawMode()
        XCTAssertFalse(view.isRawMode)
        XCTAssertTrue(waitUntilMain {
            lock.lock(); defer { lock.unlock() }
            return contentLoadThreads.count == 2
        })
        XCTAssertTrue(view.markdownView.string.contains("Formatted markdown payload"))
        lock.lock()
        XCTAssertEqual(contentLoadThreads, [false, false])
        lock.unlock()
    }

    // MARK: - Project card colors

    @MainActor func testProjectCardColorsResolveDeterministicallyPersistOverridesAndLabelCards() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Collision-free automatic colors for up to palette size projects, deterministic across calls.
        let sampleProjects = (0..<KanbanProjectColor.allCases.count).map { index in
            KanbanProjectOption(id: UUID(), name: "proj-\(index)", path: "/tmp/proj-\(index)")
        }
        let resolverA = KanbanProjectPaletteResolver(projects: sampleProjects)
        let resolverB = KanbanProjectPaletteResolver(projects: sampleProjects.reversed())
        let assignedColors = Set(sampleProjects.map { resolverA.color(for: $0) })
        XCTAssertEqual(assignedColors.count, KanbanProjectColor.allCases.count)
        for project in sampleProjects {
            XCTAssertEqual(resolverA.color(for: project), resolverB.color(for: project))
        }

        // 2. Lenient JSON decoding ignores invalid colors and omits empty project_colors on encode.
        let rawJSON = """
        {
          "version": 1,
          "tickets": [],
          "project_colors": {
            "/tmp/alpha": "emerald",
            "/tmp/invalid": "neon_rainbow"
          }
        }
        """
        let decoded = try JSONDecoder().decode(KanbanBoardDocument.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.projectColors.count, 1)
        XCTAssertEqual(decoded.projectColors[KanbanTicket.standardizedPath("/tmp/alpha")], .emerald)

        let emptyEncoded = String(decoding: try JSONEncoder().encode(KanbanBoardDocument()), as: UTF8.self)
        XCTAssertFalse(emptyEncoded.contains("project_colors"))

        // 3. Full controller + card styling + context menu customization persistence.
        let suite = "Mimpli.KanbanColors.\(UUID())"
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

        let alpha = try await controller.performControl("mimpli_project_create", arguments: ["name": "Alpha"])
        let beta = try await controller.performControl("mimpli_project_create", arguments: ["name": "Beta"])
        let alphaID = try XCTUnwrap(alpha["id"] as? String)
        let betaID = try XCTUnwrap(beta["id"] as? String)
        let alphaPath = try XCTUnwrap(alpha["path"] as? String)

        _ = try await controller.performControl("mimpli_view", arguments: ["view": "kanban"])

        let alphaTicket = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Alpha task",
            "status": "todo",
            "project_id": alphaID,
        ])
        let betaTicket = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Beta task",
            "status": "todo",
            "project_id": betaID,
        ])
        let unlinkedTicket = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "No project task",
            "status": "todo",
        ])

        let alphaTicketID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(alphaTicket["id"] as? String)))
        let betaTicketID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(betaTicket["id"] as? String)))
        let unlinkedTicketID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(unlinkedTicket["id"] as? String)))

        let todoCards = controller.detail.kanban.cardViews(in: .todo)
        let kanban = controller.detail.kanban
        XCTAssertEqual(todoCards.first { $0.ticket.id == alphaTicketID }?.projectLabel?.stringValue, "Alpha")
        XCTAssertEqual(todoCards.first { $0.ticket.id == betaTicketID }?.projectLabel?.stringValue, "Beta")
        XCTAssertNil(try XCTUnwrap(todoCards.first { $0.ticket.id == unlinkedTicketID }).projectLabel)
        let projectID = try XCTUnwrap(UUID(uuidString: alphaID))
        let alphaKey = KanbanProjectPaletteResolver.projectKey(forPath: alphaPath)

        // The project's own menu in the sidebar sets its color, for every card at once.
        let colorSubmenu = try XCTUnwrap(kanban.makeProjectMenu(for: projectID)?.item(withTitle: "Couleur du projet")?.submenu)
        XCTAssertEqual(colorSubmenu.item(withTitle: "Automatique")?.state, .on)
        let roseItem = try XCTUnwrap(colorSubmenu.item(withTitle: KanbanProjectColor.rose.displayName))
        let action = try XCTUnwrap(roseItem.action)
        _ = (roseItem.target as AnyObject?)?.perform(action, with: roseItem)

        let persisted = try kanbanStore.load().document
        XCTAssertEqual(persisted.projectColors[KanbanTicket.standardizedPath(alphaPath)], .rose)
        XCTAssertEqual(kanban.colorResolver.color(forKey: alphaKey), .rose)

        // Resetting back to Automatique clears the override cleanly.
        let updatedColorSubmenu = try XCTUnwrap(kanban.makeProjectMenu(for: projectID)?.item(withTitle: "Couleur du projet")?.submenu)
        XCTAssertEqual(updatedColorSubmenu.item(withTitle: KanbanProjectColor.rose.displayName)?.state, .on)
        let autoItem = try XCTUnwrap(updatedColorSubmenu.item(withTitle: "Automatique"))
        let autoAction = try XCTUnwrap(autoItem.action)
        _ = (autoItem.target as AnyObject?)?.perform(autoAction, with: autoItem)

        let afterReset = try kanbanStore.load().document
        XCTAssertTrue(afterReset.projectColors.isEmpty)
    }

    func testBoardDocumentPreservesUnknownTopLevelAutoMergeAndRemoteTildePaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rawJSON = """
        {
          "version": 1,
          "auto_merge": {"all": false, "projects": ["mimpli"]},
          "pause": {"all": false, "projects": [{"name": "remote", "path": "~/Projets/mimpli"}]},
          "tickets": []
        }
        """
        let url = root.appendingPathComponent("kanban.json")
        try Data(rawJSON.utf8).write(to: url)

        let store = KanbanStore(url: url)
        _ = try store.mutate { doc in
            doc.tickets.append(KanbanTicket(title: "Keep auto_merge", status: .todo))
        }
        let persistedData = try Data(contentsOf: url)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: persistedData) as? [String: Any])
        let autoMerge = try XCTUnwrap(obj["auto_merge"] as? [String: Any])
        XCTAssertEqual(autoMerge["projects"] as? [String], ["mimpli"])
        let reloaded = try store.load().document
        XCTAssertEqual(reloaded.effectivePause.projects.first?.path, "~/Projets/mimpli")

        // Remote tilde paths must NOT expand against the local Mac's $HOME.
        XCTAssertEqual(KanbanTicket.standardizedPath("~/Projets/mimpli/", isRemote: true), "~/Projets/mimpli")
        XCTAssertNotEqual(KanbanTicket.standardizedPath("~/Projets/mimpli/", isRemote: true), KanbanTicket.standardizedPath("~/Projets/mimpli/", isRemote: false))
    }

    @MainActor
    func testCompactButtonGrowsWithItsTitle() {
        _ = NSApplication.shared
        // Compact WorkspaceButton with symbol must expand width when status title grows.
        let button = WorkspaceButton(symbol: "arrow.triangle.2.circlepath", help: "Sync")
        let iconOnlyWidth = button.fittingSize.width
        button.title = "Synchro…"
        XCTAssertGreaterThan(button.fittingSize.width, iconOnlyWidth + 20)
    }

    @MainActor
    func testPanelPreservesConcurrentFieldsErrorAndFeedbackStatus() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let project = KanbanProjectOption(id: UUID(), name: "mimpli", path: "/tmp/mimpli")
        let initial = KanbanTicket(
            title: "Original title",
            description: "Original body",
            status: .review,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path,
            progress: "PR ready",
            prURL: "https://github.com/agentdouble/termia/pull/10",
            branch: "sf-task/1/orig",
            jobID: "job-1",
            needsAttention: false,
            error: "Non-urgent diagnostic",
            reviewFeedback: "Old feedback"
        )

        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))
        try kanbanStore.save(KanbanBoardDocument(tickets: [initial]))
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: TermiaSettings(), store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // Edit the task while SF concurrently updates status/progress/branch on disk.
        let panel = KanbanTicketPanel(ticket: initial, projects: [project], resolvedProjectID: project.id)
        panel.beginEditing()

        // Concurrent SF update on disk before user saves title edit.
        _ = try kanbanStore.mutate { doc in
            doc.tickets[0].status = .inProgress
            doc.tickets[0].progress = "Worker · verifying"
            doc.tickets[0].branch = "sf-task/1/updated"
        }

        var draft: KanbanTicketDraft?
        panel.onSubmit = { draft = $0 }
        panel.requestView.string = "Updated title\nOriginal body"
        panel.saveEditing()

        let submitted = try XCTUnwrap(draft)
        XCTAssertEqual(submitted.error, "Non-urgent diagnostic")
        XCTAssertNil(submitted.reviewFeedback)
        XCTAssertEqual(submitted.changedFields, [])

        controller.updateKanbanTicket(id: initial.id, draft: submitted)
        let saved = try XCTUnwrap(kanbanStore.load().document.tickets.first)
        XCTAssertEqual(saved.title, "Updated title")
        // Concurrent SF status/progress/branch survived untouched!
        XCTAssertEqual(saved.status, .inProgress)
        XCTAssertEqual(saved.progress, "Worker · verifying")
        XCTAssertEqual(saved.branch, "sf-task/1/updated")
        XCTAssertEqual(saved.error, "Non-urgent diagnostic")

        // Replying to a finished task never restarts its agent, even with a leftover error.
        var finished = initial
        finished.status = .done
        let donePanel = KanbanTicketPanel(ticket: finished, projects: [project])
        var feedbackDraft: KanbanTicketDraft?
        donePanel.onSubmit = { feedbackDraft = $0 }
        donePanel.replyView.string = "Looks good, closing."
        donePanel.sendReply()
        XCTAssertEqual(feedbackDraft?.status, .done)
        XCTAssertNil(feedbackDraft?.reviewFeedback)
        XCTAssertEqual(feedbackDraft?.changedFields, [])
    }
}
