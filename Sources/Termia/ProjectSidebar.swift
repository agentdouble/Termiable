import AppKit

/// Every left edge (header text, chevrons, footer icons) starts on `gutter`;
/// every trailing action ends on `gutter` from the right.
enum SidebarLayout {
    static let gutter: CGFloat = 12
    static let buttonSize: CGFloat = 24
    static let buttonGap: CGFloat = 4
    static let indentation: CGFloat = 15
    static let chevronWidth: CGFloat = 8
    static let chevronGap: CGFloat = 5
    static let contentInset = gutter + chevronWidth + chevronGap
    static let iconWidth: CGFloat = 17
    static let titleGap: CGFloat = 6
    static let sessionTitleInset = iconWidth + titleGap - indentation
    /// Space between a symbol button's edge and its glyph.
    static let symbolInset: CGFloat = 5
}

/// Places disclosure chevrons and rows on the sidebar's shared left axis.
private final class SidebarOutlineView: NSOutlineView {
    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        let frame = super.frameOfOutlineCell(atRow: row)
        guard !frame.isEmpty else { return frame }
        let glyphLeft = SidebarLayout.gutter + CGFloat(level(forRow: row)) * indentationPerLevel
        return NSRect(x: glyphLeft - (frame.width - SidebarLayout.chevronWidth) / 2, y: frame.minY,
                      width: frame.width, height: frame.height)
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let frame = super.frameOfCell(atColumn: column, row: row)
        let x = SidebarLayout.contentInset + CGFloat(level(forRow: row)) * indentationPerLevel
        return NSRect(x: x, y: frame.minY, width: max(0, frame.maxX - x), height: frame.height)
    }
}

