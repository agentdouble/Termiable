import AgentsCore
import AppKit
import XCTest
@testable import ChatableModule

private final class HistoryStubAgentClient: ChatableAgentRunning, @unchecked Sendable {
    final class Handle: ChatableTurnHandle, @unchecked Sendable {
        func cancel() {}
    }

    struct Turn {
        let request: ChatableTurnRequest
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }

    private let lock = NSLock()
    private var recorded: [Turn] = []
    var turns: [Turn] { lock.withLock { recorded } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        lock.withLock { recorded.append(Turn(request: request, onComplete: onComplete)) }
        return Handle()
    }
}

@MainActor
final class CTOHistoryTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots.removeAll()
        super.tearDown()
    }

    private func makeView() throws -> (view: ChatableView, client: HistoryStubAgentClient, store: ChatableTranscriptStore) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("cto-history-\(UUID())", isDirectory: true)
        roots.append(root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("chatable/cto.json"))
        let client = HistoryStubAgentClient()
        let state = ChatableTabState(directory: root.path, agent: .claude, mode: .cto)
        let view = ChatableView(state: state, connection: nil, transcriptStore: store, agentClient: client)
        return (view, client, store)
    }

    private func settle(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testCTOHistoryListsConversationsAndReopensPastThreadWithoutBreakingNew() throws {
        let (view, client, _) = try makeView()
        XCTAssertNotNil(view.historyButton.superview)

        // First CTO conversation
        view.submit(prompt: "Refondre le routage SSH pour les machines distantes")
        XCTAssertEqual(client.turns.count, 1)
        client.turns[0].onComplete(.success(.init(conversationID: "cto-conv-1", responseText: "Plan SSH prêt.")))
        settle()
        let firstThreadID = view.transcript.threadID

        // Start a new conversation via /new (must archive first and reset cleanly)
        view.submit(prompt: "/new")
        XCTAssertTrue(view.transcript.messages.isEmpty)
        XCTAssertNotEqual(view.transcript.threadID, firstThreadID)
        XCTAssertNil(view.state.conversationID(for: .claude))

        // Second CTO conversation
        view.submit(prompt: "Optimiser le démarrage du terminal")
        XCTAssertEqual(client.turns.count, 2)
        client.turns[1].onComplete(.success(.init(conversationID: "cto-conv-2", responseText: "Démarrage analysé.")))
        settle()
        let secondThreadID = view.transcript.threadID

        // Open CTO history popover controller
        let controller = view.makeCTOHistoryController()
        _ = controller.view
        XCTAssertEqual(controller.rows.count, 2)
        XCTAssertTrue(controller.emptyLabel.isHidden)
        XCTAssertFalse(controller.clearButton.isHidden)

        // Most recent first, clean display titles without "CTO · " prefix, non-empty dates
        XCTAssertEqual(controller.rows[0].conversation.id, secondThreadID)
        XCTAssertTrue(controller.rows[0].isCurrent)
        XCTAssertTrue(controller.rows[0].removeButton.isHidden)
        XCTAssertEqual(controller.rows[0].titleLabel.stringValue, "Optimiser le démarrage du terminal")
        XCTAssertFalse(controller.rows[0].dateLabel.stringValue.isEmpty)

        XCTAssertEqual(controller.rows[1].conversation.id, firstThreadID)
        XCTAssertFalse(controller.rows[1].isCurrent)
        XCTAssertFalse(controller.rows[1].removeButton.isHidden)
        XCTAssertEqual(controller.rows[1].titleLabel.stringValue, "Refondre le routage SSH pour les machines distantes")
        XCTAssertFalse(controller.rows[1].dateLabel.stringValue.isEmpty)

        // Click the past conversation to reopen/resume it
        XCTAssertTrue(controller.rows[1].accessibilityPerformPress())
        XCTAssertEqual(view.transcript.threadID, firstThreadID)
        XCTAssertEqual(view.state.conversationID(for: .claude), "cto-conv-1")
        XCTAssertEqual(view.transcript.messages.first?.text, "Refondre le routage SSH pour les machines distantes")
        XCTAssertEqual(view.archivedConversations().map(\.id).sorted(), [firstThreadID, secondThreadID].sorted())

        // Follow-up in reopened conversation resumes with original conversationID and refreshed CTO system instructions
        view.submit(prompt: "Continue avec les tests unitaires")
        XCTAssertEqual(client.turns.count, 3)
        XCTAssertEqual(client.turns[2].request.conversationID, "cto-conv-1")
        XCTAssertTrue(client.turns[2].request.prompt.contains("mimpli call cto_worker_spawn"))
    }

    func testCTOHistoryPreservesWorkersWhenReopeningPastConversation() throws {
        let (view, client, store) = try makeView()

        view.submit(prompt: "Première discussion CTO")
        client.turns[0].onComplete(.success(.init(conversationID: "c-1", responseText: "OK")))
        settle()
        let firstThreadID = view.transcript.threadID

        view.submit(prompt: "/new")
        let worker = try view.ctoSpawnWorker(.init(name: "audit", path: "app", prompt: "Inspecte", agent: .claude))
        XCTAssertEqual(view.ctoListWorkers().map(\.id), [worker.id])

        let controller = view.makeCTOHistoryController()
        _ = controller.view
        let pastRow = try XCTUnwrap(controller.rows.first(where: { $0.conversation.id == firstThreadID }))
        XCTAssertTrue(pastRow.accessibilityPerformPress())

        XCTAssertEqual(view.transcript.threadID, firstThreadID)
        XCTAssertEqual(view.ctoListWorkers().map(\.id), [worker.id])
        XCTAssertEqual(store.load().ctoWorkers?.map(\.id), [worker.id])
    }

    func testCTOHistoryRemovesIndividualAndConfirmsBeforeClearingAll() throws {
        let (view, client, _) = try makeView()

        view.submit(prompt: "Conversation A")
        client.turns[0].onComplete(.success(.init(conversationID: "c-a", responseText: "A")))
        settle()
        let idA = view.transcript.threadID

        view.submit(prompt: "/new")
        view.submit(prompt: "Conversation B")
        client.turns[1].onComplete(.success(.init(conversationID: "c-b", responseText: "B")))
        settle()
        let idB = view.transcript.threadID

        let controller = view.makeCTOHistoryController()
        _ = controller.view
        XCTAssertEqual(controller.rows.map(\.conversation.id), [idB, idA])

        // Delete past conversation A
        controller.rows[1].removeButton.performClick(nil)
        XCTAssertEqual(controller.rows.map(\.conversation.id), [idB])
        XCTAssertEqual(view.archivedConversations().map(\.id), [idB])

        // First click asks for confirmation, second clears
        controller.clearButton.performClick(nil)
        XCTAssertEqual(controller.clearButton.title, "Confirmer l’effacement")
        XCTAssertEqual(controller.rows.count, 1)

        controller.clearButton.performClick(nil)
        XCTAssertTrue(controller.rows.isEmpty)
        XCTAssertFalse(controller.emptyLabel.isHidden)
        XCTAssertTrue(controller.clearButton.isHidden)
        XCTAssertTrue(view.archivedConversations().isEmpty)
    }

    func testArchivedConversationDisplayTitleFallbacks() {
        let truncated = ChatableArchivedConversation(
            id: UUID(),
            directory: "/tmp/cto",
            title: "CTO · Refondre le routage SSH …",
            agent: .claude,
            conversationIDs: [:],
            messages: [.init(role: .user, text: "Refondre le routage SSH pour les machines distantes")]
        )
        XCTAssertEqual(truncated.displayTitle, "Refondre le routage SSH pour les machines distantes")

        let generic = ChatableArchivedConversation(
            id: UUID(),
            directory: "/tmp/cto",
            title: "CTO",
            agent: .claude,
            conversationIDs: [:],
            messages: [.init(role: .user, text: "Planifier la release\nAvec notes")]
        )
        XCTAssertEqual(generic.displayTitle, "Planifier la release")

        let custom = ChatableArchivedConversation(
            id: UUID(),
            directory: "/tmp/cto",
            title: "CTO · Architecture",
            agent: .claude,
            conversationIDs: [:],
            messages: [.init(role: .user, text: "Autre message")]
        )
        XCTAssertEqual(custom.displayTitle, "Architecture")

        let empty = ChatableArchivedConversation(
            id: UUID(),
            directory: "/tmp/cto",
            title: "   ",
            agent: .claude,
            conversationIDs: [:],
            messages: []
        )
        XCTAssertEqual(empty.displayTitle, "Conversation")
    }
}
