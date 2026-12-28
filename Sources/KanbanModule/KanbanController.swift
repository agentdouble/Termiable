import AppUI
import RemoteSSH
import AppKit

public enum KanbanRemoteSyncState: Equatable {
    case idle
    case loading
    case error(String)
}

public final class KanbanController: NSViewController {
    static let boardMargin: CGFloat = 16
    static let columnSpacing: CGFloat = 14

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

    public private(set) var tickets: [KanbanTicket] = []
    public private(set) var projects: [KanbanProjectOption] = []
    public private(set) var pauseState = KanbanPauseState()
    public private(set) var colorResolver = KanbanProjectPaletteResolver()
    public private(set) var selectedProjectID: UUID?
    public private(set) var connections: [SSHConnection] = []
    public private(set) var machineTarget: KanbanMachineTarget = .local
    public private(set) var remoteSyncState: KanbanRemoteSyncState = .idle
    public private(set) var showsRejected = false
    public var remoteBridge: RemoteKanbanBridge = .shared
    public var defaultCreateProjectID: UUID?

    /// Project list shown in the sidebar while the Kanban is open.
    public let filterView = KanbanFilterView()
    public private(set) var composer: KanbanComposerView?
    public private(set) var panel: KanbanTicketPanel?

    public let titleLabel = WorkspaceTheme.label("", size: 13, color: WorkspaceTheme.text, weight: .semibold)
    public let stateSign = ActivitySignView()
    public let remoteStatusButton = WorkspaceButton(symbol: "exclamationmark.triangle.fill", help: "", title: "Hors ligne")
    public let optionsButton = WorkspaceButton(symbol: "ellipsis", help: "Options du Kanban")
    public let newButton = WorkspaceButton(symbol: "plus", help: "Nouvelle tâche")
    public let boardScroll = KanbanBoardScrollView()
    /// The sidebar holds both choices; the bar only shows them while the sidebar is hidden.
    let barMachineSelector: NSPopUpButton = WorkspacePopUpButton()
    let barProjectFilter: NSPopUpButton = WorkspacePopUpButton()

    private let topBar = NSView()
    private var leftControlsLeading: NSLayoutConstraint?
    private var headerInset: CGFloat = 0
    private var sidebarCollapsed = false
    private let boardContent = KanbanDoubleClickView()
    private let columnsStack = NSStackView()
    private var columnsTrailing: [NSLayoutConstraint] = []
    private var columnViews: [KanbanStatus: KanbanColumnView] = [:]
    private var columnConstraints: [NSLayoutConstraint] = []
    /// Empty columns the user unfolded, until another project is shown.
    private var openedColumns: Set<KanbanStatus> = []
    private var panelWidth: NSLayoutConstraint?
    private var replyDrafts: [UUID: String] = [:]
    private var composerDraft = ""

    private var pendingFocusTicketID: UUID?
    private var pendingFallbackFocus: (status: KanbanStatus, index: Int)?
    private var endSheetObserver: NSObjectProtocol?
    private let visibilityObserver = WindowVisibilityObserver()

    deinit {
        visibilityObserver.detach()
        if let endSheetObserver { NotificationCenter.default.removeObserver(endSheetObserver) }
    }

    // MARK: - View

