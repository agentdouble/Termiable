import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class TerminalSplitViewTests: XCTestCase {
    func testBothSplitDirectionsAndNestedPaneRemoval() throws {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let left = TerminalView(terminal: Terminal())
        let top = TerminalView(terminal: Terminal())
        let bottom = TerminalView(terminal: Terminal())
        let layout = TerminalSplitView(id: first, terminal: left)
        layout.setFrameSize(NSSize(width: 800, height: 480))

        XCTAssertTrue(layout.split(first, direction: .right, adding: second, number: 2, terminal: top))
        let columns = try XCTUnwrap(layout.subviews.first as? NSSplitView)
        XCTAssertTrue(columns.isVertical)
        XCTAssertEqual(left.bounds.width, top.bounds.width, accuracy: 1)
        XCTAssertGreaterThan(left.bounds.width, 300)

        XCTAssertTrue(layout.split(second, direction: .down, adding: third, number: 3, terminal: bottom))
        let rows = try XCTUnwrap(columns.arrangedSubviews.last as? NSSplitView)
        XCTAssertFalse(rows.isVertical)
        XCTAssertEqual(top.bounds.height, bottom.bounds.height, accuracy: 1)
        XCTAssertGreaterThan(bottom.bounds.height, 150)
        XCTAssertEqual(layout.activeID, third)

        columns.setPosition(500, ofDividerAt: 0)
        XCTAssertEqual(left.bounds.width, 500, accuracy: 1)
        XCTAssertEqual(top.bounds.width, bottom.bounds.width, accuracy: 1)

        layout.removePane(third)
        XCTAssertEqual(layout.activeID, second)
        XCTAssertEqual(columns.arrangedSubviews.count, 2)
        XCTAssertEqual(top.bounds.height, layout.bounds.height, accuracy: 1)
        XCTAssertTrue(left.isDescendant(of: layout))
    }

    func testRemovingAnotherPaneLeavesAgentCardTerminalMounted() {
        let first = UUID()
        let second = UUID()
        let left = TerminalView(terminal: Terminal())
        let right = TerminalView(terminal: Terminal())
        let layout = TerminalSplitView(id: first, terminal: left)
        layout.setFrameSize(NSSize(width: 800, height: 480))
        XCTAssertTrue(layout.split(first, direction: .right, adding: second, number: 2, terminal: right))

        let card = NSView()
        right.removeFromSuperview()
        card.addSubview(right)

        layout.removePane(first)
        XCTAssertTrue(right.superview === card)
        layout.mountTerminals()
        XCTAssertTrue(right.isDescendant(of: layout))
        XCTAssertEqual(right.bounds.width, 800, accuracy: 1)
    }

    func testSplitDefaultDoesNotDisplaceAnExistingShortcut() throws {
        let suite = "Termia.ShortcutTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let existing = TermiaSettings(defaults: defaults)
        existing.setShortcut(Shortcut("d"), for: .newSession)

        let updated = TermiaSettings(defaults: defaults)
        XCTAssertEqual(updated.shortcut(for: .newSession), Shortcut("d"))
        XCTAssertNil(updated.shortcut(for: .splitRight))
        XCTAssertEqual(updated.shortcut(for: .splitDown), Shortcut("d", [.command, .shift]))
    }

    func testNestedSplitsStayContainedAcrossWindowResizesAndNilFractionRestore() throws {
        _ = NSApplication.shared
        let first = UUID(), second = UUID(), third = UUID()
        let t1 = TerminalView(terminal: Terminal())
        let t2 = TerminalView(terminal: Terminal())
        let t3 = TerminalView(terminal: Terminal())
        let layout = TerminalSplitView(id: first, terminal: t1)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = layout
        defer { window.close() }
        window.layoutIfNeeded()

        XCTAssertTrue(layout.split(first, direction: .right, adding: second, number: 2, terminal: t2))
        XCTAssertTrue(layout.split(second, direction: .right, adding: third, number: 3, terminal: t3))

        for width in [CGFloat(1200), 500, 1400, 760] {
            window.setContentSize(NSSize(width: width, height: 600))
            window.layoutIfNeeded()
            layout.layoutSubtreeIfNeeded()
            let outer = layout.convert(layout.bounds, to: nil)
            for terminal in [t1, t2, t3] {
                let frame = terminal.convert(terminal.bounds, to: nil)
                XCTAssertGreaterThanOrEqual(frame.minX, outer.minX - 1)
                XCTAssertLessThanOrEqual(frame.maxX, outer.maxX + 1)
                XCTAssertGreaterThan(frame.width, 40)
            }
            let r3 = t3.convert(t3.bounds, to: nil)
            XCTAssertEqual(r3.maxX, outer.maxX, accuracy: 1, "rightmost pane must align with split view trailing edge")
        }

        let rp1 = UUID(), rp2 = UUID(), rp3 = UUID()
        let appearance = TerminalAppearance()
        let wp1 = WorkspacePane(id: rp1, number: 1, appearance: appearance)
        let wp2 = WorkspacePane(id: rp2, number: 2, appearance: appearance)
        let wp3 = WorkspacePane(id: rp3, number: 3, appearance: appearance)
        let restored = TerminalSplitView(id: rp1, terminal: wp1.terminal.view)
        restored.restore(.split(.right, .pane(rp1), .split(.right, .pane(rp2), .pane(rp3))),
                         panes: [rp1: wp1, rp2: wp2, rp3: wp3], active: rp1, fractions: nil)
        window.contentView = restored
        window.setContentSize(NSSize(width: 1000, height: 600))
        window.layoutIfNeeded()
        restored.layoutSubtreeIfNeeded()
        let restoredOuter = restored.convert(restored.bounds, to: nil)
        for pane in [wp1, wp2, wp3] {
            let frame = pane.terminal.view.convert(pane.terminal.view.bounds, to: nil)
            XCTAssertGreaterThanOrEqual(frame.minX, restoredOuter.minX - 1)
            XCTAssertLessThanOrEqual(frame.maxX, restoredOuter.maxX + 1)
            XCTAssertGreaterThan(frame.width, 100)
        }
    }
}
