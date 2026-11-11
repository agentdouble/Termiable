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
}
