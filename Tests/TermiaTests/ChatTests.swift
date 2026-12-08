import AppKit
import XCTest
import MimpliControlCore
@testable import Termia

private final class FakeChatTurnHandle: ChatAgentTurnHandle {
    var cancelled = false
    func cancel() { cancelled = true }
}

private final class FakeChatAgentClient: ChatAgentRunning {
    var requests: [AgyChatTurnRequest] = []
    var responses: [Result<AgyChatTurnResult, Error>] = []
    var streamedChunks: [[AgyChatStreamUpdate]] = []

    func runTurn(
        _ request: AgyChatTurnRequest,
        onUpdate: @escaping @Sendable (AgyChatStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (AgyChatTurnOutcome) -> Void
    ) -> ChatAgentTurnHandle {
        let index = requests.count
        requests.append(request)
        let handle = FakeChatTurnHandle()
        let updates = index < streamedChunks.count ? streamedChunks[index] : []
        let response = index < responses.count
            ? responses[index]
            : .success(AgyChatTurnResult(conversationID: "conv-default", responseText: "OK"))

        DispatchQueue.global(qos: .userInitiated).async {
            for update in updates {
                if handle.cancelled {
                    onComplete(.cancelled)
                    return
                }
                onUpdate(update)
            }
            if handle.cancelled {
                onComplete(.cancelled)
                return
            }
            switch response {
            case .success(let value):
                onComplete(.success(value))
            case .failure(let error):
                onComplete(.failure(error.localizedDescription))
            }
        }
        return handle
    }
}

final class ChatTests: XCTestCase {
    func testProjectResolverFiltersInProgressSpaceAndFallsBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marcelinaDir = root.appendingPathComponent("marcelina")
        let termiaDir = root.appendingPathComponent("termia")
        let archivedDir = root.appendingPathComponent("archived-app")
        let waitingDir = root.appendingPathComponent("waiting-app")
        for dir in [marcelinaDir, termiaDir, archivedDir, waitingDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let enCours = try WorkspaceSpace(name: "En cours")
        let enAttente = try WorkspaceSpace(name: "En attente")
        let p1 = WorkspaceProject(path: marcelinaDir.path, spaceID: enCours.id)
        let p2 = WorkspaceProject(path: termiaDir.path, spaceID: enCours.id)
        let pArchived = WorkspaceProject(path: archivedDir.path, spaceID: enCours.id)
        pArchived.archivedAt = Date()
        let pWaiting = WorkspaceProject(path: waitingDir.path, spaceID: enAttente.id)

        var doc = WorkspaceDocument()
        doc.spaces = [enCours, enAttente]
        doc.projects = [p1, p2, pArchived, pWaiting]

        let resolvedLocal = ChatProjectResolver.resolve(
            document: doc,
            target: .local,
            kanbanOptions: [p1, p2, pWaiting].map { KanbanProjectOption(id: $0.id, name: $0.name, path: $0.path) }
        )
        XCTAssertEqual(resolvedLocal.map(\.name), ["marcelina", "termia"])
        XCTAssertTrue(resolvedLocal.allSatisfy(\.isInProgressSpace))
        XCTAssertEqual(resolvedLocal.first?.localPath, KanbanTicket.standardizedPath(marcelinaDir.path))

        // Remote machine without its own "En cours" space exposes its kanban options and links matching local checkouts.
        let remoteConn = SSHConnection(name: "radis", host: "radis")
        let remoteMarcelina = KanbanProjectOption(id: UUID(), name: "marcelina", path: "/Users/radis/Projets/marcelina")
        let remoteFormable = KanbanProjectOption(id: UUID(), name: "formable", path: "/Users/radis/Projets/formable")
        let resolvedRemote = ChatProjectResolver.resolve(
            document: doc,
            target: .remote(remoteConn),
            kanbanOptions: [remoteMarcelina, remoteFormable]
        )
        XCTAssertEqual(resolvedRemote.map(\.name), ["marcelina", "formable"])
        XCTAssertEqual(resolvedRemote.first?.path, "/Users/radis/Projets/marcelina")
        XCTAssertEqual(resolvedRemote.first?.localPath, KanbanTicket.standardizedPath(marcelinaDir.path))
        XCTAssertNil(resolvedRemote.last?.localPath)

        // When no "En cours" space exists locally, fall back to all active local projects.
        var noSpaceDoc = WorkspaceDocument()
        noSpaceDoc.projects = [pWaiting]
        let fallback = ChatProjectResolver.resolve(
            document: noSpaceDoc,
            target: .local,
            kanbanOptions: [KanbanProjectOption(id: pWaiting.id, name: pWaiting.name, path: pWaiting.path)]
        )
        XCTAssertEqual(fallback.map(\.name), ["waiting-app"])
        XCTAssertEqual(fallback.first?.isInProgressSpace, false)
    }

