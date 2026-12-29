import AppKit
import TerminalCore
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
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        controller.showWindow(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        let split = try XCTUnwrap(controller.workspace.splitView as? SkySplitView)
        XCTAssertEqual(split.dividerColor, .clear)
        XCTAssertEqual(controller.workspace.splitViewItems.count, 3)

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(try XCTUnwrap(window.contentView))
        XCTAssertEqual(views.filter { $0 is SkyView }.count, 2, "sidebar and detail share the sky")
        let panel = try XCTUnwrap(views.first { $0 is FloatingPanel })
        let contentBounds = try XCTUnwrap(window.contentView).bounds
        let railRect = controller.workspace.rail.view.convert(controller.workspace.rail.view.bounds, to: nil)
        XCTAssertEqual(railRect.minX, 0, accuracy: 1)
        XCTAssertEqual(railRect.width, WorkspaceRail.width, accuracy: 1)
        let detailRect = controller.workspace.detail.view.convert(controller.workspace.detail.view.bounds, to: nil)
        let frame = panel.convert(panel.bounds, to: nil)
        // With the sidebar open, the workspace panel fills the detail pane edge-to-edge in height and to the right edge.
        XCTAssertEqual(frame.minY, 0, accuracy: 1)
        XCTAssertEqual(frame.maxY, contentBounds.height, accuracy: 1)
        XCTAssertEqual(frame.minX, detailRect.minX, accuracy: 1)
        XCTAssertEqual(frame.maxX, contentBounds.width, accuracy: 1)
        let sidebar = try XCTUnwrap(controller.workspace.sidebarSplitItem?.viewController.view)
        XCTAssertNil(sidebar.appearance, "sidebar follows the app's Day / Night appearance")

        // The sidebar toggle follows the traffic lights on their axis; the full-width creation control lives in the sidebar.
        let header = controller.workspace.header
        let toggle = header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let closeFrame = close.convert(close.bounds, to: nil)
        let zoomFrame = zoom.convert(zoom.bounds, to: nil)
        XCTAssertEqual(toggle.midY, closeFrame.midY, accuracy: 1)
        XCTAssertGreaterThan(toggle.minX, zoomFrame.maxX + 4)
        XCTAssertLessThan(toggle.minX, zoomFrame.maxX + 20)
        XCTAssertLessThan(toggle.maxX, sidebar.convert(sidebar.bounds, to: nil).maxX)
        XCTAssertEqual(header.sidebarToggle.accessibilityLabel(), "Masquer la barre latérale")

        let createControl = controller.workspace.sidebar.createControl
        let createFrame = createControl.convert(createControl.bounds, to: nil)
        let sidebarFrame = sidebar.convert(sidebar.bounds, to: nil)
        XCTAssertEqual(createControl.sessionButton.accessibilityLabel(), "Nouvelle session")
        XCTAssertEqual(createControl.sessionButton.shortcutLabel, "⌘N")
        XCTAssertEqual(createFrame.width, sidebarFrame.width - SidebarLayout.gutter * 2, accuracy: 1)

        // Collapsing the sidebar keeps the left dock rail visible, keeps the panel full height, and shifts the top bar past the toggle.
        header.sidebarToggle.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertEqual(controller.workspace.sidebarSplitItem?.isCollapsed, true)
        XCTAssertTrue(controller.workspace.settings.sidebarCollapsed)
        XCTAssertEqual(header.sidebarToggle.accessibilityLabel(), "Afficher la barre latérale")
        XCTAssertFalse(header.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil), toggle)
        let collapsedRail = controller.workspace.rail.view.convert(controller.workspace.rail.view.bounds, to: nil)
        XCTAssertEqual(collapsedRail.width, WorkspaceRail.width, accuracy: 1, "left dock rail stays visible when sidebar collapses")
        let collapsedPanel = panel.convert(panel.bounds, to: nil)
        XCTAssertEqual(collapsedPanel.minX, collapsedRail.maxX + split.dividerThickness, accuracy: 2)
        XCTAssertEqual(collapsedPanel.maxX, contentBounds.width, accuracy: 1)
        XCTAssertEqual(collapsedPanel.minY, 0, accuracy: 1)
        XCTAssertEqual(collapsedPanel.maxY, contentBounds.height, accuracy: 1, "collapsed panel stays full height")
        XCTAssertGreaterThan(collapsedPanel.minX + controller.workspace.detail.headerInset, toggle.maxX,
                             "top bars reserve space inline past the sidebar toggle")

        header.sidebarToggle.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertEqual(controller.workspace.sidebarSplitItem?.isCollapsed, false)
        XCTAssertFalse(controller.workspace.settings.sidebarCollapsed)
        XCTAssertEqual(header.sidebarToggle.accessibilityLabel(), "Masquer la barre latérale")
        XCTAssertEqual(controller.workspace.detail.headerInset, 0, accuracy: 1)
        let restoredPanel = panel.convert(panel.bounds, to: nil)
        XCTAssertEqual(restoredPanel.maxY, contentBounds.height, accuracy: 1)

        // Settings borrow the sidebar for their navigation, then give the projects back.
        let workspace = try XCTUnwrap(controller.workspace)
        workspace.rail.settingsButton.performClick(nil)
        let navigation = workspace.detail.settingsPanel.navigation
        XCTAssertTrue(navigation.isDescendant(of: workspace.sidebar.view))
        XCTAssertTrue(workspace.sidebar.createControl.isHidden)
        XCTAssertTrue(workspace.sidebar.agentsPanel.isHidden)
        navigation.backButton.performClick(nil)
        XCTAssertNil(navigation.superview)
        XCTAssertFalse(workspace.sidebar.createControl.isHidden)
        XCTAssertEqual(workspace.controlView, "projects")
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
        let top = try XCTUnwrap(window.contentView).bounds.height
        XCTAssertEqual(top - toggle.midY, WorkspaceHeader.bandHeight / 2, accuracy: 1)
        XCTAssertEqual(toggle.minX, ((WorkspaceRail.width - WorkspaceHeader.buttonHeight) / 2).rounded(),
                       accuracy: 1, "the toggle glyph sits centered in the rail's top band")

        let scroll = try XCTUnwrap(workspace.sidebar.outline.enclosingScrollView)
        let list = scroll.convert(scroll.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(toggle.minY - list.maxY, 2, "the list stays under the header")
        let panel = try XCTUnwrap(workspace.detail.view.subviews.first { $0 is FloatingPanel })
        let openPanel = panel.convert(panel.bounds, to: nil)
        XCTAssertEqual(openPanel.maxY, top, accuracy: 1, "open sidebar lets the workspace fill the full height")
        XCTAssertEqual(openPanel.minY, 0, accuracy: 1)
        XCTAssertEqual(openPanel.maxX, try XCTUnwrap(window.contentView).bounds.width, accuracy: 1)

        header.sidebarToggle.performClick(nil)
        window.layoutIfNeeded()
        XCTAssertEqual(header.sidebarToggle.convert(header.sidebarToggle.bounds, to: nil), toggle)
        let collapsedRail = workspace.rail.view.convert(workspace.rail.view.bounds, to: nil)
        let collapsedPanel = panel.convert(panel.bounds, to: nil)
        XCTAssertEqual(collapsedRail.width, WorkspaceRail.width, accuracy: 1)
        XCTAssertEqual(collapsedPanel.minX, collapsedRail.maxX + workspace.splitView.dividerThickness, accuracy: 2)
        XCTAssertEqual(collapsedPanel.minY, 0, accuracy: 1)
        XCTAssertEqual(collapsedPanel.maxX, try XCTUnwrap(window.contentView).bounds.width, accuracy: 1)
        XCTAssertEqual(collapsedPanel.maxY, top, accuracy: 1, "collapsed panel stays full height")
        XCTAssertGreaterThanOrEqual(collapsedPanel.minX + workspace.detail.headerInset, toggle.maxX,
                                    "toggle stays clear of the workspace tabs")
    }

    /// Opening Settings, Archived Projects, Compose, Agents, File Explorer, Git Diff, or many
    /// terminal tabs and split/dock panes must never widen the window or push panes off-screen.
    func testModesAndMultipleTerminalsNeverWidenWindowOrOverflowRightPane() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-layout-audit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Mimpli.LayoutAudit.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        try settings.setProjectsRoot(root.path)

        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let workspace = WorkspaceController(settings: settings, store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = workspace
        window.setContentSize(NSSize(width: 1040, height: 640))
        window.contentMinSize = NSSize(width: 640, height: 340)
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        defer {
            workspace.stopAll()
            window.orderOut(nil)
            window.close()
        }
        workspace.loadProjects()
        window.layoutIfNeeded()

        func resetWidth(_ width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 640))
            window.layoutIfNeeded()
        }
        func assertWindowBounded(_ label: String, expectedWidth: CGFloat,
                                 file: StaticString = #filePath, line: UInt = #line) {
            window.layoutIfNeeded()
            XCTAssertEqual(window.frame.width, expectedWidth, accuracy: 1,
                           "\(label) must not resize the window", file: file, line: line)
            let panel = workspace.detail.panel
            let panelRect = panel.convert(panel.bounds, to: nil)
            XCTAssertLessThanOrEqual(panelRect.maxX, window.contentLayoutRect.maxX + 1,
                                     "\(label): panel must stay inside window", file: file, line: line)
        }
        func assertPanesContained(_ label: String, in layout: TerminalSplitView, panes: [WorkspacePane],
                                  file: StaticString = #filePath, line: UInt = #line) {
            window.layoutIfNeeded()
            workspace.detail.dock.layoutSubtreeIfNeeded()
            layout.layoutSubtreeIfNeeded()
            let layoutRect = layout.convert(layout.bounds, to: nil)
            let panelRect = workspace.detail.panel.convert(workspace.detail.panel.bounds, to: nil)
            XCTAssertGreaterThanOrEqual(layoutRect.minX, panelRect.minX - 1,
                                        "\(label): split view leading edge outside panel", file: file, line: line)
            XCTAssertLessThanOrEqual(layoutRect.maxX, panelRect.maxX + 1,
                                     "\(label): split view trailing edge outside panel", file: file, line: line)
            for pane in panes where pane.terminal.view.isDescendant(of: layout) {
                let rect = pane.terminal.view.convert(pane.terminal.view.bounds, to: nil)
                XCTAssertGreaterThanOrEqual(rect.minX, layoutRect.minX - 1,
                                            "\(label): pane \(pane.number) overflows left", file: file, line: line)
                XCTAssertLessThanOrEqual(rect.maxX, layoutRect.maxX + 1,
                                         "\(label): pane \(pane.number) overflows right", file: file, line: line)
                XCTAssertGreaterThan(rect.width, 10, "\(label): pane \(pane.number) collapsed", file: file, line: line)
                XCTAssertGreaterThan(rect.height, 10, "\(label): pane \(pane.number) collapsed vertically", file: file, line: line)
            }
        }

        // 1. Settings (all panes at 1040 and 640)
        resetWidth(1040)
        workspace.showSettings()
        for pane in [SettingsPane.shortcuts, .general, .appearance, .sidebar, .notifications, .connections, .agents] {
            workspace.detail.settingsPanel.select(pane)
            assertWindowBounded("Settings \(pane) @1040", expectedWidth: 1040)
        }
        resetWidth(640)
        for pane in [SettingsPane.shortcuts, .general, .appearance, .sidebar, .notifications, .connections, .agents] {
            workspace.detail.settingsPanel.select(pane)
            assertWindowBounded("Settings \(pane) @640", expectedWidth: 640)
        }
        workspace.leaveTab()

        // 3. ArchivedProjects (at 1040 and 640)
        resetWidth(1040)
        workspace.showTab(.archivedProjects)
        assertWindowBounded("ArchivedProjects @1040", expectedWidth: 1040)
        resetWidth(640)
        assertWindowBounded("ArchivedProjects @640", expectedWidth: 640)
        workspace.leaveTab()

        // 4. Compose form with wide preferredFieldWidth at narrow window width
        resetWidth(640)
        workspace.detail.compose(title: "Add Project", prompt: "Choose a folder", placeholder: "/path/to/project",
                                 fieldLabel: "Path", button: "Add", preferredFieldWidth: 520,
                                 submit: { _ in }, cancel: {})
        assertWindowBounded("Compose preferredFieldWidth=520 @640", expectedWidth: 640)

        // 5. Session with 15 tabs and 4 nested split panes
        resetWidth(1040)
        let record = SessionRecord(title: "Work")
        workspace.document.sessions.append(record)
        workspace.updateSidebar(selecting: record)
        let run = WorkspaceSession(record: record, project: nil, appearance: settings.terminalAppearance)
        workspace.runs[record.id] = run
        for tab in run.terminalTabs { workspace.configureLayout(tab.layout, in: run) }
        workspace.render(focus: false)
        assertWindowBounded("Single terminal @1040", expectedWidth: 1040)

        for _ in 0..<14 {
            _ = run.addTerminalTab()
            workspace.configureLayout(run.layout, in: run)
        }
        workspace.render(focus: false)
        assertWindowBounded("15 terminal tabs @1040", expectedWidth: 1040)
        resetWidth(640)
        assertWindowBounded("15 terminal tabs @640", expectedWidth: 640)
        resetWidth(1040)

        let firstPaneID = try XCTUnwrap(run.focusedPane?.id)
        let p2 = try XCTUnwrap(run.addPane(beside: firstPaneID, direction: .right))
        let p3 = try XCTUnwrap(run.addPane(beside: p2.id, direction: .right))
        _ = try XCTUnwrap(run.addPane(beside: p3.id, direction: .down))
        workspace.render(focus: false)
        assertWindowBounded("4 split panes @1040", expectedWidth: 1040)
        assertPanesContained("4 split panes @1040", in: run.layout, panes: Array(run.panes.values))

        let addButtonRect = workspace.detail.terminalTabs.addButton.convert(workspace.detail.terminalTabs.addButton.bounds, to: nil)
        XCTAssertLessThanOrEqual(addButtonRect.maxX, window.contentLayoutRect.maxX + 1, "tab bar + button must stay visible")

        // Sidebar collapse & expand while split
        workspace.toggleSidebar(nil)
        assertWindowBounded("Sidebar collapsed with splits", expectedWidth: 1040)
        assertPanesContained("Sidebar collapsed with splits", in: run.layout, panes: Array(run.panes.values))
        workspace.toggleSidebar(nil)
        assertWindowBounded("Sidebar expanded with splits", expectedWidth: 1040)
        assertPanesContained("Sidebar expanded with splits", in: run.layout, panes: Array(run.panes.values))

        // Resize window down to 640, up to 1400, back to 1040
        resetWidth(640)
        assertWindowBounded("Splits shrunk to 640", expectedWidth: 640)
        assertPanesContained("Splits shrunk to 640", in: run.layout, panes: Array(run.panes.values))
        resetWidth(1400)
        assertWindowBounded("Splits grown to 1400", expectedWidth: 1400)
        assertPanesContained("Splits grown to 1400", in: run.layout, panes: Array(run.panes.values))
        resetWidth(1040)
        assertWindowBounded("Splits restored to 1040", expectedWidth: 1040)
        assertPanesContained("Splits restored to 1040", in: run.layout, panes: Array(run.panes.values))

        // Round-trip CTO -> back to split terminals: right pane stays inside window
        workspace.openCTO()
        assertWindowBounded("CTO round-trip @1040", expectedWidth: 1040)
        workspace.leaveTab()
        workspace.render(focus: false)
        assertWindowBounded("Return from CTO @1040", expectedWidth: 1040)
        assertPanesContained("Return from CTO @1040", in: run.layout, panes: Array(run.panes.values))

        // 6. Restored 3-pane split with nil dividerFractions
        let restoredRecord = SessionRecord(title: "Restored")
        let tabID = UUID()
        let rp1 = UUID(), rp2 = UUID(), rp3 = UUID()
        restoredRecord.localTerminalState = LocalTerminalState(
            tabs: [
                TerminalTabSnapshot(
                    id: tabID,
                    number: 1,
                    layout: .split(.right, .pane(rp1), .split(.right, .pane(rp2), .pane(rp3))),
                    activePaneID: rp2,
                    dividerFractions: nil
                )
            ],
            selectedTabID: tabID,
            panes: [
                LocalTerminalPane(id: rp1, directory: root.path),
                LocalTerminalPane(id: rp2, directory: root.path),
                LocalTerminalPane(id: rp3, directory: root.path),
            ]
        )
        workspace.document.sessions.append(restoredRecord)
        let restoredRun = WorkspaceSession(record: restoredRecord, project: nil, appearance: settings.terminalAppearance)
        workspace.runs[restoredRecord.id] = restoredRun
        for tab in restoredRun.terminalTabs { workspace.configureLayout(tab.layout, in: restoredRun) }
        workspace.updateSidebar(selecting: restoredRecord)
        workspace.render(focus: false)
        assertWindowBounded("Restored 3-pane nil fractions @1040", expectedWidth: 1040)
        assertPanesContained("Restored 3-pane nil fractions @1040", in: restoredRun.layout, panes: Array(restoredRun.panes.values))
        resetWidth(640)
        assertPanesContained("Restored 3-pane nil fractions @640", in: restoredRun.layout, panes: Array(restoredRun.panes.values))
        resetWidth(1040)

        // 7. 3 dock groups side by side containing split terminals
        workspace.updateSidebar(selecting: record)
        workspace.render(focus: false)
        let tabs = run.terminalTabs
        var dock = workspace.dockLayout(for: run)
        XCTAssertTrue(dock.move(tabs[0].id, to: dock.activeGroup, edge: .right))
        let rightGroup = dock.activeGroup
        XCTAssertTrue(dock.move(tabs[1].id, to: rightGroup, edge: .right))
        run.record.dockLayout = dock
        workspace.render(focus: false)
        assertWindowBounded("3 dock groups @1040", expectedWidth: 1040)
        assertPanesContained("3 dock groups @1040", in: run.layout, panes: Array(run.panes.values))
        resetWidth(640)
        assertWindowBounded("3 dock groups @640", expectedWidth: 640)
        assertPanesContained("3 dock groups @640", in: run.layout, panes: Array(run.panes.values))
        resetWidth(1040)

        // 8. File Explorer & Git Diff (inside docked layout at 1040 and 640)
        workspace.showFileExplorer()
        assertWindowBounded("FileExplorer @1040", expectedWidth: 1040)
        resetWidth(640)
        assertWindowBounded("FileExplorer @640", expectedWidth: 640)
        resetWidth(1040)
        workspace.showGitDiff()
        assertWindowBounded("GitDiff @1040", expectedWidth: 1040)
        resetWidth(640)
        assertWindowBounded("GitDiff @640", expectedWidth: 640)
    }

    func testPopulatedGitDiffWithLongBranchAndPathNeverWidensNarrowWindow() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-gitdiff-width-\(UUID())")
        let repoDir = root.appendingPathComponent("long-repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repoDir
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
        }
        try git(["init", "-b", "feature/very-long-branch-name-that-must-truncate-cleanly-without-widening-window"])
        try git(["config", "user.email", "test@example.com"])
        try git(["config", "user.name", "Test"])
        let nested = repoDir.appendingPathComponent("Sources/VeryLongDirectoryName/SubDirectory/AnotherDeepFolder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let fileURL = nested.appendingPathComponent("VeryLongSwiftFileNameThatMustTruncateCleanly.swift")
        try "let a = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-m", "init"])
        try "let a = 1\nlet b = 2\nlet c = 3\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let suite = "Mimpli.GitDiffWidth.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let workspace = WorkspaceController(settings: settings, store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 500),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = workspace
        window.setContentSize(NSSize(width: 640, height: 500))
        window.contentMinSize = NSSize(width: 640, height: 340)
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        defer {
            workspace.stopAll()
            window.orderOut(nil)
            window.close()
        }

        let project = WorkspaceProject(path: repoDir.path)
        let record = SessionRecord(title: "GitWork")
        project.sessions.append(record)
        workspace.document.projects.append(project)
        workspace.updateSidebar(selecting: record)
        let run = WorkspaceSession(record: record, project: project, appearance: settings.terminalAppearance)
        workspace.runs[record.id] = run
        workspace.render(focus: false)
        workspace.showGitDiff()

        let diffView = workspace.gitDiffView(in: run)
        diffView.refreshNow(forceRender: true)
        let deadline = Date().addingTimeInterval(3.0)
        while diffView.snapshot == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        window.layoutIfNeeded()

        XCTAssertNotNil(diffView.snapshot)
        XCTAssertEqual(window.frame.width, 640, accuracy: 1, "Populated Git Diff must not widen narrow window")
        let panelRect = workspace.detail.panel.convert(workspace.detail.panel.bounds, to: nil)
        XCTAssertLessThanOrEqual(panelRect.maxX, window.contentLayoutRect.maxX + 1)
    }

    func testRailFooterFitsMinimumSidebarAndExposesAllProviderValues() throws {
        _ = NSApplication.shared
        let rail = WorkspaceRail()
        rail.view.frame = NSRect(x: 0, y: 0, width: WorkspaceRail.width, height: 640)
        rail.view.layoutSubtreeIfNeeded()
        let buttons = rail.usageButtons
        XCTAssertEqual(buttons.map(\.agent), [.codex, .claude, .agy])
        for button in buttons {
            button.update(AgentUsageState(snapshot: AgentUsageSnapshot(windows: [
                AgentUsageWindow(title: "7 jours", usedPercent: 38, resetsAt: nil),
            ], capturedAt: Date())))
            XCTAssertEqual(button.accessibilityValue() as? String, "38 % utilisés")
            let rectInRail = button.convert(button.bounds, to: rail.view)
            XCTAssertTrue(rail.view.bounds.contains(rectInRail))
        }
        for pair in zip(buttons, buttons.dropFirst()) {
            let first = pair.0.convert(pair.0.bounds, to: rail.view)
            let second = pair.1.convert(pair.1.bounds, to: rail.view)
            XCTAssertLessThanOrEqual(second.maxY, first.minY)
        }

        let connections = (1...6).map { SSHConnection(name: "host-\($0)", host: "host-\($0).local") }
        rail.updateMachines(connections, activeConnectionID: connections.first?.id)
        rail.view.frame = NSRect(x: 0, y: 0, width: WorkspaceRail.width, height: 340)
        rail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(rail.view.hasAmbiguousLayout)
    }

    func testRailPlacesCTOButtonAboveLocalMachineButton() {
        _ = NSApplication.shared
        let rail = WorkspaceRail()
        rail.view.frame = NSRect(x: 0, y: 0, width: WorkspaceRail.width, height: 640)
        rail.view.layoutSubtreeIfNeeded()

        let ctoRect = rail.ctoButton.convert(rail.ctoButton.bounds, to: rail.view)
        let localRect = rail.projectsButton.convert(rail.projectsButton.bounds, to: rail.view)
        // NSView default coordinates have origin at bottom-left, so higher minY means visually above.
        XCTAssertGreaterThan(ctoRect.minY, localRect.maxY, "CTO button should appear above the local machine button")
        XCTAssertEqual(ctoRect.midX, localRect.midX, accuracy: 0.5, "CTO and local machine buttons should be horizontally aligned")
    }

    @MainActor
    func testClosingWindowClosesNormallyAndReopensCleanly() throws {
        _ = NSApplication.shared
        let suite = "Termish.WindowCloseTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = WorkspaceWindow(settings: TermiaSettings(defaults: defaults))
        let window = try XCTUnwrap(controller.window)
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        controller.showWindow(nil)
        defer { window.orderOut(nil) }

        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertTrue(controller.windowShouldClose(window))

        window.performClose(nil)
        XCTAssertFalse(window.isVisible)

        // Dock reopen path calls showWindow(nil) on the retained WorkspaceWindow.
        controller.showWindow(nil)
        XCTAssertTrue(window.isVisible)
    }

    @MainActor
    func testClosingFullScreenWindowExitsFullScreenBeforeClosing() throws {
        _ = NSApplication.shared
        let suite = "Termish.WindowFullScreenCloseTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = WorkspaceWindow(settings: TermiaSettings(defaults: defaults))
        let window = try XCTUnwrap(controller.window)
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        controller.showWindow(nil)
        defer { window.orderOut(nil) }

        var simulatedFullScreen = true
        var exitFullScreenCalls = 0
        controller.isWindowFullScreenForTesting = { _ in simulatedFullScreen }
        controller.exitFullScreenForTesting = { _ in exitFullScreenCalls += 1 }

        // Clicking red close while in fullscreen must exit fullscreen first instead of calling orderOut directly.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(exitFullScreenCalls, 1)
        XCTAssertTrue(window.isVisible, "Window must remain visible until fullscreen exit completes to avoid a black space")

        // A second close click while exiting fullscreen must not re-toggle fullscreen.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(exitFullScreenCalls, 1)

        // Once macOS finishes exiting fullscreen, the window closes cleanly.
        simulatedFullScreen = false
        controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
        XCTAssertFalse(window.isVisible)

        // Reopening from the Dock restores the window cleanly.
        controller.showWindow(nil)
        XCTAssertTrue(window.isVisible)
    }
}
