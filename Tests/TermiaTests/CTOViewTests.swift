import AppKit
import XCTest
@testable import ChatableModule
@testable import Termia

private final class SilentAgentClient: ChatableAgentRunning, @unchecked Sendable {
    private final class Handle: ChatableTurnHandle, @unchecked Sendable { func cancel() {} }
    private let lock = NSLock()
    private var recorded: [(request: ChatableTurnRequest, onComplete: @Sendable (ChatableTurnOutcome) -> Void)] = []
    var requests: [ChatableTurnRequest] { lock.withLock { recorded.map(\.request) } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        lock.withLock { recorded.append((request, onComplete)) }
        return Handle()
    }

    func complete(_ index: Int, text: String = "OK") {
        lock.withLock { recorded[index].onComplete }(.success(ChatableTurnResult(conversationID: "c-\(index)", responseText: text)))
    }
}

/// The dedicated CTO view, its sidebar and its scope made of enabled projects only.
final class CTOViewTests: XCTestCase {
    private var folder: URL!
    private var suites: [String] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cto-view-\(UUID())", isDirectory: true)
        for name in ["root/app/src", "root/site", "elsewhere"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        try? FileManager.default.removeItem(at: folder)
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
    private var store: WorkspaceStore { WorkspaceStore(url: folder.appendingPathComponent("data/workspace.json")) }

    @MainActor private func makeController(_ document: WorkspaceDocument? = nil) throws -> WorkspaceController {
        _ = NSApplication.shared
        if let document { try store.save(document) }
        let suite = "Mimpli.CTOViewTests.\(UUID())"
        suites.append(suite)
        let settings = TermiaSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try settings.setProjectsRoot(path("root"))
        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view
        controller.loadProjects()
        return controller
    }

    private func document() -> (WorkspaceDocument, radis: SSHConnection) {
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        var document = WorkspaceDocument()
        document.connections = [radis]
        document.projects = [WorkspaceProject(path: "/srv/formable", connectionID: radis.id),
                             WorkspaceProject(path: path("root/app")), WorkspaceProject(path: path("root/site"))]
        return (document, radis)
    }

    @MainActor private func button(_ name: String, in controller: WorkspaceController) throws -> CTOProjectButton {
        try XCTUnwrap(controller.detail.cto.sidebar.projectButtons.first { $0.title == name })
    }

    // MARK: View

    @MainActor func testRailOpensTheDedicatedViewWithoutASessionOrTheProjectsRoot() throws {
        let controller = try makeController(document().0)
        defer { controller.stopAll() }
        XCTAssertFalse(controller.rail.ctoButton.isActive)
        controller.rail.ctoButton.performClick(nil)

        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertEqual(controller.controlView, "cto")
        XCTAssertTrue(controller.rail.ctoButton.isActive)
        XCTAssertFalse(controller.rail.projectsButton.isActive)
        XCTAssertTrue(controller.document.activeSessions.isEmpty, "no session stands for the CTO")
        XCTAssertTrue(controller.runs.isEmpty)
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        XCTAssertTrue(chat.isDescendant(of: controller.detail.view))
        XCTAssertTrue(controller.detail.cto.sidebar.isDescendant(of: controller.sidebar.view))
        XCTAssertNil(chat.state.ctoTargets, "nothing is open before the user says so")
        XCTAssertFalse(chat.state.directory.hasPrefix(path("root")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: chat.state.directory))
        XCTAssertEqual(controller.sidebarAgentItems().map(\.id), [chat.state.id])

        // Leaving and coming back finds the same conversation.
        controller.rail.settingsButton.performClick(nil)
        XCTAssertFalse(controller.rail.ctoButton.isActive)
        XCTAssertNil(chat.window)
        XCTAssertFalse(controller.detail.cto.sidebar.isDescendant(of: controller.sidebar.view))
        controller.openAgentPane(sessionID: chat.state.id, paneID: chat.state.id)
        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertTrue(controller.detail.cto.chat === chat)
        controller.openCTO()
        XCTAssertEqual(controller.activeTab, .cto)
        controller.showProjects()
        XCTAssertNil(controller.activeTab)
    }

    @MainActor func testViewIsReachableThroughTheControlTool() async throws {
        let controller = try makeController(document().0)
        defer { controller.stopAll() }
        XCTAssertTrue(controller.controlSnapshot()["cto"] is NSNull)
        _ = try await controller.performControl("mimpli_view", arguments: ["view": "cto"])
        XCTAssertEqual(controller.activeTab, .cto)
        let snapshot = try XCTUnwrap(controller.controlSnapshot()["cto"] as? [String: Any])
        let id = try XCTUnwrap(snapshot["tab_id"] as? String)
        controller.showProjects()
        _ = try await controller.performControl("mimpli_select", arguments: ["kind": "tab", "id": id])
        XCTAssertEqual(controller.activeTab, .cto)
    }

    // MARK: Projects

    @MainActor func testSidebarSwitchesLocalAndSSHProjectsAndSurvivesARelaunch() throws {
        let (document, radis) = document()
        var controller = try makeController(document)
        controller.openCTO()
        let sidebar = controller.detail.cto.sidebar
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["app", "site", "formable"])
        XCTAssertEqual(Set(sidebar.addButtons.keys), [nil, radis.id])
        XCTAssertEqual(sidebar.projectButtons.map(\.isOn), [false, false, false])

        let remote = try button("formable", in: controller)
        remote.performClick(nil)
        try button("app", in: controller).performClick(nil)
        XCTAssertTrue(try button("formable", in: controller) === remote, "rows are kept, with the keyboard focus")
        XCTAssertTrue(remote.isOn)
        XCTAssertEqual(remote.accessibilityValue() as? Int, 1)
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        XCTAssertEqual(chat.ctoManager?.targets.map(\.label), ["radis:formable", "app"])
        XCTAssertEqual(chat.ctoManager?.targets.map(\.connectionID), [radis.id, nil])
        // The project tree speaks of the same CTO.
        let projects = controller.document.projects
        XCTAssertEqual(projects.map { controller.ctoMembership(of: $0) }, [.attached, .attached, CTOScopeMembership.none])
        controller.toggleCTOScope(of: projects[2])
        XCTAssertTrue(try button("site", in: controller).isOn)
        try button("app", in: controller).performClick(nil)
        controller.stopAll()

        controller = try makeController()
        defer { controller.stopAll() }
        XCTAssertNil(controller.activeTab)
        controller.openCTO()
        XCTAssertEqual(controller.detail.cto.chat?.state.id, chat.state.id)
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.isOn), [false, true, true])
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.map(\.label), ["radis:formable", "site"])
    }

    @MainActor func testExtraFoldersStayListedAndAnArchivedProjectNeverStaysOpenUnseen() throws {
        let (document, radis) = document()
        let controller = try makeController(document)
        defer { controller.stopAll() }
        controller.openCTO()
        controller.addCTOFolder(at: path("elsewhere"), on: nil)
        controller.addCTOFolder(at: "/opt/tools", on: radis)
        controller.addCTOFolder(at: path("root/app") + "/", on: nil)
        let sidebar = controller.detail.cto.sidebar
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["app", "site", "elsewhere", "formable", "tools"])
        XCTAssertEqual(sidebar.projectButtons.map(\.isOn), [true, false, true, false, true])
        XCTAssertEqual(controller.document.projects.count, 3, "a folder is not a project")
        XCTAssertEqual(try button("app", in: controller).menu(for: NSEvent())?.items.map(\.title),
                       ["Archiver le projet", "Retirer le projet…"])

        try button("elsewhere", in: controller).performClick(nil)
        XCTAssertFalse(try button("elsewhere", in: controller).isOn)
        let tools = try button("tools", in: controller)
        tools.onForget?()
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["app", "site", "elsewhere", "formable"])
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.map(\.directory), [path("root/app")])

        controller.document.projects[1].archivedAt = Date()
        controller.updateSidebar(selecting: nil)
        XCTAssertTrue(try button("app", in: controller).isOn, "still authorized, so still shown")
        try button("app", in: controller).performClick(nil)
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["site", "elsewhere", "formable"])
        XCTAssertNil(controller.detail.cto.chat?.state.ctoTargets)
    }

    // MARK: Workers

    @MainActor func testSpawnToolReachesEnabledProjectsOnly() async throws {
        let controller = try makeController(document().0)
        defer { controller.stopAll() }
        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        let client = SilentAgentClient()
        chat.agentClient = client
        func spawn(_ extra: [String: Any]) async throws -> [String: Any] {
            try await controller.performControl("mimpli_cto_worker_spawn", arguments: extra.merging(
                ["tab_id": chat.state.id.uuidString, "prompt": "Fais"], uniquingKeysWith: { a, _ in a }))
        }
        func assertRefused(_ extra: [String: Any], _ expected: CTOWorkerError, line: UInt = #line) async {
            do { _ = try await spawn(extra); XCTFail("refusal expected", line: line) }
            catch { XCTAssertEqual(error as? CTOWorkerError, expected, line: line) }
        }
        await assertRefused(["path": "app"], .noProjectEnabled)

        try button("app", in: controller).performClick(nil)
        let alone = try await spawn(["path": "src"])
        XCTAssertEqual(alone["directory"] as? String, path("root/app/src"), "a single project needs no name")

        try button("site", in: controller).performClick(nil)
        let site = try await spawn(["target_id": controller.document.projects[2].id.uuidString, "path": "."])
        XCTAssertEqual(site["directory"] as? String, path("root/site"))
        let app = try await spawn(["path": "app/src"])
        XCTAssertEqual(app["directory"] as? String, path("root/app/src"))
        await assertRefused(["path": "."], .projectRequired(["app", "site"]))
        do { _ = try await spawn(["path": path("elsewhere")]); XCTFail("refusal expected") }
        catch { XCTAssertEqual(error as? CTOScopeError, .outsideRoot(path("elsewhere"))) }
        XCTAssertEqual(client.requests.count, 3)
    }

    func testRemoteProjectFirstThenItsWorkerFollowsTheProjectSwitch() throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        let formable = CTOScopeTarget(projectName: "formable", path: "/srv/formable", connectionID: radis.id, connectionName: "radis")
        let app = CTOScopeTarget(projectName: "app", path: path("root/app"), connectionID: nil, connectionName: nil)
        let client = SilentAgentClient()
        let manager = CTOWorkerManager(tabID: UUID(), rootDirectory: folder.path, connection: nil, agentClient: client)
        manager.projectsOnly = true
        manager.targets = [formable, app]
        manager.connectionResolver = { $0 == radis.id ? radis : nil }
        manager.resolveRemoteFolder = { subpath, root, _ in (root, subpath ?? ".") }

        let remote = try manager.spawnWorker(.init(path: "formable", prompt: "Fais"))
        XCTAssertEqual(remote.directory, "/srv/formable")
        XCTAssertEqual(remote.name, "radis:formable")
        XCTAssertEqual(client.requests[0].connection?.id, radis.id)
        let local = try manager.spawnWorker(.init(path: "app", prompt: "Fais"))
        XCTAssertNil(local.connectionID)
        XCTAssertNil(client.requests[1].connection)

        _ = try manager.stopWorker(id: remote.id)
        manager.targets = [app]
        XCTAssertThrowsError(try manager.sendToWorker(id: remote.id, prompt: "Suite")) {
            XCTAssertEqual($0 as? CTOWorkerError, .projectDisabled("radis:formable"))
        }
        manager.targets = [app, formable]
        XCTAssertNoThrow(try manager.sendToWorker(id: remote.id, prompt: "Suite"))
        _ = try manager.stopWorker(id: remote.id)
        manager.connectionResolver = { _ in nil }
        XCTAssertThrowsError(try manager.sendToWorker(id: remote.id, prompt: "Suite"), "never resumed on this Mac") {
            XCTAssertEqual($0 as? CTOWorkerError, .missingSSHConnection("radis"))
        }
    }

    func testAmbiguousNamesAreRefusedAndTheDeepestFolderWins() throws {
        let radis = UUID(), ovh = UUID()
        func target(_ name: String, _ path: String, _ machine: (UUID, String)? = nil) -> CTOScopeTarget {
            CTOScopeTarget(projectName: name, path: path, connectionID: machine?.0, connectionName: machine?.1)
        }
        let onRadis = target("app", "/srv/app", (radis, "radis")), onOvh = target("app", "/srv/app", (ovh, "ovh"))
        func resolve(_ path: String?, _ targets: [CTOScopeTarget], connection: UUID? = nil) throws -> CTOProjectScope.Match {
            try CTOProjectScope.resolve(path: path, targetID: nil, connectionID: connection, targets: targets)
        }
        let twins = [onRadis, onOvh]
        for path in ["app", "/srv/app/api"] {
            XCTAssertThrowsError(try resolve(path, twins)) {
                XCTAssertEqual($0 as? CTOWorkerError, .projectRequired(["radis:app", "ovh:app"]))
            }
        }
        XCTAssertEqual(try resolve("ovh:app/api", twins), .init(target: onOvh, subpath: "api"))
        XCTAssertEqual(try resolve("app", twins, connection: radis), .init(target: onRadis, subpath: "."))
        // The exact label of the local project settles it.
        let local = target("app", "/tmp/app")
        XCTAssertEqual(try resolve("app", twins + [local]).target, local)

        let mono = target("mono", "/tmp/mono"), web = target("web", "/tmp/mono/web")
        XCTAssertEqual(try resolve("/tmp/mono/web/src", [mono, web]).target, web)
        XCTAssertEqual(try resolve("/tmp/mono/api", [mono, web]).target, mono)
        XCTAssertThrowsError(try resolve("/tmp/monolith", [mono, web]))
        XCTAssertThrowsError(try resolve("/srv/app/../secret", twins))
    }

    // MARK: Conversation

    @MainActor func testConversationKnowsTheEnabledProjectsAtEveryTurn() async throws {
        let controller = try makeController(document().0)
        defer { controller.stopAll() }
        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        let client = SilentAgentClient()
        chat.agentClient = client

        chat.submit(prompt: "Bonjour")
        XCTAssertTrue(client.requests[0].prompt.contains("Aucun projet n’est activé"))
        XCTAssertTrue(client.requests[0].prompt.contains("barre latérale"))
        XCTAssertFalse(client.requests[0].prompt.contains(path("root")))
        XCTAssertEqual(client.requests[0].additionalDirectories, [])
        client.complete(0)
        try await Task.sleep(nanoseconds: 80_000_000)

        try button("app", in: controller).performClick(nil)
        try button("formable", in: controller).performClick(nil)
        chat.submit(prompt: "Et maintenant ?")
        let prompt = client.requests[1].prompt
        XCTAssertFalse(prompt.contains("[Contexte CTO"))
        XCTAssertTrue(prompt.contains(controller.document.projects[1].id.uuidString))
        XCTAssertTrue(prompt.contains("/srv/formable"))
        XCTAssertFalse(prompt.contains(path("root/site")))
        XCTAssertEqual(client.requests[1].directory, chat.state.directory)
        XCTAssertEqual(client.requests[1].additionalDirectories, [path("root/app")])
        let arguments = ChatableCLIClient.localArguments(for: client.requests[1]).arguments
        XCTAssertEqual(arguments.firstIndex(of: "--add-dir").map { arguments[$0 + 1] }, path("root/app"))
    }

    // MARK: Compatibility

    @MainActor func testCTOTabsOfSessionsStillOpenAndKeepTheirFolder() async throws {
        var (document, _) = document()
        let session = SessionRecord(title: "Pilotage")
        // A tab as saved before the dedicated view existed.
        let saved = #"{"id":"\#(UUID().uuidString)","directory":"\#(path("root"))","agent":"claude","mode":"cto","title":"CTO · Point du jour"}"#
        let tab = try JSONDecoder().decode(ChatableTabState.self, from: Data(saved.utf8))
        XCTAssertFalse(tab.ctoProjectsOnly)
        session.chatableTabs = [tab]
        document.projects[1].sessions = [session]
        document.selectedSessionID = session.id
        let controller = try makeController(document)
        defer { controller.stopAll() }

        controller.openCTO()
        XCTAssertNotEqual(controller.detail.cto.chat?.state.id, tab.id)
        let entry = try XCTUnwrap(controller.detail.cto.sidebar.conversationButtons.first)
        XCTAssertEqual(entry.title, "Point du jour")
        XCTAssertEqual(entry.toolTip, "app · Pilotage")
        entry.performClick(nil)
        XCTAssertNil(controller.activeTab)
        XCTAssertEqual(controller.selectedRun?.record.selectedChatableTabID, tab.id)
        XCTAssertEqual(controller.targetCTOTab()?.tab.id, tab.id, "the CTO on screen receives the projects")

        let chat = try XCTUnwrap(controller.chatableViews[tab.id])
        chat.agentClient = SilentAgentClient()
        let worker = try await controller.performControl("mimpli_cto_worker_spawn", arguments: [
            "tab_id": tab.id.uuidString, "path": "site", "prompt": "Fais"])
        XCTAssertEqual(worker["directory"] as? String, path("root/site"), "its folder still covers the subfolders")
    }

    func testWorkspacesSavedBeforeTheViewStillLoad() throws {
        let data = Data(#"{"projects":[],"spaces":[],"kanban_file":"/tmp/legacy-kanban.json","softwareFactory":{"enabled":true}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(WorkspaceDocument.self, from: data).cto)
        XCTAssertEqual(ChatableTabState(directory: "/tmp/CTO", mode: .cto, ctoProjectsOnly: true).tabTitle, "CTO")

        let suite = "Mimpli.LegacyDefaults.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(UUID().uuidString, forKey: "kanbanConnectionID")
        defaults.set(["rejected"], forKey: "collapsedKanbanColumns")
        let settings = TermiaSettings(defaults: defaults)
        XCTAssertEqual(settings.projectsRoot, TermiaSettings.defaultRoot)
    }

    @MainActor func testCTODetailedRepliesPreferenceSurvivesWorkspaceRelaunch() throws {
        var controller = try makeController(document().0)
        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        XCTAssertFalse(chat.isDetailedRepliesEnabled)
        chat.detailedRepliesButton.performClick(nil)
        XCTAssertTrue(chat.isDetailedRepliesEnabled)
        controller.stopAll()

        controller = try makeController()
        defer { controller.stopAll() }
        controller.openCTO()
        let reloaded = try XCTUnwrap(controller.detail.cto.chat)
        XCTAssertTrue(reloaded.isDetailedRepliesEnabled)
        XCTAssertTrue(reloaded.detailedRepliesButton.emphasized)
    }

    // MARK: Collapsible Machine Groups

    @MainActor func testSingleMachineSectionCollapsesAndShowsDiscreteActiveCountBadge() throws {
        var doc = WorkspaceDocument()
        doc.projects = [WorkspaceProject(path: path("root/app")), WorkspaceProject(path: path("root/site"))]
        let controller = try makeController(doc)
        defer { controller.stopAll() }
        controller.openCTO()

        let sidebar = controller.detail.cto.sidebar
        let localHeader = try XCTUnwrap(sidebar.sectionHeaders[nil])
        XCTAssertEqual(sidebar.sectionHeaders.count, 1)
        XCTAssertFalse(localHeader.isCollapsed)
        XCTAssertFalse(localHeader.chevronView.isHidden)
        XCTAssertTrue(localHeader.activeCountBadge.isHidden)
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["app", "site"])

        // Collapse with 0 enabled projects: rows hide and no active badge is shown.
        localHeader.toggleButton.performClick(nil)
        let foldedEmpty = try XCTUnwrap(sidebar.sectionHeaders[nil])
        XCTAssertTrue(foldedEmpty.isCollapsed)
        XCTAssertEqual(sidebar.projectButtons, [])
        XCTAssertTrue(foldedEmpty.activeCountBadge.isHidden)

        // Enable one project while collapsed: badge appears with count 1.
        controller.toggleCTOScope(of: controller.document.projects[0])
        XCTAssertFalse(foldedEmpty.activeCountBadge.isHidden)
        XCTAssertEqual(foldedEmpty.activeCountBadge.count, 1)
        XCTAssertEqual(foldedEmpty.enabledCount, 1)
        XCTAssertEqual(sidebar.projectButtons, [], "toggling scope must keep the group collapsed")

        // Enable the second project while collapsed: badge increments to 2.
        controller.toggleCTOScope(of: controller.document.projects[1])
        XCTAssertEqual(foldedEmpty.activeCountBadge.count, 2)

        // Expand again: both rows return checked and badge hides.
        foldedEmpty.toggleButton.performClick(nil)
        let expanded = try XCTUnwrap(sidebar.sectionHeaders[nil])
        XCTAssertFalse(expanded.isCollapsed)
        XCTAssertTrue(expanded.activeCountBadge.isHidden)
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["app", "site"])
        XCTAssertEqual(sidebar.projectButtons.map(\.isOn), [true, true])
    }

    @MainActor func testMultipleMachinesCollapseIndependentlyPersistAcrossRelaunchAndHandleEdgeCases() throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        let codein = SSHConnection(name: "codein", host: "codein.invalid", projectsRoot: "/srv")
        var doc = WorkspaceDocument()
        doc.connections = [radis, codein]
        doc.projects = [
            WorkspaceProject(path: path("root/app")),
            WorkspaceProject(path: path("root/site")),
            WorkspaceProject(path: "/srv/formable", connectionID: radis.id),
        ]

        let suite = "Mimpli.CTOViewTests.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        func openFreshController(seeding: WorkspaceDocument? = nil) throws -> WorkspaceController {
            if let seeding { try store.save(seeding) }
            let settings = TermiaSettings(defaults: defaults)
            try settings.setProjectsRoot(path("root"))
            let controller = WorkspaceController(settings: settings, store: store)
            _ = controller.view
            controller.loadProjects()
            return controller
        }

        let first = try openFreshController(seeding: doc)
        first.openCTO()
        let sidebar1 = first.detail.cto.sidebar

        // Empty remote machine (`codein`) cannot be collapsed, hides chevron, and keeps its `+` button.
        let codeinHeader = try XCTUnwrap(sidebar1.sectionHeaders[codein.id])
        XCTAssertFalse(codeinHeader.toggleButton.isEnabled)
        XCTAssertTrue(codeinHeader.chevronView.isHidden)
        XCTAssertNotNil(sidebar1.addButtons[codein.id])
        codeinHeader.toggleButton.performClick(nil)
        XCTAssertFalse(sidebar1.isMachineCollapsed(codein.id))

        // Enable one local and one remote project, then collapse `radis` only.
        try button("app", in: first).performClick(nil)
        try button("formable", in: first).performClick(nil)
        try XCTUnwrap(sidebar1.sectionHeaders[radis.id]).toggleButton.performClick(nil)

        XCTAssertFalse(sidebar1.isMachineCollapsed(nil))
        XCTAssertTrue(sidebar1.isMachineCollapsed(radis.id))
        XCTAssertEqual(sidebar1.projectButtons.map(\.title), ["app", "site"])
        let radisFolded = try XCTUnwrap(sidebar1.sectionHeaders[radis.id])
        XCTAssertFalse(radisFolded.activeCountBadge.isHidden)
        XCTAssertEqual(radisFolded.activeCountBadge.count, 1)

        // Adding a folder to a collapsed machine automatically expands it so the user sees it immediately.
        first.addCTOFolder(at: "/opt/tools", on: radis)
        XCTAssertFalse(sidebar1.isMachineCollapsed(radis.id))
        XCTAssertEqual(sidebar1.projectButtons.map(\.title), ["app", "site", "formable", "tools"])

        // Collapse local machine (`Ce Mac`), then relaunch and verify persistence.
        try XCTUnwrap(sidebar1.sectionHeaders[nil]).toggleButton.performClick(nil)
        XCTAssertTrue(sidebar1.isMachineCollapsed(nil))
        XCTAssertEqual(sidebar1.projectButtons.map(\.title), ["formable", "tools"])
        first.stopAll()

        let second = try openFreshController()
        defer { second.stopAll() }
        second.openCTO()
        let sidebar2 = second.detail.cto.sidebar
        XCTAssertTrue(sidebar2.isMachineCollapsed(nil), "collapsed state must persist across launches")
        XCTAssertFalse(sidebar2.isMachineCollapsed(radis.id))
        XCTAssertEqual(sidebar2.projectButtons.map(\.title), ["formable", "tools"])
        let persistedLocal = try XCTUnwrap(sidebar2.sectionHeaders[nil])
        XCTAssertFalse(persistedLocal.activeCountBadge.isHidden)
        XCTAssertEqual(persistedLocal.activeCountBadge.count, 1)

        // Removing the only enabled local project drops the badge; removing all local projects disables collapse.
        let localProjects = second.document.projects.filter { $0.connectionID == nil }
        second.removeProject(localProjects[0])
        XCTAssertTrue(try XCTUnwrap(sidebar2.sectionHeaders[nil]).activeCountBadge.isHidden)
        second.removeProject(localProjects[1])
        let emptyLocal = try XCTUnwrap(sidebar2.sectionHeaders[nil])
        XCTAssertFalse(emptyLocal.toggleButton.isEnabled)
        XCTAssertTrue(emptyLocal.chevronView.isHidden)

        // Deleting a collapsed remote connection clears its stored collapsed key.
        try XCTUnwrap(sidebar2.sectionHeaders[radis.id]).toggleButton.performClick(nil)
        XCTAssertTrue(second.settings.ctoCollapsedMachineKeys.contains(radis.id.uuidString))
        try second.removeConnection(id: radis.id)
        XCTAssertFalse(second.settings.ctoCollapsedMachineKeys.contains(radis.id.uuidString))
        XCTAssertNil(sidebar2.sectionHeaders[radis.id])
    }

    @MainActor func testUnavailableOrphanMachineSectionStillCollapsesWithoutAddButton() throws {
        let orphanID = UUID()
        let orphanTarget = CTOScopeTarget(directory: "/srv/legacy", connectionID: orphanID, connectionName: "ancien-vps")
        var doc = WorkspaceDocument()
        var cto = CTOWorkspace(directory: path("data/CTO"), folders: [orphanTarget])
        cto.conversation.ctoTargets = [orphanTarget]
        doc.cto = cto

        let sidebar = CTOSidebarView(frame: NSRect(x: 0, y: 0, width: SidebarLayout.defaultWidth, height: 320))
        sidebar.update(doc.ctoSections, conversations: []) { _ in .systemOrange }

        let header = try XCTUnwrap(sidebar.sectionHeaders[orphanID])
        XCTAssertNil(header.addButton)
        XCTAssertTrue(header.toggleButton.isEnabled)
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["legacy"])

        header.toggleButton.performClick(nil)
        let collapsed = try XCTUnwrap(sidebar.sectionHeaders[orphanID])
        XCTAssertTrue(collapsed.isCollapsed)
        XCTAssertEqual(sidebar.projectButtons, [])
        XCTAssertFalse(collapsed.activeCountBadge.isHidden)
        XCTAssertEqual(collapsed.activeCountBadge.count, 1)
    }

    // MARK: Archive, Restore & Remove from CTO Sidebar

    @MainActor func testCTOSidebarArchiveUnchecksScopePersistsAndRestoresLocalAndSSHProjects() throws {
        let (doc, radis) = document()
        let first = try makeController(doc)
        let initialSelection = first.document.projects.first { $0.path == path("root/site") }
        first.updateSidebar(selecting: initialSelection)
        first.openCTO()

        let sidebar = first.detail.cto.sidebar
        XCTAssertNil(sidebar.archivedSectionHeader, "archived section stays hidden when empty")

        // Hover reveals the discreet options button; menu exposes Archive & Remove for projects only.
        let appButton = try button("app", in: first)
        XCTAssertEqual(appButton.moreButton.alphaValue, 0)
        appButton.setHovered(true)
        XCTAssertEqual(appButton.moreButton.alphaValue, 1)
        appButton.setHovered(false)
        XCTAssertEqual(appButton.moreButton.alphaValue, 0)

        first.addCTOFolder(at: path("elsewhere"), on: nil)
        XCTAssertEqual(try button("elsewhere", in: first).contextMenu().items.map(\.title), ["Retirer de la liste"])
        XCTAssertEqual(appButton.contextMenu().items.map(\.title), ["Archiver le projet", "Retirer le projet…"])

        // Enable both local (`app`) and SSH (`formable`) projects in CTO scope.
        try button("app", in: first).performClick(nil)
        try button("formable", in: first).performClick(nil)
        XCTAssertEqual(Set(first.detail.cto.chat?.ctoManager?.targets.map(\.label) ?? []), Set(["app", "elsewhere", "radis:formable"]))

        // Archive local `app` through its context menu item.
        let archiveApp = try XCTUnwrap(try button("app", in: first).contextMenu().items.first { $0.title == "Archiver le projet" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(archiveApp.action), to: archiveApp.target, from: archiveApp))

        XCTAssertEqual(first.activeTab, .cto, "archiving from CTO stays in CTO view")
        XCTAssertFalse(sidebar.projectButtons.contains { $0.title == "app" })
        XCTAssertFalse(first.detail.cto.chat?.ctoManager?.targets.contains { $0.directory == path("root/app") } == true,
                       "archiving automatically unchecks the project from CTO scope")
        XCTAssertEqual(first.sidebar.outline.row(forItem: first.document.projects.first { $0.path == path("root/app") } as Any), -1)

        // Leaving CTO and returning preserves the pre-existing main sidebar selection.
        first.showProjects()
        XCTAssertTrue(first.sidebar.selection as? WorkspaceProject === initialSelection, "existing main sidebar selection is preserved")
        first.openCTO()

        // Archived section appears collapsed by default with count (1).
        let archivedHeader1 = try XCTUnwrap(sidebar.archivedSectionHeader)
        XCTAssertEqual(archivedHeader1.titleLabel.stringValue, "Archivés (1)")
        XCTAssertFalse(sidebar.isArchivedSectionExpanded)
        XCTAssertTrue(sidebar.archivedProjectRows.isEmpty)

        // Archive SSH project `formable` as well.
        let archiveRemote = try XCTUnwrap(try button("formable", in: first).contextMenu().items.first { $0.title == "Archiver le projet" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(archiveRemote.action), to: archiveRemote.target, from: archiveRemote))
        XCTAssertFalse(first.detail.cto.chat?.ctoManager?.targets.contains { $0.connectionID == radis.id && $0.directory == "/srv/formable" } == true)
        XCTAssertEqual(sidebar.archivedSectionHeader?.titleLabel.stringValue, "Archivés (2)")

        // Expand archived section and inspect rows.
        sidebar.archivedSectionHeader?.performClick(nil)
        XCTAssertTrue(sidebar.isArchivedSectionExpanded)
        XCTAssertEqual(sidebar.archivedProjectRows.map(\.project.name), ["formable", "app"])
        XCTAssertEqual(sidebar.archivedProjectRows[0].project.machineName, "radis")
        XCTAssertEqual(sidebar.archivedProjectRows[0].contextMenu().items.map(\.title), ["Restaurer le projet", "Retirer le projet…"])
        first.stopAll()

        // Relaunch and verify persistence of archived state and unchecked CTO scope.
        let second = try makeController()
        defer { second.stopAll() }
        second.openCTO()
        let sidebar2 = second.detail.cto.sidebar
        XCTAssertEqual(sidebar2.projectButtons.map(\.title), ["site", "elsewhere"])
        XCTAssertEqual(second.detail.cto.chat?.ctoManager?.targets.map(\.directory), [path("elsewhere")])
        XCTAssertEqual(sidebar2.archivedSectionHeader?.titleLabel.stringValue, "Archivés (2)")
        XCTAssertFalse(sidebar2.isArchivedSectionExpanded)

        // Expand and restore SSH project `formable` in one click.
        sidebar2.archivedSectionHeader?.performClick(nil)
        let remoteRow = try XCTUnwrap(sidebar2.archivedProjectRows.first { $0.project.name == "formable" })
        remoteRow.restoreButton.performClick(nil)

        XCTAssertEqual(second.activeTab, .cto, "restoring from CTO sidebar stays in CTO view")
        XCTAssertTrue(sidebar2.projectButtons.contains { $0.title == "formable" && !$0.isOn })
        XCTAssertEqual(sidebar2.archivedSectionHeader?.titleLabel.stringValue, "Archivés (1)")
        let persistedRemote = try XCTUnwrap(try store.load().projects.first { $0.path == "/srv/formable" })
        XCTAssertNil(persistedRemote.archivedAt)

        // Restore local project `app`; archived section disappears when empty.
        let localRow = try XCTUnwrap(sidebar2.archivedProjectRows.first { $0.project.name == "app" })
        localRow.restoreButton.performClick(nil)
        XCTAssertNil(sidebar2.archivedSectionHeader)
        XCTAssertTrue(sidebar2.archivedProjectRows.isEmpty)
        XCTAssertTrue(sidebar2.projectButtons.contains { $0.title == "app" && !$0.isOn })
        XCTAssertEqual(try store.load().activeProjects.count, 3)
    }

    @MainActor func testCTOSidebarRemoveProjectFromActiveAndArchivedNeverDeletesDiskFiles() throws {
        let sentinel = folder.appendingPathComponent("root/app/keep.txt")
        try Data("important".utf8).write(to: sentinel)

        let controller = try makeController(document().0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.stopAll()
            window.close()
        }
        controller.openCTO()

        let sidebar = controller.detail.cto.sidebar
        let appProject = try XCTUnwrap(controller.document.projects.first { $0.path == path("root/app") })
        let siteProject = try XCTUnwrap(controller.document.projects.first { $0.path == path("root/site") })

        // Archive `site` first, then remove `app` (active) and `site` (archived).
        controller.setProjectArchived(siteProject, archived: true)
        XCTAssertEqual(sidebar.archivedSectionHeader?.titleLabel.stringValue, "Archivés (1)")
        sidebar.archivedSectionHeader?.performClick(nil)
        XCTAssertEqual(sidebar.archivedProjectRows.map(\.project.id), [siteProject.id])

        // Trigger removal callback via CTO sidebar (removing `app` directly through controller.removeProject to bypass modal sheet).
        try button("app", in: controller).performClick(nil)
        XCTAssertTrue(controller.detail.cto.chat?.ctoManager?.targets.contains { $0.id == appProject.id } == true)
        controller.removeProject(appProject)
        XCTAssertFalse(controller.document.projects.contains { $0.id == appProject.id })
        XCTAssertFalse(sidebar.projectButtons.contains { $0.title == "app" })
        XCTAssertFalse(controller.detail.cto.chat?.ctoManager?.targets.contains { $0.id == appProject.id } == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path), "project folder and files must never be deleted on disk")

        // Remove archived `site` as well.
        controller.removeProject(siteProject)
        XCTAssertFalse(controller.document.projects.contains { $0.id == siteProject.id })
        XCTAssertNil(sidebar.archivedSectionHeader)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("root/site")), "archived project folder must remain on disk")
        XCTAssertEqual(try store.load().projects.map(\.name), ["formable"])
    }
}
