import AppKit
import AppUI
import XCTest
@testable import Termia

@MainActor
final class SidebarCreateControlTests: XCTestCase {
    func testNewSessionTitleFitsTheNarrowestSidebar() {
        _ = NSApplication.shared
        let control = SidebarCreateControl()
        // 190 pt is the sidebar's minimum width.
        control.frame = NSRect(x: 0, y: 0, width: 190 - SidebarLayout.gutter * 2, height: 32)
        control.layoutSubtreeIfNeeded()
        let title = (control.sessionButton.title as NSString).size(withAttributes: [.font: WorkspaceTheme.ui(12.5, weight: .medium)])
        let icon = WorkspaceTheme.symbol("plus", size: 12, weight: .semibold, color: .black)?.size.width ?? 0
        XCTAssertLessThanOrEqual(10 + icon + 7 + title.width + 4, control.sessionButton.bounds.width)
    }
}
