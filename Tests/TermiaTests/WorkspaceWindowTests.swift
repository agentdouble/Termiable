import AppKit
import XCTest
@testable import Termia

final class WorkspaceWindowTests: XCTestCase {
    /// The main window builds its custom split view and floating panel without raising.
    func testMainWindowShowsTheSkyAndTheFloatingPanelUnderATransparentTitleBar() throws {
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
        let split = try XCTUnwrap(controller.workspace.splitView as? SkySplitView)
        XCTAssertEqual(split.dividerColor, .clear)
        XCTAssertEqual(controller.workspace.splitViewItems.count, 2)

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(try XCTUnwrap(window.contentView))
        XCTAssertEqual(views.filter { $0 is SkyView }.count, 2, "sidebar and detail share the sky")
        let panel = try XCTUnwrap(views.first { $0 is FloatingPanel })
        let frame = panel.convert(panel.bounds, to: nil)
        // Only the terminal floats in the sky: the title band above it stays free for moving the window.
        XCTAssertLessThanOrEqual(frame.maxY, window.contentLayoutRect.maxY)
        XCTAssertGreaterThan(frame.minY, 8)
        XCTAssertLessThan(frame.maxX, window.contentLayoutRect.maxX - 8)
        let sidebar = try XCTUnwrap(controller.workspace.splitViewItems.first?.viewController.view)
        XCTAssertEqual(sidebar.appearance?.name, .darkAqua, "light text on the sky in Day and Night")

        // The sidebar toggle, then New, follow the traffic lights on their axis.
        let header = controller.workspace.header
        let toggle = header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil)
        let new = header.new.convert(header.new.bounds, to: nil)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let closeFrame = close.convert(close.bounds, to: nil)
        let zoomFrame = zoom.convert(zoom.bounds, to: nil)
        XCTAssertEqual(header.new.accessibilityLabel(), "New")
        XCTAssertEqual(new.size, toggle.size, "New matches the sidebar toggle")
        XCTAssertEqual(toggle.midY, closeFrame.midY, accuracy: 1)
        XCTAssertEqual(new.midY, closeFrame.midY, accuracy: 1)
        XCTAssertGreaterThan(toggle.minX, zoomFrame.maxX + 4)
        XCTAssertLessThan(toggle.minX, zoomFrame.maxX + 20)
        XCTAssertEqual(new.minX - toggle.maxX, 6, accuracy: 1)
        XCTAssertLessThan(new.maxX, sidebar.convert(sidebar.bounds, to: nil).maxX)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
        XCTAssertLessThanOrEqual(frame.maxY, min(toggle.minY, new.minY), "the panel stays under the header")
        XCTAssertEqual(header.sidebarToggle.accessibilityLabel(), "Hide Sidebar")

        // Collapsing the sidebar leaves both controls where they were, above the panel.
        header.sidebarToggle.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertEqual(controller.workspace.splitViewItems.first?.isCollapsed, true)
        XCTAssertTrue(controller.workspace.settings.sidebarCollapsed)
        XCTAssertEqual(header.sidebarToggle.accessibilityLabel(), "Show Sidebar")
        XCTAssertFalse(header.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil), toggle)
        XCTAssertEqual(header.new.convert(header.new.bounds, to: nil), new)
        let collapsedPanel = panel.convert(panel.bounds, to: nil)
        XCTAssertLessThan(collapsedPanel.minX, toggle.minX, "the panel widened under the header")
        XCTAssertLessThanOrEqual(collapsedPanel.maxY, min(toggle.minY, new.minY))

        header.sidebarToggle.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertEqual(controller.workspace.splitViewItems.first?.isCollapsed, false)
        XCTAssertFalse(controller.workspace.settings.sidebarCollapsed)
        XCTAssertEqual(header.sidebarToggle.accessibilityLabel(), "Hide Sidebar")
    }

    /// Full screen hides the title bar and its safe area: the header keeps the same band,
    /// with the toggle on the sidebar gutter, and neither the list nor the panel slides under it.
    func testHeaderKeepsItsBandWhenTheTitleBarIsAbsent() throws {
        _ = NSApplication.shared
        let suite = "Mimpli.HeaderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-header-\(UUID()).json"))
        let workspace = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = workspace
        defer { window.close() }
        window.setContentSize(NSSize(width: 1040, height: 640))
        window.layoutIfNeeded()

        let header = workspace.header
        let toggle = header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil)
        let new = header.new.convert(header.new.bounds, to: nil)
        let top = try XCTUnwrap(window.contentView).bounds.height
        XCTAssertEqual(top - toggle.midY, WorkspaceHeader.bandHeight / 2, accuracy: 1)
        XCTAssertEqual(new.midY, toggle.midY, accuracy: 1)
        XCTAssertEqual(toggle.minX, 7, accuracy: 1, "the toggle glyph sits on the sidebar gutter")
        XCTAssertGreaterThan(new.minX, toggle.maxX)

        let scroll = try XCTUnwrap(workspace.sidebar.outline.enclosingScrollView)
        let list = scroll.convert(scroll.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(min(toggle.minY, new.minY) - list.maxY, 2, "the list stays under the header")
        let panel = try XCTUnwrap(workspace.detail.view.subviews.first { $0 is FloatingPanel })
        XCTAssertLessThanOrEqual(panel.convert(panel.bounds, to: nil).maxY, min(toggle.minY, new.minY))

        header.sidebarToggle.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertEqual(header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil), toggle)
        let collapsedPanel = panel.convert(panel.bounds, to: nil)
        XCTAssertLessThan(collapsedPanel.minX, toggle.minX)
        XCTAssertLessThanOrEqual(collapsedPanel.maxY, min(toggle.minY, new.minY),
                                 "collapsed, the panel still leaves the band to the header")
    }
}