final class ProjectSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    let outline: NSOutlineView = SidebarOutlineView()
    let createButton: NSButton = SidebarCreateButton()
    private let settings = WorkspaceButton(symbol: "gearshape", help: "Settings")
    private let agents = WorkspaceButton(symbol: "square.grid.2x2", help: "Agents")
    private let kanban = WorkspaceButton(symbol: "rectangle.split.3x1", help: "Kanban")
    private let factory = WorkspaceButton(symbol: "cpu", help: "SoftwareFactory")
    private let archives = WorkspaceButton(symbol: "archivebox", help: "Archived Projects", title: "Archived Projects")
    private let usageMonitor = AgentUsageMonitor()
    private let codexUsage = AgentUsageButton(agent: .codex)
    private let claudeUsage = AgentUsageButton(agent: .claude)
    private let agyUsage = AgentUsageButton(agent: .agy)
    private var selectionBeforeTab: AnyObject?
    private(set) var document = WorkspaceDocument()
    private var hasLoaded = false
    private var rootItems: [AnyObject] = []
    private var machineNodes: [UUID: WorkspaceMachine] = [:]
    private var spacesByConnection: [UUID: [WorkspaceSpace]] = [:]
    private var projectsByConnection: [UUID: [WorkspaceProject]] = [:]
    private var sessionsByConnection: [UUID: [SessionRecord]] = [:]
    private var projectsBySpace: [UUID: [WorkspaceProject]] = [:]
    private var sessionsBySpace: [UUID: [SessionRecord]] = [:]
    private var isUpdating = false

    var onAddProject: ((WorkspaceSpace?, SSHConnection?) -> Void)?
    var onAttachProject: ((WorkspaceSpace?, SSHConnection?) -> Void)?
    var onNewSpace: ((SSHConnection?) -> Void)?
    var onNewTerminal: (() -> Void)?
    var onRemoveProject: ((WorkspaceProject) -> Void)?
    var onRemoveSpace: ((WorkspaceSpace) -> Void)?
    var onArchiveProject: ((WorkspaceProject) -> Void)?
    var onShowArchivedProjects: (() -> Void)?
    var onRenameProject: ((WorkspaceProject) -> Void)?
    var projectColorInfo: ((WorkspaceProject) -> (effective: KanbanProjectColor, custom: KanbanProjectColor?))?
    var onSelectProjectColor: ((WorkspaceProject, KanbanProjectColor?) -> Void)?
    var onRenameSpace: ((WorkspaceSpace) -> Void)?
    var onDrop: ((WorkspaceDrop) -> Bool)?
    var onSettings: (() -> Void)?
    var onAgents: (() -> Void)?
    var onKanban: (() -> Void)?
    var onSoftwareFactory: (() -> Void)?
    var onNewSession: ((WorkspaceProject) -> Void)?
    var onNewIsolatedSession: ((WorkspaceProject) -> Void)?
    var onRefreshRemoteSessions: ((WorkspaceProject) -> Void)?
    var isPreparingWorktree: ((WorkspaceProject) -> Bool)?
    var onDeleteSession: ((SessionRecord) -> Void)?
    var onSelection: ((Any?) -> Void)?
    var presentation: ((SessionRecord) -> SessionPresentation?)?
    var sessionActionLabel: ((SessionRecord) -> String?)?
    var onSessionAction: ((SessionRecord) -> Void)?
    var canOpenSessionInFinder: ((SessionRecord) -> Bool)?
    var onOpenSessionInFinder: ((SessionRecord) -> Void)?
    var onOpenProjectInFinder: ((WorkspaceProject) -> Void)?

    func machineNode(for connectionID: UUID) -> WorkspaceMachine? {
        machineNodes[connectionID]
    }

    var selection: Any? {
        let row = outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) : nil
    }

    var visibleSessionIDs: Set<UUID> {
        Set((0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? SessionRecord)?.id })
    }

    override func loadView() {
        view = NSView()
        let sky = SkyView(frame: view.bounds)
        sky.autoresizingMask = [.width, .height]
        view.addSubview(sky)

        createButton.target = self
        createButton.action = #selector(openCreateMenu)
        settings.target = self
        settings.action = #selector(showSettings)
        agents.target = self
        agents.action = #selector(showAgents)
        kanban.target = self
        kanban.action = #selector(showKanban)
        factory.target = self
        factory.action = #selector(showSoftwareFactory)
        factory.setAccessibilityIdentifier("sidebar.softwareFactory")
        archives.target = self
        archives.action = #selector(showArchivedProjects)
        archives.outlined = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("project"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        // Indentation must not widen the action column past the scroll view.
        outline.autoresizesOutlineColumn = false
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.style = .plain
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.rowHeight = 29
        outline.indentationPerLevel = SidebarLayout.indentation
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        configureDragging()
        outline.setAccessibilityLabel("Spaces, Projects and Sessions")
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        outline.menu = contextMenu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        usageMonitor.onUpdate = { [weak self] agent, state in
            switch agent {
            case .codex: self?.codexUsage.update(state)
            case .claude: self?.claudeUsage.update(state)
            case .agy: self?.agyUsage.update(state)
            }
        }
        codexUsage.onRefresh = { [weak self] in self?.usageMonitor.refresh(.codex) }
        claudeUsage.onRefresh = { [weak self] in self?.usageMonitor.refresh(.claude) }
        agyUsage.onRefresh = { [weak self] in self?.usageMonitor.refresh(.agy) }
        let topDivider = NSView()
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)
        let footerDivider = NSView()
        WorkspaceTheme.fill(footerDivider, color: WorkspaceTheme.border)

        for child in [topDivider, createButton, scroll, footerDivider, archives, settings, agents, kanban, factory, codexUsage, claudeUsage, agyUsage] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        // Align the sidebar's top hairline at y = 36 with the workspace tab strip's bottom border.
        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: view.topAnchor, constant: 35),
            topDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),
            createButton.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 10),
            createButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: SidebarLayout.gutter),
            createButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -SidebarLayout.gutter),
            createButton.heightAnchor.constraint(equalToConstant: 32),
            scroll.topAnchor.constraint(equalTo: createButton.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -4),
            footerDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),
            footerDivider.bottomAnchor.constraint(equalTo: archives.topAnchor, constant: -6),
            archives.leadingAnchor.constraint(equalTo: settings.leadingAnchor),
            archives.bottomAnchor.constraint(equalTo: settings.topAnchor, constant: -4),
            settings.leadingAnchor.constraint(equalTo: view.leadingAnchor,
                                              constant: SidebarLayout.gutter - SidebarLayout.symbolInset),
            settings.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            agents.leadingAnchor.constraint(equalTo: settings.trailingAnchor, constant: 3),
            agents.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            kanban.leadingAnchor.constraint(equalTo: agents.trailingAnchor, constant: 3),
            kanban.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            factory.leadingAnchor.constraint(equalTo: kanban.trailingAnchor, constant: 3),
            factory.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            codexUsage.leadingAnchor.constraint(equalTo: factory.trailingAnchor, constant: 4),
            codexUsage.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            claudeUsage.leadingAnchor.constraint(equalTo: codexUsage.trailingAnchor, constant: 2),
            claudeUsage.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            agyUsage.leadingAnchor.constraint(equalTo: claudeUsage.trailingAnchor, constant: 2),
            agyUsage.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            agyUsage.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -4),
        ])
        for button in [settings, agents, kanban, factory] {
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
                button.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            ])
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        usageMonitor.start()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        usageMonitor.stop()
    }

    func update(_ document: WorkspaceDocument, selecting item: AnyObject? = nil,
                expanding project: WorkspaceProject? = nil) {
        _ = view
        isUpdating = true
        defer { isUpdating = false }
        let firstLoad = !hasLoaded
        hasLoaded = true
        let previousMachines = machineNodes
        var nextMachines: [UUID: WorkspaceMachine] = [:]
        var expandedMachines: [WorkspaceMachine] = []
        for connection in document.connections {
            let node: WorkspaceMachine
            let isNew: Bool
            if let existing = previousMachines[connection.id] {
                existing.connection = connection
                node = existing
                isNew = false
            } else {
                node = WorkspaceMachine(connection)
                isNew = true
            }
            nextMachines[connection.id] = node
            if firstLoad || isNew || outline.isItemExpanded(node) {
                expandedMachines.append(node)
            }
        }
        machineNodes = nextMachines

        let expandedSpaces = firstLoad ? document.spaces : self.document.spaces.filter { outline.isItemExpanded($0) }
        let activeProjects = document.activeProjects
        let expandedProjects = firstLoad ? activeProjects : activeProjects.filter { outline.isItemExpanded($0) }
        self.document = document

        let connectionIDs = Set(document.connections.map(\.id))
        let spaceIDs = Set(document.spaces.map(\.id))
        rootItems = []
        spacesByConnection.removeAll(keepingCapacity: true)
        projectsByConnection.removeAll(keepingCapacity: true)
        sessionsByConnection.removeAll(keepingCapacity: true)
        projectsBySpace.removeAll(keepingCapacity: true)
        sessionsBySpace.removeAll(keepingCapacity: true)

        for space in document.spaces {
            if let connectionID = space.connectionID, connectionIDs.contains(connectionID) {
                spacesByConnection[connectionID, default: []].append(space)
            } else {
                rootItems.append(space)
            }
        }
        for project in activeProjects {
            if let spaceID = project.spaceID, spaceIDs.contains(spaceID) {
                projectsBySpace[spaceID, default: []].append(project)
            } else if let connectionID = project.connectionID, connectionIDs.contains(connectionID) {
                projectsByConnection[connectionID, default: []].append(project)
            } else {
                rootItems.append(project)
            }
        }
        for record in document.sessions {
            if let spaceID = record.spaceID, spaceIDs.contains(spaceID) {
                sessionsBySpace[spaceID, default: []].append(record)
            } else if let connectionID = record.connectionID, connectionIDs.contains(connectionID) {
                sessionsByConnection[connectionID, default: []].append(record)
            } else {
                rootItems.append(record)
            }
        }
        for connection in document.connections {
            if let node = machineNodes[connection.id] {
                rootItems.append(node)
            }
        }

        outline.reloadData()
        for machine in expandedMachines { outline.expandItem(machine) }
        for space in expandedSpaces { outline.expandItem(space) }
        for project in expandedProjects { outline.expandItem(project) }
        selectRow(for: item, expanding: project)
    }

    func select(_ item: AnyObject, expanding project: WorkspaceProject?) {
        isUpdating = true
        defer { isUpdating = false }
        selectRow(for: item, expanding: project)
    }

    func reveal(_ container: WorkspaceContainer) {
        switch container {
        case .root: break
        case .machine(let id):
            if let machine = machineNodes[id] { outline.expandItem(machine) }
        case .space(let id):
            if let space = document.space(withID: id) {
                if let machineID = space.connectionID, let machine = machineNodes[machineID] {
                    outline.expandItem(machine)
                }
                outline.expandItem(space)
            }
        case .project(let id):
            if let project = document.projects.first(where: { $0.id == id }) {
                if let space = document.space(withID: project.spaceID) {
                    if let machineID = space.connectionID, let machine = machineNodes[machineID] {
                        outline.expandItem(machine)
                    }
                    outline.expandItem(space)
                } else if let machineID = project.connectionID, let machine = machineNodes[machineID] {
                    outline.expandItem(machine)
                }
                outline.expandItem(project)
            }
        }
    }

    private func selectRow(for item: AnyObject?, expanding project: WorkspaceProject?) {
        let parentSpaceID = (project ?? (item as? WorkspaceProject))?.spaceID ?? (item as? SessionRecord)?.spaceID
        let parentSpace = document.space(withID: parentSpaceID)
        let machineID: UUID?
        if let parentSpace {
            machineID = parentSpace.connectionID
        } else if let space = item as? WorkspaceSpace {
            machineID = space.connectionID
        } else if let targetProject = project ?? (item as? WorkspaceProject) {
            machineID = targetProject.connectionID
        } else if let record = item as? SessionRecord {
            machineID = record.connectionID
        } else {
            machineID = nil
        }
        if let machineID, let machine = machineNodes[machineID] {
            outline.expandItem(machine)
        }
        if let parentSpace {
            outline.expandItem(parentSpace)
        }
        if let project { outline.expandItem(project) }
        guard let item else { outline.deselectAll(nil); return }
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    func selectTab(_ tab: WorkspaceTab) {
        if let selection { selectionBeforeTab = selection as AnyObject }
        settings.emphasized = tab == .settings
        agents.emphasized = tab == .agents
        kanban.emphasized = tab == .kanban
        factory.emphasized = tab == .factory
        archives.emphasized = tab == .archivedProjects
        isUpdating = true
        defer { isUpdating = false }
        outline.deselectAll(nil)
    }

    func leaveTab(restoreSelection: Bool) {
        settings.emphasized = false
        agents.emphasized = false
        kanban.emphasized = false
        factory.emphasized = false
        archives.emphasized = false
        defer { selectionBeforeTab = nil }
        guard restoreSelection else { return }
        isUpdating = true
        defer { isUpdating = false }
        let previous = selectionBeforeTab.map { outline.row(forItem: $0) } ?? -1
        let row = previous >= 0 ? previous : (rootItems.isEmpty ? -1 : 0)
        if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
    }

    func refresh(_ record: SessionRecord) {
        let row = outline.row(forItem: record)
        guard row >= 0 else { return }
        let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRow
        cell?.textField?.stringValue = record.displayTitle
        cell?.setStatus(presentation?(record), workspace: record.workspace, agents: record.agentKinds)
    }

    /// The creation menu behind the full-width sidebar New button.
    func showAddMenu(below anchor: NSView) {
        let menu = NSMenu()
        menu.minimumWidth = anchor.bounds.width

        let terminal = menu.addItem(withTitle: "Terminal", action: #selector(newTerminal), keyEquivalent: "")
        terminal.target = self
        terminal.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)

        let space = menu.addItem(withTitle: "Space", action: #selector(newSpace), keyEquivalent: "")
        space.target = self
        space.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)

        let project = menu.addItem(withTitle: "Project", action: nil, keyEquivalent: "")
        project.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        let projectMenu = NSMenu()
        projectMenu.addItem(withTitle: "Create…", action: #selector(addProject), keyEquivalent: "").target = self
        addExistingFolderItem(to: projectMenu)
        project.submenu = projectMenu

        menu.appearance = NSApp.effectiveAppearance

        let y = anchor.isFlipped ? anchor.bounds.maxY + 4 : anchor.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchor)
    }

    @objc private func openCreateMenu() { showAddMenu(below: createButton) }

    @objc private func addProject() { onAddProject?(nil, nil) }
    @objc private func newSpace() { onNewSpace?(nil) }
    @objc private func newTerminal() { onNewTerminal?() }
    @objc private func showSettings() { onSettings?() }
    @objc private func showAgents() { onAgents?() }
    @objc private func showKanban() { onKanban?() }
    @objc private func showSoftwareFactory() { onSoftwareFactory?() }
    @objc private func showArchivedProjects() { onShowArchivedProjects?() }

    private func addExistingFolderItem(to menu: NSMenu, in space: WorkspaceSpace? = nil, on machine: WorkspaceMachine? = nil) {
        let item = menu.addItem(withTitle: "Existing Folder…", action: #selector(attachProject(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = space ?? (machine as AnyObject?)
    }

    @objc private func attachProject(_ sender: NSMenuItem) {
        if let space = sender.representedObject as? WorkspaceSpace {
            onAttachProject?(space, document.connection(withID: space.connectionID))
        } else if let machine = sender.representedObject as? WorkspaceMachine {
            onAttachProject?(nil, machine.connection)
        } else {
            onAttachProject?(nil, nil)
        }
    }

    private func addNewProjectItem(to menu: NSMenu, in space: WorkspaceSpace? = nil, on machine: WorkspaceMachine? = nil) {
        let item = menu.addItem(withTitle: "New Project", action: #selector(createProjectInContainer(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = space ?? (machine as AnyObject?)
    }

    @objc private func createProjectInContainer(_ sender: NSMenuItem) {
        if let space = sender.representedObject as? WorkspaceSpace {
            onAddProject?(space, document.connection(withID: space.connectionID))
        } else if let machine = sender.representedObject as? WorkspaceMachine {
            onAddProject?(nil, machine.connection)
        } else {
            onAddProject?(nil, nil)
        }
    }

    private func addNewSpaceItem(to menu: NSMenu, on machine: WorkspaceMachine) {
        let item = menu.addItem(withTitle: "New Space", action: #selector(createSpaceOnMachine(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = machine
    }

    @objc private func createSpaceOnMachine(_ sender: NSMenuItem) {
        if let machine = sender.representedObject as? WorkspaceMachine {
            onNewSpace?(machine.connection)
        }
    }

    private func showProjectMenu(in space: WorkspaceSpace, from row: NSView) {
        let menu = NSMenu()
        addNewProjectItem(to: menu, in: space)
        addExistingFolderItem(to: menu, in: space)
        menu.appearance = NSApp.effectiveAppearance

        menu.popUp(positioning: nil, at: NSPoint(x: row.bounds.maxX - SidebarLayout.gutter, y: row.bounds.minY), in: row)
    }

    private func showMachineAddMenu(for machine: WorkspaceMachine, from row: NSView) {
        let menu = NSMenu()
        addNewSpaceItem(to: menu, on: machine)
        menu.addItem(.separator())
        addNewProjectItem(to: menu, on: machine)
        addExistingFolderItem(to: menu, on: machine)
        menu.appearance = NSApp.effectiveAppearance

        menu.popUp(positioning: nil, at: NSPoint(x: row.bounds.maxX - SidebarLayout.gutter, y: row.bounds.minY), in: row)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.appearance = NSApp.effectiveAppearance
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) else { menu.removeAllItems(); return }
        configure(menu, for: item)
    }

    private func showOptions(for item: AnyObject, from row: NSView) {
        let menu = NSMenu()
        configure(menu, for: item)
        menu.appearance = NSApp.effectiveAppearance

        menu.popUp(positioning: nil, at: NSPoint(x: row.bounds.maxX - SidebarLayout.gutter, y: row.bounds.minY), in: row)
    }

    private func configure(_ menu: NSMenu, for item: Any) {
        menu.removeAllItems()
        switch item {
        case let machine as WorkspaceMachine:
            if outlineView(outline, isItemExpandable: machine) {
                let disclosure = menu.addItem(withTitle: outline.isItemExpanded(machine) ? "Collapse Machine" : "Expand Machine",
                                              action: #selector(toggleMachineDisclosure(_:)), keyEquivalent: "")
                disclosure.target = self
                disclosure.representedObject = machine
                menu.addItem(.separator())
            }
            addNewSpaceItem(to: menu, on: machine)
            addNewProjectItem(to: menu, on: machine)
            addExistingFolderItem(to: menu, on: machine)
        case let space as WorkspaceSpace:
            let rename = menu.addItem(withTitle: "Rename…", action: #selector(renameSpace(_:)), keyEquivalent: "")
            rename.target = self
            rename.representedObject = space
            let disclosure = menu.addItem(withTitle: outline.isItemExpanded(space) ? "Collapse Space" : "Expand Space",
                                          action: #selector(toggleSpaceDisclosure(_:)), keyEquivalent: "")
            disclosure.target = self
            disclosure.representedObject = space
            menu.addItem(.separator())
            addNewProjectItem(to: menu, in: space)
            addExistingFolderItem(to: menu, in: space)
            menu.addItem(.separator())
            let remove = menu.addItem(withTitle: "Remove Space…", action: #selector(removeSpace(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = space
        case let record as SessionRecord:
            if let label = sessionActionLabel?(record) {
                let item = menu.addItem(withTitle: label, action: #selector(performSessionAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = record
            }
            if canOpenSessionInFinder?(record) == true {
                if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                let open = menu.addItem(withTitle: "Open in Finder", action: #selector(openSessionInFinder(_:)), keyEquivalent: "")
                open.target = self
                open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                open.representedObject = record
            }
        case let project as WorkspaceProject:
            let rename = menu.addItem(withTitle: "Rename…", action: #selector(renameProject(_:)), keyEquivalent: "")
            rename.target = self
            rename.representedObject = project
            if let colorInfo = projectColorInfo?(project), onSelectProjectColor != nil {
                let colorItem = menu.addItem(withTitle: "Couleur des cartes", action: nil, keyEquivalent: "")
                colorItem.image = colorInfo.effective.swatchImage(size: 10)
                colorItem.submenu = KanbanProjectColor.makeSelectionMenu(
                    title: "Couleur des cartes",
                    selected: colorInfo.custom,
                    target: self,
                    action: #selector(selectProjectColor(_:)),
                    representedObject: { ProjectColorSelectionPayload(project: project, color: $0) }
                )
            }
            if project.connectionID == nil {
                let open = menu.addItem(withTitle: "Open in Finder", action: #selector(openProjectInFinder(_:)), keyEquivalent: "")
                open.target = self
                open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                open.representedObject = project
            } else {
                let refresh = menu.addItem(withTitle: "Refresh Remote Sessions", action: #selector(refreshRemoteSessions(_:)), keyEquivalent: "")
                refresh.target = self
                refresh.representedObject = project
            }
            menu.addItem(.separator())
            let archive = menu.addItem(withTitle: "Archive Project", action: #selector(archiveProject(_:)), keyEquivalent: "")
            archive.target = self
            archive.representedObject = project
            let remove = menu.addItem(withTitle: "Remove Project…", action: #selector(removeProject(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = project
        default:
            break
        }
    }

    @objc private func removeProject(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onRemoveProject?(project) }
    }

    @objc private func archiveProject(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onArchiveProject?(project) }
    }

    @objc private func refreshRemoteSessions(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onRefreshRemoteSessions?(project) }
    }

    @objc private func renameProject(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onRenameProject?(project) }
    }

    @objc private func selectProjectColor(_ sender: NSMenuItem) {
        if let payload = sender.representedObject as? ProjectColorSelectionPayload {
            onSelectProjectColor?(payload.project, payload.color)
        }
    }

    @objc private func renameSpace(_ sender: NSMenuItem) {
        if let space = sender.representedObject as? WorkspaceSpace { onRenameSpace?(space) }
    }

    @objc private func removeSpace(_ sender: NSMenuItem) {
        if let space = sender.representedObject as? WorkspaceSpace { onRemoveSpace?(space) }
    }

    @objc private func performSessionAction(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? SessionRecord { onSessionAction?(record) }
    }

    @objc private func openSessionInFinder(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? SessionRecord { onOpenSessionInFinder?(record) }
    }

    @objc private func openProjectInFinder(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onOpenProjectInFinder?(project) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let machine = item as? WorkspaceMachine {
            return (spacesByConnection[machine.id]?.count ?? 0)
                + (projectsByConnection[machine.id]?.count ?? 0)
                + (sessionsByConnection[machine.id]?.count ?? 0)
        }
        if let space = item as? WorkspaceSpace {
            return (projectsBySpace[space.id]?.count ?? 0) + (sessionsBySpace[space.id]?.count ?? 0)
        }
        if let project = item as? WorkspaceProject { return project.sessions.count }
        return item == nil ? rootItems.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let machine = item as? WorkspaceMachine {
            let spaces = spacesByConnection[machine.id] ?? []
            if index < spaces.count { return spaces[index] }
            let projects = projectsByConnection[machine.id] ?? []
            if index < spaces.count + projects.count { return projects[index - spaces.count] }
            return sessionsByConnection[machine.id]![index - spaces.count - projects.count]
        }
        if let space = item as? WorkspaceSpace {
            let projects = projectsBySpace[space.id] ?? []
            if index < projects.count { return projects[index] }
            return sessionsBySpace[space.id]![index - projects.count]
        }
        if let project = item as? WorkspaceProject { return project.sessions[index] }
        return rootItems[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        self.outlineView(outlineView, numberOfChildrenOfItem: item) > 0
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if !isUpdating { onSelection?(selection) }
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let row = WorkspaceSelectionRow()
        // Outline rows coalesce their cell buttons; expose both actions to assistive input.
        if let project = item as? WorkspaceProject {
            row.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "New Session", handler: { [weak self, weak project] in
                    guard let self, let project else { return false }
                    onNewSession?(project)
                    return true
                }),
                NSAccessibilityCustomAction(name: "New Isolated Terminal", handler: { [weak self, weak project] in
                    guard let self, let project, isPreparingWorktree?(project) != true else { return false }
                    onNewIsolatedSession?(project)
                    return true
                }),
            ])
        }
        return row
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let machine = item as? WorkspaceMachine {
            let row = SidebarRow(title: machine.name.uppercased(), symbol: "server.rack",
                                 addLabel: "Add in \(machine.name)",
                                 moreLabel: "Options for machine \(machine.name)",
                                 isSpace: true, isMachine: true)
            row.toolTip = [machine.connection.destination, machine.connection.projectsRoot].joined(separator: " · ")
            row.onNew = { [weak self, weak machine, weak row] in
                if let machine, let row { self?.showMachineAddMenu(for: machine, from: row) }
            }
            row.onMore = { [weak self, weak machine, weak row] in
                if let machine, let row { self?.showOptions(for: machine, from: row) }
            }
            return row
        }
        if let space = item as? WorkspaceSpace {
            let row = SidebarRow(title: space.name.uppercased(), addLabel: "Add Project in \(space.name)",
                                 moreLabel: "Options for space \(space.name)", isSpace: true)
            row.onNew = { [weak self, weak space, weak row] in
                if let space, let row { self?.showProjectMenu(in: space, from: row) }
            }
            row.onMore = { [weak self, weak space, weak row] in
                if let space, let row { self?.showOptions(for: space, from: row) }
            }
            return row
        }
        if let project = item as? WorkspaceProject {
            let connection = document.connections.first { $0.id == project.connectionID }
            let row = SidebarRow(title: project.name, symbol: project.connectionID == nil ? "folder" : "network", addLabel: "New Session in \(project.name)",
                                 isolatedLabel: "New Isolated Terminal in \(project.name)",
                                 moreLabel: "Options for project \(project.name)",
                                 preparingIsolation: isPreparingWorktree?(project) == true)
            row.toolTip = [connection?.name, project.path].compactMap { $0 }.joined(separator: " · ")
            row.onNew = { [weak self, weak project] in
                if let project { self?.onNewSession?(project) }
            }
            row.onNewIsolated = { [weak self, weak project] in
                if let project { self?.onNewIsolatedSession?(project) }
            }
            row.onMore = { [weak self, weak project, weak row] in
                if let project, let row { self?.showOptions(for: project, from: row) }
            }
            return row
        }
        if let session = item as? SessionRecord {
            let row = SidebarRow(title: session.displayTitle)
            row.setStatus(presentation?(session), workspace: session.workspace, agents: session.agentKinds)
            row.onDelete = { [weak self, weak session] in
                if let session { self?.onDeleteSession?(session) }
            }
            return row
        }
        return nil
    }
}

private final class SidebarRow: NSTableCellView {
    private static let statusSize: CGFloat = 14
    private static let statusGap: CGFloat = 4

    var onNew: (() -> Void)?
    var onNewIsolated: (() -> Void)?
    var onMore: (() -> Void)?
    var onDelete: (() -> Void)?
    private let indicator = NSImageView()
    private let isolationIndicator = NSImageView()
    private let agentIcons = SessionAgentIcons()
    private let spinner = NSProgressIndicator()
    private var titleTrailing: NSLayoutConstraint?
    private var isolationTrailing: NSLayoutConstraint?
    private var titleLeading: NSLayoutConstraint?
    private var agentIconsWidth: NSLayoutConstraint?
    /// Shown only while the pointer is over the row.
    private var hoverActions: [WorkspaceButton] = []
    private var hoverTracking: NSTrackingArea?

    init(title: String, symbol: String? = nil, addLabel: String? = nil,
         isolatedLabel: String? = nil, moreLabel: String? = nil,
         preparingIsolation: Bool = false, isSpace: Bool = false, isMachine: Bool = false) {
        super.init(frame: .zero)
        let labelColor = isMachine ? WorkspaceTheme.text.withAlphaComponent(0.92)
            : (isSpace ? WorkspaceTheme.muted : WorkspaceTheme.text)
        let label = WorkspaceTheme.label(title, size: isSpace ? 10.5 : 12,
                                         color: labelColor,
                                         weight: isSpace || symbol != nil ? .semibold : .regular)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if isSpace {
            label.attributedStringValue = NSAttributedString(string: title, attributes: [
                .font: WorkspaceTheme.mono(10, weight: .semibold), .foregroundColor: labelColor, .kern: 1.2,
            ])
        }
        textField = label

        let action: WorkspaceButton
        if let addLabel {
            action = WorkspaceButton(symbol: "plus", help: addLabel)
            action.action = #selector(performAdd)
        } else {
            action = WorkspaceButton(symbol: "trash", help: "Delete Session")
            action.action = #selector(deleteSession)
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isDisplayedWhenStopped = false
            spinner.isHidden = true
        }
        action.target = self
        action.alphaValue = 0
        hoverActions.append(action)

        for child in [label, action] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        var firstAction = action
        if let isolatedLabel {
            let isolated = WorkspaceButton(symbol: "plus", help: isolatedLabel, symbolSize: 9)
            isolated.target = self
            isolated.action = #selector(performIsolatedAdd)
            isolated.isEnabled = !preparingIsolation
            isolated.alphaValue = 0
            hoverActions.append(isolated)
            isolated.translatesAutoresizingMaskIntoConstraints = false
            addSubview(isolated)
            NSLayoutConstraint.activate([
                isolated.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -2),
                isolated.centerYAnchor.constraint(equalTo: centerYAnchor),
                isolated.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
                isolated.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            ])
            firstAction = isolated
        }
        if let moreLabel {
            let more = WorkspaceButton(symbol: "ellipsis", help: moreLabel)
            more.target = self
            more.action = #selector(performMore)
            more.alphaValue = 0
            hoverActions.append(more)
            more.translatesAutoresizingMaskIntoConstraints = false
            addSubview(more)
            NSLayoutConstraint.activate([
                more.trailingAnchor.constraint(equalTo: firstAction.leadingAnchor, constant: -2),
                more.centerYAnchor.constraint(equalTo: centerYAnchor),
                more.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
                more.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            ])
            firstAction = more
        }
        let labelTrailing = label.trailingAnchor.constraint(equalTo: firstAction.leadingAnchor, constant: -SidebarLayout.titleGap)
        if addLabel == nil {
            titleTrailing = labelTrailing
            isolationIndicator.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Isolated copy")
            isolationIndicator.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            isolationIndicator.contentTintColor = WorkspaceTheme.accent
            isolationIndicator.setAccessibilityLabel("Isolated copy")
            let trailing = isolationIndicator.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -Self.statusGap)
            isolationTrailing = trailing
            for child in [isolationIndicator, indicator, spinner] as [NSView] {
                child.isHidden = true
                child.translatesAutoresizingMaskIntoConstraints = false
                addSubview(child)
                NSLayoutConstraint.activate([
                    child.centerYAnchor.constraint(equalTo: centerYAnchor),
                    child.widthAnchor.constraint(equalToConstant: Self.statusSize),
                    child.heightAnchor.constraint(equalToConstant: Self.statusSize),
                ])
                if child !== isolationIndicator {
                    child.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -Self.statusGap).isActive = true
                }
            }
            trailing.isActive = true
            agentIcons.translatesAutoresizingMaskIntoConstraints = false
            addSubview(agentIcons)
            let width = agentIcons.widthAnchor.constraint(equalToConstant: 0)
            agentIconsWidth = width
            NSLayoutConstraint.activate([
                width,
                agentIcons.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarLayout.sessionTitleInset),
                agentIcons.centerYAnchor.constraint(equalTo: centerYAnchor),
                agentIcons.heightAnchor.constraint(equalToConstant: SessionAgentIcons.size),
            ])
        }
        if let symbol {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            icon.symbolConfiguration = .init(pointSize: isMachine ? 12 : 14, weight: .medium)
            icon.contentTintColor = WorkspaceTheme.muted
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: SidebarLayout.iconWidth),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: SidebarLayout.titleGap),
            ])
        } else {
            let leading = label.leadingAnchor.constraint(equalTo: leadingAnchor,
                                                         constant: isSpace ? 0 : SidebarLayout.sessionTitleInset)
            if addLabel == nil { titleLeading = leading }
            leading.isActive = true
        }
        NSLayoutConstraint.activate([
            action.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            action.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            labelTrailing,
            action.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
            action.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setStatus(_ status: SessionPresentation?, workspace: IsolatedWorkspace? = nil, agents: [SessionAgent] = []) {
        agentIcons.update(agents)
        agentIconsWidth?.constant = agentIcons.contentWidth
        titleLeading?.constant = SidebarLayout.sessionTitleInset + agentIcons.contentWidth
            + (agents.isEmpty ? 0 : SidebarLayout.titleGap)
        let statusWidth = status == nil ? 0 : Self.statusSize + Self.statusGap
        let isolationWidth = workspace == nil ? 0 : Self.statusSize + Self.statusGap
        titleTrailing?.constant = -SidebarLayout.titleGap - statusWidth - isolationWidth
        isolationTrailing?.constant = -Self.statusGap - statusWidth
        isolationIndicator.isHidden = workspace == nil
        isolationIndicator.toolTip = workspace.map { "Isolated copy\n\($0.branch)\n\($0.path)" }
        let animates = status?.animates == true
        let wasAnimating = !spinner.isHidden
        if animates != wasAnimating {
            spinner.isHidden = !animates
            if animates { spinner.startAnimation(nil) }
            else { spinner.stopAnimation(nil) }
        }
        spinner.setAccessibilityLabel(status?.label)
        indicator.isHidden = status == nil || animates
        indicator.image = status.flatMap {
            NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.label)
        }
        indicator.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        indicator.contentTintColor = status?.color
        let agentNames = agents.isEmpty ? nil : agents.map(\.title).joined(separator: " · ")
        toolTip = [textField?.stringValue, agentNames, status?.label, workspace == nil ? nil : "Isolated copy", workspace?.branch, workspace?.path]
            .compactMap { $0 }.joined(separator: "\n")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard !hoverActions.isEmpty else { return }
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInActiveApp],
                                  owner: self)
        hoverTracking = area
        addTrackingArea(area)
        // Rows rebuilt under a resting pointer receive no mouseEntered.
        if let window {
            setHovered(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
        }
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func setHovered(_ hovered: Bool) {
        for action in hoverActions { action.alphaValue = hovered ? (action.isEnabled ? 1 : 0.4) : 0 }
    }

    @objc private func performAdd() { onNew?() }
    @objc private func performIsolatedAdd() { onNewIsolated?() }
    @objc private func performMore() { onMore?() }
    @objc private func deleteSession() { onDelete?() }
}

private final class WorkspaceSelectionRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let visibleWidth = min(bounds.width, enclosingScrollView?.contentSize.width ?? bounds.width)
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: visibleWidth, height: bounds.height)
            .insetBy(dx: 6, dy: 1.5)
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        // Crisp orange vertical indicator on the active row.
        WorkspaceTheme.spark.setFill()
        NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.midY - 7, width: 2.5, height: 14),
                     xRadius: 1, yRadius: 1).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class ProjectColorSelectionPayload: NSObject {
    let project: WorkspaceProject
    let color: KanbanProjectColor?

    init(project: WorkspaceProject, color: KanbanProjectColor?) {
        self.project = project
        self.color = color
    }
}

