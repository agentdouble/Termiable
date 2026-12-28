import AppKit
@testable import ChatableModule
import RemoteSSH
import XCTest
@testable import Termia

/// This Mac and remote machines in the header, the rail and the CTO sidebar.
@MainActor
final class MachinePresentationTests: XCTestCase {
    private func makeWorkspace(connections: [SSHConnection] = []) throws -> (WorkspaceController, NSWindow) {
        _ = NSApplication.shared
        let suite = "Mimpli.MachinePresentation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-machines-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = WorkspaceStore(url: root.appendingPathComponent("workspaces.json"))
        var document = WorkspaceDocument()
        document.connections = connections
        try store.save(document)
        let workspace = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = workspace
        window.setContentSize(NSSize(width: 1040, height: 640))
        workspace.loadProjects()
        window.layoutIfNeeded()
        return (workspace, window)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }

    private func assertHeaderIsClear(_ workspace: WorkspaceController, of control: NSView, _ step: String,
                                     line: UInt = #line) {
        let header = workspace.header
        XCTAssertLessThanOrEqual(frame(header).maxX, frame(control).minX, step, line: line)
        if header.showsMachine {
            XCTAssertLessThanOrEqual(frame(header.machineLabel).maxX, frame(workspace.sidebar.view).maxX, step, line: line)
        }
    }

    func testFoldedSidebarHidesTheMachineAndLeavesTheScopeButtonOfCTOClear() throws {
        let (workspace, window) = try makeWorkspace()
        defer { window.close() }
        workspace.openCTO()
        window.layoutIfNeeded()
        let scope = try XCTUnwrap(descendants(workspace.detail.view).first {
            $0.accessibilityIdentifier() == "chatable.cto.scopeButton"
        })
        for folded in [true, false, true] {
            workspace.toggleSidebar(nil)
            window.layoutIfNeeded()
            XCTAssertEqual(workspace.sidebarSplitItem?.isCollapsed, folded)
            XCTAssertFalse(workspace.header.showsMachine)
            assertHeaderIsClear(workspace, of: scope, "folded: \(folded)")
        }
        XCTAssertEqual(frame(workspace.header).width, WorkspaceHeader.buttonHeight, accuracy: 1)
    }

    /// The longest name at the narrowest width is where the header runs out of room.
    func testMachineNameStaysInsideTheSidebarOutsideCTO() throws {
        let long = SSHConnection(name: "serveur-de-compilation-partagé-de-l’équipe", host: "long.invalid")
        let (workspace, window) = try makeWorkspace(connections: [long])
        defer { window.close() }
        for width in [SidebarLayout.minimumWidth, SidebarLayout.maximumWidth] {
            workspace.sidebarWidth.constant = width
            for id in [nil, long.id] {
                workspace.selectMachine(id)
                window.layoutIfNeeded()
                XCTAssertTrue(workspace.header.showsMachine)
                assertHeaderIsClear(workspace, of: workspace.detail.view, "open at \(width)")

                workspace.toggleSidebar(nil)
                window.layoutIfNeeded()
                XCTAssertFalse(workspace.header.showsMachine, "a folded sidebar has no title")
                XCTAssertLessThanOrEqual(frame(workspace.header).maxX,
                                         frame(workspace.detail.view).minX + max(12, workspace.detail.headerInset))
                workspace.toggleSidebar(nil)
                window.layoutIfNeeded()
                XCTAssertTrue(workspace.header.showsMachine)
            }
        }
    }

    func testHeaderNamesTheMachineOnlyWhileItsProjectsAreListed() throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid")
        let (workspace, window) = try makeWorkspace(connections: [radis])
        defer { window.close() }
        let header = workspace.header
        XCTAssertEqual(header.machine, MachinePresentation(nil, in: [radis]))
        XCTAssertEqual(header.machineLabel.stringValue, "Ce Mac")

        workspace.selectMachine(radis.id)
        XCTAssertEqual(header.machineLabel.stringValue, "radis", "the name is shown as the user wrote it")
        XCTAssertEqual(header.machine?.isRemote, true)