    public override func loadView() {
        let root = KanbanBoardRootView()
        root.onNewTaskShortcut = { [weak self] in self?.compose() }
        root.onArrowEnter = { [weak self] in self?.focusFirstCard() }
        root.onWindowChanged = { [weak self] window in
            self?.visibilityObserver.attach(to: window)
            self?.notifyVisibilityChanged()
        }
        root.onVisibilityFlagChanged = { [weak self] in self?.notifyVisibilityChanged() }
        visibilityObserver.onVisibilityChanged = { [weak self] _ in self?.notifyVisibilityChanged() }
        root.setAccessibilityRole(.group)
        root.setAccessibilityLabel("Kanban")
        root.setAccessibilityIdentifier("kanban.board")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        buildTopBar(in: root)
        buildBoard(in: root)
        view = root

        filterView.onSelect = { [weak self] in self?.setProjectFilter($0) }
        filterView.menuForProject = { [weak self] in self?.makeProjectMenu(for: $0) }
        for selector in [filterView.machineSelector, barMachineSelector] {
            selector.target = self
            selector.action = #selector(changeMachine(_:))
        }
        barProjectFilter.target = self
        barProjectFilter.action = #selector(changeProjectFilter)

        endSheetObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, let window = notification.object as? NSWindow, window === self.view.window else { return }
            self.restorePendingFocusIfNeeded()
        }
        rebuildMachineSelectors()
        updateRemoteStatus()
        render()
    }

    private func buildTopBar(in root: NSView) {
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for popup in [barMachineSelector, barProjectFilter] {
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        barMachineSelector.setAccessibilityLabel("Machine du Kanban")
        barProjectFilter.setAccessibilityLabel("Projet affiché")
        remoteStatusButton.setAccessibilityIdentifier("kanban.remoteStatusButton")
        remoteStatusButton.target = self
        remoteStatusButton.action = #selector(refreshRemote)
        optionsButton.setAccessibilityIdentifier("kanban.optionsButton")
        optionsButton.target = self
        optionsButton.action = #selector(showOptions)
        newButton.setAccessibilityIdentifier("kanban.newButton")
        newButton.target = self
        newButton.action = #selector(composeInTodo)

        let left = NSStackView(views: [barMachineSelector, barProjectFilter, titleLabel, stateSign])
        let right = NSStackView(views: [remoteStatusButton, optionsButton, newButton])
        right.setHuggingPriority(.required, for: .horizontal)
        for stack in [left, right] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = stack === left ? 8 : 4
            stack.detachesHiddenViews = true
        }
        for (child, parent) in [(topBar, root), (divider, topBar), (left, topBar), (right, topBar)] as [(NSView, NSView)] {
            child.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(child)
        }
        let leading = left.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: leadingInset)
        leftControlsLeading = leading
        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: WorkspaceTheme.topBarHeight),
            divider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            leading,
            left.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -10),
            right.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -10),
            right.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
        ])
    }

    private func buildBoard(in root: NSView) {
        columnsStack.orientation = .horizontal
        columnsStack.distribution = .fill
        columnsStack.alignment = .top
        columnsStack.spacing = Self.columnSpacing
        columnsStack.translatesAutoresizingMaskIntoConstraints = false
        for status in KanbanStatus.allCases {
            let column = KanbanColumnView(status: status)
            column.onCompose = { [weak self] in self?.compose(in: status) }
            column.onOpen = { [weak self] in self?.openColumn(status) }
            column.onDropTicket = { [weak self] ticketID, target, index in
                self?.pendingFocusTicketID = ticketID
                self?.onMoveTicket?(ticketID, target, index)
            }
            columnViews[status] = column
        }

        // boardContent keeps its autoresizing mask so the clip view scrolls it freely.
        boardContent.frame = NSRect(x: 0, y: 0, width: minimumBoardWidth(), height: 480)
        boardContent.shouldIgnoreDoubleClick = { [weak self] point in
            guard let self else { return false }
            return self.columnViews.values.contains {
                $0.superview != nil && $0.bounds.contains($0.convert(point, from: self.boardContent))
            }
        }
        boardContent.onDoubleClick = { [weak self] in self?.compose() }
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

        // Columns fill the board until they reach their maximum width, then stay on the left.
        let fill = columnsStack.trailingAnchor.constraint(equalTo: boardContent.trailingAnchor, constant: -Self.boardMargin)
        fill.priority = NSLayoutConstraint.Priority(500)
        let limit = columnsStack.trailingAnchor.constraint(lessThanOrEqualTo: boardContent.trailingAnchor, constant: -Self.boardMargin)
        limit.priority = NSLayoutConstraint.Priority(998)
        columnsTrailing = [fill, limit]
        let bottom = columnsStack.bottomAnchor.constraint(equalTo: boardContent.bottomAnchor, constant: -12)
        bottom.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            boardScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            boardScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            boardScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            boardScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            columnsStack.leadingAnchor.constraint(equalTo: boardContent.leadingAnchor, constant: Self.boardMargin),
            columnsStack.topAnchor.constraint(equalTo: boardContent.topAnchor, constant: 12),
            fill, limit, bottom,
        ])
    }

    private var leadingInset: CGFloat { headerInset > 0 ? headerInset + 10 : 18 }

    public func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        leftControlsLeading?.constant = leadingInset
    }

    public func setSidebarCollapsed(_ collapsed: Bool) {
        sidebarCollapsed = collapsed
        if isViewLoaded { updateTopBar() }
    }

    private func notifyVisibilityChanged() {
        let visible = isViewLoaded
            && view.window != nil
            && visibilityObserver.isVisible
            && !view.isHiddenOrHasHiddenAncestor
        onVisibilityChanged?(visible)
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        syncPanelRoom()
    }

    // MARK: - Machines

    public func updateMachines(_ connections: [SSHConnection], selected: KanbanMachineTarget) {
        // An unsaved edit belongs to the machine it was opened on.
        if selected.connectionID != machineTarget.connectionID {
            panel?.cancelEditing()
            closePanel()
        }
        self.connections = connections
        machineTarget = selected
        guard isViewLoaded else { return }
        rebuildMachineSelectors()
        updateRemoteStatus()
    }

    public func setRemoteSyncState(_ state: KanbanRemoteSyncState) {
        remoteSyncState = state
        if isViewLoaded { updateRemoteStatus() }
    }

    private var offersMachines: Bool { !connections.isEmpty || machineTarget.isRemote }

    private func rebuildMachineSelectors() {
        filterView.machineSelector.isHidden = !offersMachines
        for selector in [filterView.machineSelector, barMachineSelector] {
            selector.removeAllItems()
            selector.addItem(withTitle: "Ce Mac")
            for connection in connections {
                selector.addItem(withTitle: connection.name)
                selector.lastItem?.representedObject = connection.id
            }
            let index = selector.itemArray.firstIndex { ($0.representedObject as? UUID) == machineTarget.connectionID }
            selector.selectItem(at: index ?? 0)
        }
        updateTopBar()
    }

    /// Only a problem is worth a permanent place in the bar.
    private func updateRemoteStatus() {
        guard machineTarget.isRemote, case .error(let message) = remoteSyncState else {
            remoteStatusButton.isHidden = true
            updateTopBar()
            return
        }
        remoteStatusButton.isHidden = false
        let label = "\(machineTarget.displayName) : \(message)"
        remoteStatusButton.toolTip = label + "\nCliquer pour réessayer."
        remoteStatusButton.setAccessibilityLabel("Hors ligne. \(label)")
        updateTopBar()
    }

    @objc private func changeMachine(_ sender: NSPopUpButton) {
        closePanel()
        onSelectMachine?(sender.selectedItem?.representedObject as? UUID)
    }

    @objc private func refreshRemote() { onRefreshRemote?() }

    // MARK: - Data

    public func update(
        tickets: [KanbanTicket],
        projects: [KanbanProjectOption],
        pauseState: KanbanPauseState = KanbanPauseState(),
        projectColors: [String: KanbanProjectColor] = [:]
    ) {
        let projectsChanged = projects != self.projects
        self.tickets = tickets
        self.projects = projects
        self.pauseState = pauseState
        colorResolver = KanbanProjectPaletteResolver(projects: projects, tickets: tickets, overrides: projectColors)
        if let selectedProjectID, !projects.contains(where: { $0.id == selectedProjectID }) {
            self.selectedProjectID = nil
        }
        if projectsChanged, let composer {
            composer.project.update(projects: projects, colors: colorResolver, selecting: composer.project.selection.id)
        }
        updatePanel()
        if isViewLoaded { render() }
    }

    public func setProjectFilter(_ projectID: UUID?) {
        let target = projectID.flatMap { id in projects.contains { $0.id == id } ? id : nil }
        if target != selectedProjectID {
            closePanel()
            openedColumns.removeAll()
            selectedProjectID = target
            if let target { composer?.project.select(target) }
        }
        guard isViewLoaded else { return }
        render()
        let count = filteredTickets.count == 1 ? "1 tâche" : "\(filteredTickets.count) tâches"
        announce("\(boardTitle), \(count)")
    }

    public var selectedProject: KanbanProjectOption? {
        selectedProjectID.flatMap { id in projects.first { $0.id == id } }
    }

    private var boardTitle: String { selectedProject?.name ?? "Tous les projets" }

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

    public func cards(in status: KanbanStatus) -> [KanbanTicket] { filteredTickets.filter { $0.status == status } }
    public func cardViews(in status: KanbanStatus) -> [KanbanCardView] { columnViews[status]?.cardViews ?? [] }
    public func columnView(for status: KanbanStatus) -> NSView? { columnViews[status] }
    public func columnBodyView(for status: KanbanStatus) -> NSView? { columnViews[status]?.bodyDocumentView }
    public func isNarrow(_ status: KanbanStatus) -> Bool { columnViews[status]?.isNarrow == true }

    // MARK: - Rendering

    private func render() {
        renderColumns()
        layoutColumns()
        updateTopBar()
        updateFilter()
        rebuildKeyViewLoop()
        restorePendingFocusIfNeeded()
    }

    private func isHalted(_ ticket: KanbanTicket) -> Bool {
        pauseState.all || pauseState.isProjectPaused(name: ticket.displayProjectName, path: ticket.projectPath)
    }

    private func renderColumns() {
        let focusedID = (view.window?.firstResponder as? KanbanCardView)?.ticket.id
        let groups = Dictionary(grouping: filteredTickets, by: \.status)
        let actions = makeCardActions()
        for status in KanbanStatus.allCases {
            let tickets = groups[status] ?? []
            columnViews[status]?.update(cards: tickets.enumerated().map { index, ticket in
                let card = KanbanCardView(
                    ticket: ticket,
                    showProject: selectedProjectID == nil,
                    projectColor: colorResolver.canonicalKey(for: ticket).map { colorResolver.color(forKey: $0) },
                    isHalted: isHalted(ticket),
                    positionInColumn: index,
                    columnCount: tickets.count
                )
                card.actions = actions
                card.isSelected = ticket.id == panel?.ticket.id
                return card
            })
        }
        if pendingFocusTicketID == nil && pendingFallbackFocus == nil { pendingFocusTicketID = focusedID }
    }

    private func makeCardActions() -> KanbanCardActions {
        var actions = KanbanCardActions()
        actions.open = { [weak self] in self?.openTicket($0, focusReply: $1) }
        actions.reply = { [weak self] in self?.openTicket($0, focusReply: true) }
        actions.setPaused = { [weak self] in self?.setTicketPaused($0, $1) }
        actions.resume = { [weak self] in self?.resumeTicket($0) }
        actions.move = { [weak self] id, status in
            self?.pendingFocusTicketID = id
            self?.onMoveTicket?(id, status, nil)
        }
        actions.reorder = { [weak self] id, index in
            guard let self, let status = tickets.first(where: { $0.id == id })?.status else { return }
            pendingFocusTicketID = id
            onMoveTicket?(id, status, index)
        }
        actions.delete = { [weak self] in self?.confirmDelete($0) }
        actions.openURL = { [weak self] in self?.onOpenURL?($0) }
        actions.navigate = { [weak self] in self?.navigate(from: $0, direction: $1) }
        actions.keyboardMove = { [weak self] in self?.keyboardMove(ticketID: $0, direction: $1) }
        actions.compose = { [weak self] in self?.compose(in: $0) }
        return actions
    }

    private func setTicketPaused(_ id: UUID, _ paused: Bool) {
        pendingFocusTicketID = id
        onToggleTicketPause?(id, paused)
        announce(paused ? "Tâche mise en pause" : "Tâche reprise")
    }

    private func resumeTicket(_ id: UUID) {
        pendingFocusTicketID = id
        onResumeTicket?(id)
        announce("Tâche reprise")
    }

    private func updateTopBar() {
        titleLabel.stringValue = boardTitle
        titleLabel.isHidden = sidebarCollapsed
        barProjectFilter.isHidden = !sidebarCollapsed
        barMachineSelector.isHidden = !sidebarCollapsed || !offersMachines
        barProjectFilter.removeAllItems()
        barProjectFilter.addItem(withTitle: "Tous les projets")
        for project in projects {
            barProjectFilter.addItem(withTitle: project.name)
            barProjectFilter.lastItem?.representedObject = project.id
            barProjectFilter.lastItem?.image = colorResolver.color(for: project).tileImage(size: 8)
        }
        barProjectFilter.selectItem(at: selectedProjectID.flatMap { id in projects.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0)

        if pauseState.all {
            stateSign.sign = .paused
            stateSign.toolTip = "SoftwareFactory est en pause"
        } else if let project = selectedProject, pauseState.isProjectPaused(name: project.name, path: project.path) {
            stateSign.sign = .paused
            stateSign.toolTip = "\(project.name) est en pause"
        } else if machineTarget.isRemote, remoteSyncState == .loading {
            stateSign.sign = .working
            stateSign.toolTip = "Synchronisation avec \(machineTarget.displayName)"
        } else {
            stateSign.sign = .none
        }
    }

    private func updateFilter() {
        // A project waits as soon as one of its tasks does, whatever the current filter.
        let waiting = Set(tickets.filter { $0.awaitsUser && !$0.paused }.compactMap(resolvedProjectID(for:)))
        let rows = projects.map { project in
            let paused = pauseState.isProjectPaused(name: project.name, path: project.path)
            return KanbanFilterView.Row(
                id: project.id, name: project.name, color: colorResolver.color(for: project).accent,
                sign: waiting.contains(project.id) ? .waiting : paused ? .paused : .none
            )
        }
        let all = KanbanFilterView.Row(id: nil, name: "Tous les projets", color: WorkspaceTheme.muted, sign: .none)
        filterView.update([all] + rows, selected: selectedProjectID)
    }

    @objc private func changeProjectFilter() {
        setProjectFilter(barProjectFilter.selectedItem?.representedObject as? UUID)
    }

    // MARK: - Columns

    private var visibleStatuses: [KanbanStatus] { KanbanStatus.allCases.filter { showsRejected || $0 != .rejected } }

    private var wideStatuses: Set<KanbanStatus> {
        let filled = Set(filteredTickets.map(\.status))
        let wide = Set(visibleStatuses.filter {
            filled.contains($0) || openedColumns.contains($0) || composer?.status == $0
        })
        return wide.isEmpty ? [.todo] : wide
    }

    private func layoutColumns() {
        let visible = visibleStatuses.compactMap { columnViews[$0] }
        let wide = wideStatuses
        NSLayoutConstraint.deactivate(columnConstraints)
        if columnsStack.arrangedSubviews != visible {
            columnsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            visible.forEach(columnsStack.addArrangedSubview)
        }
        visible.forEach { $0.setNarrow(!wide.contains($0.status)) }
        columnConstraints = visible.map { $0.heightAnchor.constraint(equalTo: columnsStack.heightAnchor) }
        let wideColumns = visible.filter { !$0.isNarrow }
        var widths = visible.filter(\.isNarrow).map { $0.widthAnchor.constraint(equalToConstant: KanbanColumnView.stripWidth) }
        for column in wideColumns {
            widths.append(column.widthAnchor.constraint(greaterThanOrEqualToConstant: KanbanColumnView.minimumWidth))
            widths.append(column.widthAnchor.constraint(lessThanOrEqualToConstant: KanbanColumnView.maximumWidth))
            if let first = wideColumns.first, first !== column {
                widths.append(column.widthAnchor.constraint(equalTo: first.widthAnchor))
            }
        }
        widths.forEach { $0.priority = NSLayoutConstraint.Priority(999) }
        columnConstraints += widths
        NSLayoutConstraint.activate(columnConstraints)
        boardScroll.syncDocumentFrame()
    }

    public func minimumBoardWidth() -> CGFloat {
        let count = CGFloat(visibleStatuses.count), wide = CGFloat(wideStatuses.count)
        return Self.boardMargin * 2 + Self.columnSpacing * (count - 1)
            + KanbanColumnView.minimumWidth * wide + KanbanColumnView.stripWidth * (count - wide)
    }

    public func openColumn(_ status: KanbanStatus) {
        openedColumns.insert(status)
        layoutColumns()
        rebuildKeyViewLoop()
    }

    public func setShowsRejected(_ shows: Bool) {
        showsRejected = shows
        guard isViewLoaded else { return }
        layoutColumns()
        rebuildKeyViewLoop()
        if shows { boardScroll.scrollHorizontally(to: 0) }
    }

    // MARK: - New task

    @objc private func composeInTodo() { compose() }

    /// Opens the inline composer at the top of a column, keeping what was already typed.
    public func compose(in status: KanbanStatus = .todo) {
        closePanel()
        if let composer, composer.status == status {
            view.window?.makeFirstResponder(composer.requestView)
            return
        }
        let draft = composer?.requestView.string ?? composerDraft
        removeComposer()
        let composer = KanbanComposerView(status: status)
        composer.project.update(projects: projects, colors: colorResolver, selecting: selectedProjectID ?? defaultCreateProjectID)
        composer.requestView.string = draft
        composer.onCancel = { [weak self] in
            self?.composerDraft = ""
            self?.removeComposer()
            self?.view.window?.makeFirstResponder(self?.view)
        }
        composer.onCreate = { [weak self] draft in
            self?.composerDraft = draft.request
            self?.removeComposer()
            self?.onCreateTicket?(draft)
        }
        self.composer = composer
        columnViews[status]?.setComposer(composer)
        layoutColumns()
        rebuildKeyViewLoop()
        view.layoutSubtreeIfNeeded()
        composer.scrollToVisible(composer.bounds)
        view.window?.makeFirstResponder(composer.requestView)
    }

    private func removeComposer() {
        guard let composer else { return }
        self.composer = nil
        columnViews[composer.status]?.setComposer(nil)
        layoutColumns()
        rebuildKeyViewLoop()
    }

    // MARK: - Task panel

    public func openTicket(_ ticket: KanbanTicket, focusReply: Bool = false, tab: KanbanPanelTab? = nil) {
        guard view.window?.attachedSheet == nil else { return }
        if panel?.ticket.id != ticket.id {
            let previousTab = panel?.selectedTab
            closePanel()
            // Saving the previous task may have refreshed this one.
            let current = tickets.first { $0.id == ticket.id } ?? ticket
            showPanel(for: current)
            if let previousTab { panel?.select(previousTab) }
        }
        if let tab { panel?.select(tab) }
        syncPanelRoom()
        reveal(ticketID: ticket.id)
        if focusReply, let panel { view.window?.makeFirstResponder(panel.replyView) }
    }

    private func showPanel(for ticket: KanbanTicket) {
        let id = ticket.id
        let panel = KanbanTicketPanel(
            ticket: ticket, projects: projects, colors: colorResolver, resolvedProjectID: resolvedProjectID(for: ticket),
            replyDraft: replyDrafts[id] ?? "", machineTarget: machineTarget, remoteBridge: remoteBridge
        )
        panel.onSubmit = { [weak self] in self?.onUpdateTicket?(id, $0) }
        panel.onMove = { [weak self] in self?.onMoveTicket?(id, $0, nil) }
        panel.onSetPaused = { [weak self] in self?.setTicketPaused(id, $0) }
        panel.onResume = { [weak self] in self?.resumeTicket(id) }
        panel.onOpenURL = { [weak self] in self?.onOpenURL?($0) }
        panel.onClose = { [weak self] in
            self?.closePanel()
            self?.focusTicket(id: id)
        }
        panel.onLayoutChange = { [weak self] in
            self?.syncPanelRoom()
            self?.rebuildKeyViewLoop()
        }
        self.panel = panel
        view.addSubview(panel)
        // Below the split view's priorities: the panel gives way before the window grows.
        let width = panel.widthAnchor.constraint(equalToConstant: KanbanTicketPanel.width)
        width.priority = NSLayoutConstraint.Priority(450)
        panelWidth = width
        NSLayoutConstraint.activate([
            width,
            panel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        markSelectedCard()
        rebuildKeyViewLoop()
    }

    /// Closes the panel, saving an edit in progress and keeping an unsent reply for later.
    public func closePanel() {
        guard let panel else { return }
        self.panel = nil
        replyDrafts[panel.ticket.id] = KanbanTicket.cleanedOptional(panel.replyView.string)
        panel.saveEditing()
        panel.removeFromSuperview()
        panelWidth = nil
        syncPanelRoom()
        markSelectedCard()
        rebuildKeyViewLoop()
    }

    private func updatePanel() {
        guard let panel else { return }
        if let ticket = tickets.first(where: { $0.id == panel.ticket.id }) {
            panel.update(ticket: ticket, projects: projects, colors: colorResolver, resolvedProjectID: resolvedProjectID(for: ticket))
        } else {
            panel.cancelEditing()
            closePanel()
        }
    }

    private func markSelectedCard() {
        for card in columnViews.values.flatMap(\.cardViews) { card.isSelected = card.ticket.id == panel?.ticket.id }
    }

    /// The board can scroll its last columns out from under the panel.
    private func syncPanelRoom() {
        guard isViewLoaded else { return }
        let width = panel?.selectedTab == .activity ? KanbanTicketPanel.activityWidth : KanbanTicketPanel.width
        if let panelWidth, panelWidth.constant != width { panelWidth.constant = width }
        let room = panel == nil ? 0 : min(width, view.bounds.width)
        guard boardScroll.trailingRoom != room else { return }
        for constraint in columnsTrailing { constraint.constant = -(Self.boardMargin + room) }
        boardScroll.trailingRoom = room
    }

    private func reveal(ticketID: UUID) {
        view.layoutSubtreeIfNeeded()
        guard let card = cardView(withID: ticketID) else { return }
        let frame = boardContent.convert(card.bounds, from: card)
        let visible = max(0, boardScroll.contentView.bounds.width - boardScroll.trailingRoom)
        let origin = boardScroll.contentView.bounds.origin.x
        if frame.maxX > origin + visible {
            boardScroll.scrollHorizontally(to: min(frame.minX - Self.boardMargin, frame.maxX - visible + Self.boardMargin))
        }
    }

    // MARK: - Focus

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

    public func focusTicket(id: UUID) {
        pendingFocusTicketID = id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
    }

    public func handleTicketCreated(_ ticket: KanbanTicket) {
        composerDraft = ""
        focusTicket(id: ticket.id)
        announce("Tâche créée dans \(ticket.status.title)")
    }

    public func handleTicketUpdated(id: UUID) {
        focusTicket(id: id)
        announce("Tâche enregistrée")
    }

    public func handleTicketMoved(id: UUID, to status: KanbanStatus) {
        focusTicket(id: id)
        announce("Déplacée vers \(status.title)")
    }

    public func handleTicketDeleted() { announce("Tâche supprimée") }

    /// Refreshing the board must never interrupt typing in the composer or the panel.
    private var isTypingBesideCards: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return [composer, panel].contains { $0.map(responder.isDescendant(of:)) == true }
    }

    private func restorePendingFocusIfNeeded() {
        guard let window = view.window, window.attachedSheet == nil else { return }
        defer {
            pendingFocusTicketID = nil
            pendingFallbackFocus = nil
        }
        guard !isTypingBesideCards else { return }
        if let id = pendingFocusTicketID, let card = cardView(withID: id) {
            window.makeFirstResponder(card)
        } else if let fallback = pendingFallbackFocus {
            let remaining = cardViews(in: fallback.status)
            let next = remaining.isEmpty ? columnViews.values.lazy.flatMap(\.cardViews).first
                : remaining[min(fallback.index, remaining.count - 1)]
            window.makeFirstResponder(next ?? newButton)
        }
    }

    private func rebuildKeyViewLoop() {
        var views: [NSView] = [barMachineSelector, barProjectFilter, remoteStatusButton].filter { !$0.isHidden }
        views += [optionsButton, newButton]
        for column in visibleStatuses.compactMap({ columnViews[$0] }) {
            if column.isNarrow {
                views.append(column.strip)
                continue
            }
            if let composer, composer.status == column.status { views += composer.keyViews }
            for card in column.cardViews { views += [card] + card.prButtons as [NSView] }
        }
        if let panel { views += panel.keyViews }
        for index in views.indices { views[index].nextKeyView = views[(index + 1) % views.count] }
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

    // MARK: - Deletion

    private func confirmDelete(_ id: UUID) {
        guard let ticket = tickets.first(where: { $0.id == id }) else { return }
        confirm("Supprimer la tâche « \(ticket.title) » ?", action: "Supprimer") { [weak self] in
            guard let self else { return }
            if let position = cardPosition(for: id) { pendingFallbackFocus = (position.status, position.index) }
            onDeleteTicket?(id)
        }
    }

    public func clearColumn(_ status: KanbanStatus) {
        let ids = cards(in: status).map(\.id)
        if !ids.isEmpty { onDeleteTickets?(ids) }
    }

    func confirmClearIdeas() {
        let count = cards(in: .ideas).count
        guard count > 0 else { return }
        let scope = selectedProject.map { " de « \($0.name) »" } ?? ""
        confirm(count == 1 ? "Supprimer l’idée\(scope) ?" : "Supprimer les \(count) idées\(scope) ?", action: "Supprimer") { [weak self] in
            self?.clearColumn(.ideas)
        }
    }

    private func confirm(_ message: String, action: String, perform: @escaping () -> Void) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "Cette suppression est définitive."
        let destructive = alert.addButton(withTitle: action)
        destructive.hasDestructiveAction = true
        destructive.keyEquivalent = ""
        alert.addCancelButton()
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { perform() } }
    }

    func announce(_ message: String) {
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

    @objc private func showOptions() {
        makeOptionsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: optionsButton.isFlipped ? optionsButton.bounds.height + 4 : -4), in: optionsButton)
    }
}
