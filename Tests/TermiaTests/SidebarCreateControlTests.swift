import AppKit
import AppUI
import XCTest
@testable import Termia

@MainActor
final class SidebarCreateControlTests: XCTestCase {
    func testNewSessionTitleFitsTheSidebar() {
        _ = NSApplication.shared
        let control = SidebarCreateControl()
        for (width, expected) in [(SidebarLayout.defaultWidth, "Nouvelle session"), (SidebarLayout.minimumWidth, "Session")] {
            control.frame = NSRect(x: 0, y: 0, width: width - SidebarLayout.gutter * 2, height: 32)
            control.layoutSubtreeIfNeeded()
            let icon = WorkspaceTheme.symbol("plus", size: 12, weight: .semibold, color: .black)?.size.width ?? 0
            let available = control.sessionButton.bounds.width - (10 + icon + 6 + 4)
            let title = control.sessionButton.displayedTitle(in: available)
            XCTAssertEqual(title, expected)
            XCTAssertLessThanOrEqual((title as NSString).size(withAttributes: [.font: WorkspaceTheme.ui(12.5, weight: .medium)]).width,
                                     available)
        }
    }
}
