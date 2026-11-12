import AppKit
import XCTest
@testable import Termia

final class SidebarDraggingTests: XCTestCase {
    func testNativePasteboardDropMovesATerminalIntoTheTargetProject() throws {
        _ = NSApplication.shared
        let project = WorkspaceProject(path: "/tmp/project")
        let terminal = SessionRecord(title: "Terminal")
        var document = WorkspaceDocument()
        document.projects = [project]
        document.sessions = [terminal]
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        sidebar.onDrop = { drop in
            do { _ = try WorkspaceMove.apply(drop, to: &document); return true }
            catch { return false }
        }
        let writer = try XCTUnwrap(sidebar.outlineView(sidebar.outline, pasteboardWriterForItem: terminal))
        let info = DragInfo(source: sidebar.outline)
        defer { info.draggingPasteboard.releaseGlobally() }
        XCTAssertTrue(info.draggingPasteboard.writeObjects([writer]))
        XCTAssertEqual(sidebar.outlineView(sidebar.outline, validateDrop: info, proposedItem: project,
                                           proposedChildIndex: -1), .move)
        XCTAssertTrue(sidebar.outlineView(sidebar.outline, acceptDrop: info, item: project, childIndex: -1))
        XCTAssertTrue(document.sessions.isEmpty)
        XCTAssertTrue(project.sessions.first === terminal)
        XCTAssertEqual(terminal.directory, NSHomeDirectory())
    }

    func testDroppingOnATerminalInsertsAfterItAndRejectsAnotherWindow() throws {
        _ = NSApplication.shared
        let project = WorkspaceProject(path: "/tmp/project")
        let first = SessionRecord(title: "First")
        let dragged = SessionRecord(title: "Dragged")
        project.sessions = [first]
        var document = WorkspaceDocument()
        document.projects = [project]
        document.sessions = [dragged]
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        sidebar.onDrop = { drop in
            do { _ = try WorkspaceMove.apply(drop, to: &document); return true }
            catch { return false }
        }
        let writer = try XCTUnwrap(sidebar.outlineView(sidebar.outline, pasteboardWriterForItem: dragged))
        let info = DragInfo(source: NSOutlineView())
        defer { info.draggingPasteboard.releaseGlobally() }
        XCTAssertTrue(info.draggingPasteboard.writeObjects([writer]))
        XCTAssertFalse(sidebar.outlineView(sidebar.outline, acceptDrop: info, item: first, childIndex: -1))
        XCTAssertEqual(document.sessions.count, 1)
        info.draggingSource = sidebar.outline
        XCTAssertTrue(sidebar.outlineView(sidebar.outline, acceptDrop: info, item: first, childIndex: -1))
        XCTAssertEqual(project.sessions.map(\.id), [first.id, dragged.id])
    }
}

private final class DragInfo: NSObject, NSDraggingInfo {
    var draggingSource: Any?
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(source: Any?) { draggingSource = source }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
