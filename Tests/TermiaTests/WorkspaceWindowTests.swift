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
        // The panel bar shares the title bar band; the sky shows below and beside the panel.
        XCTAssertGreaterThan(frame.maxY, window.contentLayoutRect.maxY)
        XCTAssertGreaterThan(frame.minY, 8)
        XCTAssertLessThan(frame.maxX, window.contentLayoutRect.maxX - 8)
        let sidebar = try XCTUnwrap(controller.workspace.splitViewItems.first?.viewController.view)
        XCTAssertEqual(sidebar.appearance?.name, .darkAqua, "light text on the sky in Day and Night")
    }
}
