import AppKit
import TerminalCore
import XCTest
@testable import Termia

/// Writes PNG previews of the main window when TERMISH_PREVIEW_DIR is set; skipped otherwise.
final class WindowPreviewTests: XCTestCase {
    func testRenderPreviews() throws {
        guard let output = ProcessInfo.processInfo.environment["TERMISH_PREVIEW_DIR"] else {
            throw XCTSkip("Set TERMISH_PREVIEW_DIR to render previews.")
        }
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer {
            NSApp.appearance = previous
            WorkspaceTheme.refresh()
        }
        for mode in [InterfaceAppearance.night, .day] {
            for scene in ["session", "collapsed", "project", "kanban", "empty"]
                + ["archives"] + SettingsPane.allCases.map({ "settings-\($0.rawValue)" }) {
                try render(scene: scene, mode: mode, to: URL(fileURLWithPath: output))
            }
        }
    }

    private func render(scene: String, mode: InterfaceAppearance, to output: URL) throws {
        let suite = "Mimpli.Preview.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TermiaSettings(defaults: defaults)
        settings.setInterfaceAppearance(mode)
        let appearanceController = InterfaceAppearanceController(settings: settings)
        defer { withExtendedLifetime(appearanceController) {} }

        let space = try WorkspaceSpace(name: "Clients")
        let mimpli = WorkspaceProject(path: "/tmp/mimpli", spaceID: space.id)
        mimpli.displayName = "mimpli"
        let refonte = SessionRecord(title: "Ambiance nocturne")
        let review = SessionRecord(title: "Revue du moteur VT")
        let zsh = SessionRecord(title: "zsh")
        mimpli.sessions = [refonte, review, zsh]
        let brefgo = WorkspaceProject(path: "/tmp/brefgo", spaceID: space.id)
        let notes = WorkspaceProject(path: "/tmp/notes")
        notes.sessions = [SessionRecord(title: "Journal")]
        var document = WorkspaceDocument()
        document.spaces = scene == "empty" ? [] : [space]
        document.projects = scene == "empty" ? [] : [mimpli, brefgo, notes]
        document.sessions = scene == "empty" ? [] : [SessionRecord(title: "~")]

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Mimpli Dev"
        window.isReleasedWhenClosed = false
        WorkspaceTheme.style(window, titleBar: WorkspaceTheme.skyTop, fullHeight: true)
        let split = NSSplitViewController()
        split.splitView = SkySplitView()
        split.splitView.isVertical = true
        split.splitView.dividerStyle = .thin
        let rail = WorkspaceRail()
        _ = rail.view
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        for button in descendants(rail.view).compactMap({ $0 as? AgentUsageButton }) {
            let used: Double
            switch button.agent {
            case .codex: used = 11
            case .claude: used = 38
            case .agy: used = 44
            }
            button.update(AgentUsageState(snapshot: AgentUsageSnapshot(windows: [
                AgentUsageWindow(title: "7 jours", usedPercent: used,
                                 resetsAt: Date().addingTimeInterval(3600)),
            ], capturedAt: Date())))
        }
        let sidebar = ProjectSidebar()
        _ = sidebar.view
        sidebar.presentation = { record in
            if record === refonte {
                return .init(label: "Claude Code est au travail", sign: .working)
            }
            if record === review {
                return .init(label: "Codex attend une réponse", sign: .waiting)
            }
            return nil
        }
        if scene != "empty" {
            func agent(_ record: SessionRecord, _ agent: SessionAgent, _ state: SidebarAgentState) -> SidebarAgentItem {
                .init(id: record.id, sessionID: record.id, agent: agent, title: record.title, subtitle: nil,
                      machineName: nil, connectionID: nil, state: state, stateChangedAt: Date(), isSelected: false)
            }
            sidebar.updateAgents([agent(refonte, .claude, .working), agent(review, .codex, .blocked), agent(zsh, .agy, .idle)])
        }
        let railItem = NSSplitViewItem(viewController: rail)
        railItem.minimumThickness = WorkspaceRail.width
        railItem.maximumThickness = WorkspaceRail.width
        railItem.canCollapse = false
        railItem.holdingPriority = .required
        split.addSplitViewItem(railItem)
        let sidebarItem = NSSplitViewItem(viewController: sidebar)
        sidebarItem.minimumThickness = 190
        sidebarItem.preferredThicknessFraction = 0.24
        split.addSplitViewItem(sidebarItem)
        let detail = WorkspaceDetail(settings: settings)
        let detailItem = NSSplitViewItem(viewController: detail)
        split.addSplitViewItem(detailItem)
        window.contentViewController = split
        split.view.wantsLayer = true
        window.setContentSize(NSSize(width: 1040, height: 640))
        split.splitView.setPosition(WorkspaceRail.width, ofDividerAt: 0)
        split.splitView.setPosition(WorkspaceRail.width + 240, ofDividerAt: 1)
        let header = WorkspaceHeader()
        header.translatesAutoresizingMaskIntoConstraints = false
        split.view.addSubview(header, positioned: .above, relativeTo: split.splitView)
        window.layoutIfNeeded()
        let placement = WorkspaceHeader.placement(in: split.view)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: split.view.leadingAnchor, constant: placement.leading),
            header.centerYAnchor.constraint(equalTo: split.view.topAnchor, constant: placement.centerFromTop),
        ])
        if scene == "collapsed" { sidebarItem.isCollapsed = true }
        window.layoutIfNeeded()
        header.update(sidebarCollapsed: sidebarItem.isCollapsed)
        detail.setSidebarCollapsed(sidebarItem.isCollapsed)
        let detailOriginX = detail.view.convert(detail.view.bounds, to: split.view).minX
        detail.setHeaderInset(sidebarItem.isCollapsed ? max(0, placement.leading + WorkspaceHeader.buttonHeight + 10 - detailOriginX) : 0)

        switch scene {
        case "session", "collapsed":
            sidebar.update(document, selecting: refonte, expanding: mimpli)
            let terminal = Terminal(columns: 90, rows: 30)
            let view = TerminalView(terminal: terminal, appearance: settings.terminalAppearance)
            terminal.feed(Self.sample.utf8)
            let firstTab = UUID()
            detail.terminalTabs.update([.init(id: firstTab, title: "Terminal"),
                                        .init(id: UUID(), title: "Terminal 2")], selectedID: firstTab)
            detail.show(terminals: TerminalSplitView(id: UUID(), terminal: view))
        case "project":
            sidebar.update(document, selecting: brefgo)
            detail.show(placeholder: "No sessions yet", button: "New Session")
        case "kanban":
            sidebar.update(document)
            rail.setActiveTab(.kanban)
            sidebar.selectTab(.kanban)
            detail.showTab(.kanban)
            detail.kanban.update(
                tickets: [
                    KanbanTicket(title: "Add export CSV", status: .todo, projectID: brefgo.id, projectName: "brefgo", projectPath: brefgo.path),
                    KanbanTicket(title: "Sync daily notes", status: .todo, projectID: notes.id, projectName: "notes", projectPath: notes.path, paused: true),
                    KanbanTicket(title: "Fix PTY resize", status: .inProgress, projectID: mimpli.id, projectName: "mimpli", projectPath: mimpli.path, progress: "Worker · TerminalView.swift", branch: "sf-task/1/pty"),
                    KanbanTicket(title: "Clarify shortcut", status: .inProgress, projectID: brefgo.id, projectName: "brefgo", projectPath: brefgo.path, jobID: "sf-demo", needsAttention: true, error: "Confirm key binding"),
                    KanbanTicket(title: "Kanban mode", status: .review, projectID: mimpli.id, projectName: "mimpli", projectPath: mimpli.path, progress: "Checks passed", prURL: "https://github.com/agentdouble/termia/pull/42"),
                    KanbanTicket(title: "Markdown index", status: .merge, projectID: notes.id, projectName: "notes", projectPath: notes.path, progress: "Merge queue", prURL: "https://github.com/agentdouble/notes/pull/8"),
                    KanbanTicket(title: "Inherit split dir", status: .done, projectID: mimpli.id, projectName: "mimpli", projectPath: mimpli.path, prURL: "https://github.com/agentdouble/termia/pull/39"),
                ],
                projects: [
                    KanbanProjectOption(id: mimpli.id, name: "mimpli", path: mimpli.path),
                    KanbanProjectOption(id: brefgo.id, name: "brefgo", path: brefgo.path),
                    KanbanProjectOption(id: notes.id, name: "notes", path: notes.path),
                ]
            )
        case "archives":
            sidebar.update(document)
            rail.setActiveTab(.archivedProjects)
            sidebar.setContext(detail.settingsPanel.navigation, keepsAgents: false)
            detail.showTab(.archivedProjects)
            notes.archivedAt = Date()
            detail.archivedProjects.update(document)
        case let scene where scene.hasPrefix("settings"):
            sidebar.update(document)
            rail.setActiveTab(.settings)
            sidebar.selectTab(.settings)
            detail.showTab(.settings)
            sidebar.setContext(detail.settingsPanel.navigation, keepsAgents: false)
            detail.settingsPanel.connectionsView.read = { [SSHConnection(name: "radis", host: "radis.example"), SSHConnection(name: "codein", host: "codein.example")] }
            let page = scene.split(separator: "-").last.flatMap { SettingsPane(rawValue: String($0)) }
            detail.settingsPanel.select(page ?? .general)
        default:
            sidebar.update(document)
            detail.show(button: "New Project", secondaryButton: "Existing Folder…")
        }
        window.layoutIfNeeded()
        window.displayIfNeeded()

        let frame = try XCTUnwrap(window.contentView?.superview)
        frame.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        // cacheDisplay skips layer contents (the painting); composite the content layer tree on top.
        let content = try XCTUnwrap(window.contentView)
        content.displayIfNeeded()
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
        let origin = content.convert(NSPoint.zero, to: frame)
        graphics.cgContext.scaleBy(x: scale, y: scale)
        graphics.cgContext.translateBy(x: origin.x, y: origin.y - content.bounds.height)
        content.layer?.render(in: graphics.cgContext)
        graphics.flushGraphics()
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("\(mode.rawValue)-\(scene).png"))
        window.close()
    }

    private static let sample: String = {
        let esc = "\u{1b}["
        return [
            "\(esc)?25l\(esc)1m›\(esc)0m Donne une vraie ambiance nocturne à Mimpli",
            "",
            "\(esc)1m•\(esc)0m Explored",
            "  \(esc)2m└ Read WorkspaceTheme.swift, ProjectSidebar.swift\(esc)22m",
            "",
            "\(esc)1m•\(esc)0m Ran \(esc)1mswift test -c release\(esc)0m",
            "  \(esc)2m└ Executed 64 tests, with 0 failures (0 unexpected)\(esc)22m",
            "",
            "\(esc)1m•\(esc)0m Edited Sources/Termia/WorkspaceTheme.swift \(esc)32m(+14\(esc)0m \(esc)31m-8)\(esc)0m",
            "    \(esc)2m12\(esc)22m \(esc)31m-    static let canvas = color(0x101516, day: 0xf8faf7)\(esc)0m",
            "    \(esc)2m12\(esc)22m \(esc)32m+    static let canvas = color(0x0c1238, day: 0xf8f2e2)\(esc)0m",
            "",
            "\(esc)34mmain\(esc)0m \(esc)33m⇡2\(esc)0m \(esc)36m~/Projects/mimpli\(esc)0m \(esc)35m✦ swift 6.4\(esc)0m",
            "",
            "Le terminal est la lampe ; le reste de la nuit tourne autour.",
            "",
            "\(esc)1m›\(esc)0m \(esc)2mAsk Codex to do anything\(esc)22m\(esc)?25h",
        ].joined(separator: "\r\n") + "\(esc)17;3H"
    }()
}
