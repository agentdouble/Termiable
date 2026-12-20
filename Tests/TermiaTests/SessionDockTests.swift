import AppKit
import XCTest
@testable import Termia

final class SessionDockTests: XCTestCase {
    func testEveryEdgeKeepsBothTabsAndCenterMergesWithoutClosingContent() throws {
        for edge in [DockEdge.left, .right, .top, .bottom] {
            let a = UUID(), b = UUID(), c = UUID()
            var layout = SessionDockLayout(tabs: [a, b, c], selected: a)
            let original = layout.activeGroup
            XCTAssertTrue(layout.move(b, to: original, edge: edge))
            XCTAssertEqual(layout.root.groups.count, 2)
            XCTAssertEqual(Set(layout.root.groups.flatMap(\.tabs)), [a, b, c])
            XCTAssertEqual(layout.selected, b)
            let added = try XCTUnwrap(layout.root.groups.first { $0.id != original })
            XCTAssertFalse(layout.move(b, to: added.id, edge: .right), "A sole tab cannot split against itself")
            XCTAssertTrue(layout.move(b, to: added.id, edge: .center, index: 0), "Dropping a sole tab back in its own strip preserves it")
            XCTAssertEqual(layout.root.groups.count, 2)
            XCTAssertTrue(layout.move(c, to: added.id, edge: .center, index: 0))
            XCTAssertEqual(layout.root.groups.first { $0.id == added.id }?.tabs, [c, b])
            XCTAssertTrue(layout.move(a, to: added.id, edge: .center))
            XCTAssertEqual(layout.root.groups.count, 1, "An empty source group is removed")
            XCTAssertEqual(layout.root.groups[0].tabs, [c, b, a])
        }
    }

    func testReorderingAndNestedGeometrySurviveDocumentRoundTrip() throws {
        let ids = (0..<5).map { _ in UUID() }
        var layout = SessionDockLayout(tabs: ids, selected: ids[0])
        let first = layout.activeGroup
        layout.move(ids[0], to: first, edge: .center, index: 3)
        XCTAssertEqual(layout.root.groups[0].tabs, [ids[1], ids[2], ids[0], ids[3], ids[4]])
        layout.move(ids[4], to: first, edge: .right)
        layout.move(ids[3], to: layout.activeGroup, edge: .bottom)
        guard case .split(let splitID, _, _, _, _) = layout.root else { return XCTFail("Missing split") }
        layout.resize(splitID, fraction: 0.37)
        let record = SessionRecord(title: "Dock")
        record.dockLayout = layout
        let restored = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(restored.dockLayout, layout)
        XCTAssertEqual(restored.dockLayout?.selected, ids[3])
        XCTAssertEqual(restored.dockLayout?.root.groups.count, 3)
    }

    func testReconciliationPreservesSurvivingGroupsAndRepairsStaleTabs() {
        let a = UUID(), b = UUID(), c = UUID(), added = UUID()
        var layout = SessionDockLayout(tabs: [a, b, c], selected: a)
        let first = layout.activeGroup
        layout.move(b, to: first, edge: .right)
        let second = layout.activeGroup
        layout.reconcile(tabs: [a, b, added], selected: b)
        XCTAssertEqual(Set(layout.root.groups.flatMap(\.tabs)), [a, b, added])
        XCTAssertEqual(layout.root.groups.map(\.id), [first, second])
        XCTAssertEqual(layout.root.groups.first { $0.id == second }?.tabs, [b, added])
        layout.reconcile(tabs: [a], selected: a)
        XCTAssertEqual(layout.root.groups.count, 1)
        XCTAssertEqual(layout.activeGroup, first)
        XCTAssertEqual(layout.selected, a)
    }

