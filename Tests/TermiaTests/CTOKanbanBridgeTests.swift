import XCTest
@testable import ChatableModule

final class CTOKanbanBridgeTests: XCTestCase {
    private var studio: FactoryStudioStub!
    private let alpha = CTOScopeTarget(label: "alpha", directory: "/projets/alpha")
    private let beta = CTOScopeTarget(label: "beta", directory: "/projets/beta")

    override func setUpWithError() throws { studio = try FactoryStudioStub() }
    override func tearDown() { studio.stop() }

    private func bridge(_ targets: [CTOScopeTarget]? = nil, timeout: TimeInterval = 5) -> CTOKanbanBridge {
        let url = studio.url
        return CTOKanbanBridge(client: CTOFactoryStudioClient(addresses: { [url] }, timeout: timeout), targets: targets ?? [alpha, beta])
    }

    private func draft(_ level: CTOTaskComplexity = .complex, title: String = "Exporter en PDF", column: CTOKanbanColumn = .todo) -> CTOKanbanDraft {
        CTOKanbanDraft(title: title, objective: "Partager l’itinéraire", constraints: "Hors ligne", acceptance: "- Le PDF s’ouvre", proof: " ", level: level, priority: .high, column: column)
    }

    private func assertThrows<T>(_ expected: some Error & Equatable, _ operation: () async throws -> T, line: UInt = #line) async {
        do {
            _ = try await operation()
            XCTFail("Aucune erreur", line: line)
        } catch { XCTAssertEqual(String(reflecting: error), String(reflecting: expected), line: line) }
    }

    func testCreateSendsAStructuredTicketToTheStationOfItsLevel() async throws {
        let (ticket, notice) = try await bridge().create(draft(), in: alpha)
        XCTAssertNil(notice)
        XCTAssertEqual(ticket.column, .todo)
        XCTAssertEqual(ticket.level, .complex)
        let sent = try XCTUnwrap(studio.posts.first)
        XCTAssertEqual(sent.path, "/v1/kanban/tickets")
        XCTAssertEqual(sent.body as? [String: String], [
            "title": "Exporter en PDF", "level": "complexe", "priority": "high", "status": "todo", "projectPath": "/projets/alpha", "projectName": "alpha",
            "description": "## Objectif\nPartager l’itinéraire\n\n## Contraintes\nHors ligne\n\n## Critères d’acceptation\n- Le PDF s’ouvre",
        ])
    }

    func testCreateRefusesAnIncompleteContractAndARemoteProject() async {
        var incomplete = draft()
        incomplete.acceptance = "  \n"
        await assertThrows(CTOKanbanError.emptyField("acceptance")) { try await bridge().create(incomplete, in: alpha) }
        let remote = CTOScopeTarget(label: "radis:site", directory: "~/site", connectionID: UUID(), connectionName: "radis")
        await assertThrows(CTOKanbanError.remoteProject("radis:site")) { try await bridge([remote]).create(draft(), in: remote) }
        XCTAssertTrue(studio.posts.isEmpty)
    }

    func testNoticeWhenNothingWillTakeTheTicket() async throws {
        studio.listen([("Dev simple", "todo", "simple")])
        let waiting = try await bridge().create(draft(), in: alpha).notice
        XCTAssertTrue(try XCTUnwrap(waiting).contains("de niveau Complexe"))
        let taken = try await bridge().create(draft(.simple), in: alpha).notice
        XCTAssertNil(taken)
        let idea = try await bridge().create(draft(column: .ideas), in: alpha).notice
        XCTAssertNil(idea)
        studio.pause()
        let paused = try await bridge().create(draft(.simple), in: alpha).notice
        XCTAssertTrue(try XCTUnwrap(paused).contains("en pause"))
    }

    func testListFiltersAndOrdersTheTicketsOfEnabledProjects() async throws {
        let done = studio.add("Fini", project: "/projets/alpha", status: "done")
        let open = studio.add("Ouvert", project: "/projets/alpha/module", fields: ["tags": ["niveau:simple"], "description": "Écran d’accueil"])
        let blocked = studio.add("Bloqué", project: "/projets/beta", status: "in_progress", fields: ["needs_attention": true, "error": "Clé absente"])
        studio.add("Ailleurs", project: "/projets/alphabet")

        func ids(_ filter: CTOKanbanFilter) async throws -> [String] {
            (try await bridge().list(filter)["tickets"] as? [[String: Any]] ?? []).compactMap { $0["ticket_id"] as? String }
        }
        let all = try await bridge().list(CTOKanbanFilter())
        XCTAssertEqual((all["tickets"] as? [[String: Any]])?.compactMap { $0["ticket_id"] as? String }, [blocked, open, done])
        XCTAssertEqual(all["hidden_from_disabled_projects"] as? Int, 1)
        let results = [
            try await ids(.init(targetID: alpha.id)), try await ids(.init(column: .done)), try await ids(.init(level: .simple)),
            try await ids(.init(attentionOnly: true)), try await ids(.init(query: "ACCUEIL")), try await ids(.init(limit: 1)),
        ]
        XCTAssertEqual(results, [[open, done], [done], [open], [blocked], [open], [blocked]])
        let unknown = UUID()
        await assertThrows(CTOWorkerError.targetNotFound(unknown)) { try await bridge().list(.init(targetID: unknown)) }
    }

