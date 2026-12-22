import AppKit
import TerminalCore
import XCTest
@testable import TerminalModule
import AppUI
import AgentsCore

final class TerminalLinkTests: XCTestCase {
    func testCommandClickAndContextMenuOpenTheExactTarget() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 420, height: 128))
        let raw = "http://localhost:3000/ok?from=terminal"
        let labeled = "https://example.org/path;a"
        terminal.feed("(\(raw)).\r\n\u{1b}]8;;\(labeled)\u{7}界 Doc\u{1b}]8;;\u{7}".utf8)
        var opened: [String] = []
        view.onOpenLink = { opened.append($0.absoluteString) }

        try click(view, row: 0, column: 4, flags: [])
        XCTAssertTrue(opened.isEmpty)
        try click(view, row: 0, column: 4)
        try click(view, row: 1, column: 1)
        XCTAssertEqual(opened, [raw, labeled])

        let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown, view, row: 1, column: 2)))
        let item = try XCTUnwrap(menu.item(withTitle: "Ouvrir le lien"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(opened, [raw, labeled, labeled])
        try click(view, row: 0, column: 0)
        XCTAssertEqual(opened.count, 3)
    }

    func testCommandDragAndUnsupportedSchemesDoNotOpenLinks() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 420, height: 128))
        terminal.feed("https://example.org\r\n\u{1b}]8;;javascript:alert(1)\u{7}Unsafe\u{1b}]8;;\u{7}".utf8)
        view.onOpenLink = { _ in XCTFail("Unexpected open") }
        view.mouseDown(with: try mouse(.leftMouseDown, view, row: 0, column: 0))
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, row: 0, column: 1))
        view.mouseUp(with: try mouse(.leftMouseUp, view, row: 0, column: 1))
        try click(view, row: 1, column: 1)
        XCTAssertNil(TerminalLinks.target("file://remote.example/tmp/report"))
        XCTAssertEqual(TerminalLinks.target("file:///tmp/report%20name#L3")?.path, "/tmp/report name")
    }

    func testWrappedAddressOpensWhenItsStartHasScrolledOffscreen() throws {
        _ = NSApplication.shared
        let terminal = Terminal()
        let view = TerminalView(terminal: terminal)
        view.setFrameSize(NSSize(width: 116, height: 56))
        let address = "https://example.org/path"
        terminal.feed((address + "\r\nnext line").utf8)
        XCTAssertGreaterThan(terminal.historyCount, 0)
        var opened: URL?
        view.onOpenLink = { opened = $0 }
        try click(view, row: 0, column: 4)
        XCTAssertEqual(opened?.absoluteString, address)
    }

    private func click(_ view: TerminalView, row: Int, column: Int, flags: NSEvent.ModifierFlags = .command) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, view, row: row, column: column, flags: flags))
        view.mouseUp(with: try mouse(.leftMouseUp, view, row: row, column: column, flags: flags))
    }

    private func mouse(_ type: NSEvent.EventType, _ view: TerminalView, row: Int, column: Int,
                       flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        let point = CGPoint(x: 14 + 8 * column, y: Int(view.bounds.maxY) - 19 - 18 * row)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1))
    }
}
