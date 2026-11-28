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
        XCTAssertFalse(sheet.statusPicker.isAccessibilityElement())
        XCTAssertEqual(sheet.statusPicker.accessibilityRole(), .radioGroup)
        XCTAssertEqual(sheet.statusPicker.buttons.count, KanbanStatus.allCases.count)
        XCTAssertEqual(sheet.statusPicker.buttons[1].accessibilityRole(), .radioButton)
        XCTAssertEqual(sheet.statusPicker.buttons[1].accessibilityValue() as? Int, 1)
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

        // 3. Regular Todo or non-SF Review ticket hides feedback field and card Reply button
        let plainReview = KanbanTicket(title: "Manual review", status: .review)
        XCTAssertFalse(plainReview.canSendFeedback)
        let plainCard = KanbanCardView(ticket: plainReview, showProject: true)
        XCTAssertNil(plainCard.replyButton)
        let plainSheet = KanbanTicketSheet(existing: plainReview, projects: [project], defaultStatus: .review, defaultProjectID: project.id)
        _ = plainSheet.view
        XCTAssertNil(plainSheet.feedbackView.superview)
        XCTAssertNil(plainSheet.agentMessageView.superview)

        // 4. JSON round-trip & Control API support review_feedback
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

    @MainActor func testTodoColumnNewTaskSheetSingleInputAndRoundTrip() throws {
        _ = NSApplication.shared

        func editableTextInputs(in view: NSView) -> [NSView] {
            var found: [NSView] = []
            if let field = view as? NSTextField, field.isEditable {
                found.append(field)
            } else if let textView = view as? NSTextView, textView.isEditable {
                found.append(textView)
            }
            for child in view.subviews {
                found.append(contentsOf: editableTextInputs(in: child))
            }
            return found
        }

        func findButton(in view: NSView, identifier: String) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityIdentifier() == identifier {
                return button
            }
            for child in view.subviews {
                if let match = findButton(in: child, identifier: identifier) {
                    return match
                }
            }
            return nil
        }

        func assertSingleTaskInput(on sheet: KanbanTicketSheet) {
            let sheetView = sheet.view
            XCTAssertEqual(sheetView.accessibilityRole(), .sheet)
            XCTAssertEqual(sheetView.accessibilityLabel(), "New Task")

            let inputs = editableTextInputs(in: sheetView)
            XCTAssertEqual(inputs.count, 1)
            XCTAssertTrue(inputs.first === sheet.requestView)
            XCTAssertEqual(inputs.first?.accessibilityLabel(), "Task")

            XCTAssertEqual(sheet.requestView.string, "")
            XCTAssertFalse(sheet.submitButton.isEnabled)

            sheet.requestView.string = "   \n\t \n  "
            sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.requestView))
            XCTAssertFalse(sheet.submitButton.isEnabled)
        }

        // 1. Host a KanbanController in an NSWindow with representative Todo and Review tickets.
        let boardWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        boardWindow.isReleasedWhenClosed = false
        defer { boardWindow.close() }

        let kanban = KanbanController()
        boardWindow.contentViewController = kanban
        _ = kanban.view
        boardWindow.setContentSize(NSSize(width: 1040, height: 640))

        let sampleProject = KanbanProjectOption(id: UUID(), name: "mimpli", path: "/tmp/mimpli")
        kanban.update(
            tickets: [
                KanbanTicket(
                    title: "Audit Todo sheet",
                    description: "Verify single input",
                    status: .todo,
                    projectID: sampleProject.id,
                    projectName: sampleProject.name,
                    projectPath: sampleProject.path
                ),
                KanbanTicket(
                    title: "Review PR #18",
                    status: .review,
                    projectID: sampleProject.id,
                    projectName: sampleProject.name,
                    projectPath: sampleProject.path,
                    progress: "PR #18",
                    prURL: "https://github.com/agentdouble/termia/pull/18"
                ),
            ],
            projects: [sampleProject]
        )
        boardWindow.layoutIfNeeded()

        var openedSheets: [(sheet: KanbanTicketSheet, status: KanbanStatus)] = []
        kanban.presentEditorSheetOverride = { sheet, status in
            openedSheets.append((sheet, status))
        }

        let todoColumn = try XCTUnwrap(kanban.columnView(for: .todo))
        let newTaskAction = try XCTUnwrap(
            (todoColumn.accessibilityCustomActions() ?? []).first { $0.name == "New Task in Todo" }
        )
        let actionHandler = try XCTUnwrap(newTaskAction.handler)
        XCTAssertTrue(actionHandler())
        XCTAssertEqual(openedSheets.count, 1)
        XCTAssertEqual(openedSheets[0].status, .todo)
        assertSingleTaskInput(on: openedSheets[0].sheet)

        let todoAddButton = try XCTUnwrap(findButton(in: todoColumn, identifier: "kanban.column.todo.add"))
        XCTAssertTrue(todoAddButton.isEnabled)
        XCTAssertFalse(todoAddButton.isHidden)
        todoAddButton.performClick(nil)
        XCTAssertEqual(openedSheets.count, 2)
        XCTAssertEqual(openedSheets[1].status, .todo)
        assertSingleTaskInput(on: openedSheets[1].sheet)

        // 2. Submit a two-line request through a WorkspaceController with temp stores and verify card, edit sheet, and kanban.json.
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

        let workspaceWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        workspaceWindow.isReleasedWhenClosed = false
        workspaceWindow.contentViewController = controller
        _ = controller.view
        controller.loadProjects()
        controller.showKanban()
        workspaceWindow.layoutIfNeeded()
        defer { controller.stopAll(); workspaceWindow.close() }

        var createSheet: KanbanTicketSheet?
        controller.detail.kanban.presentEditorSheetOverride = { sheet, status in
            XCTAssertEqual(status, .todo)
            createSheet = sheet
        }
        let workspaceTodoColumn = try XCTUnwrap(controller.detail.kanban.columnView(for: .todo))
        let workspaceNewTaskAction = try XCTUnwrap(
            (workspaceTodoColumn.accessibilityCustomActions() ?? []).first { $0.name == "New Task in Todo" }
        )
        let workspaceActionHandler = try XCTUnwrap(workspaceNewTaskAction.handler)
        XCTAssertTrue(workspaceActionHandler())

        let activeCreateSheet = try XCTUnwrap(createSheet)
        assertSingleTaskInput(on: activeCreateSheet)
        // Submitting whitespace-only text must not create any ticket.
        activeCreateSheet.submitAction()
        XCTAssertTrue(controller.kanbanDocument.tickets.isEmpty)

        let expectedRequest = "Ship single Todo input\nPreserve multiline task details"
        activeCreateSheet.requestView.string = "  Ship single Todo input  \n  Preserve multiline task details  \n"
        activeCreateSheet.textDidChange(Notification(name: NSText.didChangeNotification, object: activeCreateSheet.requestView))
        XCTAssertTrue(activeCreateSheet.submitButton.isEnabled)
        activeCreateSheet.submitAction()

        let todoCards = controller.detail.kanban.cardViews(in: .todo)
        XCTAssertEqual(todoCards.count, 1)
        let createdCard = todoCards[0]
        XCTAssertEqual(createdCard.accessibilityLabel(), expectedRequest)

        var reopenedSheet: KanbanTicketSheet?
        controller.detail.kanban.presentEditorSheetOverride = { sheet, status in
            XCTAssertEqual(status, .todo)
            reopenedSheet = sheet
        }
        XCTAssertTrue(createdCard.accessibilityPerformPress())
        let activeEditSheet = try XCTUnwrap(reopenedSheet)
        _ = activeEditSheet.view
        XCTAssertEqual(activeEditSheet.requestView.string, expectedRequest)

        let reloaded = try kanbanStore.load().document
        XCTAssertEqual(reloaded.tickets.count, 1)
        XCTAssertEqual(reloaded.tickets[0].status, .todo)
        XCTAssertEqual(reloaded.tickets[0].title, "Ship single Todo input")
        XCTAssertEqual(reloaded.tickets[0].description, "Preserve multiline task details")
        XCTAssertEqual(reloaded.tickets[0].requestText, expectedRequest)
    }

    @MainActor func testControlAPISingleRequestCreateUpdateValidationAndLegacyCompatibility() async throws {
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

        func expectControlFailure(_ tool: String, arguments: [String: Any], file: StaticString = #filePath, line: UInt = #line) async {
            do {
                _ = try await controller.performControl(tool, arguments: arguments)
                XCTFail("Expected ControlFailure for \(tool) with \(arguments)", file: file, line: line)
            } catch is ControlFailure {
                // expected
            } catch {
                XCTFail("Expected ControlFailure, got \(error)", file: file, line: line)
            }
        }

        // Invalid create payloads fail cleanly without adding any ticket in memory or on disk.
        await expectControlFailure("mimpli_kanban_create", arguments: [:])
        await expectControlFailure("mimpli_kanban_create", arguments: ["request": ""])
        await expectControlFailure("mimpli_kanban_create", arguments: ["request": "  \n\t  "])
        await expectControlFailure("mimpli_kanban_create", arguments: ["title": "  \n  "])
        await expectControlFailure("mimpli_kanban_create", arguments: ["description": "Details without title"])
        await expectControlFailure("mimpli_kanban_create", arguments: ["request": "Task text", "title": "Legacy title"])
        await expectControlFailure("mimpli_kanban_create", arguments: ["request": "Task text", "description": "Legacy details"])
        XCTAssertTrue(controller.kanbanDocument.tickets.isEmpty)
        XCTAssertTrue(try kanbanStore.load().document.tickets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kanbanStore.url.path))

        // Create with only `request` adds a Todo ticket with trimmed full text.
        let expectedCreatedText = "Single request headline\nSecond line details"
        let created = try await controller.performControl("mimpli_kanban_create", arguments: [
            "request": "  Single request headline  \n  Second line details  \n",
        ])
        let ticketID = try XCTUnwrap(created["id"] as? String)
        let createdTicket = try XCTUnwrap(created["ticket"] as? [String: Any])
        XCTAssertEqual(createdTicket["status"] as? String, "todo")
        XCTAssertEqual(createdTicket["request"] as? String, expectedCreatedText)
        XCTAssertEqual(createdTicket["title"] as? String, "Single request headline")
        XCTAssertEqual(createdTicket["description"] as? String, "Second line details")

        XCTAssertEqual(controller.kanbanDocument.tickets.count, 1)
        XCTAssertEqual(controller.kanbanDocument.tickets[0].requestText, expectedCreatedText)
        let savedAfterCreate = try kanbanStore.load().document
        XCTAssertEqual(savedAfterCreate.tickets.count, 1)
        XCTAssertEqual(savedAfterCreate.tickets[0].status, .todo)
        XCTAssertEqual(savedAfterCreate.tickets[0].requestText, expectedCreatedText)

        // Update with `request` replaces both title and description.
        let updatedMultiline = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": ticketID,
            "request": "  Updated headline  \n  Updated body line  ",
        ])
        let updatedMultilineTicket = try XCTUnwrap(updatedMultiline["ticket"] as? [String: Any])
        XCTAssertEqual(updatedMultilineTicket["request"] as? String, "Updated headline\nUpdated body line")
        XCTAssertEqual(try kanbanStore.load().document.tickets.first?.requestText, "Updated headline\nUpdated body line")

        let updatedSingleLine = try await controller.performControl("mimpli_kanban_update", arguments: [
            "id": ticketID,
            "request": "  Headline only replacement  ",
        ])
        let updatedSingleLineTicket = try XCTUnwrap(updatedSingleLine["ticket"] as? [String: Any])
        XCTAssertEqual(updatedSingleLineTicket["request"] as? String, "Headline only replacement")
        XCTAssertEqual(updatedSingleLineTicket["title"] as? String, "Headline only replacement")
        XCTAssertEqual(updatedSingleLineTicket["description"] as? String, "")
        XCTAssertEqual(try kanbanStore.load().document.tickets.first?.requestText, "Headline only replacement")

        // Blank or ambiguous update `request` is rejected and leaves saved text unchanged.
        await expectControlFailure("mimpli_kanban_update", arguments: ["id": ticketID, "request": ""])
        await expectControlFailure("mimpli_kanban_update", arguments: ["id": ticketID, "request": "   \n\t  "])
        await expectControlFailure("mimpli_kanban_update", arguments: ["id": ticketID, "request": "New text", "title": "Conflict"])
        await expectControlFailure("mimpli_kanban_update", arguments: ["id": ticketID, "request": "New text", "description": "Conflict"])
        XCTAssertEqual(controller.kanbanDocument.tickets.first?.requestText, "Headline only replacement")
        XCTAssertEqual(try kanbanStore.load().document.tickets.first?.requestText, "Headline only replacement")

        // Legacy title + description create and kanban_list both expose `request`.
        let legacyCreated = try await controller.performControl("mimpli_kanban_create", arguments: [
            "title": "Legacy headline",
            "description": "Legacy details",
        ])
        let legacyID = try XCTUnwrap(legacyCreated["id"] as? String)
        let legacyTicket = try XCTUnwrap(legacyCreated["ticket"] as? [String: Any])
        XCTAssertEqual(legacyTicket["request"] as? String, "Legacy headline\nLegacy details")
        XCTAssertEqual(legacyTicket["title"] as? String, "Legacy headline")
        XCTAssertEqual(legacyTicket["description"] as? String, "Legacy details")

        let listed = try await controller.performControl("mimpli_kanban_list", arguments: [:])
        let listedTickets = try XCTUnwrap(listed["tickets"] as? [[String: Any]])
        XCTAssertEqual(listedTickets.count, 2)
        let listedUpdated = try XCTUnwrap(listedTickets.first { ($0["id"] as? String) == ticketID })
        let listedLegacy = try XCTUnwrap(listedTickets.first { ($0["id"] as? String) == legacyID })
        XCTAssertEqual(listedUpdated["request"] as? String, "Headline only replacement")
        XCTAssertEqual(listedLegacy["request"] as? String, "Legacy headline\nLegacy details")
    }
}
