import AppKit
import XCTest
@testable import ChatableModule
@testable import Termia

final class CTOScopeSidebarTests: XCTestCase {
    // MARK: State

    func testLocalFoldersAreDeduplicatedWhateverTheirSpelling() {
        var tab = ChatableTabState(directory: "/tmp/root", mode: .cto)
        XCTAssertTrue(tab.addCTOTarget(CTOScopeTarget(directory: "/tmp/api"), primaryConnectionID: nil))
        XCTAssertFalse(tab.addCTOTarget(CTOScopeTarget(directory: "/tmp/api/"), primaryConnectionID: nil))
        XCTAssertFalse(tab.addCTOTarget(CTOScopeTarget(directory: "/tmp/x/../api"), primaryConnectionID: nil))
        XCTAssertEqual(tab.ctoTargets?.map(\.directory), ["/tmp/api"])
        XCTAssertTrue(tab.toggleCTOTarget(CTOScopeTarget(directory: "/tmp/api/"), primaryConnectionID: nil))
        XCTAssertNil(tab.ctoTargets)
    }

    func testTheSamePathOnAnotherMachineIsAnotherFolder() {
        let radis = UUID(), ovh = UUID()
        var tab = ChatableTabState(directory: "/srv/app", mode: .cto)
        for id in [radis, ovh] {
            XCTAssertTrue(tab.toggleCTOTarget(CTOScopeTarget(directory: "/srv/app", connectionID: id), primaryConnectionID: nil))
        }
        XCTAssertEqual(tab.ctoTargets?.count, 2)
        XCTAssertTrue(tab.toggleCTOTarget(CTOScopeTarget(directory: "/srv/app/", connectionID: radis), primaryConnectionID: nil))
        XCTAssertEqual(tab.ctoTargets?.map(\.connectionID), [ovh])
        XCTAssertEqual(tab.ctoMembership(directory: "/srv/app", connectionID: radis, primaryConnectionID: nil), .none)
        XCTAssertEqual(tab.ctoMembership(directory: "/srv/app", connectionID: ovh, primaryConnectionID: nil), .attached)
    }

    func testPrimaryFolderIsNeverATargetAndDirectChatsHaveNone() {
        let machine = UUID()
        var remote = ChatableTabState(directory: "/srv/app", mode: .cto)
        let primary = CTOScopeTarget(directory: "/srv/app/", connectionID: machine)
        XCTAssertEqual(remote.ctoMembership(directory: "/srv/app", connectionID: machine, primaryConnectionID: machine), .primary)
        XCTAssertFalse(remote.toggleCTOTarget(primary, primaryConnectionID: machine))
        XCTAssertFalse(remote.addCTOTarget(primary, primaryConnectionID: machine))
        XCTAssertNil(remote.ctoTargets)
        var direct = ChatableTabState(directory: "/tmp/root")
        XCTAssertFalse(direct.toggleCTOTarget(CTOScopeTarget(directory: "/tmp/api"), primaryConnectionID: nil))
    }

    // MARK: Sidebar

    @MainActor func testProjectRowAndMenuFollowTheMembership() throws {
        _ = NSApplication.shared
        let project = WorkspaceProject(path: "/tmp/project")
        var document = WorkspaceDocument()
        document.projects = [project]
        let sidebar = ProjectSidebar()
        var membership: CTOScopeMembership?
        var toggles = 0
        sidebar.ctoMembership = { _ in membership }
        sidebar.onToggleCTO = { _ in toggles += 1 }
        sidebar.update(document)
        let row = try XCTUnwrap(sidebar.outline.view(atColumn: 0, row: 0, makeIfNecessary: true) as? SidebarRow)
        XCTAssertNil(row.ctoControl, "no CTO, no control")
        func menuItem(_ title: String) -> NSMenuItem? { sidebar.optionsMenu(for: project).items.first { $0.title == title } }
        XCTAssertNil(menuItem("Ajouter au CTO"))

        membership = CTOScopeMembership.none
        sidebar.refreshCTOMembership()
        let control = try XCTUnwrap(row.ctoControl)
        let event = try XCTUnwrap(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0))
        XCTAssertEqual(control.button.alphaValue, 0)
        row.setFrameSize(NSSize(width: 220, height: 29))
        row.mouseEntered(with: event)
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(control.button.alphaValue, 1)
        let hoveredFrame = control.frame
        let title = try XCTUnwrap(row.textField)
        XCTAssertLessThanOrEqual(title.frame.maxX, control.frame.minX)
        control.button.performClick(nil)
        XCTAssertEqual(toggles, 1)
        XCTAssertNotNil(menuItem("Ajouter au CTO"))

