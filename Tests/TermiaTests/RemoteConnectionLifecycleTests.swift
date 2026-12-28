import AppKit
import XCTest
@testable import RemoteSSH
@testable import SpacesModule
@testable import ChatableModule
@testable import KanbanModule
@testable import Termia

private final class SpyTurnHandle: ChatableTurnHandle, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var cancelCount = 0
    private(set) var detachCount = 0

    func cancel() {
        lock.withLock { cancelCount += 1 }
    }

    func detach() {
        lock.withLock { detachCount += 1 }
    }
}

private final class SpyAgentClient: ChatableAgentRunning, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var handles: [SpyTurnHandle] = []
    private(set) var requests: [ChatableTurnRequest] = []

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let handle = SpyTurnHandle()
        lock.withLock {
            requests.append(request)
            handles.append(handle)
        }
        return handle
    }
}

final class RemoteConnectionLifecycleTests: XCTestCase {
    private var tempRoot: URL!
    private var suites: [String] = []

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("Mimpli.RemoteLifecycle.\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for suite in suites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func makeSettings(suiteName: String? = nil) throws -> (TermiaSettings, String) {
        let suite = suiteName ?? "Mimpli.RemoteLifecycle.\(UUID())"
        if !suites.contains(suite) { suites.append(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(tempRoot.appendingPathComponent("Projects").path)
        return (settings, suite)
    }

    @MainActor private func makeOffscreenWindow(for controller: WorkspaceController) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1040, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.contentViewController = controller
        window.orderFront(nil)
        return window
    }

    private func pumpMainRunLoop(until predicate: () -> Bool, timeout: TimeInterval = 2.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }

    private func stubOfflineSSH(on controller: WorkspaceController) {
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in
            throw RemoteFailure("Machine distante injoignable.")
        }
        controller.launchRemoteTerminal = { _, _, _ in
            throw RemoteFailure("Machine distante injoignable.")
        }
        controller.publishRemoteSessionHandler = { _, _, _ in }
        controller.terminateRemoteSessionHandler = { _, _, _ in
            throw RemoteFailure("Machine distante injoignable.")
        }
    }

