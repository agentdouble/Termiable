import AppKit
import XCTest
@testable import Termia

final class ArchivedProjectsTests: XCTestCase {
    func testArchivedProjectStaysHiddenAfterReloadAndRestoresToItsSpace() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = TermiaSettings()
        let space = try WorkspaceSpace(name: "Clients")
        let project = WorkspaceProject(path: root.path, spaceID: space.id)
        let session = SessionRecord(title: "Work")
        project.sessions = [session]
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        document.selectedSessionID = session.id
        try store.save(document)

        let first = WorkspaceController(settings: settings, store: store)
        _ = first.view
        first.loadProjects()
        let loaded = try XCTUnwrap(first.document.projects.first)
        let pane = try XCTUnwrap(first.runs[session.id]?.focusedPane)
        XCTAssertTrue(pane.terminal.isRunning)
        first.sidebar.onArchiveProject?(loaded)
        XCTAssertEqual(first.sidebar.outline.row(forItem: loaded), -1)
        XCTAssertTrue(first.document.activeProjects.isEmpty)
        XCTAssertTrue(pane.terminal.isRunning)
        XCTAssertNil(first.document.selectedSessionID)
        XCTAssertNotNil(try store.load().projects.first?.archivedAt)
        first.stopAll()

        let reopened = WorkspaceController(settings: TermiaSettings(), store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = reopened
        defer { window.close() }
        _ = reopened.view
        reopened.loadProjects()
        defer { reopened.stopAll() }
        let archived = try XCTUnwrap(reopened.document.projects.first)
        XCTAssertEqual(reopened.sidebar.outline.row(forItem: archived), -1)
        XCTAssertTrue(reopened.runs.isEmpty)
        reopened.detail.settingsPanel.onShowArchivedProjects?()
        XCTAssertEqual(reopened.controlView, "archived_projects")

        func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let buttons = descendants(of: reopened.detail.archivedProjects.view).compactMap { $0 as? NSButton }
        let restore = try XCTUnwrap(buttons.first { $0.title == "Restaurer" })
        window.layoutIfNeeded()
        let row = try XCTUnwrap(restore.superview)
        XCTAssertGreaterThan(row.bounds.width, 300)
        XCTAssertEqual(restore.frame.maxX, row.bounds.maxX, accuracy: 1)
        restore.performClick(nil)
        XCTAssertEqual(reopened.controlView, "projects")
        XCTAssertTrue(reopened.sidebar.selection as? WorkspaceProject === archived)
        XCTAssertGreaterThanOrEqual(reopened.sidebar.outline.row(forItem: archived), 0)

        let restored = try XCTUnwrap(store.load().projects.first)
        XCTAssertNil(restored.archivedAt)
        XCTAssertEqual(restored.id, project.id)
        XCTAssertEqual(restored.path, project.path)
        XCTAssertEqual(restored.spaceID, space.id)
        XCTAssertEqual(restored.sessions.map(\.id), [session.id])
    }
}
