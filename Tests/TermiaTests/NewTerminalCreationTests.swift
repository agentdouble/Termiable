import AppKit
import XCTest
@testable import Termia

@MainActor
final class NewTerminalCreationTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suites: [String] = []

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        suites.removeAll()
        tempDirs.forEach { try? FileManager.default.removeItem(at: $0) }
        tempDirs.removeAll()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-new-terminal-\(UUID())", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testCreateMenuOffersNewTerminalWithShortcutAndOpensImmediateHomeShell() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let project = WorkspaceProject(path: root.path)
        var doc = WorkspaceDocument()
        doc.projects = [project]

        let suite = "Mimpli.NewTerminal.\(UUID())"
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

        // Verify shortcut is free, coherent (Cmd+T), and advertised in the sidebar creation menu.
        XCTAssertEqual(settings.shortcut(for: .newTerminal), Shortcut("t"))
        let menu = controller.sidebar.creationMenu()
        let newTerminalItem = try XCTUnwrap(menu.item(withTitle: "Nouveau terminal"))
        XCTAssertEqual(newTerminalItem.keyEquivalent, "t")
        XCTAssertEqual(newTerminalItem.keyEquivalentModifierMask, .command)

        // Trigger directly from the sidebar creation menu item.
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(newTerminalItem.action), to: newTerminalItem.target, from: newTerminalItem))
        window.layoutIfNeeded()

        // Opens immediately without any composer form or agent.
        XCTAssertNil(controller.composer)
        XCTAssertNil(controller.activeTab)
        XCTAssertEqual(controller.document.sessions.count, 1)
        XCTAssertTrue(controller.document.projects.first?.sessions.isEmpty == true,
                      "New terminal must not be attached to any project")

        let record = try XCTUnwrap(controller.document.sessions.first)
        XCTAssertNil(record.spaceID)
        XCTAssertNil(record.connectionID)
        XCTAssertNil(record.workspace)
        XCTAssertEqual(record.directory, NSHomeDirectory())
        XCTAssertTrue(controller.isSelected(record))
        XCTAssertGreaterThanOrEqual(controller.sidebar.outline.row(forItem: record), 0,
                                    "New terminal remains visible and reachable in the sidebar")

        let run = try XCTUnwrap(controller.runs[record.id])
        XCTAssertNil(run.project)
        XCTAssertEqual(run.workingDirectory, NSHomeDirectory())
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertTrue(pane.terminal.isRunning)
        XCTAssertNil(pane.program)
        XCTAssertNil(pane.resumeConversation)
        XCTAssertNil(record.chatableTabs)
    }

    func testNewTerminalPersistsAndRestoresAcrossRestartInHomeDirectory() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let suite = "Mimpli.NewTerminalRestore.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)

        let firstController = WorkspaceController(settings: settings, store: store)
        _ = firstController.view
        firstController.loadProjects()
        firstController.newTerminal()

        let created = try XCTUnwrap(firstController.document.sessions.first)
        XCTAssertEqual(created.directory, NSHomeDirectory())
        XCTAssertEqual(firstController.document.selectedSessionID, created.id)
        firstController.stopAll()

        // Reload in a brand new controller, simulating app relaunch.
        let secondController = WorkspaceController(settings: settings, store: store)
        defer { secondController.stopAll() }
        _ = secondController.view
        secondController.loadProjects()

        XCTAssertEqual(secondController.document.sessions.map(\.id), [created.id])
        let restored = try XCTUnwrap(secondController.document.sessions.first)
        XCTAssertEqual(restored.directory, NSHomeDirectory())
        XCTAssertNil(secondController.project(containing: restored))
        XCTAssertTrue(secondController.isSelected(restored))
        XCTAssertGreaterThanOrEqual(secondController.sidebar.outline.row(forItem: restored), 0)

        let restoredRun = try XCTUnwrap(secondController.runs[restored.id])
        XCTAssertEqual(restoredRun.workingDirectory, NSHomeDirectory())
        XCTAssertEqual(restoredRun.focusedPane?.savedDirectory, NSHomeDirectory())
        XCTAssertTrue(restoredRun.focusedPane?.terminal.isRunning == true)
    }

    func testNewTerminalFromRemoteMachineSwitchesToLocalHome() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let ssh = SSHConnection(name: "radis", host: "radis.invalid")
        let remoteProject = WorkspaceProject(path: "/srv/app", connectionID: ssh.id)
        var doc = WorkspaceDocument()
        doc.connections = [ssh]
        doc.projects = [remoteProject]

        let suite = "Mimpli.NewTerminalRemote.\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(doc)

        let controller = WorkspaceController(settings: settings, store: store)
        defer { controller.stopAll() }
        _ = controller.view
        controller.loadProjects()
        controller.selectMachine(ssh.id)
        XCTAssertEqual(controller.activeConnectionID, ssh.id)

        controller.newTerminal()
        XCTAssertNil(controller.activeConnectionID)
        let record = try XCTUnwrap(controller.document.sessions.first)
        XCTAssertNil(record.connectionID)
        XCTAssertEqual(record.directory, NSHomeDirectory())
        XCTAssertTrue(controller.isSelected(record))
    }
}
