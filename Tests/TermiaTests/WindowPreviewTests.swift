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
            for scene in ["session", "collapsed", "project", "remote", "empty"]
                + ["kanban", "kanban-panel", "kanban-edit", "kanban-compose", "kanban-wide"]
                + ["cto", "cto-collapsed", "cto-empty", "cto-wide", "factory"]
                + ["archives"] + SettingsPane.allCases.map({ "settings-\($0.rawValue)" }) {
                try render(scene: scene, mode: mode, to: URL(fileURLWithPath: output))
            }
            for scene in ["session", "kanban", "cto", "settings-general"] {
                for (name, width) in [("min", SidebarLayout.minimumWidth), ("max", SidebarLayout.maximumWidth)] {
                    try render(scene: scene, sidebarWidth: width, suffix: "-sidebar-\(name)", mode: mode, to: URL(fileURLWithPath: output))
                }
            }
        }
    }

    private func render(scene: String, sidebarWidth: CGFloat = SidebarLayout.defaultWidth, suffix: String = "", mode: InterfaceAppearance, to output: URL) throws {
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
        sidebarItem.minimumThickness = SidebarLayout.minimumWidth
        sidebarItem.maximumThickness = SidebarLayout.maximumWidth
        split.addSplitViewItem(sidebarItem)
        let detail = WorkspaceDetail(settings: settings)
        let detailItem = NSSplitViewItem(viewController: detail)
        split.addSplitViewItem(detailItem)
        window.contentViewController = split
        split.view.wantsLayer = true
        window.setContentSize(NSSize(width: 1040, height: 640))
        split.splitView.setPosition(WorkspaceRail.width, ofDividerAt: 0)
        sidebar.view.widthAnchor.constraint(equalToConstant: sidebarWidth).isActive = true
        let header = WorkspaceHeader()
        header.translatesAutoresizingMaskIntoConstraints = false
        split.view.addSubview(header, positioned: .above, relativeTo: split.splitView)
        window.layoutIfNeeded()
        let placement = WorkspaceHeader.placement(in: split.view)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: split.view.leadingAnchor, constant: placement.leading),
            header.centerYAnchor.constraint(equalTo: split.view.topAnchor, constant: placement.centerFromTop),
        ])
        if ["collapsed", "kanban-wide", "cto-wide"].contains(scene) { sidebarItem.isCollapsed = true }
        window.layoutIfNeeded()
        let radis = SSHConnection(name: "radis", host: "radis.example")
        let codein = SSHConnection(name: "codein", host: "codein.example")
        let hasOwnSidebar = ["cto", "kanban", "settings", "archives"].contains { scene.hasPrefix($0) }
        header.update(machine: hasOwnSidebar ? nil : .init(scene == "remote" ? radis : nil, in: [codein, radis]))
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
            detail.show(placeholder: "Aucune session", button: "Nouvelle session")
        case "remote":
            document.connections = [codein, radis]
            let formable = WorkspaceProject(path: "/srv/formable", connectionID: radis.id)
            formable.sessions = [SessionRecord(title: "Exports")]
            document.projects += [formable, WorkspaceProject(path: "/srv/marcelina", connectionID: radis.id)]
            rail.updateMachines(document.connections, activeConnectionID: radis.id)
            sidebar.update(document, activeConnectionID: radis.id, selecting: formable.sessions[0])
            detail.show(placeholder: "Aucune session", button: "Nouvelle session")
        case let scene where scene.hasPrefix("kanban"):
            sidebar.update(document)
            rail.setActiveTab(.kanban)
            sidebar.selectTab(.kanban)
            detail.showTab(.kanban)
            sidebar.setContext(detail.kanban.filterView)
            func task(_ title: String, _ status: KanbanStatus, _ project: WorkspaceProject, pr: Int? = nil) -> KanbanTicket {
                KanbanTicket(title: title, status: status, projectID: project.id, projectName: project.name, projectPath: project.path,
                             prURL: pr.map { "https://github.com/agentdouble/\(project.name)/pull/\($0)" })
            }
            var paused = task("Synchroniser les notes du jour", .todo, notes)
            paused.paused = true
            var running = task("Corriger le redimensionnement du terminal", .inProgress, mimpli)
            running.jobID = "preview-running"
            var question = task("Clarifier le raccourci de partage", .inProgress, brefgo, pr: 12)
            question.description = "Le raccourci actuel entre en conflit avec celui du système.\n\n- Choisir une combinaison libre\n- Mettre à jour `Shortcut.swift`"
            question.jobID = "preview-question"
            question.replies = [KanbanReply(text: "Regarde d’abord les raccourcis déjà pris.")]
            question.needsAttention = true
            question.error = "Quel raccourci faut-il utiliser pour le partage ?"
            detail.kanban.updateMachines([SSHConnection(name: "radis", host: "radis.example")], selected: .local)
            detail.kanban.update(
                tickets: [task("Ajouter l’export CSV", .todo, brefgo), paused, running, question,
                          task("Isoler le module Kanban", .review, mimpli, pr: 42),
                          task("Restaurer les onglets au lancement", .done, mimpli, pr: 39), task("Importer le journal", .done, notes, pr: 7)],
                projects: [mimpli, brefgo, notes].map { KanbanProjectOption(id: $0.id, name: $0.name, path: $0.path) }
            )
            window.layoutIfNeeded()
            switch scene {
            case "kanban-panel": detail.kanban.openTicket(question)
            case "kanban-edit":
                detail.kanban.openTicket(question)
                detail.kanban.panel?.beginEditing()
            case "kanban-compose":
                detail.kanban.setProjectFilter(brefgo.id)
                detail.kanban.compose()
            default: break
            }
        case let scene where scene.hasPrefix("cto"):
            let formable = WorkspaceProject(path: "/srv/formable", connectionID: radis.id)
            document.connections = [codein, radis]
            document.projects.append(formable)
            let data = FileManager.default.temporaryDirectory.appendingPathComponent("cto-preview-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: data) }
            document.cto = CTOWorkspace(directory: data.path, folders: [CTOScopeTarget(directory: "/tmp/outils")])
            if scene != "cto-empty" {
                let enabled = [mimpli, formable].map(document.ctoTarget(for:))
                document.cto?.conversation.ctoTargets = enabled
            }
            sidebar.update(document)
            rail.updateMachines(document.connections, activeConnectionID: nil)
            rail.setActiveTab(.cto)
            sidebar.selectTab(.cto)
            let chat = ChatableView(state: try XCTUnwrap(document.cto).conversation, connection: nil,
                                    transcriptStore: ChatableTranscriptStore(url: data.appendingPathComponent("transcript.json")))
            detail.cto.show(chat)
            detail.showTab(.cto)
            sidebar.setContext(detail.cto.sidebar)
            if scene == "cto-collapsed" {
                detail.cto.sidebar.setCollapsedMachineKeys([CTOSidebarView.localMachineKey])
            }
            detail.cto.sidebar.update(document.ctoSections, conversations: scene == "cto-empty" ? [] : [
                .init(id: UUID(), title: "Pilotage", location: "mimpli · Pilotage"),
            ]) { id in id.map { WorkspaceMachineAccent.color(for: $0, in: document.connections) } ?? WorkspaceTheme.spark }
        case "factory":
            sidebar.update(document)
            rail.setActiveTab(.factory)
            sidebar.selectTab(.factory)
            detail.showTab(.factory)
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
            detail.show(button: "Nouveau projet", secondaryButton: "Dossier existant…")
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
        try data.write(to: output.appendingPathComponent("\(mode.rawValue)-\(scene)\(suffix).png"))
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
