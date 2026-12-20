import AppUI
import RemoteSSH
import AppKit

public enum KanbanRemoteSyncState: Equatable {
    case idle
    case loading
    case error(String)
}

public final class KanbanController: NSViewController {
    public var onCreateTicket: ((KanbanTicketDraft) -> Void)?
    public var onUpdateTicket: ((UUID, KanbanTicketDraft) -> Void)?
    public var onMoveTicket: ((UUID, KanbanStatus, Int?) -> Void)?
    public var onDeleteTicket: ((UUID) -> Void)?
    public var onDeleteTickets: (([UUID]) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    public var onToggleProjectPause: ((String, String?, Bool) -> Void)?
    public var onToggleAllPause: ((Bool, Bool) -> Void)?
    public var onToggleTicketPause: ((UUID, Bool) -> Void)?
    public var onResumeTicket: ((UUID) -> Void)?
    public var onOpenSFSettings: ((String?) -> Void)?
    public var onSelectProjectColor: ((String, KanbanProjectColor?) -> Void)?
    public var onSelectMachine: ((UUID?) -> Void)?
    public var onRefreshRemote: (() -> Void)?
    public var onVisibilityChanged: ((Bool) -> Void)?
    public var presentEditorSheetOverride: ((KanbanTicketSheet, KanbanStatus) -> Void)?

    public private(set) var tickets: [KanbanTicket] = []
    public private(set) var projects: [KanbanProjectOption] = []
    public private(set) var pauseState = KanbanPauseState()
    public private(set) var projectColors: [String: KanbanProjectColor] = [:]
    public private(set) var colorResolver = KanbanProjectPaletteResolver()
    public private(set) var selectedProjectID: UUID?
    public private(set) var connections: [SSHConnection] = []
    public private(set) var machineTarget: KanbanMachineTarget = .local
    public private(set) var remoteSyncState: KanbanRemoteSyncState = .idle
    public var remoteBridge: RemoteKanbanBridge = .shared
    public var defaultCreateProjectID: UUID?

    private let topBar = NSView()
    private let leftControls = NSStackView()
    private var leftControlsLeading: NSLayoutConstraint?
    private var headerInset: CGFloat = 0
    public let machineSelector: NSPopUpButton = WorkspacePopUpButton()
    private let projectFilter: NSPopUpButton = WorkspacePopUpButton()
    public let pauseButton = WorkspaceButton(symbol: "pause.fill", help: "Pause SoftwareFactory", title: "Pause")
    public let columnsButton = WorkspaceButton(symbol: "rectangle.split.3x1", help: "Afficher ou replier des colonnes", title: "Colonnes")
    public let remoteStatusButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Actualiser le Kanban distant", title: "")
    public let sfSettingsButton = WorkspaceButton(symbol: "slider.horizontal.3", help: "Réglages SoftwareFactory", title: "")
    private let newButton = WorkspaceButton(symbol: "plus", help: "New Task", title: "New", emphasized: true)
    public let boardScroll = KanbanBoardScrollView()
    private let boardContent = KanbanDoubleClickView()
    private let columnsStack = NSStackView()
    private var columnViews: [KanbanStatus: KanbanColumnView] = [:]
    private var columnWidthConstraints: [NSLayoutConstraint] = []
    public private(set) var collapsedColumns: Set<KanbanStatus> = [.rejected]
    public var isRejectedColumnCollapsed: Bool { collapsedColumns.contains(.rejected) }

    private var pendingFocusTicketID: UUID?
    private var pendingFallbackFocus: (status: KanbanStatus, index: Int)?
    private var endSheetObserver: NSObjectProtocol?
    private let visibilityObserver = WindowVisibilityObserver()

    deinit {
        visibilityObserver.detach()
        if let endSheetObserver {
            NotificationCenter.default.removeObserver(endSheetObserver)
        }
    }

    public override func loadView() {
        let root = KanbanBoardRootView()
        root.onNewTaskShortcut = { [weak self] in self?.presentEditor(existing: nil, status: .todo) }
        root.onArrowEnter = { [weak self] in self?.focusFirstCard() }
        root.onWindowChanged = { [weak self] window in
            self?.visibilityObserver.attach(to: window)
            self?.notifyVisibilityChanged()
        }
        root.onVisibilityFlagChanged = { [weak self] in
            self?.notifyVisibilityChanged()
        }
        visibilityObserver.onVisibilityChanged = { [weak self] _ in
            self?.notifyVisibilityChanged()
        }
        root.setAccessibilityRole(.group)
        root.setAccessibilityLabel("Kanban Board")
        root.setAccessibilityIdentifier("kanban.board")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        // Top bar: Machine + Project filter + Pause + Columns on the left, Remote sync + SF Settings + New on the right
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(divider)

        machineSelector.toolTip = "Machine Kanban (Ce Mac ou SSH)"
        machineSelector.setAccessibilityLabel("Machine Kanban")
        machineSelector.setAccessibilityIdentifier("kanban.machineSelector")
        machineSelector.setContentHuggingPriority(.required, for: .horizontal)
        machineSelector.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        machineSelector.target = self
        machineSelector.action = #selector(changeMachineSelector)
        machineSelector.translatesAutoresizingMaskIntoConstraints = false

        projectFilter.toolTip = "Filter by project"
        projectFilter.setAccessibilityLabel("Filter by project")
        projectFilter.setAccessibilityIdentifier("kanban.projectFilter")
        projectFilter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectFilter.target = self
        projectFilter.action = #selector(changeProjectFilter)
        projectFilter.translatesAutoresizingMaskIntoConstraints = false

        pauseButton.setAccessibilityIdentifier("kanban.pauseButton")
        pauseButton.target = self
        pauseButton.action = #selector(pauseButtonTapped)
        pauseButton.setContentHuggingPriority(.required, for: .horizontal)
        pauseButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pauseButton.translatesAutoresizingMaskIntoConstraints = false

        columnsButton.setAccessibilityIdentifier("kanban.columnsButton")
        columnsButton.target = self
        columnsButton.action = #selector(columnsButtonTapped)
        columnsButton.setContentHuggingPriority(.required, for: .horizontal)
        columnsButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        columnsButton.translatesAutoresizingMaskIntoConstraints = false

        leftControls.orientation = .horizontal
        leftControls.alignment = .centerY
        leftControls.spacing = 8
        leftControls.detachesHiddenViews = true
        leftControls.translatesAutoresizingMaskIntoConstraints = false
        leftControls.addArrangedSubview(machineSelector)
        leftControls.addArrangedSubview(projectFilter)
        leftControls.addArrangedSubview(pauseButton)
        leftControls.addArrangedSubview(columnsButton)
        topBar.addSubview(leftControls)

        remoteStatusButton.setAccessibilityLabel("Actualiser le Kanban distant")
        remoteStatusButton.setAccessibilityIdentifier("kanban.remoteStatusButton")
        remoteStatusButton.target = self
        remoteStatusButton.action = #selector(remoteStatusButtonTapped)
        remoteStatusButton.setContentHuggingPriority(.required, for: .horizontal)
        remoteStatusButton.translatesAutoresizingMaskIntoConstraints = false
        remoteStatusButton.isHidden = true
        topBar.addSubview(remoteStatusButton)

        sfSettingsButton.setAccessibilityLabel("Réglages SoftwareFactory")
        sfSettingsButton.setAccessibilityIdentifier("kanban.sfSettingsButton")
        sfSettingsButton.target = self
        sfSettingsButton.action = #selector(sfSettingsButtonTapped)
        sfSettingsButton.setContentHuggingPriority(.required, for: .horizontal)
        sfSettingsButton.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(sfSettingsButton)

        newButton.setAccessibilityIdentifier("kanban.newButton")
        newButton.target = self
        newButton.action = #selector(openNewTicketSheet)
        newButton.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(newButton)

        // Board columns inside horizontal scroll view (fills width when wide, scrolls cleanly when narrow)
        columnsStack.orientation = .horizontal
        columnsStack.distribution = .fill
        columnsStack.alignment = .top
        columnsStack.spacing = 10
        columnsStack.translatesAutoresizingMaskIntoConstraints = false

        for status in KanbanStatus.allCases {
            let column = KanbanColumnView(
                status: status,
                showAdd: status == .todo,
                showHeaderCollapse: status == .rejected,
                showClearAll: status == .ideas,
                initiallyCollapsed: collapsedColumns.contains(status)
            )
            column.onAdd = { [weak self] in self?.presentEditor(existing: nil, status: status) }
            column.onClearAll = { [weak self] in self?.confirmClearColumn(status) }
            column.onDropTicket = { [weak self] ticketID, targetStatus, index in
                self?.pendingFocusTicketID = ticketID
                self?.onMoveTicket?(ticketID, targetStatus, index)
            }
            column.onToggleCollapse = { [weak self] collapsed in
                self?.setColumn(status, collapsed: collapsed)
            }
            columnViews[status] = column
            columnsStack.addArrangedSubview(column)
        }
        rebuildColumnWidthConstraints()

        // Keep translatesAutoresizingMaskIntoConstraints = true on boardContent so NSClipView can
        // scroll horizontally freely without Auto Layout pinning documentView.minX to clipView.minX.
        // Start with a valid non-zero frame matching minimumBoardWidth so initial layout has zero conflicts.
        boardContent.translatesAutoresizingMaskIntoConstraints = true
        boardContent.frame = NSRect(x: 0, y: 0, width: minimumBoardWidth(), height: 480)
        boardContent.shouldIgnoreDoubleClick = { [weak self] point in
            guard let self else { return false }
            return self.columnViews.values.contains { $0.bounds.contains($0.convert(point, from: self.boardContent)) }
        }
        boardContent.onDoubleClick = { [weak self] in
            self?.presentEditor(existing: nil, status: .todo)
        }
        boardContent.addSubview(columnsStack)

        boardScroll.minimumBoardWidth = { [weak self] in self?.minimumBoardWidth() ?? 0 }
        boardScroll.documentView = boardContent
        boardScroll.drawsBackground = false
        boardScroll.hasHorizontalScroller = true
        boardScroll.hasVerticalScroller = false
        boardScroll.autohidesScrollers = true
        boardScroll.verticalScrollElasticity = .none
        boardScroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(boardScroll)

        let preferredFilterMinWidth = projectFilter.widthAnchor.constraint(greaterThanOrEqualToConstant: 150)
        preferredFilterMinWidth.priority = NSLayoutConstraint.Priority(450)
        let preferredMachineMinWidth = machineSelector.widthAnchor.constraint(greaterThanOrEqualToConstant: 96)
        preferredMachineMinWidth.priority = NSLayoutConstraint.Priority(450)

        let stackTrailing = columnsStack.trailingAnchor.constraint(equalTo: boardContent.trailingAnchor, constant: -14)
        stackTrailing.priority = NSLayoutConstraint.Priority(999)
        let stackBottom = columnsStack.bottomAnchor.constraint(equalTo: boardContent.bottomAnchor, constant: -12)
        stackBottom.priority = NSLayoutConstraint.Priority(999)

        let rightCluster = NSStackView(views: [remoteStatusButton, sfSettingsButton, newButton])
        rightCluster.orientation = .horizontal
        rightCluster.alignment = .centerY
        rightCluster.spacing = 8
        rightCluster.detachesHiddenViews = true
        rightCluster.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(rightCluster)

        let leadingConstraint = leftControls.leadingAnchor.constraint(
            equalTo: topBar.leadingAnchor,
            constant: max(14, headerInset > 0 ? headerInset + 10 : 14)
        )
        leftControlsLeading = leadingConstraint

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),

            divider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            leadingConstraint,
            leftControls.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            leftControls.trailingAnchor.constraint(lessThanOrEqualTo: rightCluster.leadingAnchor, constant: -10),

            preferredMachineMinWidth,
            machineSelector.widthAnchor.constraint(lessThanOrEqualToConstant: 180),

            projectFilter.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            preferredFilterMinWidth,
            projectFilter.widthAnchor.constraint(lessThanOrEqualToConstant: 260),

            pauseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            columnsButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),

