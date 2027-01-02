import XCTest
@testable import ChatableModule

/// Checks the client against the real Factory Studio engine, running apart from the user's own (see `skills/test-app/SKILL.md`).
final class CTOKanbanContractTests: XCTestCase {
    func testTheRealEngineAnswersAsExpected() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["CTO_KANBAN_CONTRACT_URL"].flatMap(URL.init(string:)), let project = environment["CTO_KANBAN_CONTRACT_PROJECT"] else {
            throw XCTSkip("CTO_KANBAN_CONTRACT_URL et CTO_KANBAN_CONTRACT_PROJECT absents.")
        }
        try XCTSkipIf(address.port == 19420, "Ce port est celui du vrai Factory Studio.")
        let target = CTOScopeTarget(label: "Contrat", directory: project)
        let bridge = CTOKanbanBridge(client: CTOFactoryStudioClient(addresses: { [address] }), targets: [target])
        func draft(_ level: CTOTaskComplexity) -> CTOKanbanDraft {
            CTOKanbanDraft(title: "Ticket \(level.kanbanName)", objective: "o", constraints: "c", acceptance: "a", level: level, priority: .high)
        }

        let status = try await bridge.status()
        XCTAssertEqual(status["reachable"] as? Bool, true)
        XCTAssertEqual((status["stations"] as? [String: Any])?["simple"] as? String, "Dev simple")

        // Nobody takes this level: the ticket waits, and can be changed without starting anything.
        let (waiting, notice) = try await bridge.create(draft(.complex), in: target)
        XCTAssertEqual([waiting.column.rawValue, waiting.level?.kanbanName, waiting.priority.rawValue, waiting.projectPath], ["todo", "complexe", "high", project])
        XCTAssertNotNil(notice)
        let updated = try await bridge.update(waiting.id, reply: "Réponse", column: .review, level: .maximal, priority: .low).ticket
        XCTAssertEqual([updated.column.rawValue, updated.level?.kanbanName, updated.priority.rawValue], ["review", "maximal", "low"])
        XCTAssertEqual(updated.replies.map { [$0.author, $0.text] }, [["user", "Réponse"]])

        // The station of this level runs, then the ticket is ready to merge.
        let (taken, none) = try await bridge.create(draft(.simple), in: target)
        XCTAssertNil(none)
        var result: [String: Any] = [:]
        for _ in 0..<100 where result["column"] as? String != "merge" {
            try await Task.sleep(nanoseconds: 200_000_000)
            result = try await bridge.read(taken.id)
        }
        XCTAssertEqual(result["column"] as? String, "merge")
        let execution = try XCTUnwrap((result["executions"] as? [[String: Any]])?.first)
        XCTAssertEqual(execution["agent"] as? String, "Dev simple")
        XCTAssertEqual(execution["exit_code"] as? Int, 0)
        XCTAssertTrue((execution["log_tail"] as? String)?.contains("PREUVE") == true)

        let progress = try await CTOFactoryStudioClient(addresses: { [address] }).progress(of: [CTOKanbanTrackedTicket(taken)])
        var settings = CTOKanbanSettings(isEnabled: true)
        settings.track(taken)
        XCTAssertEqual(settings.observe(progress.tickets, isReviewAutomatic: progress.isReviewAutomatic).map(\.summary), ["Ticket simple : Fusion"])
        for id in [waiting.id, taken.id] {
            let closed = try await bridge.update(id, column: .rejected).ticket
            XCTAssertEqual(closed.column, .rejected)
        }
    }
}
