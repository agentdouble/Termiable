import XCTest
@testable import ChatableModule

final class CTOKanbanPromptTests: XCTestCase {
    private let tab = UUID()

    private func ticket(_ id: UUID = UUID(), _ status: String, _ extra: [String: Any] = [:]) throws -> CTOKanbanTicket {
        let fields: [String: Any] = ["id": id.uuidString, "title": "Export PDF", "status": status, "project_name": "alpha", "project_path": "/p/alpha", "tags": ["ui", "niveau:complexe"]]
        return try JSONDecoder().decode(CTOKanbanTicket.self, from: JSONSerialization.data(withJSONObject: fields.merging(extra) { _, new in new }))
    }

    private func full(_ tickets: [CTOKanbanTrackedTicket]?, remote: Bool = false, goal: Bool = false) -> String {
        CTOPromptBuilder.systemInstructions(tabID: tab, rootDirectory: "/tmp", projects: [], projectsOnly: true, workers: [], isRemoteSSH: remote,
                                            goalMode: goal, screenAccessMode: .control, strategyIndex: .init(entries: []), kanbanTickets: tickets)
    }

    private func followUp(_ tickets: [CTOKanbanTrackedTicket]?, remote: Bool = false, goal: Bool = false) -> String {
        CTOPromptBuilder.wrapUserPrompt("Suite", tabID: tab, rootDirectory: "/tmp", projects: [], projectsOnly: true, workers: [], isRemoteSSH: remote,
                                        includeFullSystemInstructions: false, goalMode: goal, kanbanTickets: tickets)
    }

    // MARK: Prompt

    func testKanbanModeReplacesWorkerDelegationWithTickets() {
        let prompt = full([])
        XCTAssertTrue(prompt.contains("[Mode Kanban actif — Factory Studio]"))
        for tool in ["create", "list", "read", "update", "status"] {
            XCTAssertTrue(prompt.contains("`mimpli call cto_kanban_\(tool) '{\"tab_id\":\"\(tab.uuidString)\""), tool)
        }
        for level in ["simple", "standard", "complexe", "maximal"] { XCTAssertTrue(prompt.contains("  - `\(level)` : "), level) }
        for heading in ["**Objectif** (`objective`)", "**Contraintes** (`constraints`)", "**Critères d’acceptation** (`acceptance`)", "**Preuve cliquable** (`proof`)"] {
            XCTAssertTrue(prompt.contains(heading), heading)
        }
        // Nothing may still tell CTO to hand development over to a worker.
        for former in ["Les développements reviennent aux workers", "Chaque prompt de worker suit ce format", "délègue à des agents headless",
                       "délègue à un worker", "délègue toujours via `cto_worker_spawn`"] {
            XCTAssertFalse(prompt.contains(former), former)
        }
        XCTAssertFalse(followUp([]).contains(CTOPromptBuilder.delegationReminder))
        XCTAssertTrue(followUp([]).contains("au lieu de lancer un worker"))
    }

    func testQuickActionsScreenAndStrategyStayAvailableInKanbanMode() {
        let prompt = full([])
        for kept in ["lancer une application ou une commande simple", "faire le point", "coup d’œil ciblé et rapide", "mimpli call cto_peekaboo",
                     "`\"computer_use\":true`", "cto_memory_update", "projets distants SSH"] {
            XCTAssertTrue(prompt.contains(kept), kept)
        }
    }

    func testPromptIsUnchangedWhenTheModeIsOffOrCTORunsOverSSH() {
        for prompt in [full(nil), followUp(nil), full([], remote: true), followUp([], remote: true), full([], remote: true, goal: true)] {
            XCTAssertFalse(prompt.contains("Kanban"))
            XCTAssertFalse(prompt.contains("cto_kanban_"))
        }
        XCTAssertTrue(full(nil).contains(CTOPromptBuilder.executiveRole))
        XCTAssertTrue(full(nil).contains("délègue toujours via `cto_worker_spawn`"))
    }

    func testGoalModeAppliesToTickets() {
        XCTAssertTrue(full([], goal: true).contains(CTOPromptBuilder.kanbanGoalNote))
        XCTAssertTrue(followUp([], goal: true).contains(CTOPromptBuilder.kanbanGoalNote))
        XCTAssertFalse(full([]).contains(CTOPromptBuilder.kanbanGoalNote))
        XCTAssertFalse(full(nil, goal: true).contains(CTOPromptBuilder.kanbanGoalNote))
    }

