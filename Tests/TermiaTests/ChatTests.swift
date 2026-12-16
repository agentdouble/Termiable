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
        XCTAssertTrue(resolvedLocal.allSatisfy(\.isOpenSpace))
        XCTAssertEqual(resolvedLocal.first?.localPath, KanbanTicket.standardizedPath(marcelinaDir.path))

        // Opening "En attente" to chat includes both spaces and their projects.
        enAttente.chatEnabled = true
        let expandedScope = ChatProjectResolver.resolveScope(
            document: doc,
            target: .local,
            kanbanOptions: [p1, p2, pWaiting].map { KanbanProjectOption(id: $0.id, name: $0.name, path: $0.path) }
        )
        XCTAssertEqual(expandedScope.spaces.map(\.name), ["En cours", "En attente"])
        XCTAssertEqual(expandedScope.projects.map(\.name), ["marcelina", "termia", "waiting-app"])

        // Explicitly closing all spaces on a machine respects the user's choice.
        enCours.chatEnabled = false
        enAttente.chatEnabled = false
        let closedScope = ChatProjectResolver.resolveScope(
            document: doc,
            target: .local,
            kanbanOptions: [p1, p2, pWaiting].map { KanbanProjectOption(id: $0.id, name: $0.name, path: $0.path) }
        )
        XCTAssertTrue(closedScope.usesOpenSpaces)
        XCTAssertTrue(closedScope.spaces.isEmpty)
        XCTAssertTrue(closedScope.projects.isEmpty)

        // Restore default for remote cross-checkout test.
        enCours.chatEnabled = nil
        enAttente.chatEnabled = nil

        // Remote machine without its own open spaces exposes its kanban options and links matching local checkouts.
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

        // When no space has been opened or configured locally, fall back to all active local projects.
        var noSpaceDoc = WorkspaceDocument()
        noSpaceDoc.projects = [pWaiting]
        let fallback = ChatProjectResolver.resolve(
            document: noSpaceDoc,
            target: .local,
            kanbanOptions: [KanbanProjectOption(id: pWaiting.id, name: pWaiting.name, path: pWaiting.path)]
        )
        XCTAssertEqual(fallback.map(\.name), ["waiting-app"])
        XCTAssertEqual(fallback.first?.isOpenSpace, false)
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
        let spaceID = UUID()
        let spaceEnCours = ChatSpaceContext(id: spaceID, name: "En cours", projectCount: 2)
        let pMarcelina = ChatProjectContext(
            id: UUID(),
            name: "marcelina",
            path: "/tmp/marcelina",
            localPath: nil,
            spaceID: spaceID,
            spaceName: "En cours",
            isOpenSpace: true
        )
        let pTermia = ChatProjectContext(
            id: UUID(),
            name: "termia",
            path: "/tmp/termia",
            localPath: nil,
            spaceID: spaceID,
            spaceName: "En cours",
            isOpenSpace: true
        )
        let projects = [pMarcelina, pTermia]
        let spaces = [spaceEnCours]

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

        // `/` with empty query lists open spaces first, then their projects, then Auto.
        let allSlash = ChatSlashProjectMatcher.options(for: "", spaces: spaces, projects: projects, usesOpenSpaces: true)
        XCTAssertEqual(allSlash.first?.spaceID, spaceID)
        XCTAssertEqual(allSlash.compactMap(\.projectID), [pMarcelina.id, pTermia.id])

        // Filtering ranks prefix matches cleanly.
        let filtered = ChatSlashProjectMatcher.options(for: "mar", spaces: spaces, projects: projects, usesOpenSpaces: true)
        XCTAssertEqual(filtered.map(\.projectID), [pMarcelina.id])
        let spaceFiltered = ChatSlashProjectMatcher.options(for: "enc", spaces: spaces, projects: projects, usesOpenSpaces: true)
        XCTAssertEqual(spaceFiltered.first?.spaceID, spaceID)
        let autoFiltered = ChatSlashProjectMatcher.options(for: "au", spaces: spaces, projects: projects, usesOpenSpaces: true)
        XCTAssertEqual(autoFiltered.map(\.projectID), [nil])

        // Leading `/project message`, `/space message`, and `/auto message` extraction.
        let extracted = ChatSlashProjectMatcher.extractLeadingProjectPrefix(from: "/marcelina Refais le menu", spaces: spaces, projects: projects)
        XCTAssertTrue(extracted.matched)
        XCTAssertEqual(extracted.project?.id, pMarcelina.id)
        XCTAssertEqual(extracted.remainingText, "Refais le menu")

        let extractedSpace = ChatSlashProjectMatcher.extractLeadingProjectPrefix(from: "/encours Fais le tri", spaces: spaces, projects: projects)
        XCTAssertTrue(extractedSpace.matched)
        XCTAssertEqual(extractedSpace.space?.id, spaceID)
        XCTAssertEqual(extractedSpace.remainingText, "Fais le tri")

        let extractedAuto = ChatSlashProjectMatcher.extractLeadingProjectPrefix(from: "/auto Fais le point", spaces: spaces, projects: projects)
        XCTAssertTrue(extractedAuto.matched)
        XCTAssertNil(extractedAuto.project)
        XCTAssertNil(extractedAuto.space)
        XCTAssertEqual(extractedAuto.remainingText, "Fais le point")

        // Live ChatController integration: typing `/ter` opens inlineMenu; accepting selects `termia` & strips `/ter`.
        let chat = ChatController()
        _ = chat.view
        chat.updateContext(
            scope: ChatProjectResolver.ResolvedScope(spaces: spaces, projects: projects, usesOpenSpaces: true),
            tickets: [],
            projectColors: [:]
        )

        chat.inputView.string = "Corrige le bug /ter"
        chat.inputView.setSelectedRange(NSRange(location: (chat.inputView.string as NSString).length, length: 0))
        chat.inputView.didChangeText()

        XCTAssertFalse(chat.inlineMenu.isHidden)
        XCTAssertEqual(chat.inlineMenu.items, [.slash(ChatSlashProjectOption(kind: .project(pTermia), title: "termia", subtitle: "En cours"))])

        let chosen = try XCTUnwrap(chat.inlineMenu.highlightedItem)
        chat.applyInlineItem(chosen)
        XCTAssertTrue(chat.inlineMenu.isHidden)
        XCTAssertEqual(chat.selectedProject?.id, pTermia.id)
        XCTAssertEqual(chat.inputView.string, "Corrige le bug ")
    }

    @MainActor func testChatFollowsConnectedMachineSupportsAtMachineTagAndSpaceChatToggle() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.ChatMachineTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let workspaceStore = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: root.appendingPathComponent("kanban.json"))

        let localDir = root.appendingPathComponent("termia")
        let extraDir = root.appendingPathComponent("side-project")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)

        let radis = SSHConnection(name: "radis", host: "radis")
        let localEnCours = try WorkspaceSpace(name: "En cours")
        let localExtra = try WorkspaceSpace(name: "Perso")
        let radisSpace = try WorkspaceSpace(name: "Usine", connectionID: radis.id, chatEnabled: true)

        let localProj = WorkspaceProject(path: localDir.path, spaceID: localEnCours.id)
        let extraProj = WorkspaceProject(path: extraDir.path, spaceID: localExtra.id)
        let radisProj = WorkspaceProject(path: "/Users/radis/Projets/formable", spaceID: radisSpace.id, connectionID: radis.id)

        var initialDoc = WorkspaceDocument()
        initialDoc.connections = [radis]
        initialDoc.spaces = [localEnCours, localExtra, radisSpace]
        initialDoc.projects = [localProj, extraProj, radisProj]
        try workspaceStore.save(initialDoc)

        let controller = WorkspaceController(settings: settings, store: workspaceStore, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // 1. Connected to local Mac by default: Chat follows local and sees only "En cours".
        XCTAssertEqual(controller.effectiveChatTarget, .local)
        XCTAssertEqual(controller.detail.chat.spaces.map(\.name), ["En cours"])
        XCTAssertEqual(controller.detail.chat.projects.map(\.name), ["termia"])

        // 2. Toggle "Ouvrir au chat" on "Perso" space -> immediately exposed to Chat and persisted.
        let persoSpace = try XCTUnwrap(controller.document.spaces.first { $0.id == localExtra.id })
        XCTAssertFalse(persoSpace.isChatEnabled)
        controller.toggleSpaceChat(persoSpace)
        XCTAssertTrue(persoSpace.isChatEnabled)
        XCTAssertEqual(controller.detail.chat.spaces.map(\.name), ["En cours", "Perso"])
        XCTAssertEqual(controller.detail.chat.projects.map(\.name), ["termia", "side-project"])

        // 3. Switching active machine to `radis` in the rail makes Chat follow `radis` automatically.
        controller.selectMachine(radis.id)
        XCTAssertEqual(controller.effectiveChatTarget, .remote(radis))
        XCTAssertEqual(controller.detail.chat.spaces.map(\.name), ["Usine"])
        XCTAssertEqual(controller.detail.chat.projects.map(\.name), ["formable"])

        // 4. Switching back to local Mac resets Chat to local, then `@radis` overrides back to `radis`.
        controller.selectMachine(nil)
        controller.showChat()
        XCTAssertEqual(controller.effectiveChatTarget, .local)

        let chat = controller.detail.chat
        chat.inputView.string = "@ra"
        chat.inputView.setSelectedRange(NSRange(location: 3, length: 0))
        chat.inputView.didChangeText()
        XCTAssertFalse(chat.inlineMenu.isHidden)
        if case .machine(let opt) = chat.inlineMenu.highlightedItem {
            XCTAssertEqual(opt.connection?.id, radis.id)
            chat.applyInlineItem(.machine(opt))
        } else {
            XCTFail("Expected @radis machine suggestion")
        }
        XCTAssertEqual(controller.effectiveChatTarget, .remote(radis))
        XCTAssertEqual(chat.inputView.string, "")
        XCTAssertEqual(chat.projects.map(\.name), ["formable"])

        // 5. Pure `@` matcher ignores emails and extracts standalone `@radis` tags cleanly.
        XCTAssertNil(ChatAtMachineMatcher.activeToken(in: "user@radis", cursorUTF16: 10))
        let tag = ChatAtMachineMatcher.extractMachineTag(from: "@radis ajoute le mode sombre", connections: [radis])
        XCTAssertTrue(tag.matched)
        XCTAssertEqual(tag.target, .remote(radis))
        XCTAssertEqual(tag.remainingText, "ajoute le mode sombre")
    }

    @MainActor func testChatTabAllowsFullscreenWindowWidthWithoutClamping() throws {
        _ = NSApplication.shared
        let suite = "Mimpli.ChatFullscreenTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        let windowController = WorkspaceWindow(settings: settings)
        let window = try XCTUnwrap(windowController.window)
        let workspace = windowController.workspace
        defer {
            workspace.stopAll()
            window.close()
        }

        workspace.showChat()
        window.setContentSize(NSSize(width: 2200, height: 1200))
        window.layoutIfNeeded()
        workspace.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(window.contentLayoutRect.width, 2200, accuracy: 1.0)
        XCTAssertGreaterThan(workspace.detail.chat.view.frame.width, 1600)
        XCTAssertEqual(workspace.detail.chat.topBar.frame.width, workspace.detail.chat.view.frame.width, accuracy: 1.0)
    }

    @MainActor func testStreamingPreviewHandlesUnicodeCaseExpansionAndUserBubbleSizesWithoutPills() throws {
        _ = NSApplication.shared

        // 1. UTF-8 length-changing uppercase characters (İ -> i\u{0307}) before kanban fence must not crash or mis-slice.
        let turkish = "İstanbul İİİ\n```KANBAN-TODO\n[]\n```"
        let preview = ChatController.streamingPreview(from: turkish)
        XCTAssertTrue(preview.isCreatingTickets)
        XCTAssertEqual(preview.visibleMarkdown, "İstanbul İİİ")

        let tilde = "Résumé\n~~~kanban-todo\n[]\n~~~"
        let tildePreview = ChatController.streamingPreview(from: tilde)
        XCTAssertTrue(tildePreview.isCreatingTickets)
        XCTAssertEqual(tildePreview.visibleMarkdown, "Résumé")

        // 2. User message bubble in Auto mode (no context pills) must size visibly to its text width.
        let msg = ChatMessage(role: .user, text: "Bonjour, peux-tu créer un ticket ?")
        let row = ChatMessageRowView(
            message: msg,
            projectColor: nil,
            colorResolver: KanbanProjectPaletteResolver(overrides: [:]),
            isStreaming: false,
            activity: nil,
            canRetry: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 200))
        container.addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        let bubble = try XCTUnwrap(row.subviews.first)
        XCTAssertGreaterThan(bubble.frame.width, 120, "User bubble must not collapse when there are no context pills")
        XCTAssertGreaterThan(bubble.frame.height, 28)
    }
}