        membership = .attached
        sidebar.refreshCTOMembership()
        row.mouseExited(with: event)
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(control.button.alphaValue, 1, "an attached project stays marked")
        XCTAssertEqual(control.button.toolTip, "Retirer du CTO")
        XCTAssertEqual(control.frame, hoveredFrame)
        XCTAssertLessThanOrEqual(title.frame.maxX, control.frame.minX)
        let remove = try XCTUnwrap(menuItem("Retirer du CTO"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(remove.action), to: remove.target, from: remove))
        XCTAssertEqual(toggles, 2)

        membership = .primary
        sidebar.refreshCTOMembership()
        XCTAssertTrue(control.button.isHidden)
        XCTAssertFalse(control.primaryMark.isHidden)
        XCTAssertEqual(menuItem("Dossier principal du CTO")?.isEnabled, false)

        membership = nil
        sidebar.refreshCTOMembership()
        XCTAssertTrue(control.isHidden)
    }

    // MARK: Controller

    @MainActor func testTogglingProjectsUpdatesTheRightCTOAndSurvivesARelaunch() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cto-scope-\(UUID())", isDirectory: true)
        let paths = ["root", "api"].map { folder.appendingPathComponent($0, isDirectory: true) }
        for url in paths { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }

        let connection = SSHConnection(name: "radis", host: "radis.invalid", projectsRoot: "/srv")
        let root = WorkspaceProject(path: paths[0].path), api = WorkspaceProject(path: paths[1].path)
        let remote = WorkspaceProject(path: "/srv/formable", connectionID: connection.id)
        let first = SessionRecord(title: "A"), second = SessionRecord(title: "B")
        let older = ChatableTabState(directory: paths[0].path, mode: .cto)
        let newer = ChatableTabState(directory: paths[0].path, mode: .cto)
        first.chatableTabs = [older]
        first.selectedChatableTabID = older.id
        second.chatableTabs = [newer]
        root.sessions = [first, second]
        var document = WorkspaceDocument()
        document.connections = [connection]
        document.projects = [root, api, remote]
        document.selectedSessionID = first.id
        let store = WorkspaceStore(url: folder.appendingPathComponent("workspace.json"))
        try store.save(document)

        let suite = "Mimpli.CTOScope.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        _ = controller.view
        defer { controller.stopAll() }
        controller.loadProjects()
        let projects = controller.document.projects
        XCTAssertEqual(controller.targetCTOTab()?.tab.id, older.id, "the CTO on screen wins")
        XCTAssertEqual(controller.ctoMembership(of: projects[0]), .primary)

        controller.toggleCTOScope(of: projects[0])
        controller.toggleCTOScope(of: projects[1])
        controller.toggleCTOScope(of: projects[2])
        XCTAssertEqual(controller.ctoMembership(of: projects[1]), .attached)
        XCTAssertEqual(controller.ctoMembership(of: projects[2]), .attached)
        let chat = try XCTUnwrap(controller.chatableViews[older.id])
        XCTAssertEqual(chat.ctoManager?.targets.count, 2, "the next turn dispatches to both folders")

        func savedTargets(_ index: Int) throws -> [CTOScopeTarget]? {
            try store.load().projects[0].sessions[index].chatableTabs?.first?.ctoTargets
        }
        let saved = try XCTUnwrap(savedTargets(0))
        XCTAssertEqual(saved.map(\.directory), [paths[1].path, "/srv/formable"])
        XCTAssertEqual(saved.map(\.connectionID), [nil, connection.id])
        XCTAssertEqual(saved.map(\.connectionName), [nil, "radis"])
        XCTAssertEqual(saved.last?.label, "radis:formable")
        XCTAssertNil(try savedTargets(1))

        controller.toggleCTOScope(of: projects[1])
        XCTAssertEqual(try savedTargets(0)?.map(\.directory), ["/srv/formable"])

        // Another CTO that has no view yet takes over once the first is gone.
        XCTAssertTrue(controller.closeChatableTab(older.id))
        XCTAssertEqual(controller.targetCTOTab()?.tab.id, newer.id)
        XCTAssertNil(controller.chatableViews[newer.id])
        controller.toggleCTOScope(of: projects[2])
        XCTAssertEqual(try savedTargets(1)?.map(\.directory), ["/srv/formable"])

        XCTAssertTrue(controller.closeChatableTab(newer.id))
        XCTAssertNil(controller.ctoMembership(of: projects[1]))
    }

    // MARK: Header

    @MainActor func testFolderBadgeIsAButtonOnlyWithAnAction() {
        _ = NSApplication.shared
        let badge = ChatFolderBadge(symbol: "folder")
        badge.title = "Pilotage"
        let staticWidth = badge.fittingSize.width
        XCTAssertFalse(badge.accessibilityPerformPress())
        var presses = 0
        badge.onPress = { presses += 1 }
        XCTAssertGreaterThan(badge.fittingSize.width, staticWidth, "the pill adds its margins and chevron")
        XCTAssertEqual(badge.accessibilityRole(), .button)
        XCTAssertTrue(badge.accessibilityPerformPress())
        XCTAssertEqual(presses, 1)
    }
}