    func testCreateExampleIsValidForTheShellAndTheTool() throws {
        let line = try XCTUnwrap(full([]).components(separatedBy: "\n").first { $0.contains("mimpli call cto_kanban_create '") })
        let json = try XCTUnwrap(line.components(separatedBy: "'").dropFirst().first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["tab_id", "target_id", "title", "objective", "constraints", "acceptance", "proof", "level"])
        XCTAssertEqual((object["acceptance"] as? String)?.components(separatedBy: "\n").count, 2)
    }

    func testFollowedTicketsAreNamedWithinALimit() throws {
        let blocked = CTOKanbanTrackedTicket(try ticket(UUID(), "in_progress", ["needs_attention": true]))
        for prompt in [full([blocked]), followUp([blocked])] {
            XCTAssertTrue(prompt.contains("- `\(blocked.id.uuidString)` · **Export PDF** · alpha · complexe · En cours (bloqué)"))
        }
        let many = try (0..<20).map { _ in CTOKanbanTrackedTicket(try ticket(UUID(), "todo")) }
        XCTAssertEqual(followUp(many).components(separatedBy: "**Export PDF**").count - 1, 15)
        XCTAssertTrue(followUp(many).contains("et 5 autres"))
        XCTAssertTrue(followUp([]).contains("Tu ne suis aucun ticket en cours."))
    }

    func testEventPromptCarriesTheReasonTheProofAndTheNextStep() throws {
        let known = CTOKanbanTrackedTicket(try ticket(UUID(), "todo"))
        let moved = try ticket(known.id, "merge", [
            "branch": "cto/abcd", "pr_urls": ["https://example.com/pr/1"],
            "replies": [["author": "agent", "text": "Fait, voir /tmp/preuve.png"], ["author": "user", "text": "Merci"]],
        ])
        let event = try XCTUnwrap(CTOKanbanEvent(from: known, to: moved, isReviewAutomatic: true))
        let prompt = CTOPromptBuilder.kanbanEventPrompt([event], tabID: tab, voiceMode: false, detailedReplies: false, goalMode: true, hasStrategyMemory: true)
        for part in ["[Événement CTO — Tickets Factory Studio (tab_id=\(tab.uuidString))]", known.id.uuidString, "colonne: Fusion", "`cto/abcd`",
                     "https://example.com/pr/1", "Fait, voir /tmp/preuve.png", "critères d’acceptation", "[Mode Goal actif]", "cto_memory_update"] {
            XCTAssertTrue(prompt.contains(part), part)
        }
        XCTAssertFalse(prompt.contains("Merci"))
    }

    // MARK: Settings

