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

    @MainActor func testSingleFieldTicketSheetSubmissionAndAccessibility() throws {
        _ = NSApplication.shared
        let project = KanbanProjectOption(id: UUID(), name: "mimpli", path: "/tmp/mimpli")
        let sheet = KanbanTicketSheet(existing: nil, projects: [project], defaultStatus: .inProgress, defaultProjectID: project.id)
        _ = sheet.view

        // Only the single request text view is shown in create mode (no separate editable title NSTextField).
        func editableTextFields(in view: NSView) -> [NSTextField] {
            var found: [NSTextField] = []
            if let field = view as? NSTextField, field.isEditable { found.append(field) }
            for child in view.subviews { found.append(contentsOf: editableTextFields(in: child)) }
            return found
        }
        XCTAssertTrue(editableTextFields(in: sheet.view).isEmpty)
        XCTAssertEqual(sheet.requestView.accessibilityLabel(), "Task")
        XCTAssertEqual(sheet.requestView.accessibilityIdentifier(), "kanban.sheet.request")
        XCTAssertFalse(sheet.submitButton.isEnabled)

        // Status SegmentedPill exposes accessible radio buttons and supports arrow key selection.
        let inProgressIndex = try XCTUnwrap(KanbanStatus.allCases.firstIndex(of: .inProgress))
        XCTAssertFalse(sheet.statusPicker.isAccessibilityElement())
        XCTAssertEqual(sheet.statusPicker.accessibilityRole(), .radioGroup)
        XCTAssertEqual(sheet.statusPicker.buttons.count, KanbanStatus.allCases.count)
        XCTAssertEqual(sheet.statusPicker.buttons[inProgressIndex].accessibilityRole(), .radioButton)
        XCTAssertEqual(sheet.statusPicker.buttons[inProgressIndex].accessibilityValue() as? Int, 1)
        XCTAssertEqual(sheet.statusPicker.buttons[0].accessibilityValue() as? Int, 0)

        var submitted: KanbanTicketDraft?
        sheet.onSubmit = { submitted = $0 }
        sheet.requestView.string = "Improve Kanban accessibility\nSupport keyboard navigation"
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.requestView))
        XCTAssertTrue(sheet.submitButton.isEnabled)
        sheet.submitAction()

        let draft = try XCTUnwrap(submitted)
        XCTAssertEqual(draft.request, "Improve Kanban accessibility\nSupport keyboard navigation")
        XCTAssertEqual(draft.status, .inProgress)
        XCTAssertEqual(draft.projectID, project.id)

        // Editing an existing ticket with legacy title + description combines both into the single request field.
        let legacy = KanbanTicket(title: "Legacy title", description: "Legacy details", status: .review, projectID: project.id, projectName: project.name, projectPath: project.path)
        let editSheet = KanbanTicketSheet(existing: legacy, projects: [project], defaultStatus: legacy.status, defaultProjectID: project.id)
        _ = editSheet.view
        XCTAssertEqual(editSheet.requestView.string, "Legacy title\nLegacy details")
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

        var openedStatuses: [KanbanStatus] = []
        kanban.presentEditorSheetOverride = { _, status in openedStatuses.append(status) }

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

        // Double-click empty area of the Review column -> opens New Task sheet with .review status.
        let reviewBody = try XCTUnwrap(kanban.columnBodyView(for: .review))
        let reviewPoint = reviewBody.convert(NSPoint(x: reviewBody.bounds.midX, y: reviewBody.bounds.midY), to: nil)
        try doubleClick(at: reviewPoint, on: reviewBody)
        XCTAssertEqual(openedStatuses, [.review])

        // Double-click empty area below cards in Todo column -> opens New Task sheet with .todo status.
        let todoBody = try XCTUnwrap(kanban.columnBodyView(for: .todo))
        let card = try XCTUnwrap(kanban.cardViews(in: .todo).first)
        XCTAssertGreaterThan(todoBody.bounds.height, card.bounds.height + 100)
        let todoEmptyPoint = todoBody.convert(NSPoint(x: todoBody.bounds.midX, y: todoBody.bounds.maxY - 12), to: nil)
        try doubleClick(at: todoEmptyPoint, on: todoBody)
        XCTAssertEqual(openedStatuses, [.review, .todo])

        // Double-click directly on an existing card must NOT open a new task sheet via column double-click.
        let cardPoint = card.convert(NSPoint(x: card.bounds.midX, y: card.bounds.midY), to: nil)
        try doubleClick(at: cardPoint, on: todoBody)
        XCTAssertEqual(openedStatuses, [.review, .todo])

        // Double-click on a column header (outside any button) also opens New Task for that column.
        let doneColumn = try XCTUnwrap(kanban.columnView(for: .done))
        let doneHeaderPoint = doneColumn.convert(NSPoint(x: doneColumn.bounds.midX, y: doneColumn.bounds.maxY - 18), to: nil)
        try doubleClick(at: doneHeaderPoint, on: doneColumn)
        XCTAssertEqual(openedStatuses, [.review, .todo, .done])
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
        XCTAssertEqual(todoColumn.accessibilityLabel(), "Todo, 2 tasks")
        XCTAssertTrue((todoColumn.accessibilityCustomActions() ?? []).contains { $0.name == "New Task in Todo" })

        let todoCards = controller.detail.kanban.cardViews(in: .todo)
        XCTAssertEqual(todoCards.count, 2)
        let firstCard = todoCards[0]
        XCTAssertTrue(firstCard.acceptsFirstResponder)
        XCTAssertTrue(firstCard.canBecomeKeyView)
        XCTAssertEqual(firstCard.accessibilityRole(), .button)
        XCTAssertEqual(firstCard.accessibilityRoleDescription(), "Kanban task")
        XCTAssertEqual(firstCard.accessibilityLabel(), "First task")
        let summary = try XCTUnwrap(firstCard.accessibilityValue() as? String)
        XCTAssertTrue(summary.contains("Needs attention: Confirm label"))
        XCTAssertTrue(summary.contains("PR #42"))
        let actionNames = (firstCard.accessibilityCustomActions() ?? []).map(\.name)
        XCTAssertTrue(actionNames.contains("Edit Task"))
        XCTAssertTrue(actionNames.contains("Move to In Progress"))
        XCTAssertTrue(actionNames.contains("Move Down"))
        XCTAssertTrue(actionNames.contains("Open PR #42"))
        XCTAssertTrue(actionNames.contains("Delete Task"))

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

        // Pressing 'n' on a focused card opens New Task for that card's column.
        var openedNewStatus: KanbanStatus?
        let currentCard = try XCTUnwrap(window.firstResponder as? KanbanCardView)
        controller.detail.kanban.presentEditorSheetOverride = { _, status in
            openedNewStatus = status
        }
        currentCard.keyDown(with: try keyEvent(45, chars: "n"))
        XCTAssertEqual(openedNewStatus, .inProgress)

        // accessibilityPerformPress opens edit sheet for the card.
        var openedEdit = false
        controller.detail.kanban.presentEditorSheetOverride = { sheet, _ in
            openedEdit = sheet.requestView.string == "Second task"
        }
        XCTAssertTrue(currentCard.accessibilityPerformPress())
        XCTAssertTrue(openedEdit)
    }

    @MainActor func testReviewAndAttentionFeedbackSheetAndControlAPI() async throws {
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

        let reviewSheet = KanbanTicketSheet(existing: reviewTicket, projects: [project], defaultStatus: .review, defaultProjectID: project.id)
        _ = reviewSheet.view
        XCTAssertNotNil(reviewSheet.feedbackView.superview)
        XCTAssertEqual(reviewSheet.feedbackView.accessibilityIdentifier(), "kanban.sheet.feedback")
        XCTAssertEqual(reviewSheet.feedbackView.placeholder, "Request changes…")
        XCTAssertNil(reviewSheet.agentMessageView.superview)
        XCTAssertFalse(reviewSheet.sendFeedbackButton.isEnabled)

        var submitted: KanbanTicketDraft?
        reviewSheet.onSubmit = { submitted = $0 }
        reviewSheet.feedbackView.string = "Align button to the right"
        reviewSheet.textDidChange(Notification(name: NSText.didChangeNotification, object: reviewSheet.feedbackView))
        XCTAssertTrue(reviewSheet.sendFeedbackButton.isEnabled)
        reviewSheet.sendFeedbackAction()

        let draft = try XCTUnwrap(submitted)
        XCTAssertEqual(draft.request, "Add export button\nCSV export in toolbar")
        XCTAssertEqual(draft.status, .inProgress)
        XCTAssertEqual(draft.progress, "Revision requested…")
        XCTAssertEqual(draft.reviewFeedback, "Align button to the right")
        XCTAssertFalse(draft.needsAttention)
        XCTAssertNil(draft.error)

        // Saving without typing feedback keeps .review and does not set reviewFeedback
        let emptySheet = KanbanTicketSheet(existing: reviewTicket, projects: [project], defaultStatus: .review, defaultProjectID: project.id)
        _ = emptySheet.view
        var savedOnly: KanbanTicketDraft?
        emptySheet.onSubmit = { savedOnly = $0 }
        emptySheet.submitAction()
        XCTAssertEqual(savedOnly?.status, .review)
        XCTAssertNil(savedOnly?.reviewFeedback)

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

        // Card exposes an explicit Reply button & accessibility action for attention tickets
        let clarifyCard = KanbanCardView(ticket: clarifyTicket, showProject: true)
        XCTAssertNotNil(clarifyCard.replyButton)
        XCTAssertEqual(clarifyCard.replyButton?.accessibilityLabel(), "Reply to agent")
        var repliedFromCard = false
        clarifyCard.onReply = { ticket in repliedFromCard = (ticket.id == clarifyTicket.id) }
        clarifyCard.replyButton?.performClick(nil)
        XCTAssertTrue(repliedFromCard)
        XCTAssertTrue((clarifyCard.accessibilityCustomActions() ?? []).contains { $0.name == "Reply to Agent" })

        let replySheet = KanbanTicketSheet(existing: clarifyTicket, projects: [project], defaultStatus: .inProgress, defaultProjectID: project.id)
        _ = replySheet.view
        XCTAssertNotNil(replySheet.agentMessageView.superview)
        XCTAssertEqual(replySheet.agentMessageView.string, longQuestion)
        XCTAssertFalse(replySheet.agentMessageView.isEditable)
        XCTAssertTrue(replySheet.agentMessageView.isSelectable)
        XCTAssertNotNil(replySheet.feedbackView.superview)
        XCTAssertEqual(replySheet.feedbackView.placeholder, "Reply to agent…")

        // Saving attention ticket without replying preserves the agent message
        var unchangedDraft: KanbanTicketDraft?
        replySheet.onSubmit = { unchangedDraft = $0 }
        replySheet.submitAction()
        XCTAssertEqual(unchangedDraft?.error, longQuestion)
        XCTAssertEqual(unchangedDraft?.needsAttention, true)
        XCTAssertNil(unchangedDraft?.reviewFeedback)

        // Pressing Return in feedbackView sends multiline reply and clears attention
        var replyDraft: KanbanTicketDraft?
        replySheet.onSubmit = { replyDraft = $0 }
        replySheet.feedbackView.string = "Désactiver uniquement le vérificateur\nPar projet via sfactory init"
        replySheet.textDidChange(Notification(name: NSText.didChangeNotification, object: replySheet.feedbackView))
        replySheet.feedbackView.insertNewline(nil)
        XCTAssertEqual(replyDraft?.reviewFeedback, "Désactiver uniquement le vérificateur\nPar projet via sfactory init")
        XCTAssertEqual(replyDraft?.progress, "Reply sent…")
        XCTAssertEqual(replyDraft?.status, .inProgress)
        XCTAssertFalse(replyDraft?.needsAttention ?? true)
        XCTAssertNil(replyDraft?.error)

        // 3. Every existing ticket (including Idées agent and non-SF cards) supports replying directly
        let plainReview = KanbanTicket(title: "Manual review", status: .review)
        XCTAssertFalse(plainReview.canSendFeedback)
        let plainCard = KanbanCardView(ticket: plainReview, showProject: true)
        XCTAssertNotNil(plainCard.replyButton)
        XCTAssertEqual(plainCard.replyButton?.title, "Reply")
        let plainSheet = KanbanTicketSheet(existing: plainReview, projects: [project], defaultStatus: .review, defaultProjectID: project.id)
        _ = plainSheet.view
        XCTAssertNotNil(plainSheet.feedbackView.superview)
        XCTAssertEqual(plainSheet.feedbackView.placeholder, "Reply…")
        XCTAssertNil(plainSheet.agentMessageView.superview)
        XCTAssertNil(plainSheet.repliesView.superview)

        // Create mode (existing == nil) stays single-field without reply section
        let newSheet = KanbanTicketSheet(existing: nil, projects: [project], defaultStatus: .todo, defaultProjectID: project.id)
        _ = newSheet.view
        XCTAssertNil(newSheet.feedbackView.superview)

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

        // 2. Card displays Reply button with reply count + preview tooltip
        let ideaCardWithReplies = KanbanCardView(ticket: decodedIdea, showProject: true)
        XCTAssertEqual(ideaCardWithReplies.replyButton?.title, "Reply · 2")
        XCTAssertTrue((ideaCardWithReplies.accessibilityValue() as? String)?.contains("2 replies") == true)
        XCTAssertTrue((ideaCardWithReplies.accessibilityCustomActions() ?? []).contains { $0.name == "Reply" })

        // 3. Sheet on an Idées agent card shows existing replies, "Reply before launching…" placeholder, and keeps status .ideas on Send
        let freshIdea = KanbanTicket(
            title: "Ajouter cache Redis",
            description: "Mettre en cache les sessions",
            status: .ideas,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path
        )
        let ideaSheet = KanbanTicketSheet(
            existing: freshIdea,
            projects: [project],
            defaultStatus: .ideas,
            defaultProjectID: project.id,
            focusReply: true
        )
        _ = ideaSheet.view
        XCTAssertTrue(ideaSheet.focusReply)
        XCTAssertEqual(ideaSheet.feedbackView.placeholder, "Reply before launching…")
        XCTAssertNil(ideaSheet.repliesView.superview)

        var ideaDraft: KanbanTicketDraft?
        ideaSheet.onSubmit = { ideaDraft = $0 }
        ideaSheet.feedbackView.string = "Prévoir un fallback mémoire en dev"
        ideaSheet.textDidChange(Notification(name: NSText.didChangeNotification, object: ideaSheet.feedbackView))
        ideaSheet.sendFeedbackAction()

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

        // Second reply via sheet preserves first reply and displays thread in repliesView
        let secondSheet = KanbanTicketSheet(
            existing: afterFirstReply,
            projects: [project],
            defaultStatus: .ideas,
            defaultProjectID: project.id
        )
        _ = secondSheet.view
        XCTAssertNotNil(secondSheet.repliesView.superview)
        XCTAssertTrue(secondSheet.repliesView.string.contains("Commencer par les endpoints auth"))
        secondSheet.onSubmit = { controller.updateKanbanTicket(id: ideaID, draft: $0) }
        secondSheet.feedbackView.string = "Ajouter un test d'intégration"
        secondSheet.textDidChange(Notification(name: NSText.didChangeNotification, object: secondSheet.feedbackView))
        secondSheet.sendFeedbackAction()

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
        XCTAssertTrue(kanban.isRejectedColumnCollapsed)
        let rejectedCol = try XCTUnwrap(kanban.columnView(for: .rejected))
        XCTAssertEqual(rejectedCol.frame.width, 42, accuracy: 1)
        XCTAssertTrue(rejectedCol.accessibilityLabel()?.contains("collapsed") == true)

        // Expand Idées refusées column -> full column width
        kanban.setRejectedColumnCollapsed(false)
        window.layoutIfNeeded()
        XCTAssertFalse(kanban.isRejectedColumnCollapsed)
        XCTAssertGreaterThanOrEqual(rejectedCol.frame.width, 185)
        XCTAssertEqual(rejectedCol.accessibilityLabel(), "Idées refusées, 1 task")

        // Collapse again
        kanban.setRejectedColumnCollapsed(true)
        window.layoutIfNeeded()
        XCTAssertEqual(rejectedCol.frame.width, 42, accuracy: 1)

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
}
