import AppKit
import XCTest
@testable import Termia

final class SidebarDisclosureTests: XCTestCase {
    func testClosingASpaceFoldsEveryProjectAndLeavesOtherSpacesOpen() throws {
        _ = NSApplication.shared
        let space = try WorkspaceSpace(name: "Team")
        let otherSpace = try WorkspaceSpace(name: "Other team")
        let projects = (0..<2).map { WorkspaceProject(path: "/tmp/team-\($0)", spaceID: space.id) }
        let other = WorkspaceProject(path: "/tmp/other", spaceID: otherSpace.id)
        let root = WorkspaceProject(path: "/tmp/root")
        for project in projects + [other, root] {
            project.sessions = [SessionRecord(title: "Terminal")]
        }
        let loose = SessionRecord(title: "Space terminal")
        loose.spaceID = space.id
        var document = WorkspaceDocument()
        document.spaces = [space, otherSpace]
        document.projects = projects + [other, root]
        document.sessions = [loose]
        let saved = try JSONEncoder().encode(document)
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        XCTAssertTrue(projects.allSatisfy { sidebar.outline.isItemExpanded($0) })

        sidebar.outline.collapseItem(space)

        XCTAssertFalse(sidebar.outline.isItemExpanded(space))
        XCTAssertTrue(projects.allSatisfy { !sidebar.outline.isItemExpanded($0) })
        XCTAssertTrue(sidebar.outline.isItemExpanded(otherSpace))
        XCTAssertTrue(sidebar.outline.isItemExpanded(other))
        XCTAssertTrue(sidebar.outline.isItemExpanded(root))
        XCTAssertEqual(sidebar.visibleSessionIDs, Set([other.sessions[0].id, root.sessions[0].id]))

        sidebar.outline.expandItem(space)
        sidebar.update(document, selecting: space)

        XCTAssertTrue(projects.allSatisfy { !sidebar.outline.isItemExpanded($0) })
        XCTAssertEqual(sidebar.visibleSessionIDs, Set([loose.id, other.sessions[0].id, root.sessions[0].id]))
        // Folding only affects the outline; the saved hierarchy and sessions stay intact.
        let before = try JSONSerialization.jsonObject(with: saved) as? NSDictionary
        let after = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? NSDictionary
        XCTAssertEqual(before, after)
    }

    func testSpaceMenuActionReopensTheSpaceWithItsProjectsFolded() throws {
        _ = NSApplication.shared
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: "/tmp/team", spaceID: space.id)
        project.sessions = [SessionRecord(title: "Terminal")]
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        let item = NSMenuItem(title: "Collapse Space", action: #selector(ProjectSidebar.toggleSpaceDisclosure(_:)), keyEquivalent: "")
        item.representedObject = space

        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: sidebar, from: item))
        XCTAssertFalse(sidebar.outline.isItemExpanded(space))
        XCTAssertFalse(sidebar.outline.isItemExpanded(project))
        XCTAssertTrue(sidebar.visibleSessionIDs.isEmpty)

        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: sidebar, from: item))
        XCTAssertTrue(sidebar.outline.isItemExpanded(space))
        XCTAssertFalse(sidebar.outline.isItemExpanded(project))
        sidebar.outline.expandItem(project)
        XCTAssertEqual(sidebar.visibleSessionIDs, [project.sessions[0].id])
    }

    func testFoldingTheSelectedSessionKeepsItsShellRunning() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.Disclosure.\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: folder.path, spaceID: space.id)
        let record = SessionRecord(title: "Running terminal")
        project.sessions = [record]
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: folder.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }
        let sidebar = try XCTUnwrap(controller.splitViewItems.first?.viewController as? ProjectSidebar)
        let loadedSpace = try XCTUnwrap(sidebar.document.spaces.first)
        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertTrue(pane.terminal.isRunning)

        sidebar.outline.collapseItem(loadedSpace)
        sidebar.outline.expandItem(loadedSpace)

        XCTAssertFalse(sidebar.outline.isItemExpanded(sidebar.document.projects[0]))
        XCTAssertTrue(sidebar.visibleSessionIDs.isEmpty)
        XCTAssertTrue(controller.runs[record.id] === run)
        XCTAssertTrue(pane.terminal.isRunning)
        let responsive = expectation(description: "The original shell still accepts commands after folding")
        pane.terminal.onTitle = { if $0 == "disclosure-shell-alive" { responsive.fulfill() } }
        pane.terminal.view.onInput?(Data("printf '\\033]0;disclosure-shell-alive\\007'\n".utf8))
        wait(for: [responsive], timeout: 8)
        XCTAssertEqual(try store.load().projects[0].sessions[0].id, record.id)
    }
}