    func testReadGivesRepliesExecutionsAndProofs() async throws {
        let shot = FileManager.default.temporaryDirectory.appendingPathComponent("kanban-\(UUID()).png")
        try Data([0]).write(to: shot)
        defer { try? FileManager.default.removeItem(at: shot) }
        let id = studio.add("Export", project: "/projets/alpha", status: "merge", fields: [
            "active_run_id": "run-1", "branch": "cto/1234", "pr_urls": ["https://github.com/a/b/pull/12"],
            "replies": [["author": "agent", "text": "Terminé : \(shot.path)", "created_at": "2027-01-02T08:00:00Z"]],
        ])
        studio.run("run-1", ["agentName": "Dev simple", "status": "succeeded", "exitCode": 0, "logs": String(repeating: "a", count: 900) + "FIN", "worktreePath": "/w"])
        studio.run("run-2", ["agentName": "Autre", "status": "failed"])
        let result = try await bridge().read(try XCTUnwrap(UUID(uuidString: id)), maxChars: 500)
        XCTAssertEqual(result["column"] as? String, "merge")
        XCTAssertEqual((result["replies"] as? [[String: String]])?.first?["author"], "agent")
        let executions = try XCTUnwrap(result["executions"] as? [[String: Any]])
        XCTAssertEqual(executions.map { $0["agent"] as? String }, ["Dev simple"])
        XCTAssertEqual(executions.first?["exit_code"] as? Int, 0)
        let log = try XCTUnwrap(executions.first?["log_tail"] as? String)
        XCTAssertEqual(log.count, 500)
        XCTAssertTrue(log.hasSuffix("FIN"))
        XCTAssertEqual((result["links"] as? [[String: Any]])?.first?["target"] as? String, "https://github.com/a/b/pull/12")
        XCTAssertEqual((result["screenshots"] as? [[String: Any]])?.count, 1)
    }

    func testUpdateRepliesAsTheUserBeforeAnythingCanStart() async throws {
        let id = studio.add("Export", project: "/projets/alpha", status: "in_progress", fields: ["needs_attention": true, "error": "Quel format ?"])
        let (ticket, notice) = try await bridge().update(try XCTUnwrap(UUID(uuidString: id)), reply: " Format A4 ", column: .todo, level: .simple, priority: .urgent)
        XCTAssertNil(notice)
        XCTAssertEqual(studio.posts.map(\.path), ["/v1/kanban/tickets/update", "/v1/kanban/tickets/update", "/v1/kanban/tickets/move"])
        XCTAssertEqual(studio.posts[0].body["replyText"] as? String, "Format A4")
        XCTAssertEqual(studio.posts[0].body["replyAuthor"] as? String, "user")
        XCTAssertNil(ticket.attention)
        XCTAssertEqual([ticket.column.rawValue, ticket.level?.kanbanName, ticket.priority.rawValue], ["todo", "simple", "urgent"])
    }

    func testUpdateStaysInScopeAndReportsWhatWasDone() async throws {
        let id = try XCTUnwrap(UUID(uuidString: studio.add("Export", project: "/projets/alpha")))
        let foreign = try XCTUnwrap(UUID(uuidString: studio.add("Ailleurs", project: "/autre")))
        await assertThrows(CTOKanbanError.nothingToUpdate) { try await bridge().update(id, reply: " ") }
        await assertThrows(CTOKanbanError.ticketOutOfScope("Ailleurs")) { try await bridge().update(foreign, column: .done) }
        let unknown = UUID()
        await assertThrows(CTOKanbanError.unknownTicket(unknown)) { try await bridge().read(unknown) }
        XCTAssertTrue(studio.posts.isEmpty)

        studio.refuse("/v1/kanban/tickets/move", "Colonne verrouillée")
        await assertThrows(CTOKanbanError.repliedOnly(CTOFactoryStudioError.refused("Colonne verrouillée").localizedDescription)) {
            try await bridge().update(id, reply: "Ok", column: .review)
        }
        await assertThrows(CTOFactoryStudioError.refused("Colonne verrouillée")) { try await bridge().update(id, column: .review) }
    }

    func testStatusDescribesTheBoardAndItsStations() async throws {
        studio.listen([("Dev simple", "todo", "simple"), ("Relecteur", "review", nil)])
        studio.add("A", project: "/projets/alpha", fields: ["error": "x"])
        studio.add("B", project: "/autre")
        let status = try await bridge().status()
        XCTAssertEqual(status["reachable"] as? Bool, true)
        XCTAssertEqual(status["needs_attention_count"] as? Int, 1)
        XCTAssertEqual((status["columns"] as? [String: Int])?["todo"], 1)
        XCTAssertEqual((status["stations"] as? [String: Any])?["simple"] as? String, "Dev simple")
        XCTAssertTrue((status["stations"] as? [String: Any])?["maximal"] is NSNull)
    }

    func testClosedFactoryStudioIsSaidClearly() async throws {
        let bridge = bridge()
        studio.stop()
        try await Task.sleep(nanoseconds: 100_000_000)
        let status = try await bridge.status()
        XCTAssertEqual(status["reachable"] as? Bool, false)
        XCTAssertTrue(try XCTUnwrap(status["error"] as? String).contains("Ouvre Factory Studio"))
        await assertThrows(CTOFactoryStudioError.unreachable) { try await bridge.create(draft(), in: alpha) }
        await assertThrows(CTOFactoryStudioError.unreachable) { try await bridge.list(.init()) }
    }

    func testMissingAnswerIsNotTakenForAFailure() async {
        studio.ignore("/v1/kanban/tickets")
        await assertThrows(CTOFactoryStudioError.noAnswer) { try await bridge(timeout: 1).create(draft(), in: alpha) }
        XCTAssertEqual(studio.posts.count, 0)
    }
}
