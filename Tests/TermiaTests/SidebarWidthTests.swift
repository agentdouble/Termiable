import AppKit
import BrowserModel
import XCTest
@testable import ChatableModule
@testable import Termia

/// The sidebar keeps the width chosen by the user, whatever the page on screen.
@MainActor
final class SidebarWidthTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var settings: TermiaSettings!
    private var opened: [(window: NSWindow, workspace: WorkspaceController)] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("sidebar-width-\(UUID())")
        for name in ["projects/app", "projects/" + Self.longName] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        suite = "Mimpli.SidebarWidth.\(UUID())"
        settings = TermiaSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try settings.setProjectsRoot(root.appendingPathComponent("projects").path)
        var document = WorkspaceDocument()
        document.connections = [SSHConnection(name: Self.longName, host: "machine.invalid", projectsRoot: "/srv/" + Self.longName)]
        document.projects = [WorkspaceProject(path: root.appendingPathComponent("projects/app").path),
                             WorkspaceProject(path: root.appendingPathComponent("projects/" + Self.longName).path),
                             WorkspaceProject(path: "/srv/" + Self.longName, connectionID: document.connections[0].id)]
        document.projects[1].sessions = (1...40).map { SessionRecord(title: "\($0) " + Self.longName) }
        try store.save(document)
    }

    override func tearDown() async throws {
        for (window, workspace) in opened {
            workspace.stopAll()
            window.orderOut(nil)
            window.close()
        }
        opened = []
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private static let longName = "un-projet-au-nom-vraiment-tres-long-qui-ne-tient-dans-aucune-barre-laterale-raisonnable"
    private var store: WorkspaceStore { WorkspaceStore(url: root.appendingPathComponent("workspace.json")) }

    private func open(width: CGFloat = 1040) -> (window: NSWindow, workspace: WorkspaceController) {
        let workspace = WorkspaceController(settings: settings, store: store,
                                            kanbanStore: KanbanStore(url: root.appendingPathComponent("kanban.json")))
        workspace.launchRemoteTerminal = { _, _, _ in }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = workspace
        WorkspaceTheme.style(window, titleBar: WorkspaceTheme.skyTop, fullHeight: true)
        window.contentMinSize = NSSize(width: 640, height: 340)
        window.alphaValue = 0
        window.hasShadow = false
        window.orderFront(nil)
        opened.append((window, workspace))
        resize(window, to: width)
        workspace.loadProjects()
        window.layoutIfNeeded()
        return (window, workspace)
    }

    private func resize(_ window: NSWindow, to width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: 640))
        window.layoutIfNeeded()
    }

    private func width(_ workspace: WorkspaceController) -> CGFloat {
        workspace.view.layoutSubtreeIfNeeded()
        return workspace.sidebar.view.convert(workspace.sidebar.view.bounds, to: nil).width
    }

    /// The hairline, in window coordinates.
    private func seam(_ workspace: WorkspaceController) -> CGFloat {
        workspace.sidebar.view.convert(workspace.sidebar.view.bounds, to: nil).maxX + 0.5
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, clicks: Int = 1, in window: NSWindow) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 300), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)))
        window.layoutIfNeeded()
    }

    /// Goes through the window, so a neighbour covering the handle would break it.
    private func drag(by delta: CGFloat, from offset: CGFloat = 0, _ workspace: WorkspaceController, in window: NSWindow) throws {
        let start = seam(workspace) + offset
        try mouse(.leftMouseDown, x: start, in: window)
        try mouse(.leftMouseDragged, x: start + delta / 2, in: window)
        try mouse(.leftMouseDragged, x: start + delta, in: window)
        try mouse(.leftMouseUp, x: start + delta, in: window)
    }

    // MARK: Pages

    private func pages(_ workspace: WorkspaceController) -> [(name: String, show: () -> Void)] {
        func inSession(_ action: @escaping (WorkspaceSession) -> Void) -> () -> Void {
            { if let run = workspace.selectedRun { action(run) } else { XCTFail("no session") } }
        }
        let folder = root.path
        return [
            ("nouvelle session", { workspace.newSession(in: workspace.document.projects[0]) }),
            ("second terminal", { workspace.newTerminalTab() }),
            ("fichiers", { workspace.showFileExplorer() }),
            ("diff Git", { workspace.showGitDiff() }),
            ("chat", { workspace.newChatableTab(directory: folder + "/" + Self.longName) }),
            ("chat divisé", { workspace.newChatableTab(directory: folder, split: true) }),
            ("CTO de session", { workspace.newChatableTab(directory: folder, mode: .cto) }),
            ("navigateur", inSession { run in
                let page = ChromiumTab(sessionID: run.record.id, ownerID: run.focusedPane?.id ?? UUID(), title: Self.longName)
                run.record.chromeTabs = [page]
                XCTAssertTrue(workspace.selectChromeTab(page.id))
            }),
            ("Kanban", { workspace.showKanban() }),
            ("CTO", { workspace.openCTO() }),
            ("réglages CTO", {
                let settings = workspace.ctoChatView().makeCTOSettingsController()
                _ = settings.view
            }),
            ("SoftwareFactory", { workspace.showSoftwareFactory() }),
            ("réglages", { workspace.showSettings() }),
            ("projets archivés", { workspace.showTab(.archivedProjects) }),
            ("retour", { workspace.leaveTab() }),
            ("nouveau projet", { workspace.sidebar.onAddProject?(nil, nil) }),
            ("machine distante", { workspace.selectMachine(workspace.document.connections[0].id) }),
            ("ce Mac", { workspace.selectMachine(nil) }),
        ]
    }

    func testNoPageMovesTheSidebarNorTheWindow() throws {
        let (window, workspace) = open()
        for chosen in [SidebarLayout.minimumWidth, SidebarLayout.defaultWidth, 300, SidebarLayout.maximumWidth] {
            workspace.sidebarWidth.constant = chosen
            for size: CGFloat in [1040, 640, 1900] {
                resize(window, to: size)
                // Only the window itself may take room from a wide sidebar, and it does so once.
                let expected = min(chosen, size - WorkspaceRail.width - 2 - WorkspaceController.minimumDetailWidth)
                let toggle = workspace.header.convert(workspace.header.bounds.origin, to: nil)
                for page in pages(workspace) {
                    page.show()
                    window.layoutIfNeeded()
                    let label = "\(page.name), barre \(chosen), fenêtre \(size)"
                    XCTAssertEqual(width(workspace), expected, accuracy: 0.5, label)
                    XCTAssertEqual(window.frame.width, size, accuracy: 0.5, label)
                    XCTAssertEqual(workspace.sidebar.view.convert(NSPoint.zero, to: nil).x, WorkspaceRail.width + 1, accuracy: 0.5, label)
                    let panel = workspace.detail.panel
                    XCTAssertEqual(panel.convert(panel.bounds, to: nil).maxX, size, accuracy: 0.5, label)
                    XCTAssertEqual(workspace.header.convert(workspace.header.bounds.origin, to: nil).x, toggle.x, accuracy: 0.5, label)
                    XCTAssertLessThanOrEqual(workspace.header.convert(workspace.header.bounds, to: nil).maxX, seam(workspace), label)
                }
            }
        }
    }

    /// Pages no longer widen a small window to fit: they have to fit in it.
    func testPagesFitBesideTheSidebarInTheSmallestWindow() throws {
        let (window, workspace) = open(width: 640)
        func cut(_ view: NSView) -> [String] {
            // Scrolled content may be wider than its view.
            guard !view.isHidden, !(view is NSClipView) else { return [] }
            let frame = view.convert(view.bounds, to: nil)
            return (frame.maxX > 640.5 ? ["\(type(of: view)) \(frame.maxX.rounded())"] : []) + view.subviews.flatMap(cut)
        }
        for page in pages(workspace) {
            page.show()
            window.layoutIfNeeded()
            XCTAssertEqual(cut(workspace.detail.panel), [], page.name)
        }
    }

    func testTheTreeKeepsItsPlaceWhilePagesChange() throws {
        let (window, workspace) = open()
        let clip = try XCTUnwrap(workspace.sidebar.outline.enclosingScrollView?.contentView)
        workspace.newSession(in: workspace.document.projects[0])
        // CTO joins the running agents for good: its row is there before measuring.
        workspace.openCTO()
        workspace.leaveTab()
        window.layoutIfNeeded()
        let frame = clip.convert(clip.bounds, to: nil)
        clip.scroll(to: NSPoint(x: 0, y: 500))
        XCTAssertEqual(clip.bounds.minY, 500, accuracy: 1)
        for page in pages(workspace).filter({ ["Kanban", "CTO", "SoftwareFactory", "réglages"].contains($0.name) }) {
            page.show()
            window.layoutIfNeeded()
            workspace.leaveTab()
            window.layoutIfNeeded()
            XCTAssertEqual(clip.bounds.minY, 500, accuracy: 1, page.name)
            XCTAssertEqual(clip.convert(clip.bounds, to: nil), frame, page.name)
        }
        for page in pages(workspace).filter({ ["second terminal", "fichiers", "diff Git", "chat"].contains($0.name) }) {
            page.show()
            window.layoutIfNeeded()
            XCTAssertEqual(clip.bounds.minY, 500, accuracy: 1, page.name)
        }

        // Neither does a refresh in the background, nor a page that lends the agents' room to the column.
        workspace.updateSidebar(selecting: workspace.sidebar.selection as AnyObject?)
        XCTAssertEqual(clip.bounds.minY, 500, accuracy: 1)
        let bottom = workspace.sidebar.outline.frame.height - clip.bounds.height
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        workspace.showSettings()
        window.layoutIfNeeded()
        workspace.leaveTab()
        window.layoutIfNeeded()
        XCTAssertEqual(clip.bounds.minY, bottom, accuracy: 1)
    }

    func testTheAgentListKeepsItsPlaceWhenTheSelectedAgentChanges() throws {
        let (window, workspace) = open()
        let date = Date()
        let ids = (0..<30).map { _ in UUID() }
        func agents(selected: Int) -> [SidebarAgentItem] {
            ids.enumerated().map { index, id in
                .init(id: id, sessionID: id, agent: .claude, title: "Agent \(index)", subtitle: nil, machineName: nil, connectionID: nil,
                      state: .idle, stateChangedAt: date.addingTimeInterval(-Double(index)), isSelected: index == selected)
            }
        }
        workspace.sidebar.updateAgents(agents(selected: 0))
        window.layoutIfNeeded()
        let clip = try XCTUnwrap(workspace.sidebar.agentsPanel.subviews.compactMap { $0 as? NSScrollView }.first?.contentView)
        clip.scroll(to: NSPoint(x: 0, y: 300))
        workspace.sidebar.updateAgents(agents(selected: 12))
        window.layoutIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 300, accuracy: 1)
    }

    func testNarrowProjectRowsKeepAReadableTitle() throws {
        _ = NSApplication.shared
        for depth: CGFloat in [0, 1] {
            let row = SidebarRow(kind: .project, title: Self.longName, addLabel: "Ajouter", moreLabel: "Options")
            row.ctoMembership = .attached
            let width = SidebarLayout.minimumWidth - SidebarLayout.contentInset - depth * SidebarLayout.indentation
            row.setFrameSize(NSSize(width: width, height: 28))
            row.layoutSubtreeIfNeeded()
            let title = try XCTUnwrap(row.textField), control = try XCTUnwrap(row.ctoControl)
            XCTAssertFalse(control.isHidden, "an attached project stays marked")
            XCTAssertGreaterThan(title.frame.width, 70)
            XCTAssertLessThanOrEqual(title.frame.maxX, control.frame.minX + 1)
            row.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(
                with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, trackingNumber: 0, userData: nil)))
            row.layoutSubtreeIfNeeded()
            XCTAssertTrue(control.isHidden, "the menu keeps the action")
            XCTAssertGreaterThan(title.frame.width, 38)
        }
    }

    // MARK: Handle

    func testDraggingStaysWithinTheBoundsAndFoldsFarBelowTheMinimum() throws {
        let (window, workspace) = open()
        XCTAssertEqual(width(workspace), SidebarLayout.defaultWidth, accuracy: 0.5)
        workspace.newSession(in: workspace.document.projects[0])
        workspace.newChatableTab(directory: root.path)
        // Grabbed off the line, on both sides.
        try drag(by: 60, from: -4, workspace, in: window)
        XCTAssertEqual(width(workspace), SidebarLayout.defaultWidth + 60, accuracy: 0.5)
        try drag(by: -20, from: 4, workspace, in: window)
        XCTAssertEqual(width(workspace), SidebarLayout.defaultWidth + 40, accuracy: 0.5)
        try drag(by: 900, workspace, in: window)
        XCTAssertEqual(width(workspace), SidebarLayout.maximumWidth, accuracy: 0.5)
        try drag(by: SidebarLayout.minimumWidth - SidebarLayout.maximumWidth - 20, workspace, in: window)
        XCTAssertEqual(width(workspace), SidebarLayout.minimumWidth, accuracy: 0.5)
        XCTAssertEqual(workspace.sidebarSplitItem?.isCollapsed, false)

        try drag(by: -140, workspace, in: window)
        XCTAssertEqual(workspace.sidebarSplitItem?.isCollapsed, true)
        XCTAssertFalse(workspace.sidebarHandle.isResizable)
        workspace.toggleSidebar(nil)
        XCTAssertEqual(width(workspace), SidebarLayout.minimumWidth, accuracy: 0.5)
        XCTAssertEqual(window.frame.width, 1040)
    }

    func testTheHandleLeavesNeighboursAndTheTitleBandAlone() throws {
        let (window, workspace) = open()
        let frameView = try XCTUnwrap(window.contentView?.superview)
        func hit(_ offset: CGFloat, y: CGFloat = 300) -> NSView? {
            frameView.hitTest(frameView.convert(NSPoint(x: seam(workspace) + offset, y: y), from: nil))
        }
        for offset: CGFloat in [-4, 0, 4] { XCTAssertTrue(hit(offset) === workspace.sidebarHandle, "\(offset)") }
        for offset: CGFloat in [-6, 6] { XCTAssertFalse(hit(offset) === workspace.sidebarHandle, "\(offset)") }
        XCTAssertFalse(hit(0, y: 640 - WorkspaceHeader.bandHeight / 2) === workspace.sidebarHandle)
        XCTAssertGreaterThanOrEqual(SidebarLayout.gutter, SidebarResizeHandle.thickness / 2, "row buttons end before the handle")
        workspace.toggleSidebar(nil)
        window.layoutIfNeeded()
        for offset: CGFloat in [-4, 0, 4] { XCTAssertFalse(hit(offset) === workspace.sidebarHandle) }
    }

    func testTheWidthSurvivesFoldingNarrowWindowsAndRelaunch() throws {
        let (window, workspace) = open()
        try drag(by: 100, workspace, in: window)
        let chosen = SidebarLayout.defaultWidth + 100
        XCTAssertEqual(settings.sidebarWidth, chosen, accuracy: 0.5)
        workspace.toggleSidebar(nil)
        window.layoutIfNeeded()
        workspace.showKanban()
        workspace.toggleSidebar(nil)
        XCTAssertEqual(width(workspace), chosen, accuracy: 0.5)

        // A narrow window borrows room; a plain click there must not make the loan permanent.
        resize(window, to: 640)
        XCTAssertLessThan(width(workspace), chosen)
        try mouse(.leftMouseDown, x: seam(workspace), in: window)
        try mouse(.leftMouseUp, x: seam(workspace), in: window)
        resize(window, to: 1040)
        XCTAssertEqual(width(workspace), chosen, accuracy: 0.5)

        let relaunched = open(width: 1600)
        XCTAssertEqual(width(relaunched.workspace), chosen, accuracy: 0.5)
        workspace.sidebarSplitItem?.isCollapsed = true
        let folded = open()
        XCTAssertEqual(folded.workspace.sidebarSplitItem?.isCollapsed, true)
        folded.workspace.toggleSidebar(nil)
        XCTAssertEqual(width(folded.workspace), chosen, accuracy: 0.5)

        // Double-click: back to the default, for the next launch too.
        try mouse(.leftMouseDown, x: seam(folded.workspace), in: folded.window)
        try mouse(.leftMouseUp, x: seam(folded.workspace), in: folded.window)
        try mouse(.leftMouseDown, x: seam(folded.workspace), clicks: 2, in: folded.window)
        try mouse(.leftMouseUp, x: seam(folded.workspace), clicks: 2, in: folded.window)
        XCTAssertEqual(width(folded.workspace), SidebarLayout.defaultWidth, accuracy: 0.5)
        XCTAssertEqual(settings.sidebarWidth, SidebarLayout.defaultWidth)
    }

    func testAnUnusableSavedWidthFallsBackWithinTheBounds() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (saved, expected) in [(20.0, SidebarLayout.minimumWidth), (4000, SidebarLayout.maximumWidth), (.nan, SidebarLayout.defaultWidth)] {
            defaults.set(saved, forKey: "sidebarWidth")
            XCTAssertEqual(settings.sidebarWidth, expected)
        }
    }

    func testLongContentIsCutInsteadOfWideningTheNarrowestSidebar() throws {
        settings.sidebarWidth = SidebarLayout.minimumWidth
        let (window, workspace) = open()
        workspace.sidebar.updateAgents([.init(id: UUID(), sessionID: UUID(), agent: .claude, title: Self.longName, subtitle: nil,
                                              machineName: Self.longName, connectionID: nil, state: .blocked,
                                              stateChangedAt: Date(), isSelected: false)])
        func overflowing(_ view: NSView) -> [NSView] {
            guard !view.isHidden else { return [] }
            let frame = view.convert(view.bounds, to: workspace.sidebar.view)
            let isOut = frame.maxX > SidebarLayout.minimumWidth + 0.5 && !(view is SkyView)
            return (isOut ? [view] : []) + view.subviews.flatMap(overflowing)
        }
        for page in pages(workspace) {
            page.show()
            window.layoutIfNeeded()
            XCTAssertEqual(width(workspace), SidebarLayout.minimumWidth, accuracy: 0.5, page.name)
            XCTAssertEqual(overflowing(workspace.sidebar.view).map { String(describing: type(of: $0)) }, [], page.name)
        }
    }
}
