import AppKit
@testable import ChatableModule
import RemoteSSH
import TerminalCore
import XCTest
@testable import Termia

private final class CTOAgentsStubClient: ChatableAgentRunning, @unchecked Sendable {
    final class Handle: ChatableTurnHandle, @unchecked Sendable {
        func cancel() {}
    }
    struct Turn {
        let request: ChatableTurnRequest
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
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
        let turn = Turn(request: request, onUpdate: onUpdate, onComplete: onComplete)
        lock.withLock { recorded.append(turn) }
        return Handle()
    }
}

@MainActor
final class CTOSidebarAgentsTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suites: [String] = []

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        tempDirs.forEach { try? FileManager.default.removeItem(at: $0) }
        tempDirs.removeAll()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-cto-agents-\(UUID())", isDirectory: true)
            .resolvingSymlinksInPath()
        for folder in ["app", "site"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        tempDirs.append(root)
        return root
    }

    private func settle(_ seconds: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testDedicatedCTOWorkersSyncStatesOrderAndOpenCardOnClick() throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let appProject = WorkspaceProject(path: root.appendingPathComponent("app").path)
        let siteProject = WorkspaceProject(path: root.appendingPathComponent("site").path)
        let session = SessionRecord(title: "Terminal")
        appProject.sessions = [session]
        var doc = WorkspaceDocument()
        doc.projects = [appProject, siteProject]
        doc.selectedSessionID = session.id

        let suite = "Mimpli.CTOSidebarAgents.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(doc)

        let controller = WorkspaceController(settings: settings, store: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()
        window.layoutIfNeeded()

        // Open dedicated CTO view and enable both projects.
        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        let client = CTOAgentsStubClient()
        chat.agentClient = client
        chat.ctoCompletionDebounceInterval = 60
        for project in controller.document.projects {
            controller.toggleCTOScope(of: project)
        }
        // Leave CTO to verify clicking a CTO worker navigates back to CTO.
        controller.showProjects()
        XCTAssertNil(controller.activeTab)

        // 1. Add two workers -> both appear in sidebar Agents panel with name, project, CTO origin, and running state.
        let w1 = try chat.ctoSpawnWorker(.init(name: "Refonte UI", path: "app", prompt: "Refonte", agent: .claude))
        let w2 = try chat.ctoSpawnWorker(.init(name: "Tests API", path: "site", prompt: "Tests", agent: .codex))
        window.layoutIfNeeded()

        let items = controller.sidebar.agentsPanel.visibleRowItems
        XCTAssertEqual(items.count, 3, "CTO tab + 2 active workers")
        XCTAssertEqual(Set(items.map(\.id)).count, 3, "No duplicates")
        let row1 = try XCTUnwrap(items.first(where: { $0.id == w1.id }))
        let row2 = try XCTUnwrap(items.first(where: { $0.id == w2.id }))
        XCTAssertEqual(row1.title, "Refonte UI")
        XCTAssertEqual(row1.projectName, "app")
        XCTAssertEqual(row1.state, .working)
        XCTAssertTrue(row1.isCTOWorker)
        XCTAssertEqual(row1.ctoTabID, chat.state.id)
        XCTAssertEqual(row2.title, "Tests API")
        XCTAssertEqual(row2.projectName, "site")
        XCTAssertEqual(row2.state, .working)
        XCTAssertTrue(row2.isCTOWorker)

        // Running workers rank ahead of the idle CTO tab.
        XCTAssertEqual(items.last?.id, chat.state.id)
        XCTAssertEqual(controller.sidebar.agentsPanel.header.accessibilityLabel(), "Agents, 3 en cours")
        XCTAssertFalse(controller.sidebar.view.hasAmbiguousLayout)

        // Row accessibility label clearly identifies CTO origin and project.
        let renderedRow1 = try XCTUnwrap(controller.sidebar.agentsPanel.rowViews.first { $0.item.id == w1.id })
        let a11y = try XCTUnwrap(renderedRow1.accessibilityLabel())
        XCTAssertTrue(a11y.contains("Refonte UI"))
        XCTAssertTrue(a11y.contains("app"))
        XCTAssertTrue(a11y.contains("CTO"))

        // Streaming live updates do not replace rows or cause duplicate entries.
        client.turns[0].onUpdate(.activity("Lecture de App.swift"))
        client.turns[0].onUpdate(.textDelta("En cours"))
        settle(0.2)
        XCTAssertTrue(controller.sidebar.agentsPanel.rowViews.first { $0.item.id == w1.id } === renderedRow1,
                      "Streaming text deltas must not rebuild the sidebar rows")

        // 2. Clicking a CTO worker opens the CTO tab on that worker's card & inspector.
        XCTAssertTrue(renderedRow1.accessibilityPerformPress())
        window.layoutIfNeeded()
        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertEqual(chat.focusedWorkerID, w1.id)
        XCTAssertEqual(chat.inspectedWorkerID, w1.id)

        // 3. State changes: w2 errors -> waits at top; w1 finishes (.done -> closed) -> leaves list!
        client.turns[1].onComplete(.failure("Quota atteint"))
        settle()
        let afterError = controller.sidebar.agentsPanel.visibleRowItems
        XCTAssertEqual(afterError.first?.id, w2.id, "Errored worker moves to top for attention")
        XCTAssertEqual(afterError.first?.state, .error)
        XCTAssertEqual(controller.sidebar.agentsPanel.header.accessibilityLabel(), "Agents, 3 en cours, 1 en attente")

        client.turns[0].onComplete(.success(.init(conversationID: "c-1", responseText: "Fait")))
        settle()
        let afterDone = controller.sidebar.agentsPanel.visibleRowItems
        XCTAssertFalse(afterDone.contains(where: { $0.id == w1.id }), "Finished/closed worker must not clutter the list")
        XCTAssertEqual(afterDone.map(\.id), [w2.id, chat.state.id])
        XCTAssertEqual(controller.sidebar.agentsPanel.header.accessibilityLabel(), "Agents, 2 en cours, 1 en attente")

        // 4. Closing the errored worker removes it from the list and clears waiting badge.
        _ = try chat.ctoCloseWorker(id: w2.id)
        let afterClose = controller.sidebar.agentsPanel.visibleRowItems
        XCTAssertEqual(afterClose.map(\.id), [chat.state.id])
        XCTAssertEqual(controller.sidebar.agentsPanel.header.accessibilityLabel(), "Agents, 1 en cours")

        // 5. Stopping a relaunched worker shows paused state below running workers until closed.
        _ = try chat.ctoRelaunchWorker(id: w1.id, followUp: "Continue")
        _ = try chat.ctoRelaunchWorker(id: w2.id, followUp: "Réessaie")
        _ = try chat.ctoStopWorker(id: w2.id)
        let afterStop = controller.sidebar.agentsPanel.visibleRowItems
        XCTAssertEqual(afterStop.map(\.id), [w1.id, w2.id, chat.state.id],
                       "Running worker ranks ahead of stopped worker and idle CTO tab")
        XCTAssertEqual(afterStop[0].state, .working)
        XCTAssertEqual(afterStop[1].state, .paused)
    }

    func testSessionCTOTabWorkersAppearAndClickingSelectsTheirSessionTab() throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let appProject = WorkspaceProject(path: root.appendingPathComponent("app").path)
        let sessionA = SessionRecord(title: "Session CTO")
        let sessionB = SessionRecord(title: "Autre session")
        appProject.sessions = [sessionA, sessionB]
        var doc = WorkspaceDocument()
        doc.projects = [appProject]
        doc.selectedSessionID = sessionA.id

        let suite = "Mimpli.SessionCTOWorkers.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(doc)

        let controller = WorkspaceController(settings: settings, store: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()
        window.layoutIfNeeded()

        let loadedA = try XCTUnwrap(controller.document.projects.first?.sessions.first)
        let loadedB = try XCTUnwrap(controller.document.projects.first?.sessions.last)
        let runA = try XCTUnwrap(controller.runs[loadedA.id])
        let ctoTab = controller.openChatable(in: runA, directory: root.path, agent: .claude, mode: .cto)
        let chat = try XCTUnwrap(controller.chatableViews[ctoTab.id])
        chat.agentClient = CTOAgentsStubClient()
        chat.ctoCompletionDebounceInterval = 60

        let worker = try chat.ctoSpawnWorker(.init(name: "Audit", path: "app", prompt: "Vérifie", agent: .agy))
        // Switch away to session B.
        controller.selectSessionRecord(loadedB, expanding: controller.document.projects.first)
        controller.render(focus: false)
        XCTAssertTrue(controller.isSelected(loadedB))

        // Worker is still listed and clicking it jumps back to session A's CTO tab on its card.
        let workerRow = try XCTUnwrap(controller.sidebar.agentsPanel.rowViews.first { $0.item.id == worker.id })
        XCTAssertEqual(workerRow.item.projectName, "app")
        XCTAssertEqual(workerRow.item.ctoTabID, ctoTab.id)
        XCTAssertTrue(workerRow.accessibilityPerformPress())
        window.layoutIfNeeded()

        XCTAssertTrue(controller.isSelected(loadedA))
        XCTAssertEqual(loadedA.selectedChatableTabID, ctoTab.id)
        XCTAssertEqual(chat.focusedWorkerID, worker.id)
    }

    func testNewInCTOKeepsWorkersVisibleInSidebarAndWindowsRemoteWorkerIsReferenced() throws {
        _ = NSApplication.shared
        let root = try makeRoot()
        let winConn = SSHConnection(
            name: "windows",
            host: "windows.invalid",
            user: "rekta",
            projectsRoot: "~/Projects",
            platform: .windows
        )
        let winProject = WorkspaceProject(path: "C:\\Users\\rekta\\Projects\\Jeu1", connectionID: winConn.id)
        let localProject = WorkspaceProject(path: root.appendingPathComponent("app").path)
        let session = SessionRecord(title: "Terminal")
        localProject.sessions = [session]
        var doc = WorkspaceDocument()
        doc.connections = [winConn]
        doc.projects = [localProject, winProject]
        doc.selectedSessionID = session.id

        let suite = "Mimpli.CTOSidebarWinAndNew.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(doc)

        let controller = WorkspaceController(settings: settings, store: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()
        window.layoutIfNeeded()

        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        let client = CTOAgentsStubClient()
        chat.agentClient = client
        chat.ctoCompletionDebounceInterval = 60
        chat.ctoManager?.resolveRemoteFolder = { requested, rootDir, _ in
            guard let req = requested, !req.isEmpty, req != "." else {
                return (rootDir, ".")
            }
            return (rootDir + "\\" + req.replacingOccurrences(of: "/", with: "\\"), req)
        }
        for project in controller.document.projects {
            controller.toggleCTOScope(of: project)
        }

        // Spawn a Windows SSH worker targeting windows:Jeu1.
        let winTarget = try XCTUnwrap(chat.state.ctoTargets?.first(where: { $0.connectionID == winConn.id }))
        let winWorker = try chat.ctoSpawnWorker(.init(
            name: "Jeu1 · prototype Battlerite",
            path: ".",
            prompt: "Crée le prototype",
            agent: .claude,
            targetID: winTarget.id
        ))
        window.layoutIfNeeded()

        // Verify the Windows worker is referenced in the sidebar Agents panel with machine + project name.
        let itemsBeforeNew = controller.sidebar.agentsPanel.visibleRowItems
        let winRowBefore = try XCTUnwrap(itemsBeforeNew.first(where: { $0.id == winWorker.id }))
        XCTAssertEqual(winRowBefore.title, "Jeu1 · prototype Battlerite")
        XCTAssertEqual(winRowBefore.machineName, "windows")
        XCTAssertEqual(winRowBefore.connectionID, winConn.id)
        XCTAssertEqual(winRowBefore.projectName, "Jeu1")
        XCTAssertEqual(winRowBefore.state, .working)
        XCTAssertTrue(winRowBefore.isCTOWorker)

        // Now run `/new` in CTO: the Windows worker must remain alive and listed in the sidebar Agents panel.
        chat.submit(prompt: "/new")
        settle()
        window.layoutIfNeeded()

        let itemsAfterNew = controller.sidebar.agentsPanel.visibleRowItems
        let winRowAfter = try XCTUnwrap(itemsAfterNew.first(where: { $0.id == winWorker.id }),
                                        "Windows CTO worker must stay visible in Agents sidebar after /new")
        XCTAssertEqual(winRowAfter.state, .working)
        XCTAssertEqual(winRowAfter.machineName, "windows")
        XCTAssertEqual(winRowAfter.projectName, "Jeu1")

        // Leave CTO and click the preserved worker row -> navigates back to CTO and focuses it.
        controller.showProjects()
        let renderedRow = try XCTUnwrap(controller.sidebar.agentsPanel.rowViews.first { $0.item.id == winWorker.id })
        XCTAssertTrue(renderedRow.accessibilityPerformPress())
        window.layoutIfNeeded()
        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertEqual(chat.focusedWorkerID, winWorker.id)
    }
}