    /// Verifies the full fix for deleting an offline remote machine with attached spaces,
    /// active/archived projects, root/project/moved sessions, archived worktrees, and CTO targets.
    @MainActor func testDeletingOfflineRemoteMachineWithAttachedStateAndCheckingUIEntryPoints() throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))

        let offline = SSHConnection(name: "Serveur HS", host: "offline.invalid", user: "ops", port: 2222, projectsRoot: "/srv")
        let localDir = tempRoot.appendingPathComponent("local-app", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        let remoteSpace = try WorkspaceSpace(name: "Prod", connectionID: offline.id)
        let activeRemoteProject = WorkspaceProject(path: "/srv/api", spaceID: remoteSpace.id, connectionID: offline.id)
        let remoteSession = SessionRecord(title: "Logs")
        remoteSession.connectionID = offline.id
        remoteSession.directory = "/srv/api"
        activeRemoteProject.sessions = [remoteSession]

        let archivedRemoteProject = WorkspaceProject(path: "/srv/old", connectionID: offline.id)
        archivedRemoteProject.archivedAt = Date()

        let localProject = WorkspaceProject(path: localDir.path)
        let movedRemoteSession = SessionRecord(title: "Session déplacée")
        movedRemoteSession.connectionID = offline.id
        movedRemoteSession.directory = "/srv/api"
        let localCTO = ChatableTabState(
            directory: localDir.path,
            mode: .cto,
            ctoTargets: [
                CTOScopeTarget(projectName: "api", path: "/srv/api", connectionID: offline.id, connectionName: offline.name),
                CTOScopeTarget(projectName: "local-app", path: localDir.path, connectionID: nil, connectionName: nil),
            ]
        )
        let localSession = SessionRecord(title: "Local")
        localSession.chatableTabs = [localCTO]
        localProject.sessions = [localSession, movedRemoteSession]

        let rootRemoteSession = SessionRecord(title: "Root SSH")
        rootRemoteSession.connectionID = offline.id
        rootRemoteSession.directory = "/srv"

        let archivedWorktree = ArchivedWorktree(
            id: UUID(),
            name: "Serveur HS / api / worktree",
            workspace: IsolatedWorkspace(path: "/srv/.wt/a", rootPath: "/srv/.wt/a", branch: "termish/a", baseCommit: "abc1234"),
            connectionID: offline.id,
            archivedAt: Date()
        )

        var cto = CTOWorkspace(
            directory: tempRoot.appendingPathComponent("CTO").path,
            folders: [CTOScopeTarget(directory: "/srv/extra", connectionID: offline.id, connectionName: offline.name)]
        )
        cto.conversation.ctoTargets = [
            CTOScopeTarget(projectName: "api", path: "/srv/api", connectionID: offline.id, connectionName: offline.name),
            CTOScopeTarget(directory: "/srv/extra", connectionID: offline.id, connectionName: offline.name),
            CTOScopeTarget(projectName: "local-app", path: localDir.path, connectionID: nil, connectionName: nil),
        ]

        var doc = WorkspaceDocument()
        doc.connections = [offline]
        doc.spaces = [remoteSpace]
        doc.projects = [activeRemoteProject, archivedRemoteProject, localProject]
        doc.sessions = [rootRemoteSession]
        doc.archivedWorktrees = [archivedWorktree]
        doc.cto = cto
        doc.selectedSessionID = remoteSession.id
        try store.save(doc)

        let (settings, suite) = try makeSettings()
        settings.kanbanConnectionID = offline.id
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: controller)
        var terminateCalls = 0
        controller.terminateRemoteSessionHandler = { _, _, _ in terminateCalls += 1 }
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // 1. Direct delete button exists on the machine row in Settings -> Connections.
        controller.showSettings()
        controller.detail.settingsPanel.select(.connections)
        let rowButtons = descendants(of: controller.detail.settingsPanel.connectionsView).compactMap { $0 as? NSButton }
        XCTAssertTrue(
            rowButtons.contains { $0.title == "Supprimer…" || $0.accessibilityLabel() == "Supprimer Serveur HS" },
            "ConnectionsSettingsView must expose a direct delete button on each machine row"
        )

        // 2. Context menu on the rail machine button exposes edit & delete actions.
        let railButton = try XCTUnwrap(controller.rail.machineButton(for: offline.id))
        let railMenu = try XCTUnwrap(railButton.menu(for: NSEvent()))
        XCTAssertTrue(railMenu.items.contains { $0.title == "Modifier la connexion…" })
        XCTAssertTrue(railMenu.items.contains { $0.title == "Supprimer la machine…" })

        // 3. Removing the offline machine succeeds without SSH and leaves zero orphan references.
        let onRemove = try XCTUnwrap(controller.detail.settingsPanel.connectionsView.onRemove)
        XCTAssertNoThrow(try onRemove(offline.id))
        XCTAssertEqual(terminateCalls, 0, "deleting a machine must never issue SSH terminate commands")

        let reloaded = try store.load()
        XCTAssertTrue(reloaded.connections.isEmpty, "deleted machine must not remain or reappear after reload")
        XCTAssertTrue(reloaded.spaces.isEmpty)
        XCTAssertEqual(reloaded.projects.map(\.path), [localDir.path])
        XCTAssertEqual(reloaded.projects.first?.sessions.map(\.title), ["Local"])
        XCTAssertTrue(reloaded.sessions.isEmpty)
        XCTAssertTrue(reloaded.archivedWorktrees.isEmpty)
        XCTAssertEqual(reloaded.cto?.folders.filter { $0.connectionID == offline.id }.count, 0)
        XCTAssertEqual(reloaded.cto?.conversation.ctoTargets?.filter { $0.connectionID == offline.id }.count, 0)
        XCTAssertEqual(reloaded.cto?.conversation.ctoTargets?.count, 1)
        XCTAssertEqual(reloaded.projects.first?.sessions.first?.chatableTabs?.first?.ctoTargets?.count, 1)
        XCTAssertNotEqual(reloaded.selectedSessionID, remoteSession.id)
        XCTAssertNil(settings.kanbanConnectionID)
        XCTAssertNil(controller.activeConnectionID)
        XCTAssertTrue(controller.rail.machineButtons.isEmpty)

        // 4. Reopening the workspace from disk must never bring the deleted machine back.
        let (reloadedSettings, _) = try makeSettings(suiteName: suite)
        let reopened = WorkspaceController(settings: reloadedSettings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: reopened)
        _ = reopened.view
        reopened.loadProjects()
        defer { reopened.stopAll() }
        XCTAssertTrue(reopened.document.connections.isEmpty)
        XCTAssertTrue(reopened.rail.machineButtons.isEmpty)
        XCTAssertNil(reopened.settings.kanbanConnectionID)
        XCTAssertEqual(reopened.document.ctoSections.count, 1, "only Ce Mac remains, no orphan machine section")
    }

    @MainActor func testDeletingMachineFromRailDetachesRunningRemoteWorkersWithoutInterruptingAndPreservesSSHFiles() throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))

        // Synthetic user SSH files inside tempRoot (never touches ~/.ssh).
        let sshDir = tempRoot.appendingPathComponent("fake-ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let fakeKey = sshDir.appendingPathComponent("id_test_ed25519")
        let fakeConfig = sshDir.appendingPathComponent("config")
        try "PRIVATE-KEY-CONTENT".write(to: fakeKey, atomically: true, encoding: .utf8)
        try "Host radis-test\n  HostName radis.invalid\n".write(to: fakeConfig, atomically: true, encoding: .utf8)

        let radis = SSHConnection(
            name: "radis",
            host: "radis.invalid",
            user: "radis",
            identityFile: fakeKey.path,
            projectsRoot: "/srv"
        )
        let remoteProject = WorkspaceProject(path: "/srv/app", connectionID: radis.id)
        let remoteTarget = CTOScopeTarget(projectName: "app", path: "/srv/app", connectionID: radis.id, connectionName: "radis")
        var cto = CTOWorkspace(directory: tempRoot.appendingPathComponent("CTO").path)
        cto.conversation.ctoTargets = [remoteTarget]

        var doc = WorkspaceDocument()
        doc.connections = [radis]
        doc.projects = [remoteProject]
        doc.cto = cto
        try store.save(doc)

        let (settings, _) = try makeSettings()
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: controller)
        let window = makeOffscreenWindow(for: controller)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()

        // Open CTO and launch a remote worker with a spy handle.
        controller.openCTO()
        let chat = try XCTUnwrap(controller.detail.cto.chat)
        let spyClient = SpyAgentClient()
        chat.agentClient = spyClient
        let manager = try XCTUnwrap(chat.ctoManager)
        manager.resolveRemoteFolder = { subpath, root, _ in (root, subpath ?? ".") }
        let worker = try chat.ctoSpawnWorker(CTOWorkerSpawnOptions(path: "app", prompt: "Inspecter les logs"))
        XCTAssertEqual(worker.connectionID, radis.id)
        XCTAssertEqual(spyClient.handles.count, 1)

        // Trigger deletion from the left rail context menu.
        let railButton = try XCTUnwrap(controller.rail.machineButton(for: radis.id))
        let menu = try XCTUnwrap(railButton.menu(for: NSEvent()))
        let removeItem = try XCTUnwrap(menu.item(withTitle: "Supprimer la machine…"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(removeItem.action), to: removeItem.target, from: removeItem))

        let sheet = try XCTUnwrap(window.attachedSheet)
        let sheetText = descendants(of: try XCTUnwrap(sheet.contentView))
            .compactMap { ($0 as? NSTextField)?.stringValue }
            .joined(separator: "\n")
        XCTAssertTrue(sheetText.contains("1 projet"))
        XCTAssertTrue(sheetText.contains("1 worker CTO"))
        XCTAssertTrue(sheetText.contains("détaché sans être interrompu"))
        XCTAssertTrue(sheetText.contains("vos clés ainsi que votre configuration SSH"))

        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil && controller.document.connections.isEmpty })

        XCTAssertTrue(controller.document.connections.isEmpty)
        XCTAssertTrue(chat.ctoListWorkers().isEmpty, "orphan remote workers are cleaned from Termiable")
        XCTAssertEqual(spyClient.handles[0].detachCount, 1, "running remote worker must be detached, never killed")
        XCTAssertEqual(spyClient.handles[0].cancelCount, 0, "deleting a machine must never cancel remote work")
        XCTAssertEqual(try String(contentsOf: fakeKey, encoding: .utf8), "PRIVATE-KEY-CONTENT")
        XCTAssertEqual(try String(contentsOf: fakeConfig, encoding: .utf8), "Host radis-test\n  HostName radis.invalid\n")
        XCTAssertTrue(try store.load().connections.isEmpty)
        XCTAssertNil(ChatableTranscriptStore(url: ChatableTranscriptStore.url(for: chat.state.id, workspaceStore: store)).load().ctoWorkers)
    }

    @MainActor func testDeletingMachineRollsBackCompletelyWhenWorkspaceSaveFails() throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))

        let machine = SSHConnection(name: "Serveur", host: "srv.invalid")
        let localDir = tempRoot.appendingPathComponent("local", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        let localProject = WorkspaceProject(path: localDir.path)
        let movedRemote = SessionRecord(title: "Moved SSH")
        movedRemote.connectionID = machine.id
        let localSession = SessionRecord(title: "Local")
        localSession.chatableTabs = [
            ChatableTabState(
                directory: localDir.path,
                mode: .cto,
                ctoTargets: [CTOScopeTarget(directory: "/srv/app", connectionID: machine.id, connectionName: "Serveur")]
            ),
        ]
        localProject.sessions = [localSession, movedRemote]

        var doc = WorkspaceDocument()
        doc.connections = [machine]
        doc.projects = [WorkspaceProject(path: "/srv/app", connectionID: machine.id), localProject]
        try store.save(doc)

        let (settings, _) = try makeSettings()
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: controller)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // Force store.save to fail by replacing workspace.json with a directory.
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)

        XCTAssertThrowsError(try controller.removeConnection(id: machine.id))
        XCTAssertEqual(controller.document.connections.map(\.id), [machine.id])
        XCTAssertEqual(controller.document.projects.count, 2)
        let survivingLocal = try XCTUnwrap(controller.document.projects.first { $0.path == localDir.path })
        XCTAssertEqual(survivingLocal.sessions.count, 2, "moved remote session must be rolled back on save failure")
        XCTAssertEqual(survivingLocal.sessions.first?.chatableTabs?.first?.ctoTargets?.count, 1,
                       "CTO target mutation must be rolled back on save failure")
    }

    @MainActor func testAddAndEditRemoteMachineRejectsDuplicatesAndPropagatesRename() throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))

        let (settings, _) = try makeSettings()
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: controller)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // 1. Add valid connection.
        let alpha = SSHConnection(name: "Radis", host: "radis.invalid", user: "ops", port: 22, projectsRoot: "/srv")
        try controller.saveConnection(alpha)
        XCTAssertEqual(try store.load().connections.count, 1)

        // 2. Duplicate name (case-insensitive) is refused without partial state.
        let dupName = SSHConnection(name: "radis", host: "other.invalid", user: "ops", port: 22)
        XCTAssertThrowsError(try controller.saveConnection(dupName)) { error in
            XCTAssertTrue(error.localizedDescription.contains("existe déjà"))
        }
        XCTAssertEqual(controller.document.connections.count, 1)

        // 3. Duplicate host + user + port is refused without partial state.
        let dupHost = SSHConnection(name: "Autre nom", host: "RADIS.INVALID", user: "ops", port: 22)
        XCTAssertThrowsError(try controller.saveConnection(dupHost)) { error in
            XCTAssertTrue(error.localizedDescription.contains("existe déjà"))
        }
        XCTAssertEqual(controller.document.connections.count, 1)

        // 4. Attach a CTO folder & remote project, then verify changing host is refused while renaming succeeds.
        let remoteProject = WorkspaceProject(path: "/srv/app", connectionID: alpha.id)
        controller.document.projects.append(remoteProject)
        var cto = CTOWorkspace(
            directory: tempRoot.appendingPathComponent("CTO").path,
            folders: [CTOScopeTarget(directory: "/srv/extra", connectionID: alpha.id, connectionName: "Radis")]
        )
        cto.conversation.ctoTargets = [
            CTOScopeTarget(projectName: "app", path: "/srv/app", connectionID: alpha.id, connectionName: "Radis"),
        ]
        controller.document.cto = cto
        try store.save(controller.document)

        var movedHost = alpha
        movedHost.host = "different.invalid"
        XCTAssertThrowsError(try controller.saveConnection(movedHost)) { error in
            XCTAssertTrue(error.localizedDescription.contains("utilisent cette connexion"))
        }

        var renamed = alpha
        renamed.name = "Mac Mini"
        try controller.saveConnection(renamed)

        let persisted = try store.load()
        XCTAssertEqual(persisted.connections.first?.name, "Mac Mini")
        XCTAssertEqual(persisted.cto?.folders.first?.connectionName, "Mac Mini")
        XCTAssertEqual(persisted.cto?.folders.first?.label, "Mac Mini:extra")
        XCTAssertEqual(persisted.cto?.conversation.ctoTargets?.first?.connectionName, "Mac Mini")
        XCTAssertEqual(persisted.cto?.conversation.ctoTargets?.first?.label, "Mac Mini:app")
    }

    @MainActor func testOfflineRemoteSessionDeletionOffersLocalFallbackAndArchivedProjectCanBeRemoved() throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))

        let offline = SSHConnection(name: "Offline", host: "offline.invalid")
        let project = WorkspaceProject(path: "/srv/app", connectionID: offline.id)
        let session = SessionRecord(title: "Remote shell")
        session.connectionID = offline.id
        session.directory = "/srv/app"
        project.sessions = [session]

        let archived = WorkspaceProject(path: tempRoot.appendingPathComponent("archived-local").path)
        archived.archivedAt = Date()

        var doc = WorkspaceDocument()
        doc.connections = [offline]
        doc.projects = [project, archived]
        doc.selectedSessionID = session.id
        try store.save(doc)

        let (settings, _) = try makeSettings()
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: controller)
        let window = makeOffscreenWindow(for: controller)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()

        let loadedSession = try XCTUnwrap(controller.document.projects.first?.sessions.first)
        controller.deleteSession(loadedSession)
        pumpMainRunLoop(until: { window.attachedSheet != nil })
        let fallbackSheet = try XCTUnwrap(window.attachedSheet)
        let sheetText = descendants(of: try XCTUnwrap(fallbackSheet.contentView))
            .compactMap { ($0 as? NSTextField)?.stringValue }
            .joined(separator: "\n")
        XCTAssertTrue(sheetText.contains("n’ont pas pu être arrêtées"))
        window.endSheet(fallbackSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil && controller.document.projects.first?.sessions.isEmpty == true })

        let afterSessionDelete = try store.load()
        XCTAssertTrue(afterSessionDelete.projects.first?.sessions.isEmpty == true)
        XCTAssertNil(afterSessionDelete.selectedSessionID)

        // Direct removal of an archived project from the ArchivedProjects view.
        controller.showTab(.archivedProjects)
        let removeBtn = try XCTUnwrap(
            descendants(of: controller.detail.archivedProjects.view)
                .compactMap { $0 as? NSButton }
                .first { $0.title == "Retirer…" }
        )
        removeBtn.performClick(nil)
        let confirmSheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(confirmSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil && controller.document.projects.count == 1 })
        XCTAssertEqual(try store.load().projects.count, 1)
    }

    @MainActor func testOrphanRemoteWorktreeArchiveCanBeDiscardedLocallyWithoutSSH() async throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))

        let orphan = ArchivedWorktree(
            id: UUID(),
            name: "Ancienne machine / app",
            workspace: IsolatedWorkspace(path: "/srv/.wt/old", rootPath: "/srv/.wt/old", branch: "termish/old", baseCommit: "deadbee"),
            connectionID: UUID(),
            archivedAt: Date()
        )
        var doc = WorkspaceDocument()
        doc.archivedWorktrees = [orphan]
        try store.save(doc)

        let (settings, _) = try makeSettings()
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        let infos: [WorktreeArchiveInfo] = await withCheckedContinuation { continuation in
            controller.refreshWorktreeArchives { continuation.resume(returning: $0) }
        }
        let info = try XCTUnwrap(infos.first)
        XCTAssertTrue(info.canRemove, "orphan remote archive entry must be clearable locally")

        let error: String? = await withCheckedContinuation { continuation in
            controller.emptyWorktreeArchives([orphan.id]) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(error)
        XCTAssertTrue(try store.load().archivedWorktrees.isEmpty)
    }

    @MainActor func testCreateRenameDeletePersistenceAcrossSpacesProjectsSessionsCTOKanbanAndShortcuts() throws {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: tempRoot.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempRoot.appendingPathComponent("kanban.json"))
        let (settings, suite) = try makeSettings()
        let controller = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)
        stubOfflineSSH(on: controller)
        let window = makeOffscreenWindow(for: controller)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            controller.stopAll()
            window.close()
        }
        controller.loadProjects()

        // 1. Add a remote machine + remote project to ensure removing local items never jumps to remote.
        let remote = SSHConnection(name: "Remote", host: "remote.invalid")
        try controller.saveConnection(remote)
        controller.document.projects.append(WorkspaceProject(path: "/srv/remote-only", connectionID: remote.id))
        try store.save(controller.document)

        // 2. Space create -> rename -> remove (stays on Ce Mac).
        controller.newSpace(on: nil)
        controller.createSpace(named: "Produit")
        let space = try XCTUnwrap(controller.document.spaces.first)
        XCTAssertEqual(try store.load().spaces.map(\.name), ["Produit"])
        controller.renameSpace(space)
        let renameSpaceSheet = try XCTUnwrap(window.attachedSheet)
        let renameField = try XCTUnwrap(descendants(of: try XCTUnwrap(renameSpaceSheet.contentView))
            .compactMap { $0 as? NSTextField }.first { $0.isEditable })
        renameField.stringValue = "Produit Renommé"
        window.endSheet(renameSpaceSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        XCTAssertEqual(try store.load().spaces.first?.name, "Produit Renommé")

        // 3. Local project create -> rename -> remove (files stay on disk; stays on Ce Mac).
        controller.addProject(in: space, on: nil)
        controller.createProject(named: "MonProjet", in: space)
        let project = try XCTUnwrap(controller.document.projects.first { $0.connectionID == nil })
        let projectDiskPath = project.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectDiskPath))

        controller.renameProject(project)
        let renameProjSheet = try XCTUnwrap(window.attachedSheet)
        let projField = try XCTUnwrap(descendants(of: try XCTUnwrap(renameProjSheet.contentView))
            .compactMap { $0 as? NSTextField }.first { $0.isEditable })
        projField.stringValue = "Mon Projet Renommé"
        window.endSheet(renameProjSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        XCTAssertEqual(try store.load().projects.first { $0.id == project.id }?.name, "Mon Projet Renommé")
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectDiskPath))

        controller.removeSpace(space)
        XCTAssertTrue(try store.load().spaces.isEmpty)
        XCTAssertNil(controller.activeConnectionID, "removing a local space must keep the user on Ce Mac")

        // 4. Session create -> delete updates selectedSessionID and persists.
        controller.newSession(in: project)
        let session = try XCTUnwrap(project.sessions.first)
        XCTAssertEqual(try store.load().projects.first { $0.id == project.id }?.sessions.map(\.id), [session.id])
        controller.deleteSession(session)
        XCTAssertTrue(try store.load().projects.first { $0.id == project.id }?.sessions.isEmpty == true)
        XCTAssertNil(try store.load().selectedSessionID)

        // 5. Remove local project -> disk folder preserved & stays on Ce Mac.
        controller.removeProject(project)
        XCTAssertFalse(try store.load().projects.contains { $0.id == project.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectDiskPath))
        XCTAssertNil(controller.activeConnectionID, "removing last local project must not jump to a remote machine")

        // 6. CTO extra folder add -> forget -> reload verification.
        let extraDir = tempRoot.appendingPathComponent("cto-extra", isDirectory: true)
        try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)
        controller.openCTO()
        controller.addCTOFolder(at: extraDir.path, on: nil)
        XCTAssertEqual(try store.load().cto?.conversation.ctoTargets?.count, 1)
        let extraButton = try XCTUnwrap(controller.detail.cto.sidebar.projectButtons.first { $0.title == "cto-extra" })
        extraButton.onForget?()
        XCTAssertTrue(try store.load().cto?.folders.isEmpty == true)
        XCTAssertNil(try store.load().cto?.conversation.ctoTargets)

        // 7. Kanban ticket create -> update -> delete confirmation has non-Return destructive button -> persists.
        controller.showKanban()
        controller.createKanbanTicket(from: KanbanTicketDraft(
            request: "Titre initial\nDétail",
            status: .todo,
            projectID: nil,
            projectName: nil,
            projectPath: nil,
            progress: nil,
            prURL: nil,
            branch: nil,
            jobID: nil,
            paused: false,
            needsAttention: false,
            error: nil
        ))
        let createdTicket = try XCTUnwrap(try kanbanStore.load().document.tickets.first)
        XCTAssertEqual(createdTicket.title, "Titre initial")

        controller.updateKanbanTicket(id: createdTicket.id, draft: KanbanTicketDraft(
            request: "Titre modifié\nDétail",
            status: .todo,
            projectID: nil,
            projectName: nil,
            projectPath: nil,
            progress: nil,
            prURL: nil,
            branch: nil,
            jobID: nil,
            paused: false,
            needsAttention: false,
            error: nil
        ))
        XCTAssertEqual(try kanbanStore.load().document.tickets.first?.title, "Titre modifié")

        let card = try XCTUnwrap(controller.detail.kanban.cardViews(in: .todo).first)
        card.actions.delete(createdTicket.id)
        let kanbanDeleteSheet = try XCTUnwrap(window.attachedSheet)
        let destructive = try XCTUnwrap(
            descendants(of: try XCTUnwrap(kanbanDeleteSheet.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.title == "Supprimer" }
        )
        XCTAssertEqual(destructive.keyEquivalent, "", "destructive Kanban delete button must not bind Return")
        window.endSheet(kanbanDeleteSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        XCTAssertTrue(try kanbanStore.load().document.tickets.isEmpty)

        // 8. Shortcuts setting change & reset persists after re-reading UserDefaults.
        let custom = Shortcut("l", [.command, .shift])
        settings.setShortcut(custom, for: .openCTO)
        let (reloadedSettings, _) = try makeSettings(suiteName: suite)
        XCTAssertEqual(reloadedSettings.shortcut(for: .openCTO), custom)
        reloadedSettings.resetShortcuts()
        let (resetSettings, _) = try makeSettings(suiteName: suite)
        XCTAssertEqual(resetSettings.shortcut(for: .openCTO), ShortcutAction.openCTO.defaultShortcut)
    }
}
