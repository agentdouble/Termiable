import AppKit
import XCTest
import MimpliControlCore
@testable import ChatableModule
@testable import SpacesModule
@testable import Termia

private final class KanbanAgentClient: ChatableAgentRunning, @unchecked Sendable {
    private final class Handle: ChatableTurnHandle, @unchecked Sendable { func cancel() {} }
    private let lock = NSLock()
    private var entries: [(request: ChatableTurnRequest, onComplete: @Sendable (ChatableTurnOutcome) -> Void)] = []

    var prompts: [String] { lock.withLock { entries.map(\.request.prompt) } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        lock.withLock { entries.append((request, onComplete)) }
        return Handle()
    }

    func complete(_ index: Int) {
        lock.withLock { entries[index].onComplete }(.success(ChatableTurnResult(conversationID: "kanban", responseText: "OK")))
    }
}

final class CTOKanbanModeTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var studio: FactoryStudioStub!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("cto-kanban-\(UUID().uuidString)", isDirectory: true)
        for folder in ["Projects/alpha", "Projects/beta"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        suite = "Termiable.CTOKanbanModeTests.\(UUID().uuidString)"
        studio = try FactoryStudioStub()
    }

    override func tearDownWithError() throws {
        studio.stop()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private var client: CTOFactoryStudioClient {
        let url = studio.url
        return CTOFactoryStudioClient(addresses: { [url] }, timeout: 5)
    }

    @MainActor private func makeController() throws -> WorkspaceController {
        _ = NSApplication.shared
        let settings = TermiaSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try settings.setProjectsRoot(root.appendingPathComponent("Projects").path)
        let controller = WorkspaceController(settings: settings, store: WorkspaceStore(url: root.appendingPathComponent("data/workspace.json")))
        _ = controller.view
        controller.loadProjects()
        return controller
    }

    @MainActor private func makeView(mode: Bool = true, tracked: [CTOKanbanTrackedTicket] = [], connection: SSHConnection? = nil) -> (ChatableView, KanbanAgentClient) {
        _ = NSApplication.shared
        let agent = KanbanAgentClient()
        let view = ChatableView(
            state: ChatableTabState(
                directory: root.path, agent: .claude, mode: .cto,
                ctoTargets: [CTOScopeTarget(label: "alpha", directory: root.appendingPathComponent("Projects/alpha").path)], ctoProjectsOnly: true,
                ctoKanban: CTOKanbanSettings(isEnabled: mode, tracked: tracked)
            ),
            connection: connection,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("transcript-\(UUID()).json")),
            agentClient: agent
        )
        view.inspectAgentAvailability = { _ in [] }
        let client = client
        view.ctoFactoryStudioProvider = { client }
        return (view, agent)
    }

    @MainActor private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what, line: line)
    }

    // MARK: Tools

    @MainActor func testToolsCreateFollowAndUpdateATicketOfAnEnabledProject() async throws {
        let controller = try makeController()
        XCTAssertNil(controller.ctoFactoryStudio, "A controller never reaches the real Factory Studio by default")
        let alpha = try await controller.performControl("mimpli_cto_project_add", arguments: ["path": root.appendingPathComponent("Projects/alpha").path])
        let beta = try await controller.performControl("mimpli_cto_project_add", arguments: ["path": root.appendingPathComponent("Projects/beta").path, "enabled": false])
        let tab = try XCTUnwrap(alpha["tab_id"] as? String)
        do {
            _ = try await controller.performControl("mimpli_cto_kanban_status", arguments: ["tab_id": tab])
            XCTFail("Aucun Factory Studio")
        } catch { XCTAssertEqual(error as? CTOKanbanError, .unavailable) }
        controller.ctoFactoryStudio = client

        let fields: [String: Any] = ["tab_id": tab, "title": "Export", "objective": "o", "constraints": "c", "acceptance": "a", "proof": "p", "level": "maximal"]
        let created = try await controller.performControl("mimpli_cto_kanban_create", arguments: fields)
        let id = try XCTUnwrap(created["ticket_id"] as? String)
        XCTAssertEqual(created["level"] as? String, "maximal")
        XCTAssertEqual(studio.ticket(id)?["project_path"] as? String, root.appendingPathComponent("Projects/alpha").path)
        XCTAssertTrue((studio.ticket(id)?["description"] as? String)?.hasSuffix("## Preuve attendue\np") == true)
        let view = try controller.resolveRemoteCTOTab(args: [:]).1
        XCTAssertEqual(view.state.ctoKanban.tracked.map(\.id.uuidString), [id])

        do {
            _ = try await controller.performControl("mimpli_cto_kanban_create", arguments: fields.merging(["target_id": beta["target_id"]!]) { _, new in new })
            XCTFail("Projet désactivé")
        } catch { XCTAssertTrue(error is CTOWorkerError) }

        let list = try await controller.performControl("mimpli_cto_kanban_list", arguments: ["tab_id": tab, "column": "todo"])
        XCTAssertEqual(list["total"] as? Int, 1)
        let read = try await controller.performControl("mimpli_cto_kanban_read", arguments: ["tab_id": tab, "ticket_id": id])
        XCTAssertEqual(read["title"] as? String, "Export")
        let updated = try await controller.performControl("mimpli_cto_kanban_update", arguments: ["tab_id": tab, "ticket_id": id, "reply": "Merci", "column": "done"])
        XCTAssertEqual(updated["column"] as? String, "done")
        XCTAssertTrue(view.state.ctoKanban.tracked.isEmpty, "CTO closed it itself")
        let status = try await controller.performControl("mimpli_cto_kanban_status", arguments: ["tab_id": tab])
        XCTAssertEqual(status["kanban_mode"] as? Bool, false)
        XCTAssertEqual(status["reachable"] as? Bool, true)
    }

    func testToolArgumentsAreValidated() {
        let base: [String: Any] = ["tab_id": UUID().uuidString, "title": "t", "objective": "o", "constraints": "c", "acceptance": "a", "level": "complexe"]
        XCTAssertNoThrow(try ControlTools.validate("mimpli_cto_kanban_create", arguments: base))
        for invalid in [["level": "complex"], ["priority": "haute"], ["column": "backlog"], ["ticket_id": "x"]] {
            XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_kanban_create", arguments: base.merging(invalid) { _, new in new }))
        }
        for key in ["title", "objective", "constraints", "acceptance", "level"] {
            XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_kanban_create", arguments: base.filter { $0.key != key }), key)
        }
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_kanban_update", arguments: ["tab_id": UUID().uuidString, "ticket_id": "x"]))
    }

    // MARK: Mode

    @MainActor func testTogglingTheModeChangesThePromptThePillAndTheSavedState() throws {
        let (view, agent) = makeView(mode: false)
        var saved: [ChatableTabState] = []
        view.onStateChanged = { saved.append($0) }
        view.submit(prompt: "Bonjour")
        XCTAssertFalse(agent.prompts[0].contains("Kanban"))

        view.setCTOKanbanMode(true)
        XCTAssertEqual(saved.last?.ctoKanban.isEnabled, true)
        XCTAssertTrue(view.settingsPill.marks.contains { $0.symbol == "rectangle.split.3x1" })
        XCTAssertTrue(view.settingsPill.toolTip?.contains("Mode Kanban") == true)

        view.stopCurrentTurn()
        view.submit(prompt: "Ajoute l’export PDF")
        XCTAssertTrue(agent.prompts[1].contains("[Mode Kanban actif — Factory Studio]"), "The full instructions are sent again")

        view.setCTOKanbanMode(false)
        XCTAssertFalse(view.settingsPill.marks.contains { $0.symbol == "rectangle.split.3x1" })
        view.stopCurrentTurn()
        view.submit(prompt: "Suite")
        XCTAssertFalse(agent.prompts[2].contains("Kanban"))
    }

    @MainActor func testModeIsUnavailableOverSSH() {
        let (view, agent) = makeView(mode: false, connection: SSHConnection(name: "radis", host: "radis.example"))
        view.setCTOKanbanMode(true)
        XCTAssertFalse(view.state.ctoKanban.isEnabled)
        XCTAssertThrowsError(try view.ctoKanbanBridge())
        XCTAssertNil(view.makeCTOSettingsController().kanban)
        XCTAssertTrue(agent.prompts.isEmpty)
    }

    @MainActor func testSettingsSwitchDrivesTheModeAndShowsWhetherFactoryStudioIsOpen() async throws {
        let (view, _) = makeView(mode: false)
        let settings = view.makeCTOSettingsController()
        _ = settings.view
        let kanban = try XCTUnwrap(settings.kanban)
        XCTAssertEqual(kanban.modeSwitch.state, .off)
        kanban.modeSwitch.performClick(nil)
        XCTAssertTrue(view.state.ctoKanban.isEnabled)
        try await wait("Ouvert") { kanban.statusLabel.stringValue == "Ouvert" && kanban.openButton.isHidden }

        studio.stop()
        try await Task.sleep(nanoseconds: 100_000_000)
        kanban.checkFactoryStudio()
        try await wait("Fermé") { kanban.statusLabel.stringValue == "Fermé" && !kanban.openButton.isHidden }
        kanban.modeSwitch.performClick(nil)
        XCTAssertFalse(view.state.ctoKanban.isEnabled)
    }

    // MARK: Follow-up

    @MainActor private func track(_ view: ChatableView, _ id: String) async throws {
        let ticket = try await client.board().tickets.first { $0.id.uuidString == id }
        view.trackKanbanTicket(try XCTUnwrap(ticket))
    }

    @MainActor func testCTOIsWokenUpOnceWhenAFollowedTicketIsReady() async throws {
        let (view, agent) = makeView()
        let id = studio.add("Export", project: root.appendingPathComponent("Projects/alpha").path)
        studio.add("Ticket créé à la main", project: root.appendingPathComponent("Projects/alpha").path, status: "merge")
        XCTAssertFalse(view.kanbanWatch.isRunning)
        try await track(view, id)
        XCTAssertTrue(view.kanbanWatch.isRunning)

        studio.change(id, ["status": "in_progress"])
        view.refreshKanbanTickets()
        try await wait("En cours") { view.state.ctoKanban.tracked.first?.column == .inProgress }
        XCTAssertTrue(agent.prompts.isEmpty)

        studio.change(id, ["status": "merge", "branch": "cto/1"])
        view.refreshKanbanTickets()
        try await wait("Réveil") { agent.prompts.count == 1 }
        XCTAssertTrue(agent.prompts[0].contains("[Événement CTO — Tickets Factory Studio"))
        XCTAssertFalse(agent.prompts[0].contains("Ticket créé à la main"))
        XCTAssertEqual(view.transcript.messages.first { $0.role == .system }?.text, "↳ Ticket Export : Fusion")
        agent.complete(0)
        try await wait("Libre") { !view.isRunning }
        view.refreshKanbanTickets()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(agent.prompts.count, 1)

        studio.remove(id)
        view.refreshKanbanTickets()
        try await wait("Supprimé") { view.state.ctoKanban.tracked.isEmpty && !view.kanbanWatch.isRunning }
    }

    @MainActor func testEventsWaitForTheEndOfTheCurrentTurn() async throws {
        let (view, agent) = makeView()
        let id = studio.add("Export", project: root.appendingPathComponent("Projects/alpha").path, status: "in_progress")
        try await track(view, id)
        view.submit(prompt: "Autre sujet")
        studio.change(id, ["needs_attention": true, "error": "Quel format ?"])
        view.refreshKanbanTickets()
        try await wait("En attente") { view.pendingKanbanEvents.count == 1 }
        XCTAssertEqual(agent.prompts.count, 1)
        agent.complete(0)
        try await wait("Réveil") { agent.prompts.count == 2 }
        XCTAssertTrue(agent.prompts[1].contains("- bloqué: Quel format ?"))
    }

    @MainActor func testItsOwnChangesAndAClosedFactoryStudioDoNotWakeCTOUp() async throws {
        let (view, agent) = makeView()
        let id = studio.add("Export", project: root.appendingPathComponent("Projects/alpha").path, status: "in_progress")
        try await track(view, id)
        view.refreshKanbanTickets()
        // The answer under way describes the board from before this change.
        studio.change(id, ["status": "merge"])
        try await track(view, id)
        try await Task.sleep(nanoseconds: 300_000_000)
        view.refreshKanbanTickets()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(agent.prompts.isEmpty)

        studio.stop()
        view.refreshKanbanTickets()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(view.state.ctoKanban.tracked.map(\.column), [.merge])
        XCTAssertTrue(agent.prompts.isEmpty)
        view.setCTOKanbanMode(false)
        XCTAssertFalse(view.kanbanWatch.isRunning)
        XCTAssertEqual(view.state.ctoKanban.tracked.count, 1, "Followed again when the mode comes back")
    }

    // MARK: Rendering

    /// Writes PNGs in both appearances when `CTO_SNAPSHOT_DIR` is set.
    @MainActor func testRenderSnapshots() async throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else { throw XCTSkip("CTO_SNAPSHOT_DIR absent.") }
        defer { NSApplication.shared.appearance = nil }
        for (name, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", .darkAqua)] {
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            let (chat, _) = makeView()
            chat.setCTOWorkerSettings(CTOWorkerSettings(isDynamic: true))
            let settings = chat.makeCTOSettingsController()
            _ = settings.view
            try await wait("Ouvert") { settings.kanban?.statusLabel.stringValue == "Ouvert" }
            settings.view.layoutSubtreeIfNeeded()
            for (view, file, size) in [(settings.view, "cto-kanban-reglages", settings.view.fittingSize), (chat, "cto-kanban-pilule", NSSize(width: 760, height: 420))] as [(NSView, String, NSSize)] {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 200_000_000)
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(file)-\(name).png"))
                window.contentView = nil
            }
        }
    }
}
