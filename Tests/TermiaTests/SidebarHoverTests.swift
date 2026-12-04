import AppKit
import XCTest
@testable import Termia

final class SidebarHoverTests: XCTestCase {
    func testRowActionsAppearOnHoverWithOptionsBeforePlusButtonsAndNoTitleMovement() throws {
        _ = NSApplication.shared
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: "/tmp/project", spaceID: space.id)
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        let sidebar = ProjectSidebar()
        sidebar.update(document)
        let event = try XCTUnwrap(NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, subtype: 0, data1: 0, data2: 0))
        for item in [space as AnyObject, project as AnyObject] {
            let row = try XCTUnwrap(sidebar.outline.view(atColumn: 0, row: sidebar.outline.row(forItem: item),
                                                         makeIfNecessary: true) as? NSTableCellView)
            row.setFrameSize(NSSize(width: 195, height: 29))
            row.layoutSubtreeIfNeeded()
            let buttons = row.subviews.compactMap { $0 as? NSButton }.sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(buttons.count, item is WorkspaceSpace ? 2 : 3)
            XCTAssertTrue(buttons.allSatisfy { $0.alphaValue == 0 })
            XCTAssertTrue(buttons.first?.toolTip?.hasPrefix("Options for") == true)
            let field = try XCTUnwrap(row.textField)
            let unhoveredFrame = field.frame
            XCTAssertEqual(field.alignmentRect(forFrame: unhoveredFrame).maxX, row.bounds.maxX - SidebarLayout.gutter, accuracy: 1)
            row.mouseEntered(with: event)
            row.layoutSubtreeIfNeeded()
            XCTAssertTrue(buttons.allSatisfy { $0.alphaValue == 1 })
            let hoveredFrame = field.frame
            XCTAssertEqual(hoveredFrame.minX, unhoveredFrame.minX, accuracy: 0.5)
            XCTAssertLessThanOrEqual(field.alignmentRect(forFrame: hoveredFrame).maxX, buttons.first!.frame.minX - SidebarLayout.titleGap + 0.5)
            row.mouseExited(with: event)
            row.layoutSubtreeIfNeeded()
            XCTAssertTrue(buttons.allSatisfy { $0.alphaValue == 0 })
            XCTAssertEqual(field.frame, unhoveredFrame)
        }
    }
}
