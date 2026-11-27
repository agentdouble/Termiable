import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class OpenInFinderTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-finder-" + UUID().uuidString)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func rightClickEvent(in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
    }

    func testTerminalPanelContextMenuShowsOpenInFinderAndInvokesCallback() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        let split = TerminalSplitView(id: UUID(), terminal: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = split
        defer { window.close() }

        let event = rightClickEvent(in: window)
        let withoutCallback = try XCTUnwrap(view.menu(for: event))
        XCTAssertNil(withoutCallback.item(withTitle: "Open in Finder"))

        var opened = false
        view.onOpenInFinder = { opened = true }
        let withCallback = try XCTUnwrap(view.menu(for: event))
        let item = try XCTUnwrap(withCallback.item(withTitle: "Open in Finder"))
        _ = item.target?.perform(item.action, with: item)
        XCTAssertTrue(opened)
    }

    func testWorkspaceOpensLiveAgentDirectoryFromTerminalSidebarProjectAndOverview() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let subfolder = root.appendingPathComponent("agent-subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)

        let suite = "Mimpli.OpenInFinderTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let project = WorkspaceProject(path: root.path)
        let localSession = SessionRecord(title: "Agent Session")
        localSession.localTerminalState = LocalTerminalState(
            tabs: [TerminalTabSnapshot(id: localSession.id, number: 1, layout: .pane(localSession.id), activePaneID: localSession.id)],
            selectedTabID: localSession.id,
            panes: [LocalTerminalPane(id: localSession.id, directory: subfolder.path, codexThreadID: nil)]
        )
        project.sessions = [localSession]

        let remoteConnection = SSHConnection(name: "Remote Box", host: "example.invalid")
        let remoteProject = WorkspaceProject(path: "/srv/remote", connectionID: remoteConnection.id)
        let remoteSession = SessionRecord(title: "Remote Session")
        remoteSession.connectionID = remoteConnection.id
        remoteProject.sessions = [remoteSession]

        var doc = WorkspaceDocument()
        doc.connections = [remoteConnection]
        doc.projects = [project, remoteProject]
        doc.selectedSessionID = nil
        try store.save(doc)

        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        var openedURLs: [URL] = []
        controller.openFolderInFinder = { url in
            openedURLs.append(url)
            return true
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.layoutIfNeeded()
        controller.loadProjects()
        defer { controller.stopAll(); window.close() }

        let loadedProject = try XCTUnwrap(controller.document.projects.first { $0.id == project.id })
        let loadedSession = try XCTUnwrap(loadedProject.sessions.first)
        let loadedRemoteProject = try XCTUnwrap(controller.document.projects.first { $0.id == remoteProject.id })
        let loadedRemoteSession = try XCTUnwrap(loadedRemoteProject.sessions.first)

        // Local session before shell starts resolves its saved pane folder
        XCTAssertTrue(controller.isLocalSession(loadedSession))
        XCTAssertEqual(controller.liveDirectory(for: loadedSession), subfolder.path)
        controller.openInFinder(session: loadedSession)
        XCTAssertEqual(openedURLs.last?.path, subfolder.path)

        // Local project opens project folder
        controller.openInFinder(project: loadedProject)
        XCTAssertEqual(openedURLs.last?.path, root.path)

        // Remote session & remote project cannot open in local Finder
        XCTAssertFalse(controller.isLocalSession(loadedRemoteSession))
        XCTAssertNil(controller.liveDirectory(for: loadedRemoteSession))
        let countBeforeRemote = openedURLs.count
        controller.openInFinder(session: loadedRemoteSession)
        controller.openInFinder(project: loadedRemoteProject)
        XCTAssertEqual(openedURLs.count, countBeforeRemote)

        // Sidebar exposes "Open in Finder" for local sessions & projects, hides it for remote
        let localRow = controller.sidebar.outline.row(forItem: loadedSession)
        XCTAssertGreaterThanOrEqual(localRow, 0)
        XCTAssertEqual(controller.sidebar.canOpenSessionInFinder?(loadedSession), true)
        XCTAssertEqual(controller.sidebar.canOpenSessionInFinder?(loadedRemoteSession), false)

        // Open the local session and verify its terminal pane + Agent overview entry wire Open in Finder
        controller.openShell(loadedSession, in: loadedProject)
        let run = try XCTUnwrap(controller.runs[loadedSession.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertNotNil(pane.terminal.view.onOpenInFinder)
        pane.terminal.view.onOpenInFinder?()
        XCTAssertEqual(openedURLs.last?.path, subfolder.path)

        // Simulate agent running in this pane and verify Agent overview card wires Open in Finder
        let vt = Terminal()
        vt.feed("\u{1b}]7501;app=claude:state=working\u{7}".utf8)
        pane.program = try XCTUnwrap(vt.programStatus)
        controller.showAgents()
        let event = rightClickEvent(in: window)
        let terminalMenu = try XCTUnwrap(pane.terminal.view.menu(for: event))
        XCTAssertNotNil(terminalMenu.item(withTitle: "Open in Finder"))
    }
}
