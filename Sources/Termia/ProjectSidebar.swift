import AppKit

/// Every left edge (header text, chevrons, footer icons) starts on `gutter`;
/// every trailing action ends on `gutter` from the right.
enum SidebarLayout {
    static let minimumWidth: CGFloat = 150
    static let defaultWidth: CGFloat = 184
    static let maximumWidth: CGFloat = 380
    static let gutter: CGFloat = 12
    static let buttonSize: CGFloat = 24
    static let buttonGap: CGFloat = 4
    static let indentation: CGFloat = 15
    static let chevronWidth: CGFloat = 8
    static let chevronGap: CGFloat = 5
    static let contentInset = gutter + chevronWidth + chevronGap
    static let titleGap: CGFloat = 6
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
        // Sessions line up with their project's title: weight alone tells them apart.
        let isProjectSession = item(atRow: row) is SessionRecord && parent(forItem: item(atRow: row)) is WorkspaceProject
        let depth = CGFloat(level(forRow: row) - (isProjectSession ? 1 : 0))
        let x = SidebarLayout.contentInset + depth * indentationPerLevel
        return NSRect(x: x, y: frame.minY, width: max(0, frame.maxX - x), height: frame.height)
    }
}

final class ProjectSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    let outline: NSOutlineView = SidebarOutlineView()
    let createControl = SidebarCreateControl()
    let agentsDivider = SidebarHorizontalDivider()
    let agentsPanel = SidebarAgentsPanel()
    private var preferredAgentsHeight: CGFloat = SidebarAgentsPanel.defaultExpandedHeight
    private var agentsHeightConstraint: NSLayoutConstraint?
    private(set) var preferences = SidebarPreferences()
    /// Where the column lays out: its texts never widen the sidebar.
    private var content = NSLayoutGuide()
    private let scroll = NSScrollView()
    private let topDivider = NSView()
    private var contextView: NSView?
    private var contextHidesAgents = false
    /// Where the tree was scrolled when a page took its place.
    private var treeOrigin: NSPoint?
    private var selectionBeforeTab: AnyObject?
    private(set) var document = WorkspaceDocument()
    private(set) var activeConnectionID: UUID?
    private var hasLoaded = false
    private var rootItems: [AnyObject] = []
    private var machineNodes: [UUID: WorkspaceMachine] = [:]
    private var projectsBySpace: [UUID: [WorkspaceProject]] = [:]
    private var sessionsBySpace: [UUID: [SessionRecord]] = [:]
    var collapsedItemIDs: Set<UUID> = []
    var isUpdating = false

    var onAddProject: ((WorkspaceSpace?, SSHConnection?) -> Void)?
    var onAttachProject: ((WorkspaceSpace?, SSHConnection?) -> Void)?
    var onNewSpace: ((SSHConnection?) -> Void)?
    var onNewTerminal: (() -> Void)?
    var onCreateSession: (() -> Void)?
    var shortcut: ((ShortcutAction) -> Shortcut?)? { didSet { refreshShortcuts() } }
    var onRemoveProject: ((WorkspaceProject) -> Void)?
    var onRemoveSpace: ((WorkspaceSpace) -> Void)?
    var onArchiveProject: ((WorkspaceProject) -> Void)?
    var onRenameProject: ((WorkspaceProject) -> Void)?
    var projectColorInfo: ((WorkspaceProject) -> (effective: KanbanProjectColor, custom: KanbanProjectColor?))?
    var onSelectProjectColor: ((WorkspaceProject, KanbanProjectColor?) -> Void)?
    var onRenameSpace: ((WorkspaceSpace) -> Void)?
    var onDrop: ((WorkspaceDrop) -> Bool)?
    var onNewSession: ((WorkspaceProject) -> Void)?
    var onNewIsolatedSession: ((WorkspaceProject) -> Void)?
    var onRefreshRemoteSessions: ((WorkspaceProject) -> Void)?
    var isPreparingWorktree: ((WorkspaceProject) -> Bool)?
    /// How a project relates to the open CTO, or `nil` when there is none.
    var ctoMembership: ((WorkspaceProject) -> CTOScopeMembership?)?
    var onToggleCTO: ((WorkspaceProject) -> Void)?
    var onDeleteSession: ((SessionRecord) -> Void)?
    var onSelection: ((Any?) -> Void)?
    var presentation: ((SessionRecord) -> SessionPresentation?)?
    var sessionActionLabel: ((SessionRecord) -> String?)?
    var onSessionAction: ((SessionRecord) -> Void)?
    var canOpenSessionInFinder: ((SessionRecord) -> Bool)?
    var onOpenSessionInFinder: ((SessionRecord) -> Void)?
    var onOpenProjectInFinder: ((WorkspaceProject) -> Void)?
    var onSelectAgent: ((UUID, UUID) -> Void)?
    var onSelectAgentItem: ((SidebarAgentItem) -> Void)?
    var onAgentsHeightChanged: ((CGFloat) -> Void)?
    var onAgentsCollapsedChanged: ((Bool) -> Void)?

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
        let pane = SplitPaneView()
        view = pane
        content = pane.contentGuide
        let sky = SkyView(frame: view.bounds)
        sky.autoresizingMask = [.width, .height]
        view.addSubview(sky)

        createControl.sessionButton.target = self
        createControl.sessionButton.action = #selector(createSession)
        createControl.menuButton.target = self
        createControl.menuButton.action = #selector(openCreateMenu)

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
        outline.rowHeight = preferences.rowHeight
        outline.indentationPerLevel = SidebarLayout.indentation
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        configureDragging()
        outline.setAccessibilityLabel("Espaces, projets et sessions")
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        outline.menu = contextMenu

        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)

        agentsPanel.onSelectAgent = { [weak self] sessionID, paneID in
            self?.onSelectAgent?(sessionID, paneID)
        }
        agentsPanel.onSelectItem = { [weak self] item in
            guard let self else { return }
            if let onSelectAgentItem {
                onSelectAgentItem(item)
            } else {
                onSelectAgent?(item.sessionID, item.id)
            }
        }
        agentsPanel.accentColorForConnection = { [weak self] connectionID in
            guard let self else { return WorkspaceMachineAccent.local }
            return WorkspaceMachineAccent.color(forConnectionID: connectionID, name: nil, in: document.connections)
        }
        agentsPanel.accentColorForItem = { [weak self] item in
            guard let self else { return WorkspaceMachineAccent.local }
            return WorkspaceMachineAccent.color(
                forConnectionID: item.connectionID,
                name: item.machineName,
                in: document.connections
            )
        }
        agentsPanel.onCollapsedChanged = { [weak self] collapsed in
            self?.applyAgentsPanelHeight()
            self?.onAgentsCollapsedChanged?(collapsed)
        }
        agentsDivider.onDragDelta = { [weak self] delta in
            self?.adjustAgentsPanelHeight(by: delta)
        }
        agentsDivider.onResetHeight = { [weak self] in
            self?.resetAgentsPanelHeight()
        }

        for child in [topDivider, createControl, scroll, agentsDivider, agentsPanel] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        let agentsHeight = agentsPanel.heightAnchor.constraint(equalToConstant: SidebarAgentsPanel.collapsedHeight)
        agentsHeight.priority = NSLayoutConstraint.Priority(999)
        agentsHeightConstraint = agentsHeight
        // Align the sidebar's top hairline at y = 36 with the workspace tab strip's bottom border.
        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: view.topAnchor, constant: 35),
            topDivider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),
            createControl.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 10),
            createControl.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: SidebarLayout.gutter),
            createControl.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -SidebarLayout.gutter),
            createControl.heightAnchor.constraint(equalToConstant: 32),
            scroll.topAnchor.constraint(equalTo: createControl.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: agentsDivider.topAnchor),
            agentsDivider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            agentsDivider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            agentsDivider.heightAnchor.constraint(equalToConstant: 7),
            agentsPanel.topAnchor.constraint(equalTo: agentsDivider.bottomAnchor),
            agentsPanel.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            agentsPanel.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            agentsPanel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            agentsHeight,
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        applyAgentsPanelHeight()
    }

    /// Lends the column to the open page, whose own navigation replaces the project tree.
    func setContext(_ context: NSView?, keepsAgents: Bool = true) {
        _ = view
        contextHidesAgents = context != nil && !keepsAgents
        if contextView !== context {
            if contextView == nil { treeOrigin = scroll.contentView.bounds.origin }
            contextView?.removeFromSuperview()
            contextView = context
            if let context {
                context.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(context)
                NSLayoutConstraint.activate([
                    context.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
                    context.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                    context.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                    context.bottomAnchor.constraint(equalTo: agentsDivider.topAnchor),
                ])
            }
            createControl.isHidden = context != nil
            scroll.isHidden = context != nil
        }
        applyAgentsPanelHeight()
        if context == nil, let origin = treeOrigin {
            treeOrigin = nil
            view.layoutSubtreeIfNeeded()
            scrollTree(to: origin)
        }
    }

    func setPreferredAgentsHeight(_ height: CGFloat) {
        preferredAgentsHeight = max(SidebarAgentsPanel.minimumExpandedHeight, height)
        if isViewLoaded {
            applyAgentsPanelHeight()
        }
    }

    func updateAgents(_ items: [SidebarAgentItem]) {
        _ = view
        agentsPanel.update(items)
        applyAgentsPanelHeight()
    }

    func setAgentsCollapsed(_ collapsed: Bool) {
        _ = view
        agentsPanel.isCollapsed = collapsed
        applyAgentsPanelHeight()
    }

    func apply(_ preferences: SidebarPreferences) {
        self.preferences = preferences
        guard isViewLoaded else { return }
        outline.rowHeight = preferences.rowHeight
        applyAgentsPanelHeight()
        refreshSummaries()
    }

    /// The panel hugs its list, up to the height chosen by dragging and to the room left by the tree.
    private var maximumAgentsHeight: CGFloat {
        let available = view.bounds.height > 140
            ? max(SidebarAgentsPanel.minimumExpandedHeight, floor((view.bounds.height - 96) * 0.62))
            : .greatestFiniteMagnitude
        return min(available, agentsPanel.fittingListHeight)
    }

    private func applyAgentsPanelHeight() {
        let isShown = preferences.showsAgents && !contextHidesAgents
        agentsPanel.isHidden = !isShown
        agentsDivider.isHidden = !isShown
        let isExpanded = isShown && !agentsPanel.items.isEmpty && !agentsPanel.isCollapsed
        agentsDivider.isResizable = isExpanded
        let target: CGFloat
        if !isShown { target = 0 }
        else if isExpanded { target = min(preferredAgentsHeight, maximumAgentsHeight) }
        else { target = SidebarAgentsPanel.collapsedHeight }
        if abs((agentsHeightConstraint?.constant ?? 0) - target) > 0.5 {
            agentsHeightConstraint?.constant = target
        }
    }

    private func adjustAgentsPanelHeight(by delta: CGFloat) {
        guard agentsDivider.isResizable, let current = agentsHeightConstraint?.constant else { return }
        let maximum = maximumAgentsHeight
        let height = min(max(current + delta, min(SidebarAgentsPanel.minimumExpandedHeight, maximum)), maximum).rounded()
        guard abs(height - current) >= 0.5 else { return }
        preferredAgentsHeight = height
        applyAgentsPanelHeight()
        onAgentsHeightChanged?(preferredAgentsHeight)
    }

    private func resetAgentsPanelHeight() {
        guard agentsDivider.isResizable else { return }
        preferredAgentsHeight = SidebarAgentsPanel.defaultExpandedHeight
        applyAgentsPanelHeight()
        onAgentsHeightChanged?(preferredAgentsHeight)
    }

    private var activeAccentColor: NSColor {
        if let activeConnectionID {
            return WorkspaceMachineAccent.color(for: activeConnectionID, in: document.connections)
        }
        return WorkspaceTheme.spark
    }

    func update(_ document: WorkspaceDocument, selecting item: AnyObject? = nil,
                expanding project: WorkspaceProject? = nil) {
        update(document, activeConnectionID: activeConnectionID, selecting: item, expanding: project)
    }

    func update(_ document: WorkspaceDocument, activeConnectionID: UUID?,
                selecting item: AnyObject? = nil, expanding project: WorkspaceProject? = nil) {
        _ = view
        isUpdating = true
        defer { isUpdating = false }
        let firstLoad = !hasLoaded
        hasLoaded = true
        // A background refresh reloads the tree under the user: it must stay where they scrolled it.
        let previousSelection = selection as AnyObject?
        let previousOrigin = scroll.contentView.bounds.origin

        let previousMachines = machineNodes
        var nextMachines: [UUID: WorkspaceMachine] = [:]
        for connection in document.connections {
            if let existing = previousMachines[connection.id] {
                existing.connection = connection
                nextMachines[connection.id] = existing
            } else {
                nextMachines[connection.id] = WorkspaceMachine(connection)
            }
        }
        machineNodes = nextMachines

        // Preserve any programmatic collapse made on currently mounted items before reloading.
        if !firstLoad {
            for space in self.document.spaces where outline.row(forItem: space) >= 0 {
                if outline.isItemExpanded(space) { collapsedItemIDs.remove(space.id) }
                else if outlineView(outline, isItemExpandable: space) { collapsedItemIDs.insert(space.id) }
            }
            for existingProject in self.document.activeProjects where outline.row(forItem: existingProject) >= 0 {
                if outline.isItemExpanded(existingProject) { collapsedItemIDs.remove(existingProject.id) }
                else if outlineView(outline, isItemExpandable: existingProject) { collapsedItemIDs.insert(existingProject.id) }
            }
        }

        self.document = document
        let connectionIDs = Set(document.connections.map(\.id))
        let scopedConnectionID = activeConnectionID.flatMap { connectionIDs.contains($0) ? $0 : nil }
        self.activeConnectionID = scopedConnectionID

        let activeConnection = scopedConnectionID.flatMap { document.connection(withID: $0) }
        let accent = activeAccentColor
        createControl.sessionButton.toolTip = activeConnection.map { "Nouvelle session sur \($0.name)" } ?? "Nouvelle session"
        refreshShortcuts()
        createControl.sessionButton.accentColor = activeConnection != nil ? accent : WorkspaceTheme.accent

        let activeProjects = document.activeProjects
        let scopedSpaces = document.spaces.filter { space in
            if let scopedConnectionID {
                return space.connectionID == scopedConnectionID
            }
            return space.connectionID == nil || !connectionIDs.contains(space.connectionID!)
        }
        let scopedSpaceIDs = Set(scopedSpaces.map(\.id))

        rootItems = []
        projectsBySpace.removeAll(keepingCapacity: true)
        sessionsBySpace.removeAll(keepingCapacity: true)

        for space in scopedSpaces {
            rootItems.append(space)
        }
        var scopedProjects: [WorkspaceProject] = []
        for project in activeProjects {
            let belongsToScope: Bool
            if let scopedConnectionID {
                belongsToScope = project.connectionID == scopedConnectionID
            } else {
                belongsToScope = project.connectionID == nil || !connectionIDs.contains(project.connectionID!)
            }
            guard belongsToScope else { continue }
            scopedProjects.append(project)
            if let spaceID = project.spaceID, scopedSpaceIDs.contains(spaceID) {
                projectsBySpace[spaceID, default: []].append(project)
            } else {
                rootItems.append(project)
            }
        }
        for record in document.sessions {
            let belongsToScope: Bool
            if let scopedConnectionID {
                belongsToScope = record.connectionID == scopedConnectionID
            } else {
                belongsToScope = record.connectionID == nil || !connectionIDs.contains(record.connectionID!)
            }
            guard belongsToScope else { continue }
            if let spaceID = record.spaceID, scopedSpaceIDs.contains(spaceID) {
                sessionsBySpace[spaceID, default: []].append(record)
            } else {
                rootItems.append(record)
            }
        }

        outline.reloadData()
        for space in scopedSpaces where !collapsedItemIDs.contains(space.id) {
            outline.expandItem(space)
        }
        for project in scopedProjects where !collapsedItemIDs.contains(project.id) {
            if let spaceID = project.spaceID, collapsedItemIDs.contains(spaceID) { continue }
            outline.expandItem(project)
        }
        selectRow(for: item, expanding: project)
        if !firstLoad, item === previousSelection { scrollTree(to: previousOrigin) }
    }

    private func scrollTree(to origin: NSPoint) {
        outline.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func refreshShortcuts() {
        createControl.sessionButton.shortcutLabel = shortcut?(.newSession)?.label ?? ""
    }

    func select(_ item: AnyObject, expanding project: WorkspaceProject?) {
        isUpdating = true
        defer { isUpdating = false }
        selectRow(for: item, expanding: project)
    }

    func reveal(_ container: WorkspaceContainer) {
        switch container {
        case .root, .machine: break
        case .space(let id):
            if let space = document.space(withID: id) {
                collapsedItemIDs.remove(space.id)
                outline.expandItem(space)
            }
        case .project(let id):
            if let project = document.projects.first(where: { $0.id == id }) {
                if let space = document.space(withID: project.spaceID) {
                    collapsedItemIDs.remove(space.id)
                    outline.expandItem(space)
                }
                collapsedItemIDs.remove(project.id)
                outline.expandItem(project)
            }
        }
    }

    private func selectRow(for item: AnyObject?, expanding project: WorkspaceProject?) {
        if item is WorkspaceMachine {
            outline.deselectAll(nil)
            return
        }
        let parentSpaceID = (project ?? (item as? WorkspaceProject))?.spaceID ?? (item as? SessionRecord)?.spaceID
        if let parentSpace = document.space(withID: parentSpaceID) {
            collapsedItemIDs.remove(parentSpace.id)
            outline.expandItem(parentSpace)
        }
        if let project {
            collapsedItemIDs.remove(project.id)
            outline.expandItem(project)
        }
        guard let item else { outline.deselectAll(nil); return }
        let row = outline.row(forItem: item)
        guard row >= 0 else { outline.deselectAll(nil); return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    func selectTab(_ tab: WorkspaceTab) {
        if let selection { selectionBeforeTab = selection as AnyObject }
        isUpdating = true
        defer { isUpdating = false }
        outline.deselectAll(nil)
    }

    func leaveTab(restoreSelection: Bool) {
        defer { selectionBeforeTab = nil }
        // Settings may have changed the shortcut shown on the creation button.
        refreshShortcuts()
        guard restoreSelection else { return }
        isUpdating = true
        defer { isUpdating = false }
        let previous = selectionBeforeTab.map { outline.row(forItem: $0) } ?? -1
        let row = previous >= 0 ? previous : (rootItems.isEmpty ? -1 : 0)
        if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
    }

    func refresh(_ record: SessionRecord) {
        // A folded project speaks for its sessions, whose own rows are gone.
        if let project = document.projects.first(where: { $0.sessions.contains { $0 === record } }) {
            refreshSummary(of: project)
            if let space = document.space(withID: project.spaceID) { refreshSummary(of: space) }
        } else if let space = document.space(withID: record.spaceID) {
            refreshSummary(of: space)
        }
        rowView(for: record)?.setSession(record, status: presentation?(record))
    }

    private func rowView(for item: AnyObject) -> SidebarRow? {
        let row = outline.row(forItem: item)
        guard row >= 0 else { return nil }
        return outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRow
    }

    private func refreshSummaries() {
        for row in 0..<outline.numberOfRows {
            if let item = outline.item(atRow: row) as AnyObject? { refreshSummary(of: item) }
        }
    }

    func refreshSummary(of item: AnyObject) {
        if let row = rowView(for: item) { updateSummary(row, for: item) }
    }

    func refreshCTOMembership() {
        guard isViewLoaded else { return }
        for index in 0..<outline.numberOfRows {
            guard let project = outline.item(atRow: index) as? WorkspaceProject, let row = rowView(for: project) else { continue }
            let membership = ctoMembership?(project)
            guard row.ctoMembership != membership else { continue }
            row.ctoMembership = membership
            outline.rowView(atRow: index, makeIfNecessary: false)?
                .setAccessibilityCustomActions(accessibilityActions(for: project))
        }
    }

    private func updateSummary(_ row: SidebarRow, for item: AnyObject) {
        let sessions: [SessionRecord]
        var isPreparing = false
        if let project = item as? WorkspaceProject {
            sessions = project.sessions
            isPreparing = isPreparingWorktree?(project) == true
        } else if let space = item as? WorkspaceSpace {
            sessions = (projectsBySpace[space.id] ?? []).flatMap(\.sessions) + (sessionsBySpace[space.id] ?? [])
        } else { return }
        let isFolded = !sessions.isEmpty && !outline.isItemExpanded(item)
        let isWaiting = isFolded && sessions.contains { presentation?($0)?.sign == .waiting }
        let count = isFolded && !isWaiting && item is WorkspaceProject && preferences.countsCollapsedSessions ? sessions.count : nil
        let description = isPreparing ? "préparation d’une copie isolée"
            : (isWaiting ? "une session attend une réponse" : count.map { $0 == 1 ? "1 session" : "\($0) sessions" })
        row.setSummary(sign: isWaiting ? .waiting : (isPreparing ? .working : .none), count: isPreparing ? nil : count,
                       description: description)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let space = item as? WorkspaceSpace {
            return (projectsBySpace[space.id]?.count ?? 0) + (sessionsBySpace[space.id]?.count ?? 0)
        }
        if let project = item as? WorkspaceProject { return project.sessions.count }
        return item == nil ? rootItems.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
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
        row.indicatorColor = activeAccentColor
        // Outline rows coalesce their cell buttons; expose their actions to assistive input.
        if let project = item as? WorkspaceProject {
            row.setAccessibilityCustomActions(accessibilityActions(for: project))
        }
        return row
    }

    private func accessibilityActions(for project: WorkspaceProject) -> [NSAccessibilityCustomAction] {
        var actions = [
            NSAccessibilityCustomAction(name: "Nouvelle session", handler: { [weak self, weak project] in
                guard let self, let project else { return false }
                onNewSession?(project)
                return true
            }),
            NSAccessibilityCustomAction(name: "Nouvelle session isolée", handler: { [weak self, weak project] in
                guard let self, let project, isPreparingWorktree?(project) != true else { return false }
                onNewIsolatedSession?(project)
                return true
            }),
        ]
        if let membership = ctoMembership?(project), membership != .primary {
            actions.append(NSAccessibilityCustomAction(name: SidebarCTOControl.title(for: membership), handler: { [weak self, weak project] in
                guard let self, let project else { return false }
                onToggleCTO?(project)
                return true
            }))
        }
        return actions
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let machine = item as? WorkspaceMachine {
            let row = SidebarRow(kind: .machine, title: machine.name, addLabel: "Ajouter sur \(machine.name)",
                                 moreLabel: "Autres actions pour \(machine.name)")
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
            let row = SidebarRow(kind: .space, title: space.name, addLabel: "Ajouter un projet dans \(space.name)",
                                 moreLabel: "Autres actions pour \(space.name)")
            row.toolTip = space.name
            row.onNew = { [weak self, weak space, weak row] in
                if let space, let row { self?.showProjectMenu(in: space, from: row) }
            }
            row.onMore = { [weak self, weak space, weak row] in
                if let space, let row { self?.showOptions(for: space, from: row) }
            }
            updateSummary(row, for: space)
            return row
        }
        if let project = item as? WorkspaceProject {
            let connection = document.connections.first { $0.id == project.connectionID }
            let row = SidebarRow(kind: .project, title: project.name, addLabel: "Nouvelle session dans \(project.name)",
                                 moreLabel: "Autres actions pour \(project.name)")
            row.toolTip = [connection?.name, project.path].compactMap { $0 }.joined(separator: " · ")
            row.onNew = { [weak self, weak project] in
                if let project { self?.onNewSession?(project) }
            }
            row.onToggleCTO = { [weak self, weak project] in
                if let project { self?.onToggleCTO?(project) }
            }
            row.ctoMembership = ctoMembership?(project)
            row.onMore = { [weak self, weak project, weak row] in
                if let project, let row { self?.showOptions(for: project, from: row) }
            }
            updateSummary(row, for: project)
            return row
        }
        if let session = item as? SessionRecord {
            let row = SidebarRow(kind: .session, title: session.displayTitle,
                                 moreLabel: "Autres actions pour \(session.displayTitle)")
            row.setSession(session, status: presentation?(session))
            row.onMore = { [weak self, weak session, weak row] in
                if let session, let row { self?.showOptions(for: session, from: row) }
            }
            return row
        }
        return nil
    }
}