        for tab in [WorkspaceTab.cto, .kanban, .settings, .archivedProjects] {
            workspace.showTab(tab)
            XCTAssertNil(header.machine, "\(tab) spans every machine")
            XCTAssertFalse(header.showsMachine)
            // A background refresh must not bring the name back.
            workspace.updateSidebar(selecting: nil)
            XCTAssertFalse(header.showsMachine)
        }
        workspace.showTab(.factory)
        XCTAssertEqual(header.machine?.name, "radis", "SoftwareFactory keeps the project tree")
        workspace.leaveTab()
        XCTAssertEqual(header.machine?.name, "radis")
    }

    func testRemoteMachinesLookDifferentFromThisMac() throws {
        let machines = ["codein", "radis"].map { SSHConnection(name: $0, host: "\($0).invalid") }
        let local = MachinePresentation(nil, in: machines)
        let remotes = machines.map { MachinePresentation($0, in: machines) }
        XCTAssertFalse(local.isRemote)
        XCTAssertEqual(local.accessibilityLabel, "Ce Mac")
        for remote in remotes {
            XCTAssertNotEqual(remote.symbol, local.symbol)
            XCTAssertNotEqual(remote.color, local.color)
            XCTAssertEqual(remote.accessibilityLabel, "\(remote.name), machine distante")
        }
        XCTAssertNotEqual(remotes[0].color, remotes[1].color)
        for symbol in [local.symbol, remotes[0].symbol] {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
        }

        let rail = WorkspaceRail()
        _ = rail.view
        rail.updateMachines(machines, activeConnectionID: nil)
        XCTAssertEqual(rail.projectsButton.symbolName, MachinePresentation.localSymbol)
        XCTAssertEqual(rail.machineButtons.map { $0.accessibilityLabel() }, remotes.map(\.accessibilityLabel))
        XCTAssertEqual(rail.machineButtons.map(\.accentColor), remotes.map(\.color))
    }

    func testCTOListsRemoteFoldersUnderTheirMachineOnTheSameAxes() throws {
        let radis = SSHConnection(name: "radis", host: "radis.invalid")
        var document = WorkspaceDocument()
        document.connections = [radis]
        document.projects = [WorkspaceProject(path: "/tmp/site"), WorkspaceProject(path: "/srv/formable", connectionID: radis.id)]
        XCTAssertEqual(document.ctoSections.map(\.title), ["Ce Mac", "radis"])
        XCTAssertEqual(document.ctoSections.map { $0.rows.map(\.target.nameWithoutMachine) }, [["site"], ["formable"]])

        let sidebar = CTOSidebarView(frame: NSRect(x: 0, y: 0, width: SidebarLayout.minimumWidth, height: 400))
        sidebar.update(document.ctoSections, conversations: []) { _ in .systemTeal }
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.projectButtons.map(\.title), ["site", "formable"])
        XCTAssertEqual(sidebar.machineIcons.map(\.contentTintColor), [WorkspaceTheme.muted, .systemTeal])
        for (icon, row) in zip(sidebar.machineIcons, sidebar.projectButtons) {
            XCTAssertEqual(icon.convert(icon.bounds, to: sidebar).midX,
                           row.convert(row.bounds, to: sidebar).minX + CTOProjectButton.checkboxCenter, accuracy: 1)
        }
    }

    func testAgentCardsAndSidebarRowsShareMachineAccentColorsAcrossLocalAndSSH() throws {
        _ = NSApplication.shared
        let agentia = SSHConnection(name: "agentia", host: "agentia.invalid")
        let windows = SSHConnection(name: "windows", host: "windows.invalid")
        let connections = [agentia, windows]

        let localColor = WorkspaceMachineAccent.color(forConnectionID: nil, name: nil, in: connections)
        let agentiaColor = WorkspaceMachineAccent.color(forConnectionID: agentia.id, name: agentia.name, in: connections)
        let windowsColor = WorkspaceMachineAccent.color(forConnectionID: windows.id, name: windows.name, in: connections)

        XCTAssertEqual(localColor, WorkspaceMachineAccent.local)
        XCTAssertEqual(agentiaColor, WorkspaceMachineAccent.color(for: agentia.id, in: connections))
        XCTAssertEqual(windowsColor, WorkspaceMachineAccent.color(for: windows.id, in: connections))
        XCTAssertNotEqual(localColor, agentiaColor)
        XCTAssertNotEqual(localColor, windowsColor)
        XCTAssertNotEqual(agentiaColor, windowsColor)

        // Removed/unresolved connections still receive deterministic colors instead of collapsing to a single color.
        let orphanA = WorkspaceMachineAccent.color(forConnectionID: UUID(), name: "agentia", in: [])
        let orphanB = WorkspaceMachineAccent.color(forConnectionID: UUID(), name: "agentia", in: [])
        XCTAssertEqual(orphanA, orphanB)

        // CTO top bar + CTO conversation cards + sidebar Agents list all share the same machine accent.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-machine-cards-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let localWorker = CTOWorkerRecord(
            name: "Local UI",
            agent: .claude,
            relativePath: "termia",
            directory: root.path,
            status: .running,
            liveActivity: "Édition des cartes"
        )
        let agentiaWorker = CTOWorkerRecord(
            name: "API Agentia",
            agent: .codex,
            relativePath: "backend",
            directory: "/srv/backend",
            connectionID: agentia.id,
            connectionName: agentia.name,
            status: .running,
            liveActivity: "Tests d’intégration"
        )
        let windowsWorker = CTOWorkerRecord(
            name: "Build Windows",
            agent: .agy,
            relativePath: "win",
            directory: "C:\\src\\win",
            connectionID: windows.id,
            connectionName: windows.name,
            status: .running,
            liveActivity: "Compilation"
        )

        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        var doc = ChatableTranscriptDocument()
        doc.ctoWorkers = [localWorker, agentiaWorker, windowsWorker]
        doc.messages = [localWorker, agentiaWorker, windowsWorker].map {
            ChatableMessage(role: .workerCard, agent: $0.agent, text: $0.name, workerID: $0.id)
        }
        try store.save(doc)

        let tab = ChatableTabState(directory: root.path, agent: .claude, mode: .cto)
        let chat = ChatableView(state: tab, connection: nil, transcriptStore: store)
        // Setting availableConnectionsProvider after init refreshes existing worker cards.
        chat.availableConnectionsProvider = { connections }

        let barByID = Dictionary(uniqueKeysWithValues: chat.activeWorkersBar.cards.map { ($0.worker.id, $0) })
        XCTAssertEqual(barByID[localWorker.id]?.machineAccentColor, localColor)
        XCTAssertEqual(barByID[agentiaWorker.id]?.machineAccentColor, agentiaColor)
        XCTAssertEqual(barByID[windowsWorker.id]?.machineAccentColor, windowsColor)

        XCTAssertEqual(chat.activeWorkerCardRows[localWorker.id]?.first?.machineAccentColor, localColor)
        XCTAssertEqual(chat.activeWorkerCardRows[agentiaWorker.id]?.first?.machineAccentColor, agentiaColor)
        XCTAssertEqual(chat.activeWorkerCardRows[windowsWorker.id]?.first?.machineAccentColor, windowsColor)

        // The rounded card surface must stay strictly inside the row bounds so its corners and border are never clipped.
        let card = try XCTUnwrap(chat.activeWorkerCardRows[localWorker.id]?.first)
        chat.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        chat.layoutSubtreeIfNeeded()
        XCTAssertEqual(card.cardSurface.frame, card.bounds)
        XCTAssertGreaterThan(card.cardSurface.layer?.cornerRadius ?? 0, 0)
        XCTAssertGreaterThan(card.cardSurface.layer?.borderWidth ?? 0, 0)
        XCTAssertEqual(card.cardSurface.layer?.masksToBounds, true)

        let panel = SidebarAgentsPanel()
        panel.accentColorForItem = { item in
            WorkspaceMachineAccent.color(forConnectionID: item.connectionID, name: item.machineName, in: connections)
        }
        let now = Date()
        panel.update([
            SidebarAgentItem(id: localWorker.id, sessionID: UUID(), agent: .claude, title: localWorker.name, subtitle: nil, machineName: nil, connectionID: nil, state: .working, stateChangedAt: now, isSelected: false, ctoTabID: tab.id),
            SidebarAgentItem(id: agentiaWorker.id, sessionID: UUID(), agent: .codex, title: agentiaWorker.name, subtitle: nil, machineName: agentia.name, connectionID: agentia.id, state: .working, stateChangedAt: now, isSelected: false, ctoTabID: tab.id),
            SidebarAgentItem(id: windowsWorker.id, sessionID: UUID(), agent: .agy, title: windowsWorker.name, subtitle: nil, machineName: windows.name, connectionID: windows.id, state: .working, stateChangedAt: now, isSelected: false, ctoTabID: tab.id),
        ])
        let rowsByID = Dictionary(uniqueKeysWithValues: panel.rowViews.map { ($0.item.id, $0) })
        XCTAssertEqual(rowsByID[localWorker.id]?.accentColor, localColor)
        XCTAssertEqual(rowsByID[agentiaWorker.id]?.accentColor, agentiaColor)
        XCTAssertEqual(rowsByID[windowsWorker.id]?.accentColor, windowsColor)
    }
}