            rightCluster.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            rightCluster.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            boardScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            boardScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            boardScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            boardScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            columnsStack.leadingAnchor.constraint(equalTo: boardContent.leadingAnchor, constant: 14),
            stackTrailing,
            columnsStack.topAnchor.constraint(equalTo: boardContent.topAnchor, constant: 12),
            stackBottom,
        ])

        for column in columnViews.values {
            column.heightAnchor.constraint(equalTo: columnsStack.heightAnchor).isActive = true
        }

        view = root
        endSheetObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, let sheetWindow = notification.object as? NSWindow, sheetWindow === self.view.window else { return }
            self.restorePendingFocusIfNeeded()
        }
        rebuildMachineSelector()
        rebuildFilterMenu()
        updatePauseButton()
        updateColumnsButton()
        updateRemoteStatusButton()
        renderColumns()
        boardScroll.syncDocumentFrame()
    }

    public func updateMachines(_ connections: [SSHConnection], selected: KanbanMachineTarget) {
        self.connections = connections
        self.machineTarget = selected
        guard isViewLoaded else { return }
        rebuildMachineSelector()
        updateRemoteStatusButton()
    }

    public func setRemoteSyncState(_ state: KanbanRemoteSyncState) {
        remoteSyncState = state
        guard isViewLoaded else { return }
        updateRemoteStatusButton()
    }

    private func rebuildMachineSelector() {
        let shouldShow = !connections.isEmpty || machineTarget.isRemote
        machineSelector.isHidden = !shouldShow
        machineSelector.removeAllItems()

        machineSelector.addItem(withTitle: "Ce Mac")
        if let localItem = machineSelector.lastItem {
            localItem.representedObject = nil
            localItem.image = Self.machineSymbol("desktopcomputer")
        }
        for connection in connections {
            machineSelector.addItem(withTitle: connection.name)
            if let item = machineSelector.lastItem {
                item.representedObject = connection.id
                item.image = Self.machineSymbol("server.rack")
            }
        }
        if let targetID = machineTarget.connectionID,
           let idx = machineSelector.itemArray.firstIndex(where: { ($0.representedObject as? UUID) == targetID }) {
            machineSelector.selectItem(at: idx)
        } else {
            machineSelector.selectItem(at: 0)
        }
    }

    private func updateRemoteStatusButton() {
        guard machineTarget.isRemote else {
            remoteStatusButton.isHidden = true
            return
        }
        remoteStatusButton.isHidden = false
        switch remoteSyncState {
        case .idle:
            remoteStatusButton.symbolName = "arrow.clockwise"
            remoteStatusButton.title = ""
            remoteStatusButton.emphasized = false
            let label = "Actualiser \(machineTarget.displayName)"
            remoteStatusButton.toolTip = label
            remoteStatusButton.setAccessibilityLabel(label)
        case .loading:
            remoteStatusButton.symbolName = "arrow.clockwise"
            remoteStatusButton.title = "Synchro…"
            remoteStatusButton.emphasized = false
            let label = "Synchronisation avec \(machineTarget.displayName)…"
            remoteStatusButton.toolTip = label
            remoteStatusButton.setAccessibilityLabel(label)
        case .error(let message):
            remoteStatusButton.symbolName = "exclamationmark.triangle.fill"
            remoteStatusButton.title = "Hors ligne"
            remoteStatusButton.emphasized = true
            remoteStatusButton.toolTip = "\(machineTarget.displayName) : \(message)\nCliquer pour réessayer."
            remoteStatusButton.setAccessibilityLabel("Erreur SSH \(machineTarget.displayName) : \(message)")
        }
    }

    private static func machineSymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    private func notifyVisibilityChanged() {
        let visible = isViewLoaded
            && view.window != nil
            && visibilityObserver.isVisible
            && !view.isHiddenOrHasHiddenAncestor
        onVisibilityChanged?(visible)
    }

    @objc private func changeMachineSelector() {
        let connectionID = machineSelector.selectedItem?.representedObject as? UUID
        onSelectMachine?(connectionID)
    }

    @objc private func remoteStatusButtonTapped() {
        onRefreshRemote?()
    }

    public func update(
        tickets: [KanbanTicket],
        projects: [KanbanProjectOption],
        pauseState: KanbanPauseState = KanbanPauseState(),
        projectColors: [String: KanbanProjectColor] = [:]
    ) {
        self.tickets = tickets
        self.projects = projects
        self.pauseState = pauseState
        self.projectColors = projectColors
        self.colorResolver = KanbanProjectPaletteResolver(
            projects: projects,
            tickets: tickets,
            overrides: projectColors
        )
        if let selectedProjectID, !projects.contains(where: { $0.id == selectedProjectID }) {
            self.selectedProjectID = nil
        }
        guard isViewLoaded else { return }
        rebuildFilterMenu()
        updatePauseButton()
        updateColumnsButton()
        renderColumns()
        boardScroll.syncDocumentFrame()
    }

    public func setProjectFilter(_ projectID: UUID?) {
        if let projectID, projects.contains(where: { $0.id == projectID }) {
            selectedProjectID = projectID
        } else {
            selectedProjectID = nil
        }
        guard isViewLoaded else { return }
        rebuildFilterMenu()
        updatePauseButton()
        updateColumnsButton()
        renderColumns()
        boardScroll.syncDocumentFrame()
    }

    public var filteredTickets: [KanbanTicket] {
        guard let selectedProjectID else { return tickets }
        let selected = projects.first(where: { $0.id == selectedProjectID })
        let isRemote = machineTarget.isRemote
        let selectedPath = selected.map { KanbanTicket.standardizedPath($0.path, isRemote: isRemote) }
        let selectedName = selected?.name
        return tickets.filter { ticket in
            if ticket.projectID == selectedProjectID { return true }
            if let selectedPath, let path = ticket.projectPath,
               KanbanTicket.standardizedPath(path, isRemote: isRemote) == selectedPath {
                return true
            }
            if ticket.projectPath == nil, let selectedName, let name = ticket.displayProjectName,
               name.caseInsensitiveCompare(selectedName) == .orderedSame {
                return true
            }
            return false
        }
    }

    private func resolvedProjectID(for ticket: KanbanTicket) -> UUID? {
        if let projectID = ticket.projectID, projects.contains(where: { $0.id == projectID }) {
            return projectID
        }
        let isRemote = machineTarget.isRemote
        if let path = ticket.projectPath {
            let normalized = KanbanTicket.standardizedPath(path, isRemote: isRemote)
            if let match = projects.first(where: { KanbanTicket.standardizedPath($0.path, isRemote: isRemote) == normalized }) {
                return match.id
            }
        }
        if let name = ticket.displayProjectName,
           let match = projects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return match.id
        }
        return nil
    }

    public func cards(in status: KanbanStatus) -> [KanbanTicket] {
        filteredTickets.filter { $0.status == status }
    }

    public func cardViews(in status: KanbanStatus) -> [KanbanCardView] {
        columnViews[status]?.cardViews ?? []
    }

    public func columnView(for status: KanbanStatus) -> NSView? {
        columnViews[status]
    }

    public func columnBodyView(for status: KanbanStatus) -> NSView? {
        columnViews[status]?.bodyDocumentView
    }

    public func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        leftControlsLeading?.constant = max(14, headerInset > 0 ? headerInset + 10 : 14)
    }

    public func setRejectedColumnCollapsed(_ collapsed: Bool) {
        setColumn(.rejected, collapsed: collapsed)
    }

    public func setColumn(_ status: KanbanStatus, collapsed: Bool) {
        if collapsed {
            if !collapsedColumns.contains(status) && collapsedColumns.count + 1 >= KanbanStatus.allCases.count {
                return
            }
            collapsedColumns.insert(status)
        } else {
            collapsedColumns.remove(status)
        }
        NSLayoutConstraint.deactivate(columnWidthConstraints)
        columnViews[status]?.setCollapsed(collapsed)
        if isViewLoaded {
            boardScroll.syncDocumentFrame()
        }
        rebuildColumnWidthConstraints()
        updateColumnsButton()
        if isViewLoaded {
            rebuildKeyViewLoop()
            boardScroll.syncDocumentFrame()
            view.needsLayout = true
            announce(collapsed ? "Collapsed \(status.title)" : "Expanded \(status.title)")
        }
    }

    public func minimumBoardWidth() -> CGFloat {
        let statuses = KanbanStatus.allCases
        var collapsedCount = 0
        var expandedCount = 0
        for status in statuses {
            if columnViews[status]?.isCollapsed == true {
                collapsedCount += 1
            } else {
                expandedCount += 1
            }
        }
        let margins: CGFloat = 28
        let spacing = CGFloat(max(0, statuses.count - 1)) * 10
        return margins + spacing + CGFloat(collapsedCount) * 42 + CGFloat(expandedCount) * 185
    }

    private func updateColumnsButton() {
        let extraCollapsed = collapsedColumns.subtracting([.rejected]).count
        if extraCollapsed > 0 {
            columnsButton.title = "Colonnes (\(KanbanStatus.allCases.count - collapsedColumns.count))"
            columnsButton.emphasized = true
        } else {
            columnsButton.title = "Colonnes"
            columnsButton.emphasized = false
        }
    }

    public func buildColumnsMenu() -> NSMenu {
        let menu = NSMenu(title: "Colonnes")
        for status in KanbanStatus.allCases {
            let visible = !collapsedColumns.contains(status)
            let count = cards(in: status).count
            let item = NSMenuItem(
                title: "\(status.title) (\(count))",
                action: #selector(columnsMenuToggle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.state = visible ? .on : .off
            item.representedObject = status.rawValue
            menu.addItem(item)
        }
        if !collapsedColumns.subtracting([.rejected]).isEmpty {
            menu.addItem(.separator())
            let reset = NSMenuItem(title: "Afficher toutes les colonnes actives", action: #selector(columnsMenuShowActive), keyEquivalent: "")
            reset.target = self
            menu.addItem(reset)
        }
        return menu
    }

    @objc public func columnsButtonTapped() {
        let menu = buildColumnsMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: columnsButton.bounds.height + 4), in: columnsButton)
    }

    @objc public func sfSettingsButtonTapped() {
        let selectedName = selectedProjectID.flatMap { id in projects.first { $0.id == id }?.name }
        onOpenSFSettings?(selectedName)
    }

    @objc private func columnsMenuToggle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let status = KanbanStatus(rawValue: raw) else { return }
        let currentlyCollapsed = collapsedColumns.contains(status)
        // Always keep at least one column expanded
        if !currentlyCollapsed && collapsedColumns.count + 1 >= KanbanStatus.allCases.count {
            return
        }
        setColumn(status, collapsed: !currentlyCollapsed)
    }

    @objc private func columnsMenuShowActive() {
        for status in KanbanStatus.allCases where status != .rejected && collapsedColumns.contains(status) {
            setColumn(status, collapsed: false)
        }
    }

    private func rebuildColumnWidthConstraints() {
        NSLayoutConstraint.deactivate(columnWidthConstraints)
        columnWidthConstraints.removeAll(keepingCapacity: true)
        var expanded: [KanbanColumnView] = []
        for status in KanbanStatus.allCases {
            guard let column = columnViews[status] else { continue }
            if column.isCollapsed {
                let width = column.widthAnchor.constraint(equalToConstant: 42)
                width.priority = NSLayoutConstraint.Priority(999)
                columnWidthConstraints.append(width)
            } else {
                let minWidth = column.widthAnchor.constraint(greaterThanOrEqualToConstant: 185)
                minWidth.priority = NSLayoutConstraint.Priority(999)
                columnWidthConstraints.append(minWidth)
                expanded.append(column)
            }
        }
        if let first = expanded.first {
            for other in expanded.dropFirst() {
                let equal = other.widthAnchor.constraint(equalTo: first.widthAnchor)
                equal.priority = NSLayoutConstraint.Priority(999)
                columnWidthConstraints.append(equal)
            }
        }
        NSLayoutConstraint.activate(columnWidthConstraints)
    }

    public func focusBoard() {
        guard isViewLoaded, let window = view.window, window.attachedSheet == nil else { return }
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) {
            return
        }
        window.makeFirstResponder(view)
    }

    private func focusFirstCard() {
        guard let window = view.window else { return }
        if let first = KanbanStatus.allCases.lazy.flatMap({ self.cardViews(in: $0) }).first {
            window.makeFirstResponder(first)
            first.scrollToVisible(first.bounds)
        }
    }

    public func handleTicketCreated(_ ticket: KanbanTicket) {
        pendingFocusTicketID = ticket.id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
        announce("Task created in \(ticket.status.title)")
    }

    public func focusTicket(id: UUID) {
        pendingFocusTicketID = id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
    }

    public func handleTicketUpdated(id: UUID) {
        pendingFocusTicketID = id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
        announce("Task saved")
    }

    public func handleTicketMoved(id: UUID, to status: KanbanStatus) {
        pendingFocusTicketID = id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
        announce("Moved to \(status.title)")
    }

    public func handleTicketDeleted() {
        announce("Task deleted")
    }

    private func rebuildFilterMenu() {
        projectFilter.removeAllItems()
        projectFilter.addItem(withTitle: "All Projects")
        projectFilter.lastItem?.representedObject = nil
        if !projects.isEmpty {
            projectFilter.menu?.addItem(.separator())
            for project in projects {
                let isPaused = pauseState.isProjectPaused(name: project.name, path: project.path)
                projectFilter.addItem(withTitle: isPaused ? "\(project.name) · En pause" : project.name)
                projectFilter.lastItem?.representedObject = project.id
                projectFilter.lastItem?.image = colorResolver.color(for: project).swatchImage(size: 8)
            }
        }
        if let selectedProjectID,
           let item = projectFilter.itemArray.first(where: { ($0.representedObject as? UUID) == selectedProjectID }) {
            projectFilter.select(item)
        } else {
            projectFilter.selectItem(at: 0)
        }
    }

    private func renderColumns() {
        let previouslyFocusedID = (view.window?.firstResponder as? KanbanCardView)?.ticket.id
        let showProject = selectedProjectID == nil

        for status in KanbanStatus.allCases {
            let statusTickets = cards(in: status)
            columnViews[status]?.update(
                tickets: statusTickets,
                showProject: showProject,
                colorResolver: colorResolver,
                onEdit: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status, focusReply: false, initialTab: .task) },
                onReply: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status, focusReply: true, initialTab: .task) },
                onInspectActivity: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status, focusReply: false, initialTab: .activity) },
                onTogglePause: { [weak self] id, paused in
                    self?.pendingFocusTicketID = id
                    self?.onToggleTicketPause?(id, paused)
                    self?.announce(paused ? "Task paused" : "Task resumed")
                },
                onResume: { [weak self] id in
                    self?.pendingFocusTicketID = id
                    self?.onResumeTicket?(id)
                    self?.announce("Task resumed")
                },
                onMove: { [weak self] id, destination in
                    self?.pendingFocusTicketID = id
                    self?.onMoveTicket?(id, destination, nil)
                },
                onReorder: { [weak self] id, index in
                    self?.pendingFocusTicketID = id
                    self?.onMoveTicket?(id, status, index)
                },
                onDelete: { [weak self] id in self?.requestDelete(ticketID: id) },
                onOpenURL: { [weak self] url in self?.onOpenURL?(url) },
                onNavigate: { [weak self] id, direction in self?.navigate(from: id, direction: direction) },
                onKeyboardMove: { [weak self] id, direction in self?.keyboardMove(ticketID: id, direction: direction) },
                onNewTask: { [weak self] colStatus in self?.presentEditor(existing: nil, status: colStatus) },
                onSelectProjectColor: { [weak self] projectKey, color in
                    self?.onSelectProjectColor?(projectKey, color)
                }
            )
        }

        rebuildKeyViewLoop()
        boardScroll.syncDocumentFrame()

        if pendingFocusTicketID == nil && pendingFallbackFocus == nil {
            pendingFocusTicketID = previouslyFocusedID
        }
        restorePendingFocusIfNeeded()
    }

    private func rebuildKeyViewLoop() {
        var views: [NSView] = []
        if !machineSelector.isHidden {
            views.append(machineSelector)
        }
        views.append(contentsOf: [projectFilter, pauseButton, columnsButton])
        if !remoteStatusButton.isHidden {
            views.append(remoteStatusButton)
        }
        views.append(contentsOf: [sfSettingsButton, newButton])
        for status in KanbanStatus.allCases {
            guard let column = columnViews[status] else { continue }
            if let toggleButton = column.collapseButton {
                views.append(toggleButton)
            }
            if column.isCollapsed {
                continue
            }
            if let addButton = column.addButton {
                views.append(addButton)
            }
            for card in column.cardViews {
                views.append(card)
                views.append(contentsOf: card.prButtons)
                if let pauseButton = card.pauseButton {
                    views.append(pauseButton)
                }
                if let resumeButton = card.resumeButton {
                    views.append(resumeButton)
                }
                if let replyButton = card.replyButton {
                    views.append(replyButton)
                }
            }
        }
        guard views.count > 1 else { return }
        for index in views.indices {
            views[index].nextKeyView = views[(index + 1) % views.count]
        }
    }

    private func restorePendingFocusIfNeeded() {
        guard let window = view.window, window.attachedSheet == nil else { return }
        if let targetID = pendingFocusTicketID {
            pendingFocusTicketID = nil
            pendingFallbackFocus = nil
            if let card = cardView(withID: targetID) {
                window.makeFirstResponder(card)
                card.scrollToVisible(card.bounds)
                return
            }
        }
        if let fallback = pendingFallbackFocus {
            pendingFallbackFocus = nil
            let remaining = cardViews(in: fallback.status)
            if !remaining.isEmpty {
                let target = remaining[min(fallback.index, remaining.count - 1)]
                window.makeFirstResponder(target)
                target.scrollToVisible(target.bounds)
                return
            }
            if let anyCard = KanbanStatus.allCases.lazy.flatMap({ self.cardViews(in: $0) }).first {
                window.makeFirstResponder(anyCard)
                anyCard.scrollToVisible(anyCard.bounds)
                return
            }
            window.makeFirstResponder(newButton)
        }
    }

    private func cardView(withID id: UUID) -> KanbanCardView? {
        for status in KanbanStatus.allCases {
            if let match = columnViews[status]?.cardViews.first(where: { $0.ticket.id == id }) {
                return match
            }
        }
        return nil
    }

    private func cardPosition(for id: UUID) -> (status: KanbanStatus, index: Int)? {
        for status in KanbanStatus.allCases {
            let views = cardViews(in: status)
            if let index = views.firstIndex(where: { $0.ticket.id == id }) {
                return (status, index)
            }
        }
        return nil
    }

    private func navigate(from id: UUID, direction: KanbanNavigationDirection) {
        guard let pos = cardPosition(for: id), let window = view.window else { return }
        let statuses = KanbanStatus.allCases
        switch direction {
        case .up:
            let views = cardViews(in: pos.status)
            guard pos.index > 0 else { return }
            let target = views[pos.index - 1]
            window.makeFirstResponder(target)
            target.scrollToVisible(target.bounds)
        case .down:
            let views = cardViews(in: pos.status)
            guard pos.index + 1 < views.count else { return }
            let target = views[pos.index + 1]
            window.makeFirstResponder(target)
            target.scrollToVisible(target.bounds)
        case .left, .right:
            guard let colIndex = statuses.firstIndex(of: pos.status) else { return }
            let step = direction == .left ? -1 : 1
            var candidate = colIndex + step
            while statuses.indices.contains(candidate) {
                if columnViews[statuses[candidate]]?.isCollapsed == true {
                    candidate += step
                    continue
                }
                let views = cardViews(in: statuses[candidate])
                if !views.isEmpty {
                    let target = views[min(pos.index, views.count - 1)]
                    window.makeFirstResponder(target)
                    target.scrollToVisible(target.bounds)
                    return
                }
                candidate += step
            }
        }
    }

    private func keyboardMove(ticketID: UUID, direction: KanbanNavigationDirection) {
        guard let pos = cardPosition(for: ticketID) else { return }
        let statuses = KanbanStatus.allCases
        switch direction {
        case .up:
            guard pos.index > 0 else { return }
            pendingFocusTicketID = ticketID
            onMoveTicket?(ticketID, pos.status, pos.index - 1)
        case .down:
            let count = cardViews(in: pos.status).count
            guard pos.index + 1 < count else { return }
            pendingFocusTicketID = ticketID
            onMoveTicket?(ticketID, pos.status, pos.index + 1)
        case .left, .right:
            guard let colIndex = statuses.firstIndex(of: pos.status) else { return }
            let targetCol = colIndex + (direction == .left ? -1 : 1)
            guard statuses.indices.contains(targetCol) else { return }
            pendingFocusTicketID = ticketID
            onMoveTicket?(ticketID, statuses[targetCol], nil)
        }
    }

    private func requestDelete(ticketID: UUID) {
        if let pos = cardPosition(for: ticketID) {
            pendingFallbackFocus = (pos.status, pos.index)
        }
        onDeleteTicket?(ticketID)
    }

    public func clearAllButton(for status: KanbanStatus) -> WorkspaceButton? {
        columnViews[status]?.clearAllButton
    }

    public func clearColumn(_ status: KanbanStatus) {
        let ids = filteredTickets.filter { $0.status == status }.map(\.id)
        guard !ids.isEmpty else { return }
        onDeleteTickets?(ids)
    }

    private func confirmClearColumn(_ status: KanbanStatus) {
        let ids = filteredTickets.filter { $0.status == status }.map(\.id)
        guard !ids.isEmpty else { return }
        let noun = ids.count == 1 ? "ticket" : "tickets"
        let alert = NSAlert()
        if let project = selectedProject {
            alert.messageText = "Supprimer \(ids.count) \(noun) de « \(project.name) » dans « \(status.title) » ?"
        } else {
            alert.messageText = "Supprimer \(ids.count) \(noun) dans « \(status.title) » ?"
        }
        alert.informativeText = "Cette action supprimera définitivement tous les tickets affichés dans cette colonne."
        let confirm = alert.addButton(withTitle: "Supprimer tout")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        alert.addButton(withTitle: "Annuler")
        if let window = view.window {
            guard window.attachedSheet == nil else { return }
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn {
                    self?.clearColumn(status)
                }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            clearColumn(status)
        }
    }

    private func announce(_ message: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(
            element: app,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    @objc private func changeProjectFilter() {
        selectedProjectID = projectFilter.selectedItem?.representedObject as? UUID
        updatePauseButton()
        renderColumns()
        let count = filteredTickets.count
        let noun = count == 1 ? "task" : "tasks"
        if let selectedProjectID, let name = projects.first(where: { $0.id == selectedProjectID })?.name {
            announce("Showing \(count) \(noun) for \(name)")
        } else {
            announce("Showing all \(count) \(noun)")
        }
    }

    private var selectedProject: KanbanProjectOption? {
        guard let selectedProjectID else { return nil }
        return projects.first(where: { $0.id == selectedProjectID })
    }

    private func knownPauseTargets() -> [(name: String, path: String?)] {
        var targets: [(name: String, path: String?)] = []
        let isRemote = machineTarget.isRemote
        func appendIfNew(name: String?, path: String?) {
            let cleanedPath = KanbanTicket.cleanedOptional(path).map { KanbanTicket.standardizedPath($0, isRemote: isRemote) }
            let cleanedName = KanbanTicket.cleanedOptional(name)
                ?? cleanedPath.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? ""
            guard !cleanedName.isEmpty || cleanedPath != nil else { return }
            let exists = targets.contains { existing in
                if let p1 = existing.path, let p2 = cleanedPath, p1 == p2 { return true }
                return !existing.name.isEmpty && existing.name.caseInsensitiveCompare(cleanedName) == .orderedSame
            }
            if !exists {
                targets.append((name: cleanedName, path: cleanedPath))
            }
        }
        for project in projects {
            appendIfNew(name: project.name, path: project.path)
        }
        for ticket in tickets {
            appendIfNew(name: ticket.displayProjectName, path: ticket.projectPath)
        }
        for paused in pauseState.projects {
            appendIfNew(name: paused.name, path: paused.path)
        }
        return targets
    }

    private func updatePauseButton() {
        if pauseState.all {
            pauseButton.symbolName = "play.fill"
            pauseButton.title = "En pause · Tout"
            pauseButton.emphasized = true
            pauseButton.toolTip = "SoftwareFactory est en pause globale"
            pauseButton.setAccessibilityLabel("SoftwareFactory en pause globale")
            return
        }
        if let selectedProject {
            let paused = pauseState.isProjectPaused(name: selectedProject.name, path: selectedProject.path)
            pauseButton.symbolName = paused ? "play.fill" : "pause.fill"
            pauseButton.title = paused ? "Reprendre" : "Pause"
            pauseButton.emphasized = paused
            let label = paused ? "Reprendre \(selectedProject.name)" : "Mettre \(selectedProject.name) en pause"
            pauseButton.toolTip = label
            pauseButton.setAccessibilityLabel(label)
            return
        }
        let pausedCount = pauseState.projects.count
        if pausedCount == 1, let only = pauseState.projects.first {
            pauseButton.symbolName = "pause.fill"
            pauseButton.title = "En pause · \(only.name)"
            pauseButton.emphasized = true
            let label = "\(only.name) est en pause"
            pauseButton.toolTip = label
            pauseButton.setAccessibilityLabel(label)
        } else if pausedCount > 1 {
            pauseButton.symbolName = "pause.fill"
            pauseButton.title = "En pause (\(pausedCount))"
            pauseButton.emphasized = true
            let label = "\(pausedCount) projets en pause"
            pauseButton.toolTip = label
            pauseButton.setAccessibilityLabel(label)
        } else {
            pauseButton.symbolName = "pause.fill"
            pauseButton.title = "Pause"
            pauseButton.emphasized = false
            pauseButton.toolTip = "Mettre en pause un projet ou toute la factory"
            pauseButton.setAccessibilityLabel("Pause SoftwareFactory")
        }
    }

    public func buildPauseMenu() -> NSMenu {
        let menu = NSMenu(title: "Pause")
        if pauseState.all {
            let resumeAll = NSMenuItem(title: "Reprendre tout", action: #selector(pauseMenuToggleAll(_:)), keyEquivalent: "")
            resumeAll.target = self
            resumeAll.representedObject = PauseAllMenuPayload(shouldPause: false, clearProjects: true)
            menu.addItem(resumeAll)
        } else {
            let pauseAllItem = NSMenuItem(title: "Tout mettre en pause", action: #selector(pauseMenuToggleAll(_:)), keyEquivalent: "")
            pauseAllItem.target = self
            pauseAllItem.representedObject = PauseAllMenuPayload(shouldPause: true, clearProjects: false)
            menu.addItem(pauseAllItem)
            if !pauseState.projects.isEmpty {
                let resumeAll = NSMenuItem(title: "Tout reprendre", action: #selector(pauseMenuToggleAll(_:)), keyEquivalent: "")
                resumeAll.target = self
                resumeAll.representedObject = PauseAllMenuPayload(shouldPause: false, clearProjects: true)
                menu.addItem(resumeAll)
            }
        }
        let targets = knownPauseTargets()
        if !targets.isEmpty {
            menu.addItem(.separator())
            for target in targets {
                let isPaused = pauseState.isProjectPaused(name: target.name, path: target.path)
                let item = NSMenuItem(title: target.name, action: #selector(pauseMenuToggleProject(_:)), keyEquivalent: "")
                item.target = self
                item.state = isPaused ? .on : .off
                let colorKey = target.path.map(KanbanProjectPaletteResolver.projectKey(forPath:))
                    ?? KanbanProjectPaletteResolver.normalizeStorageKey(target.name)
                if let colorKey {
                    item.image = colorResolver.color(forKey: colorKey).swatchImage(size: 8)
                }
                item.representedObject = PauseProjectMenuPayload(name: target.name, path: target.path, shouldPause: !isPaused)
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc public func pauseButtonTapped() {
        if let selectedProject, !pauseState.all {
            let isPaused = pauseState.isProjectPaused(name: selectedProject.name, path: selectedProject.path)
            onToggleProjectPause?(selectedProject.name, selectedProject.path, !isPaused)
            announce(isPaused ? "Resumed \(selectedProject.name)" : "Paused \(selectedProject.name)")
            return
        }
        let menu = buildPauseMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: pauseButton.bounds.height + 4), in: pauseButton)
    }

    @objc private func pauseMenuToggleProject(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? PauseProjectMenuPayload else { return }
        onToggleProjectPause?(payload.name, payload.path, payload.shouldPause)
        announce(payload.shouldPause ? "Paused \(payload.name)" : "Resumed \(payload.name)")
    }

    @objc private func pauseMenuToggleAll(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? PauseAllMenuPayload else { return }
        onToggleAllPause?(payload.shouldPause, payload.clearProjects)
        announce(payload.shouldPause ? "Paused all projects" : "Resumed all projects")
    }

    @objc private func openNewTicketSheet() {
        presentEditor(existing: nil, status: .todo)
    }

    public func makeEditorSheet(
        existing: KanbanTicket?,
        status: KanbanStatus,
        focusReply: Bool = false,
        initialTab: KanbanSheetTab = .task
    ) -> KanbanTicketSheet {
        let preferredProject: UUID?
        if let existing {
            preferredProject = resolvedProjectID(for: existing)
        } else {
            preferredProject = selectedProjectID ?? defaultCreateProjectID
        }
        let sheet = KanbanTicketSheet(
            existing: existing,
            projects: projects,
            defaultStatus: status,
            defaultProjectID: preferredProject,
            focusReply: focusReply,
            initialTab: initialTab,
            machineTarget: machineTarget,
            remoteBridge: remoteBridge,
            hostWindowSize: view.window?.contentLayoutRect.size,
            colorResolver: colorResolver
        )
        sheet.onSubmit = { [weak self] draft in
            guard let self else { return }
            if let existing {
                onUpdateTicket?(existing.id, draft)
            } else {
                onCreateTicket?(draft)
            }
        }
        sheet.onDelete = { [weak self] id in
            self?.requestDelete(ticketID: id)
        }
        sheet.onTogglePause = { [weak self] id, paused in
            self?.onToggleTicketPause?(id, paused)
            self?.announce(paused ? "Task paused" : "Task resumed")
        }
        sheet.onResume = { [weak self] id in
            self?.pendingFocusTicketID = id
            self?.onResumeTicket?(id)
            self?.announce("Task resumed")
        }
        sheet.onOpenURL = { [weak self] url in
            self?.onOpenURL?(url)
        }
        return sheet
    }

    public func presentEditor(
        existing: KanbanTicket?,
        status: KanbanStatus,
        focusReply: Bool = false,
        initialTab: KanbanSheetTab = .task
    ) {
        guard view.window?.attachedSheet == nil else { return }
        let sheet = makeEditorSheet(existing: existing, status: status, focusReply: focusReply, initialTab: initialTab)
        if let override = presentEditorSheetOverride {
            override(sheet, status)
            return
        }
        if view.window != nil {
            presentAsSheet(sheet)
        }
    }
}

private final class PauseProjectMenuPayload: NSObject {
    let name: String
    let path: String?
    let shouldPause: Bool

    init(name: String, path: String?, shouldPause: Bool) {
        self.name = name
        self.path = path
        self.shouldPause = shouldPause
    }
}

private final class PauseAllMenuPayload: NSObject {
    let shouldPause: Bool
    let clearProjects: Bool

    init(shouldPause: Bool, clearProjects: Bool) {
        self.shouldPause = shouldPause
        self.clearProjects = clearProjects
    }
}

private final class KanbanBoardRootView: NSView {
    var onNewTaskShortcut: (() -> Void)?
    var onArrowEnter: (() -> Void)?
    var onWindowChanged: ((NSWindow?) -> Void)?
    var onVisibilityFlagChanged: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
    }

    override func viewDidHide() {
        super.viewDidHide()
        onVisibilityFlagChanged?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onVisibilityFlagChanged?()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "n" {
            onNewTaskShortcut?()
            return
        }
        if modifiers.isEmpty, [123, 124, 125, 126].contains(event.keyCode) {
            onArrowEnter?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class KanbanDoubleClickView: NSView {
    override var isFlipped: Bool { true }
    var onDoubleClick: (() -> Void)?
    var shouldIgnoreDoubleClick: ((NSPoint) -> Bool)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let point = convert(event.locationInWindow, from: nil)
            if shouldIgnoreDoubleClick?(point) == true {
                return
            }
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }
}

public final class KanbanBoardScrollView: NSScrollView {
    public var minimumBoardWidth: () -> CGFloat = { 0 }

    public override func layout() {
        super.layout()
        syncDocumentFrame()
    }

    public func syncDocumentFrame() {
        guard let doc = documentView else { return }
        let clipSize = contentView.bounds.size
        guard clipSize.width > 0 || clipSize.height > 0 else { return }
        let targetWidth = max(clipSize.width, minimumBoardWidth())
        let targetHeight = max(clipSize.height, 0)
        if abs(doc.frame.width - targetWidth) > 0.5 ||
           abs(doc.frame.height - targetHeight) > 0.5 ||
           doc.frame.origin != .zero {
            doc.frame = NSRect(origin: .zero, size: NSSize(width: targetWidth, height: targetHeight))
            doc.needsLayout = true
            reflectScrolledClipView(contentView)
        }
        let maxX = max(0, targetWidth - clipSize.width)
        let currentX = contentView.bounds.origin.x
        if currentX > maxX + 0.5 || currentX < -0.5 {
            contentView.scroll(to: NSPoint(x: min(max(0, currentX), maxX), y: 0))
            reflectScrolledClipView(contentView)
        }
    }
}

private final class KanbanColumnScrollView: NSScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        horizontalScrollElasticity = .none
    }

    required init?(coder: NSCoder) { nil }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
           let enclosing = enclosingScrollView {
            enclosing.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

private final class KanbanColumnView: NSView {
    let status: KanbanStatus
    let showHeaderCollapse: Bool
    private(set) var isCollapsed: Bool
    var onAdd: (() -> Void)?
    var onClearAll: (() -> Void)?
    var onDropTicket: ((UUID, KanbanStatus, Int?) -> Void)?
    var onToggleCollapse: ((Bool) -> Void)?

    private(set) var addButton: WorkspaceButton?
    private(set) var clearAllButton: WorkspaceButton?
    private(set) var collapseButton: WorkspaceButton?
    private var headerCollapseButton: WorkspaceButton?
    private(set) var cardViews: [KanbanCardView] = []
    private let header = NSView()
    private let collapsedRail = NSView()
    private let collapsedExpandButton: WorkspaceButton
    private let collapsedCountLabel = WorkspaceTheme.label("0", size: 11, color: WorkspaceTheme.muted, weight: .medium)
    private let countLabel = WorkspaceTheme.label("0", size: 11, color: WorkspaceTheme.muted, weight: .medium)
    private let scroll = KanbanColumnScrollView()
    private let documentView = KanbanDoubleClickView()
    private let cardsStack = NSStackView()
    private var expandedConstraints: [NSLayoutConstraint] = []
    private var collapsedConstraints: [NSLayoutConstraint] = []
    private var lastTicketCount = 0
    private var isDropHighlighted = false { didSet { updateBorder() } }

    var bodyDocumentView: NSView { documentView }

    init(status: KanbanStatus, showAdd: Bool, showHeaderCollapse: Bool = false, showClearAll: Bool = false, initiallyCollapsed: Bool = false) {
        self.status = status
        self.showHeaderCollapse = showHeaderCollapse
        self.isCollapsed = initiallyCollapsed
        self.collapsedExpandButton = WorkspaceButton(symbol: "chevron.right", help: "Expand \(status.title)", symbolSize: 11.5)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        layer?.cornerRadius = 6
        updateBorder()

        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(status.title), 0 tasks")
        setAccessibilityIdentifier("kanban.column.\(status.rawValue)")
        setAccessibilityHelp("Double-click empty area to create a new task in \(status.title).")

        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let title = WorkspaceTheme.heading(status.title)
        title.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)

        countLabel.font = WorkspaceTheme.mono(11, weight: .medium)
        countLabel.setAccessibilityLabel("0 tasks")
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(countLabel)

        var headerConstraints: [NSLayoutConstraint] = [
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 6),
            countLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ]

        if showAdd {
            let button = WorkspaceButton(symbol: "plus", help: "New Task in \(status.title)", symbolSize: 11.5)
            button.setAccessibilityIdentifier("kanban.column.\(status.rawValue).add")
            button.target = self
            button.action = #selector(addClicked)
            button.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(button)
            addButton = button
            headerConstraints += [
                button.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -6),
                button.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 26),
                button.heightAnchor.constraint(equalToConstant: 26),
                countLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -6),
            ]
        } else if showHeaderCollapse {
            let button = WorkspaceButton(symbol: "chevron.left", help: "Collapse \(status.title)", symbolSize: 11.5)
            button.setAccessibilityIdentifier("kanban.column.\(status.rawValue).toggle")
            button.target = self
            button.action = #selector(toggleCollapseClicked)
            button.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(button)
            headerCollapseButton = button
            collapseButton = button
            headerConstraints += [
                button.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -6),
                button.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 26),
                button.heightAnchor.constraint(equalToConstant: 26),
                countLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -6),
            ]
        } else if showClearAll {
            let button = WorkspaceButton(symbol: "trash", help: "Supprimer tous les tickets dans \(status.title)", symbolSize: 11.5)
            button.setAccessibilityIdentifier("kanban.column.\(status.rawValue).clear")
            button.target = self
            button.action = #selector(clearAllClicked)
            button.isEnabled = false
            button.alphaValue = 0.35
            button.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(button)
            clearAllButton = button
            headerConstraints += [
                button.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -6),
                button.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 26),
                button.heightAnchor.constraint(equalToConstant: 26),
                countLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -6),
            ]
        } else {
            headerConstraints.append(countLabel.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -10))
        }

        let hairline = NSView()
        WorkspaceTheme.fill(hairline, color: WorkspaceTheme.border)
        hairline.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(hairline)
        headerConstraints += [
            hairline.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8),
            hairline.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            hairline.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1),
        ]

        cardsStack.orientation = .vertical
        cardsStack.alignment = .leading
        cardsStack.spacing = 8
        cardsStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.shouldIgnoreDoubleClick = { [weak self] point in
            guard let self else { return false }
            return self.cardViews.contains { $0.bounds.contains($0.convert(point, from: self.documentView)) }
        }
        documentView.onDoubleClick = { [weak self] in self?.onAdd?() }
        documentView.addSubview(cardsStack)

        scroll.documentView = documentView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        collapsedRail.translatesAutoresizingMaskIntoConstraints = false
        collapsedExpandButton.setAccessibilityIdentifier("kanban.column.\(status.rawValue).expand")
        collapsedExpandButton.target = self
        collapsedExpandButton.action = #selector(toggleCollapseClicked)
        collapsedExpandButton.translatesAutoresizingMaskIntoConstraints = false
        collapsedCountLabel.font = WorkspaceTheme.mono(11, weight: .medium)
        collapsedCountLabel.alignment = .center
        collapsedCountLabel.translatesAutoresizingMaskIntoConstraints = false
        collapsedRail.addSubview(collapsedExpandButton)
        collapsedRail.addSubview(collapsedCountLabel)
        collapsedRail.toolTip = "\(status.title) · cliquer pour déplier ou glisser une carte ici"
        addSubview(collapsedRail)

        let clip = scroll.contentView
        let fitHeight = documentView.heightAnchor.constraint(equalTo: scroll.heightAnchor)
        fitHeight.priority = NSLayoutConstraint.Priority(200)

            let cardsTrailing = cardsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8)
            cardsTrailing.priority = NSLayoutConstraint.Priority(999)
            let docWidth = documentView.widthAnchor.constraint(equalTo: clip.widthAnchor)
            docWidth.priority = NSLayoutConstraint.Priority(999)

        expandedConstraints = headerConstraints + [
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            docWidth,
            documentView.heightAnchor.constraint(greaterThanOrEqualTo: scroll.heightAnchor),
            fitHeight,

            cardsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            cardsTrailing,
            cardsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 8),
            cardsStack.bottomAnchor.constraint(lessThanOrEqualTo: documentView.bottomAnchor, constant: -10),
        ]

        collapsedConstraints = [
            collapsedRail.leadingAnchor.constraint(equalTo: leadingAnchor),
            collapsedRail.trailingAnchor.constraint(equalTo: trailingAnchor),
            collapsedRail.topAnchor.constraint(equalTo: topAnchor),
            collapsedRail.bottomAnchor.constraint(equalTo: bottomAnchor),

            collapsedExpandButton.centerXAnchor.constraint(equalTo: collapsedRail.centerXAnchor),
            collapsedExpandButton.topAnchor.constraint(equalTo: collapsedRail.topAnchor, constant: 8),
            collapsedExpandButton.widthAnchor.constraint(equalToConstant: 26),
            collapsedExpandButton.heightAnchor.constraint(equalToConstant: 26),

            collapsedCountLabel.centerXAnchor.constraint(equalTo: collapsedRail.centerXAnchor),
            collapsedCountLabel.topAnchor.constraint(equalTo: collapsedExpandButton.bottomAnchor, constant: 6),
        ]

        applyCollapsedState()
        registerForDraggedTypes([KanbanCardView.dragPasteboardType])
    }

    required init?(coder: NSCoder) { nil }

    func setCollapsed(_ collapsed: Bool) {
        isCollapsed = collapsed
        applyCollapsedState()
    }

    private func applyCollapsedState() {
        header.isHidden = isCollapsed
        scroll.isHidden = isCollapsed
        collapsedRail.isHidden = !isCollapsed
        if isCollapsed {
            NSLayoutConstraint.deactivate(expandedConstraints)
            NSLayoutConstraint.activate(collapsedConstraints)
        } else {
            NSLayoutConstraint.deactivate(collapsedConstraints)
            NSLayoutConstraint.activate(expandedConstraints)
        }
        collapseButton = isCollapsed ? collapsedExpandButton : headerCollapseButton
        updateAccessibilityLabel()
    }

    private func updateAccessibilityLabel() {
        let countText = "\(lastTicketCount) \(lastTicketCount == 1 ? "task" : "tasks")"
        if isCollapsed {
            setAccessibilityLabel("\(status.title), collapsed, \(countText)")
        } else {
            setAccessibilityLabel("\(status.title), \(countText)")
        }
    }

    func update(
        tickets: [KanbanTicket],
        showProject: Bool,
        colorResolver: KanbanProjectPaletteResolver,
        onEdit: @escaping (KanbanTicket) -> Void,
        onReply: @escaping (KanbanTicket) -> Void,
        onInspectActivity: @escaping (KanbanTicket) -> Void,
        onTogglePause: @escaping (UUID, Bool) -> Void,
        onResume: @escaping (UUID) -> Void,
        onMove: @escaping (UUID, KanbanStatus) -> Void,
        onReorder: @escaping (UUID, Int) -> Void,
        onDelete: @escaping (UUID) -> Void,
        onOpenURL: @escaping (URL) -> Void,
        onNavigate: @escaping (UUID, KanbanNavigationDirection) -> Void,
        onKeyboardMove: @escaping (UUID, KanbanNavigationDirection) -> Void,
        onNewTask: @escaping (KanbanStatus) -> Void,
        onSelectProjectColor: @escaping (String, KanbanProjectColor?) -> Void
    ) {
        lastTicketCount = tickets.count
        clearAllButton?.isEnabled = !tickets.isEmpty
        clearAllButton?.alphaValue = tickets.isEmpty ? 0.35 : 1
        let countText = "\(tickets.count) \(tickets.count == 1 ? "task" : "tasks")"
        countLabel.stringValue = "\(tickets.count)"
        countLabel.setAccessibilityLabel(countText)
        collapsedCountLabel.stringValue = "\(tickets.count)"
        collapsedCountLabel.setAccessibilityLabel(countText)
        updateAccessibilityLabel()

        for child in cardsStack.arrangedSubviews {
            cardsStack.removeArrangedSubview(child)
            child.removeFromSuperview()
        }
        cardViews.removeAll(keepingCapacity: true)

        for (index, ticket) in tickets.enumerated() {
            let colorKey = colorResolver.canonicalKey(for: ticket)
            let card = KanbanCardView(
                ticket: ticket,
                showProject: showProject,
                projectColor: colorKey.map { colorResolver.color(forKey: $0) },
                projectColorKey: colorKey,
                customProjectColor: colorKey.flatMap { colorResolver.customColor(forKey: $0) },
                positionInColumn: index,
                columnCount: tickets.count
            )
            card.onEdit = onEdit
            card.onReply = onReply
            card.onInspectActivity = onInspectActivity
            card.onTogglePause = onTogglePause
            card.onResume = onResume
            card.onMove = onMove
            card.onReorder = onReorder
            card.onDelete = onDelete
            card.onOpenURL = onOpenURL
            card.onNavigate = onNavigate
            card.onKeyboardMove = onKeyboardMove
            card.onNewTask = onNewTask
            card.onSelectProjectColor = onSelectProjectColor
            cardsStack.addArrangedSubview(card)
            let cardWidth = card.widthAnchor.constraint(equalTo: cardsStack.widthAnchor)
            cardWidth.priority = NSLayoutConstraint.Priority(999)
            cardWidth.isActive = true
            cardViews.append(card)
        }
    }

    private func updateBorder() {
        layer?.borderWidth = isDropHighlighted ? 2 : 1
        WorkspaceTheme.setBorder(self, color: isDropHighlighted ? WorkspaceTheme.spark : WorkspaceTheme.border)
    }

    override func mouseDown(with event: NSEvent) {
        if isCollapsed {
            onToggleCollapse?(false)
            return
        }
        if event.clickCount == 2 {
            let point = convert(event.locationInWindow, from: nil)
            let onAddButton = addButton.map { $0.bounds.contains($0.convert(point, from: self)) } ?? false
            let onClearButton = clearAllButton.map { $0.bounds.contains($0.convert(point, from: self)) } ?? false
            let onCollapseButton = collapseButton.map { $0.bounds.contains($0.convert(point, from: self)) } ?? false
            let onCard = cardViews.contains { $0.bounds.contains($0.convert(point, from: self)) }
            if !onAddButton && !onClearButton && !onCollapseButton && !onCard {
                onAdd?()
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        let toggle = menu.addItem(
            withTitle: isCollapsed ? "Expand \(status.title)" : "Collapse \(status.title)",
            action: #selector(toggleCollapseClicked),
            keyEquivalent: ""
        )
        toggle.target = self
        let add = menu.addItem(withTitle: "New Task…", action: #selector(addClicked), keyEquivalent: "")
        add.target = self
        if clearAllButton != nil && lastTicketCount > 0 {
            menu.addItem(.separator())
            let clear = menu.addItem(withTitle: "Supprimer tous les tickets…", action: #selector(clearAllClicked), keyEquivalent: "")
            clear.target = self
        }
        return menu
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = []
        let label = isCollapsed ? "Expand \(status.title)" : "Collapse \(status.title)"
        actions.append(
            NSAccessibilityCustomAction(name: label) { [weak self] in
                guard let self else { return false }
                self.onToggleCollapse?(!self.isCollapsed)
                return true
            }
        )
        actions.append(
            NSAccessibilityCustomAction(name: "New Task in \(status.title)") { [weak self] in
                self?.onAdd?()
                return true
            }
        )
        return actions
    }

    @objc private func addClicked() { onAdd?() }

    @objc private func clearAllClicked() { onClearAll?() }

    @objc private func toggleCollapseClicked() {
        onToggleCollapse?(!isCollapsed)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard ticketID(from: sender) != nil else { return [] }
        isDropHighlighted = true
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        ticketID(from: sender) != nil ? .move : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDropHighlighted = false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        isDropHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropHighlighted = false
        guard let id = ticketID(from: sender) else { return false }
        if isCollapsed {
            onDropTicket?(id, status, nil)
            return true
        }
        let point = cardsStack.convert(sender.draggingLocation, from: nil)
        let flipped = cardsStack.isFlipped
        var targetIndex = cardsStack.arrangedSubviews.firstIndex { flipped ? point.y < $0.frame.midY : point.y > $0.frame.midY }
        if let rawIndex = targetIndex,
           let sourceIndex = cardViews.firstIndex(where: { $0.ticket.id == id }),
           sourceIndex < rawIndex {
            targetIndex = rawIndex - 1
        }
        onDropTicket?(id, status, targetIndex)
        return true
    }

    private func ticketID(from info: NSDraggingInfo) -> UUID? {
        guard let raw = info.draggingPasteboard.string(forType: KanbanCardView.dragPasteboardType) else { return nil }
        return UUID(uuidString: raw)
    }
}