    func testRepeatedMovesNeverDuplicateOrLoseATab() throws {
        let tabs = (0..<10).map { _ in UUID() }
        var layout = SessionDockLayout(tabs: tabs, selected: tabs[0])
        var seed: UInt64 = 91
        func pick(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(count))
        }
        for _ in 0..<1000 {
            let groups = layout.root.groups
            _ = layout.move(tabs[pick(tabs.count)], to: groups[pick(groups.count)].id,
                            edge: DockEdge.allCases[pick(DockEdge.allCases.count)], index: pick(12))
            let current = layout.root.groups.flatMap(\.tabs)
            XCTAssertEqual(current.count, tabs.count)
            XCTAssertEqual(Set(current), Set(tabs))
            XCTAssertTrue(layout.root.groups.allSatisfy { !$0.tabs.isEmpty && $0.tabs.contains($0.selected) })
            XCTAssertNotNil(layout.selected)
        }
        XCTAssertEqual(try JSONDecoder().decode(SessionDockLayout.self, from: JSONEncoder().encode(layout)), layout)
    }

    func testDockMountsBothExistingTerminalsAndReusesThemAcrossMoves() throws {
        _ = NSApplication.shared
        let run = WorkspaceSession(record: SessionRecord(title: "Work"), project: nil, appearance: TerminalAppearance())
        let first = run.selectedTerminalTab
        let a = try XCTUnwrap(run.focusedPane)
        let b = run.addTerminalTab()
        let second = run.selectedTerminalTab
        var layout = SessionDockLayout(tabs: [first.id, second.id], selected: first.id)
        layout.move(second.id, to: layout.activeGroup, edge: .right)
        let dock = SessionDockView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = dock
        defer { window.close() }
        let items = run.terminalTabs.map { SessionTabBar.Item(id: $0.id, title: $0.title) }
        func update() {
            dock.update(session: run.record.id, layout: layout, items: items, browserAvailable: true) { id in
                run.terminalTabs.first { $0.id == id }?.layout
            }
            window.layoutIfNeeded()
            dock.layoutSubtreeIfNeeded()
        }
        update()
        XCTAssertTrue(a.terminal.view.window === window)
        XCTAssertTrue(b.terminal.view.window === window)
        XCTAssertGreaterThan(first.layout.bounds.width, 100)
        XCTAssertGreaterThan(second.layout.bounds.width, 100)
        let group = layout.root.groups.first { $0.tabs.contains(first.id) }!.id
        layout.move(second.id, to: group, edge: .bottom)
        update()
        XCTAssertTrue(a.terminal.view.window === window)
        XCTAssertTrue(b.terminal.view.window === window)
        XCTAssertTrue(run.panes[a.id] === a)
        XCTAssertTrue(run.panes[b.id] === b)
        XCTAssertEqual(first.layout.snapshot.paneIDs, [a.id])
        XCTAssertEqual(second.layout.snapshot.paneIDs, [b.id])
        layout.move(first.id, to: layout.root.groups.first { $0.tabs.contains(second.id) }!.id, edge: .center)
        update()
        let joined = layout.activeGroup
        layout.move(first.id, to: joined, edge: .left)
        update()
        XCTAssertTrue(a.terminal.view.window === window, "A new leading group must retain the adopted view")
        XCTAssertTrue(b.terminal.view.window === window)
    }

    func testNativeDropRoutesToEdgeAndRejectsForeignSessionAndExternalSource() throws {
        _ = NSApplication.shared
        let a = UUID(), b = UUID(), session = UUID()
        let layout = SessionDockLayout(tabs: [a, b], selected: a)
        let dock = SessionDockView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = dock
        defer { window.close() }
        dock.update(session: session, layout: layout, items: [.init(id: a, title: "A"), .init(id: b, title: "B")], browserAvailable: true) { _ in NSView() }
        window.layoutIfNeeded()
        dock.layoutSubtreeIfNeeded()
        let source = DraggableTabButton()
        let info = DockDragInfo(source: source)
        defer { info.draggingPasteboard.releaseGlobally() }
        info.draggingLocation = dock.convert(NSPoint(x: 880, y: 250), to: nil)
        func payload(_ owner: UUID) throws {
            info.draggingPasteboard.clearContents()
            info.draggingPasteboard.setData(try JSONEncoder().encode(DockDrag(session: owner, tab: b)), forType: DockDrag.type)
        }
        try payload(UUID())
        XCTAssertEqual(dock.draggingUpdated(info), [])
        XCTAssertFalse(dock.prepareForDragOperation(info))
        try payload(session)
        info.draggingSource = NSButton()
        XCTAssertEqual(dock.draggingUpdated(info), [])
        info.draggingSource = source
        XCTAssertEqual(dock.draggingUpdated(info), .move)
        XCTAssertTrue(dock.prepareForDragOperation(info))
        var result = layout
        dock.onDrop = { tab, group, edge, index in
            XCTAssertEqual(tab, b)
            XCTAssertEqual(edge, .right)
            XCTAssertTrue(result.move(tab, to: group, edge: edge, index: index))
        }
        XCTAssertTrue(dock.performDragOperation(info))
        XCTAssertEqual(result.root.groups.count, 2)
        XCTAssertEqual(result.root.groups.map(\.selected), [a, b])
        XCTAssertFalse(dock.prepareForDragOperation(info), "Drop state is cleared after completion")
    }

    func testDockGroupReattachesSameContentViewAfterExternalReparenting() {
        _ = NSApplication.shared
        let session = UUID()
        let tab = UUID()
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let dock = SessionDockView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let layout = SessionDockLayout(tabs: [tab], selected: tab)
        let items = [SessionTabBar.Item(id: tab, title: "Agent")]

        dock.update(session: session, layout: layout, items: items, browserAvailable: false) { _ in contentView }
        XCTAssertNotNil(contentView.superview)
        let originalHost = contentView.superview

        // Simulate Agents overview adopting the view into an AgentTerminalCard.
        let cardHost = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        contentView.translatesAutoresizingMaskIntoConstraints = false
        cardHost.addSubview(contentView)
        XCTAssertTrue(contentView.superview === cardHost)

        // Returning to the session dock must reparent the same view back into its DockGroupView.
        dock.update(session: session, layout: layout, items: items, browserAvailable: false) { _ in contentView }
        XCTAssertTrue(contentView.superview === originalHost)
        XCTAssertFalse(contentView.translatesAutoresizingMaskIntoConstraints)
        dock.layoutSubtreeIfNeeded()
        XCTAssertEqual(contentView.frame, NSRect(x: 0, y: 36, width: 600, height: 364))
    }
}

private final class DockDragInfo: NSObject, NSDraggingInfo {
    var draggingSource: Any?
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint = .zero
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
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