/// Full-width creation button at the top of the sidebar (Terminal / Space / Project).
private final class SidebarCreateButton: NSButton {
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = "New"
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = "New Terminal, Space or Project"
        setAccessibilityLabel("New")
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        let active = isEnabled && (hover || isHighlighted)
        (active ? WorkspaceTheme.selected : WorkspaceTheme.canvas).setFill()
        path.fill()
        (active ? WorkspaceTheme.accent : WorkspaceTheme.border).setStroke()
        path.stroke()

        let plusColor = active ? WorkspaceTheme.accent : WorkspaceTheme.accent
        let textColor = isEnabled ? WorkspaceTheme.text : WorkspaceTheme.muted
        let chevronColor = active ? WorkspaceTheme.accent : WorkspaceTheme.muted

        let inset: CGFloat = 10
        var x = inset
        if let plus = WorkspaceTheme.symbol("plus", size: 12, weight: .semibold, color: plusColor) {
            plus.draw(in: NSRect(x: x, y: ((bounds.height - plus.size.height) / 2).rounded(),
                                 width: plus.size.width, height: plus.size.height))
            x += plus.size.width + 7
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(12.5, weight: .medium),
            .foregroundColor: textColor,
        ]
        let label = title as NSString
        let size = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: x, y: ((bounds.height - size.height) / 2).rounded()), withAttributes: attrs)

        if let chevron = WorkspaceTheme.symbol("chevron.down", size: 10, weight: .medium, color: chevronColor) {
            chevron.draw(in: NSRect(x: bounds.width - inset - chevron.size.width,
                                    y: ((bounds.height - chevron.size.height) / 2).rounded(),
                                    width: chevron.size.width, height: chevron.size.height))
        }
    }
}