    func testModeIsOffByDefaultAndPersistsWithTheTab() throws {
        var state = ChatableTabState(directory: "/tmp", mode: .cto)
        XCTAssertFalse(state.ctoKanban.isEnabled)
        state.ctoKanban.isEnabled = true
        state.ctoKanban.track(try ticket(UUID(), "todo"))
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(ChatableTabState.self, from: data), state)

        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        older["ctoKanban"] = nil
        XCTAssertEqual(try JSONDecoder().decode(ChatableTabState.self, from: JSONSerialization.data(withJSONObject: older)).ctoKanban, CTOKanbanSettings())
        older["ctoKanban"] = ["isEnabled": true, "tracked": [["id": UUID().uuidString, "title": "x", "column": "colonne future"]]]
        XCTAssertEqual(try JSONDecoder().decode(ChatableTabState.self, from: JSONSerialization.data(withJSONObject: older)).ctoKanban, CTOKanbanSettings(isEnabled: true))
    }

    // MARK: Tracking

    func testOnlyMeaningfulChangesAreAnnouncedOnce() throws {
        var settings = CTOKanbanSettings(isEnabled: true)
        let id = UUID()
        settings.track(try ticket(id, "todo"))
        XCTAssertEqual(settings.observe([try ticket(id, "todo")], isReviewAutomatic: true), [])
        XCTAssertEqual(settings.observe([try ticket(id, "in_progress")], isReviewAutomatic: true), [])
        XCTAssertEqual(settings.observe([try ticket(id, "review")], isReviewAutomatic: true), [], "An agent reviews it")
        XCTAssertEqual(settings.tracked.first?.column, .review)

        let ready = try ticket(id, "merge")
        let events = settings.observe([ready], isReviewAutomatic: true)
        XCTAssertEqual(events.map(\.kind), [.moved])
        XCTAssertEqual(settings.observe([ready], isReviewAutomatic: true), events, "Kept until CTO is told")
        settings.acknowledge(events)
        XCTAssertEqual(settings.observe([ready], isReviewAutomatic: true), [])

        let done = settings.observe([try ticket(id, "done")], isReviewAutomatic: true)
        XCTAssertEqual(done.map(\.summary), ["Export PDF : Terminé"])
        settings.acknowledge(done)
        XCTAssertTrue(settings.tracked.isEmpty)
    }

    func testBlockedTicketsAreAnnouncedUnlessResolvedMeanwhile() throws {
        var settings = CTOKanbanSettings(isEnabled: true)
        let id = UUID()
        settings.track(try ticket(id, "in_progress"))
        let blocked = try ticket(id, "in_progress", ["needs_attention": true, "error": "Clé absente"])
        XCTAssertEqual(settings.observe([blocked], isReviewAutomatic: true).map(\.kind), [.blocked])
        XCTAssertEqual(settings.observe([try ticket(id, "in_progress")], isReviewAutomatic: true), [], "Unblocked while CTO was busy")
        settings.acknowledge(settings.observe([blocked], isReviewAutomatic: true))
        XCTAssertEqual(settings.observe([blocked], isReviewAutomatic: true), [])
        XCTAssertEqual(settings.observe([try ticket(id, "in_progress", ["error": "Autre erreur"])], isReviewAutomatic: true).count, 1)
    }

    func testReviewWithoutReviewerAndDeletedTickets() throws {
        var settings = CTOKanbanSettings(isEnabled: true)
        let id = UUID()
        settings.track(try ticket(id, "in_progress"))
        XCTAssertEqual(settings.observe([try ticket(id, "review")], isReviewAutomatic: false).map(\.kind), [.moved])
        XCTAssertEqual(settings.observe([], isReviewAutomatic: false), [])
        XCTAssertTrue(settings.tracked.isEmpty)
    }

    func testTrackingIsBoundedAndIgnoresClosedTickets() throws {
        var settings = CTOKanbanSettings(isEnabled: true)
        for _ in 0..<60 { settings.track(try ticket(UUID(), "todo")) }
        XCTAssertEqual(settings.tracked.count, CTOKanbanSettings.maxTracked)
        let id = settings.tracked[10].id
        settings.track(try ticket(id, "rejected"))
        XCTAssertFalse(settings.tracked.contains { $0.id == id })
    }

    // MARK: Wire

    func testTicketDecodesWhatFactoryStudioLeavesOut() throws {
        let minimal = try JSONDecoder().decode(CTOKanbanTicket.self, from: Data(#"{"id":"76BCEB3D-69A9-4A55-B2FD-8692E940D5FB","title":"T","description":"","status":"ideas","created_at":"2026-12-31T01:26:44Z","updated_at":"2026-12-31T01:26:44Z"}"#.utf8))
        XCTAssertEqual(minimal.priority, .medium)
        XCTAssertNil(minimal.level)
        XCTAssertNil(minimal.attention)
        XCTAssertEqual(try ticket("todo").level, .complex)
        XCTAssertNil(try ticket("done", ["error": "ancienne"]).attention)
    }

    private func ticket(_ status: String, _ extra: [String: Any] = [:]) throws -> CTOKanbanTicket { try ticket(UUID(), status, extra) }

    func testAddressesComeFromTheEnvironmentThenTheAppThenTheDefaultPort() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("factory-home-\(UUID())")
        let folder = home.appendingPathComponent("Library/Application Support/com.agentdouble.factory-studio")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func addresses(_ environment: [String: String] = [:]) -> [String] {
            CTOFactoryStudioClient.discoverAddresses(environment: environment, home: home).map(\.absoluteString)
        }
        XCTAssertEqual(addresses(), ["http://127.0.0.1:19420"])
        func announce(_ url: String) throws {
            try JSONSerialization.data(withJSONObject: ["apiURL": url, "port": 1, "pid": 1]).write(to: folder.appendingPathComponent("server.json"))
        }
        try announce("http://127.0.0.1:50123")
        XCTAssertEqual(addresses(), ["http://127.0.0.1:50123", "http://127.0.0.1:19420"])
        try announce("http://127.0.0.1:19420")
        XCTAssertEqual(addresses(), ["http://127.0.0.1:19420"])
        try announce("http://example.com:19420")
        XCTAssertEqual(addresses(), ["http://127.0.0.1:19420"], "Tickets never leave this machine")
        XCTAssertEqual(addresses(["FACTORY_API_URL": "http://127.0.0.1:4000"]), ["http://127.0.0.1:4000"])
        XCTAssertEqual(addresses(["FACTORY_API_URL": "http://example.com"]), [])
        XCTAssertEqual(addresses(["FACTORY_DATA_DIR": "/nulle-part"]), ["http://127.0.0.1:19420"])
    }
}
