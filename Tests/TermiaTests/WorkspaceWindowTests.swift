import AppKit
import XCTest
@testable import Termia

final class WorkspaceWindowTests: XCTestCase {
    /// The main window builds its custom split view and floating panel without raising.
    func testMainWindowShowsTheGroundAndTheFloatingPanelUnderATransparentTitleBar() throws {
        _ = NSApplication.shared
        let suite = "Termish.WindowTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = WorkspaceWindow(settings: TermiaSettings(defaults: defaults))
        let window = try XCTUnwrap(controller.window)
        controller.showWindow(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        let split = try XCTUnwrap(controller.workspace.splitView as? GroundSplitView)
        XCTAssertEqual(split.dividerColor, .clear)
        XCTAssertEqual(controller.workspace.splitViewItems.count, 2)

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(try XCTUnwrap(window.contentView))
        XCTAssertEqual(views.filter { $0 is GroundView }.count, 2, "sidebar and detail share the paper")
        let panel = try XCTUnwrap(views.first { $0 is FloatingPanel })
        let frame = panel.convert(panel.bounds, to: nil)
        // Only the terminal lies on the paper: the title band above it stays free for moving the window.
        XCTAssertLessThanOrEqual(frame.maxY, window.contentLayoutRect.maxY)
        XCTAssertGreaterThan(frame.minY, 8)
        XCTAssertLessThan(frame.maxX, window.contentLayoutRect.maxX - 8)
        let sidebar = try XCTUnwrap(controller.workspace.splitViewItems.first?.viewController.view)
        XCTAssertEqual(sidebar.appearance?.name, .darkAqua, "light text on the brown paper in Day and Night")

        // New is a + level with the window buttons, in the column of the rows' + buttons.
        let new = try XCTUnwrap(views.compactMap { $0 as? WorkspaceButton }.first { $0.toolTip == "New" })
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let newFrame = new.convert(new.bounds, to: nil)
        let closeFrame = close.convert(close.bounds, to: nil)
        XCTAssertEqual(newFrame.midY, closeFrame.midY, accuracy: 1)
        XCTAssertGreaterThan(newFrame.minX, closeFrame.maxX + 40)
        XCTAssertLessThan(newFrame.maxX, sidebar.convert(sidebar.bounds, to: nil).maxX)
    }

    func testNewButtonKeepsAVisibleHeaderWhenTheTitleBarIsAbsent() throws {
        _ = NSApplication.shared
        let sidebar = ProjectSidebar()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = sidebar
        defer { window.close() }
        window.layoutIfNeeded()
        sidebar.view.layoutSubtreeIfNeeded()

        let new = try XCTUnwrap(sidebar.view.subviews.compactMap { $0 as? WorkspaceButton }
            .first { $0.toolTip == "New" })
        let scroll = try XCTUnwrap(sidebar.outline.enclosingScrollView)
        let newFrame = new.convert(new.bounds, to: nil)
        let scrollFrame = scroll.convert(scroll.bounds, to: nil)
        let sidebarFrame = sidebar.view.convert(sidebar.view.bounds, to: nil)
        XCTAssertTrue(sidebarFrame.contains(newFrame), "New stays inside the visible sidebar")
        XCTAssertGreaterThanOrEqual(newFrame.minY - scrollFrame.maxY, 4,
                                   "The list reserves a header even without a title-bar safe area")
    }
}