    func testKanbanActionParserExtractsSingleAndMultipleBlocks() {
        let markdown = """
        Parfait, je crée deux tâches dans le Kanban.

        ```kanban-todo
        [
          {
            "project": "marcelina",
            "title": "Ajouter le filtre de stock",
            "description": "- Filtrer par catégorie\\n- Conserver le tri actif",
            "status": "todo"
          },
          {
            "title": "Vérifier les tests E2E",
            "description": "Couvrir le parcours complet",
            "status": "ideas"
          }
        ]
        ```

        Dis-moi si tu veux ajuster les priorités.
        """

        let parsed = ChatKanbanActionParser.parse(markdown)
        XCTAssertEqual(parsed.actions.count, 2)
        XCTAssertEqual(parsed.actions[0].title, "Ajouter le filtre de stock")
        XCTAssertEqual(parsed.actions[0].projectHint, "marcelina")
        XCTAssertEqual(parsed.actions[0].status, .todo)
        XCTAssertEqual(parsed.actions[1].title, "Vérifier les tests E2E")
        XCTAssertNil(parsed.actions[1].projectHint)
        XCTAssertEqual(parsed.actions[1].status, .ideas)
        XCTAssertFalse(parsed.displayMarkdown.contains("kanban-todo"))
        XCTAssertTrue(parsed.displayMarkdown.contains("Parfait, je crée deux tâches"))
        XCTAssertTrue(parsed.displayMarkdown.contains("Dis-moi si tu veux ajuster"))

        // Streaming preview hides an incomplete kanban-todo block cleanly.
        let streaming = "Je prépare tes tâches.\n\n```kanban-todo\n{\"title\": \"En cours"
        let preview = ChatController.streamingPreview(from: streaming)
        XCTAssertEqual(preview.visibleMarkdown, "Je prépare tes tâches.")
        XCTAssertTrue(preview.isCreatingTickets)
    }

    func testAgyStreamEventParsingAndArguments() {
        let initLine = Data(#"{"event":"init","conversation_id":"abc-123","init":{"cwd":"/tmp"}}"#.utf8)
        XCTAssertEqual(AgyStreamEvent.parse(line: initLine), .initialized(conversationID: "abc-123"))

        let deltaLine = Data(#"{"event":"step_update","step_update":{"conversation_id":"abc-123","step_type":"agent_response","state":"ACTIVE","text_delta":"Bonjour "}}"#.utf8)
        XCTAssertEqual(AgyStreamEvent.parse(line: deltaLine), .textDelta("Bonjour ", conversationID: "abc-123"))

        let toolStart = Data(#"{"event":"step_update","step_update":{"conversation_id":"abc-123","step_type":"tool","state":"ACTIVE","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"/tmp/Package.swift"}}}}"#.utf8)
        XCTAssertEqual(AgyStreamEvent.parse(line: toolStart), .toolActivity("Lecture de Package.swift…", conversationID: "abc-123"))

        let toolDone = Data(#"{"event":"step_update","step_update":{"conversation_id":"abc-123","step_type":"tool","state":"DONE","tool_name":"read_file"}}"#.utf8)
        XCTAssertEqual(AgyStreamEvent.parse(line: toolDone), .toolActivity(nil, conversationID: "abc-123"))

        let resultLine = Data(#"{"event":"result","result":{"conversation_id":"abc-123","status":"SUCCESS","response":"Fait."}}"#.utf8)
        XCTAssertEqual(
            AgyStreamEvent.parse(line: resultLine),
            .result(conversationID: "abc-123", status: "SUCCESS", response: "Fait.", error: nil)
        )

        let args = AgyChatClient.buildArguments(for: AgyChatTurnRequest(
            prompt: "Salut",
            conversationID: "conv-42",
            workingDirectory: URL(fileURLWithPath: "/tmp/projA"),
            additionalDirectories: ["/tmp/projA", "/tmp/projB", "/tmp/projB"]
        ))
        XCTAssertTrue(args.contains("--output-format"))
        XCTAssertTrue(args.contains("stream-json"))
        XCTAssertTrue(args.contains("--conversation"))
        XCTAssertTrue(args.contains("conv-42"))
        XCTAssertEqual(args.filter { $0 == "--add-dir" }.count, 1)
        XCTAssertEqual(args.suffix(2), ["-p", "Salut"])
    }

    @MainActor func testWorkspaceChatTabCreatesKanbanTodosAndPersistsSingleConversation() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.ChatTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))

        // Pre-seed two spaces ("En cours" and "En attente") with projects.
        let enCoursDir = root.appendingPathComponent("marcelina")
        let waitingDir = root.appendingPathComponent("old-project")
        try FileManager.default.createDirectory(at: enCoursDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: waitingDir, withIntermediateDirectories: true)

        let enCoursSpace = try WorkspaceSpace(name: "En cours")
        let waitingSpace = try WorkspaceSpace(name: "En attente")
        let marcelina = WorkspaceProject(path: enCoursDir.path, spaceID: enCoursSpace.id)
        let waiting = WorkspaceProject(path: waitingDir.path, spaceID: waitingSpace.id)
        var initialDoc = WorkspaceDocument()
        initialDoc.spaces = [enCoursSpace, waitingSpace]
        initialDoc.projects = [marcelina, waiting]
        try workspaceStore.save(initialDoc)

        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // Control API accepts "chat" view.
        try ControlTools.validate("mimpli_view", arguments: ["view": "chat"])
        _ = try await controller.performControl("mimpli_view", arguments: ["view": "chat"])
        XCTAssertEqual(controller.activeTab, .chat)
        XCTAssertTrue(controller.rail.chatButton.isActive)

        let chat = controller.detail.chat
        XCTAssertEqual(chat.projects.map(\.name), ["marcelina"])

        // Select the project in the input bar so the user doesn't need to mention it.
        chat.selectProject(id: marcelina.id)
        XCTAssertEqual(chat.selectedProject?.id, marcelina.id)

        let fakeClient = FakeChatAgentClient()
        fakeClient.streamedChunks = [
            [
                .conversationID("agy-thread-1"),
                .textDelta("C’est noté, j’ajoute la tâche dans le Kanban."),
            ],
            [
                .textDelta("Voici un second ticket."),
            ],
        ]
        fakeClient.responses = [
            .success(AgyChatTurnResult(
                conversationID: "agy-thread-1",
                responseText: """
                C’est noté, j’ajoute la tâche dans le Kanban.

                ```kanban-todo
                {
                  "title": "Refaire le header mobile",
                  "description": "Aligner le menu burger sur iOS."
                }
                ```
                """
            )),
            .success(AgyChatTurnResult(
                conversationID: "agy-thread-1",
                responseText: "Voici un second ticket."
            )),
        ]
        chat.agentClient = fakeClient

        // Turn 1: creates a Kanban TODO ticket linked automatically to `marcelina`.
        chat.sendMessage("Refais le header mobile")
        let turn1Done = expectation(description: "Turn 1 completes and creates Kanban ticket")
        let poll1 = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { timer in
            if !chat.isRunning && controller.kanbanDocument.tickets.count == 1 {
                timer.invalidate()
                turn1Done.fulfill()
            }
        }
        await fulfillment(of: [turn1Done], timeout: 3.0)
        poll1.invalidate()

        XCTAssertEqual(fakeClient.requests.count, 1)
        XCTAssertNil(fakeClient.requests[0].conversationID)
        XCTAssertTrue(fakeClient.requests[0].prompt.contains("marcelina"))
        XCTAssertEqual(chat.document.conversationID, "agy-thread-1")

        let ticket = try XCTUnwrap(controller.kanbanDocument.tickets.first)
        XCTAssertEqual(ticket.title, "Refaire le header mobile")
        XCTAssertEqual(ticket.description, "Aligner le menu burger sur iOS.")
        XCTAssertEqual(ticket.status, .todo)
        XCTAssertEqual(ticket.projectID, marcelina.id)
        XCTAssertEqual(ticket.projectName, "marcelina")

        let assistantMsg = try XCTUnwrap(chat.document.messages.last)
        XCTAssertEqual(assistantMsg.createdTickets.count, 1)
        XCTAssertEqual(assistantMsg.createdTickets.first?.id, ticket.id)
        XCTAssertFalse(assistantMsg.text.contains("kanban-todo"))

        // Turn 2: reuses the single `agy-thread-1` conversation ID!
        chat.sendMessage("Et vérifie aussi le footer")
        let turn2Done = expectation(description: "Turn 2 reuses conversation ID")
        let poll2 = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { timer in
            if !chat.isRunning && chat.document.messages.count == 4 {
                timer.invalidate()
                turn2Done.fulfill()
            }
        }
        await fulfillment(of: [turn2Done], timeout: 3.0)
        poll2.invalidate()

        XCTAssertEqual(fakeClient.requests.count, 2)
        XCTAssertEqual(fakeClient.requests[1].conversationID, "agy-thread-1")

        // Persistence round-trip via ChatStore.
        let reloaded = try ChatStore(url: ChatStore.defaultURL(for: workspaceStore)).load()
        XCTAssertEqual(reloaded.conversationID, "agy-thread-1")
        XCTAssertEqual(reloaded.selectedProjectID, marcelina.id)
        XCTAssertEqual(reloaded.messages.count, 4)
        XCTAssertEqual(reloaded.messages[1].createdTickets.first?.id, ticket.id)

        // Reset clears conversation state cleanly.
        chat.resetConversation()
        XCTAssertNil(chat.document.conversationID)
        XCTAssertTrue(chat.document.messages.isEmpty)
    }

    @MainActor func testChatInputViewHasVisibleWidthAndLaidOutGlyphsInWindow() throws {
        _ = NSApplication.shared
        let chat = ChatController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = chat
        window.setContentSize(NSSize(width: 900, height: 640))
        window.layoutIfNeeded()
        chat.view.layoutSubtreeIfNeeded()

        chat.inputView.string = "Ajoute une tâche dans Kanban"
        chat.inputView.didChangeText()
        window.layoutIfNeeded()
        chat.view.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(chat.inputView.frame.width, 600)
        XCTAssertGreaterThanOrEqual(chat.inputView.frame.height, 34)
        let container = try XCTUnwrap(chat.inputView.textContainer)
        let layoutManager = try XCTUnwrap(chat.inputView.layoutManager)
        XCTAssertGreaterThan(container.containerSize.width, 600)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        XCTAssertGreaterThan(used.width, 50)
        XCTAssertGreaterThan(used.height, 10)
    }

    @MainActor func testSlashProjectPickerMatchesFiltersAppliesAndStripsLeadingPrefix() throws {
        _ = NSApplication.shared
        let pMarcelina = ChatProjectContext(
            id: UUID(),
            name: "marcelina",
            path: "/tmp/marcelina",
            localPath: nil,
            spaceName: "En cours",
            isInProgressSpace: true
        )
        let pTermia = ChatProjectContext(
            id: UUID(),
            name: "termia",
            path: "/tmp/termia",
            localPath: nil,
            spaceName: "En cours",
            isInProgressSpace: true
        )
        let projects = [pMarcelina, pTermia]

        // Token detection: triggers at start or after whitespace, never inside paths or URLs.
        XCTAssertEqual(
            ChatSlashProjectMatcher.activeToken(in: "/", cursorUTF16: 1),
            ChatSlashProjectMatcher.ActiveToken(range: NSRange(location: 0, length: 1), query: "")
        )
        XCTAssertEqual(
            ChatSlashProjectMatcher.activeToken(in: "ajoute /mar", cursorUTF16: 11),
            ChatSlashProjectMatcher.ActiveToken(range: NSRange(location: 7, length: 4), query: "mar")
        )
        XCTAssertNil(ChatSlashProjectMatcher.activeToken(in: "Sources/Termia", cursorUTF16: 14))
        XCTAssertNil(ChatSlashProjectMatcher.activeToken(in: "https://example.com", cursorUTF16: 19))
        XCTAssertNil(ChatSlashProjectMatcher.activeToken(in: "/foo/bar", cursorUTF16: 8))

        // Filtering ranks prefix matches cleanly.
        let filtered = ChatSlashProjectMatcher.options(for: "mar", projects: projects, allInProgress: true)
        XCTAssertEqual(filtered.map(\.projectID), [pMarcelina.id])
        let autoFiltered = ChatSlashProjectMatcher.options(for: "au", projects: projects, allInProgress: true)
        XCTAssertEqual(autoFiltered.map(\.projectID), [nil])

        // Leading `/project message` extraction works for direct sends too.
        let extracted = ChatSlashProjectMatcher.extractLeadingProjectPrefix(from: "/marcelina Refais le menu", projects: projects)
        XCTAssertTrue(extracted.matched)
        XCTAssertEqual(extracted.project?.id, pMarcelina.id)
        XCTAssertEqual(extracted.remainingText, "Refais le menu")

        let extractedAuto = ChatSlashProjectMatcher.extractLeadingProjectPrefix(from: "/auto Fais le point", projects: projects)
        XCTAssertTrue(extractedAuto.matched)
        XCTAssertNil(extractedAuto.project)
        XCTAssertEqual(extractedAuto.remainingText, "Fais le point")

        // Live ChatController integration: typing `/ter` opens slashMenu; accepting selects `termia` & strips `/ter`.
        let chat = ChatController()
        _ = chat.view
        chat.updateContext(projects: projects, tickets: [], projectColors: [:])

        chat.inputView.string = "Corrige le bug /ter"
        chat.inputView.setSelectedRange(NSRange(location: (chat.inputView.string as NSString).length, length: 0))
        chat.inputView.didChangeText()

        XCTAssertFalse(chat.slashMenu.isHidden)
        XCTAssertEqual(chat.slashMenu.options.map(\.projectID), [pTermia.id])

        let chosen = try XCTUnwrap(chat.slashMenu.highlightedOption)
        chat.applySlashOption(chosen)
        XCTAssertTrue(chat.slashMenu.isHidden)
        XCTAssertEqual(chat.selectedProject?.id, pTermia.id)
        XCTAssertEqual(chat.inputView.string, "Corrige le bug ")
    }
}
