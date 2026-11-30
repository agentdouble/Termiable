import AppKit

final class KanbanController: NSViewController {
    var onCreateTicket: ((KanbanTicketDraft) -> Void)?
    var onUpdateTicket: ((UUID, KanbanTicketDraft) -> Void)?
    var onMoveTicket: ((UUID, KanbanStatus, Int?) -> Void)?
    var onDeleteTicket: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onToggleProjectPause: ((String, String?, Bool) -> Void)?
    var onToggleAllPause: ((Bool, Bool) -> Void)?
    var onToggleTicketPause: ((UUID, Bool) -> Void)?
    var presentEditorSheetOverride: ((KanbanTicketSheet, KanbanStatus) -> Void)?

    private(set) var tickets: [KanbanTicket] = []
    private(set) var projects: [KanbanProjectOption] = []
    private(set) var pauseState = KanbanPauseState()
    private(set) var selectedProjectID: UUID?
    var defaultCreateProjectID: UUID?

    private let topBar = NSView()
    private let projectFilter = NSPopUpButton()
    let pauseButton = WorkspaceButton(symbol: "pause.fill", help: "Pause SoftwareFactory", title: "Pause")
    private let newButton = WorkspaceButton(symbol: "plus", help: "New Task", title: "New", emphasized: true)
    private let boardScroll = NSScrollView()
    private let boardContent = KanbanDoubleClickView()
    private let columnsStack = NSStackView()
    private var columnViews: [KanbanStatus: KanbanColumnView] = [:]
    private var columnWidthConstraints: [NSLayoutConstraint] = []
    private(set) var isRejectedColumnCollapsed = true

    private var pendingFocusTicketID: UUID?
    private var pendingFallbackFocus: (status: KanbanStatus, index: Int)?
    private var endSheetObserver: NSObjectProtocol?

    deinit {
        if let endSheetObserver {
            NotificationCenter.default.removeObserver(endSheetObserver)
        }
    }

    override func loadView() {
        let root = KanbanBoardRootView()
        root.onNewTaskShortcut = { [weak self] in self?.presentEditor(existing: nil, status: .todo) }
        root.onArrowEnter = { [weak self] in self?.focusFirstCard() }
        root.setAccessibilityRole(.group)
        root.setAccessibilityLabel("Kanban Board")
        root.setAccessibilityIdentifier("kanban.board")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        // Top bar: Project filter on the left, New task button on the right
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(divider)

        projectFilter.toolTip = "Filter by project"
        projectFilter.setAccessibilityLabel("Filter by project")
        projectFilter.setAccessibilityIdentifier("kanban.projectFilter")
        projectFilter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectFilter.target = self
        projectFilter.action = #selector(changeProjectFilter)
        projectFilter.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(projectFilter)

        pauseButton.setAccessibilityIdentifier("kanban.pauseButton")
        pauseButton.target = self
        pauseButton.action = #selector(pauseButtonTapped)
        pauseButton.setContentHuggingPriority(.required, for: .horizontal)
        pauseButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pauseButton.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(pauseButton)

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
            let collapsible = status == .rejected
            let column = KanbanColumnView(
                status: status,
                showAdd: status == .todo,
                isCollapsible: collapsible,
                initiallyCollapsed: collapsible ? isRejectedColumnCollapsed : false
            )
            column.onAdd = { [weak self] in self?.presentEditor(existing: nil, status: status) }
            column.onDropTicket = { [weak self] ticketID, targetStatus, index in
                self?.pendingFocusTicketID = ticketID
                self?.onMoveTicket?(ticketID, targetStatus, index)
            }
            column.onToggleCollapse = { [weak self] collapsed in
                self?.setRejectedColumnCollapsed(collapsed)
            }
            columnViews[status] = column
            columnsStack.addArrangedSubview(column)
        }
        rebuildColumnWidthConstraints()

        boardContent.translatesAutoresizingMaskIntoConstraints = false
        boardContent.shouldIgnoreDoubleClick = { [weak self] point in
            guard let self else { return false }
            return self.columnViews.values.contains { $0.bounds.contains($0.convert(point, from: self.boardContent)) }
        }
        boardContent.onDoubleClick = { [weak self] in
            self?.presentEditor(existing: nil, status: .todo)
        }
        boardContent.addSubview(columnsStack)

        boardScroll.documentView = boardContent
        boardScroll.drawsBackground = false
        boardScroll.hasHorizontalScroller = true
        boardScroll.hasVerticalScroller = false
        boardScroll.autohidesScrollers = true
        boardScroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(boardScroll)

        let clip = boardScroll.contentView
        let fitWidth = boardContent.widthAnchor.constraint(equalTo: clip.widthAnchor)
        // Stay below windowSizeStayPut (500) so horizontal scrolling never widens the window,
        // while staying above label compression resistance (250) so card text wraps cleanly.
        fitWidth.priority = NSLayoutConstraint.Priority(450)
        let preferredFilterMinWidth = projectFilter.widthAnchor.constraint(greaterThanOrEqualToConstant: 150)
        preferredFilterMinWidth.priority = NSLayoutConstraint.Priority(450)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),

            divider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            projectFilter.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 14),
            projectFilter.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            projectFilter.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            preferredFilterMinWidth,
            projectFilter.widthAnchor.constraint(lessThanOrEqualToConstant: 260),

            pauseButton.leadingAnchor.constraint(equalTo: projectFilter.trailingAnchor, constant: 8),
            pauseButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            pauseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            pauseButton.trailingAnchor.constraint(lessThanOrEqualTo: newButton.leadingAnchor, constant: -10),

            newButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            newButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            boardScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            boardScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            boardScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            boardScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            boardContent.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            boardContent.topAnchor.constraint(equalTo: clip.topAnchor),
            boardContent.heightAnchor.constraint(equalTo: clip.heightAnchor),
            boardContent.widthAnchor.constraint(greaterThanOrEqualTo: clip.widthAnchor),
            fitWidth,

            columnsStack.leadingAnchor.constraint(equalTo: boardContent.leadingAnchor, constant: 14),
            columnsStack.trailingAnchor.constraint(equalTo: boardContent.trailingAnchor, constant: -14),
            columnsStack.topAnchor.constraint(equalTo: boardContent.topAnchor, constant: 12),
            columnsStack.bottomAnchor.constraint(equalTo: boardContent.bottomAnchor, constant: -12),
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
        rebuildFilterMenu()
        updatePauseButton()
        renderColumns()
    }

    func update(tickets: [KanbanTicket], projects: [KanbanProjectOption], pauseState: KanbanPauseState = KanbanPauseState()) {
        self.tickets = tickets
        self.projects = projects
        self.pauseState = pauseState
        if let selectedProjectID, !projects.contains(where: { $0.id == selectedProjectID }) {
            self.selectedProjectID = nil
        }
        guard isViewLoaded else { return }
        rebuildFilterMenu()
        updatePauseButton()
        renderColumns()
    }

    func setProjectFilter(_ projectID: UUID?) {
        if let projectID, projects.contains(where: { $0.id == projectID }) {
            selectedProjectID = projectID
        } else {
            selectedProjectID = nil
        }
        guard isViewLoaded else { return }
        rebuildFilterMenu()
        updatePauseButton()
        renderColumns()
    }

    var filteredTickets: [KanbanTicket] {
        guard let selectedProjectID else { return tickets }
        let selected = projects.first(where: { $0.id == selectedProjectID })
        let selectedPath = selected.map { KanbanTicket.standardizedPath($0.path) }
        let selectedName = selected?.name
        return tickets.filter { ticket in
            if ticket.projectID == selectedProjectID { return true }
            if let selectedPath, let path = ticket.projectPath,
               KanbanTicket.standardizedPath(path) == selectedPath {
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
        if let path = ticket.projectPath {
            let normalized = KanbanTicket.standardizedPath(path)
            if let match = projects.first(where: { KanbanTicket.standardizedPath($0.path) == normalized }) {
                return match.id
            }
        }
        if let name = ticket.displayProjectName,
           let match = projects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return match.id
        }
        return nil
    }

    func cards(in status: KanbanStatus) -> [KanbanTicket] {
        filteredTickets.filter { $0.status == status }
    }

    func cardViews(in status: KanbanStatus) -> [KanbanCardView] {
        columnViews[status]?.cardViews ?? []
    }

    func columnView(for status: KanbanStatus) -> NSView? {
        columnViews[status]
    }

    func columnBodyView(for status: KanbanStatus) -> NSView? {
        columnViews[status]?.bodyDocumentView
    }

    func setRejectedColumnCollapsed(_ collapsed: Bool) {
        isRejectedColumnCollapsed = collapsed
        NSLayoutConstraint.deactivate(columnWidthConstraints)
        columnViews[.rejected]?.setCollapsed(collapsed)
        rebuildColumnWidthConstraints()
        if isViewLoaded {
            rebuildKeyViewLoop()
            view.needsLayout = true
            announce(collapsed ? "Collapsed Idées refusées" : "Expanded Idées refusées")
        }
    }

    private func rebuildColumnWidthConstraints() {
        NSLayoutConstraint.deactivate(columnWidthConstraints)
        columnWidthConstraints.removeAll(keepingCapacity: true)
        var expanded: [KanbanColumnView] = []
        for status in KanbanStatus.allCases {
            guard let column = columnViews[status] else { continue }
            if column.isCollapsed {
                columnWidthConstraints.append(column.widthAnchor.constraint(equalToConstant: 42))
            } else {
                columnWidthConstraints.append(column.widthAnchor.constraint(greaterThanOrEqualToConstant: 185))
                expanded.append(column)
            }
        }
        if let first = expanded.first {
            for other in expanded.dropFirst() {
                columnWidthConstraints.append(other.widthAnchor.constraint(equalTo: first.widthAnchor))
            }
        }
        NSLayoutConstraint.activate(columnWidthConstraints)
    }

    func focusBoard() {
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

    func handleTicketCreated(_ ticket: KanbanTicket) {
        pendingFocusTicketID = ticket.id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
        announce("Task created in \(ticket.status.title)")
    }

    func handleTicketUpdated(id: UUID) {
        pendingFocusTicketID = id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
        announce("Task saved")
    }

    func handleTicketMoved(id: UUID, to status: KanbanStatus) {
        pendingFocusTicketID = id
        pendingFallbackFocus = nil
        if isViewLoaded { restorePendingFocusIfNeeded() }
        announce("Moved to \(status.title)")
    }

    func handleTicketDeleted() {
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
                onEdit: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status, focusReply: false, initialTab: .task) },
                onReply: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status, focusReply: true, initialTab: .task) },
                onInspectActivity: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status, focusReply: false, initialTab: .activity) },
                onTogglePause: { [weak self] id, paused in
                    self?.pendingFocusTicketID = id
                    self?.onToggleTicketPause?(id, paused)
                    self?.announce(paused ? "Task paused" : "Task resumed")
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
                onNewTask: { [weak self] colStatus in self?.presentEditor(existing: nil, status: colStatus) }
            )
        }

        rebuildKeyViewLoop()

        if pendingFocusTicketID == nil && pendingFallbackFocus == nil {
            pendingFocusTicketID = previouslyFocusedID
        }
        restorePendingFocusIfNeeded()
    }

    private func rebuildKeyViewLoop() {
        var views: [NSView] = [projectFilter, pauseButton, newButton]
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
        func appendIfNew(name: String?, path: String?) {
            let cleanedPath = KanbanTicket.cleanedOptional(path).map(KanbanTicket.standardizedPath)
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

    func buildPauseMenu() -> NSMenu {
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
                item.representedObject = PauseProjectMenuPayload(name: target.name, path: target.path, shouldPause: !isPaused)
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc func pauseButtonTapped() {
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

    func makeEditorSheet(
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
            hostWindowSize: view.window?.contentLayoutRect.size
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
        sheet.onOpenURL = { [weak self] url in
            self?.onOpenURL?(url)
        }
        return sheet
    }

    func presentEditor(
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

    override var acceptsFirstResponder: Bool { true }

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

private final class KanbanColumnView: NSView {
    let status: KanbanStatus
    let isCollapsible: Bool
    private(set) var isCollapsed: Bool
    var onAdd: (() -> Void)?
    var onDropTicket: ((UUID, KanbanStatus, Int?) -> Void)?
    var onToggleCollapse: ((Bool) -> Void)?

    private(set) var addButton: WorkspaceButton?
    private(set) var collapseButton: WorkspaceButton?
    private(set) var cardViews: [KanbanCardView] = []
    private let header = NSView()
    private let collapsedRail = NSView()
    private let collapsedExpandButton = WorkspaceButton(symbol: "chevron.right", help: "Expand Idées refusées", symbolSize: 11.5)
    private let collapsedCountLabel = WorkspaceTheme.label("0", size: 11, color: WorkspaceTheme.muted, weight: .medium)
    private let countLabel = WorkspaceTheme.label("0", size: 11, color: WorkspaceTheme.muted, weight: .medium)
    private let scroll = NSScrollView()
    private let documentView = KanbanDoubleClickView()
    private let cardsStack = NSStackView()
    private var expandedConstraints: [NSLayoutConstraint] = []
    private var collapsedConstraints: [NSLayoutConstraint] = []
    private var lastTicketCount = 0
    private var isDropHighlighted = false { didSet { updateBorder() } }

    var bodyDocumentView: NSView { documentView }

    init(status: KanbanStatus, showAdd: Bool, isCollapsible: Bool = false, initiallyCollapsed: Bool = false) {
        self.status = status
        self.isCollapsible = isCollapsible
        self.isCollapsed = isCollapsible && initiallyCollapsed
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        layer?.cornerRadius = 10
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
        } else if isCollapsible {
            let button = WorkspaceButton(symbol: "chevron.left", help: "Collapse \(status.title)", symbolSize: 11.5)
            button.setAccessibilityIdentifier("kanban.column.\(status.rawValue).toggle")
            button.target = self
            button.action = #selector(toggleCollapseClicked)
            button.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(button)
            collapseButton = button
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

        expandedConstraints = headerConstraints + [
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentView.widthAnchor.constraint(equalTo: clip.widthAnchor),
            documentView.heightAnchor.constraint(greaterThanOrEqualTo: scroll.heightAnchor),
            fitHeight,

            cardsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            cardsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8),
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
        guard isCollapsible else { return }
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
        if isCollapsible {
            collapseButton = isCollapsed ? collapsedExpandButton : header.subviews.compactMap { $0 as? WorkspaceButton }.first
        }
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
        onEdit: @escaping (KanbanTicket) -> Void,
        onReply: @escaping (KanbanTicket) -> Void,
        onInspectActivity: @escaping (KanbanTicket) -> Void,
        onTogglePause: @escaping (UUID, Bool) -> Void,
        onMove: @escaping (UUID, KanbanStatus) -> Void,
        onReorder: @escaping (UUID, Int) -> Void,
        onDelete: @escaping (UUID) -> Void,
        onOpenURL: @escaping (URL) -> Void,
        onNavigate: @escaping (UUID, KanbanNavigationDirection) -> Void,
        onKeyboardMove: @escaping (UUID, KanbanNavigationDirection) -> Void,
        onNewTask: @escaping (KanbanStatus) -> Void
    ) {
        lastTicketCount = tickets.count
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
            let card = KanbanCardView(
                ticket: ticket,
                showProject: showProject,
                positionInColumn: index,
                columnCount: tickets.count
            )
            card.onEdit = onEdit
            card.onReply = onReply
            card.onInspectActivity = onInspectActivity
            card.onTogglePause = onTogglePause
            card.onMove = onMove
            card.onReorder = onReorder
            card.onDelete = onDelete
            card.onOpenURL = onOpenURL
            card.onNavigate = onNavigate
            card.onKeyboardMove = onKeyboardMove
            card.onNewTask = onNewTask
            cardsStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: cardsStack.widthAnchor).isActive = true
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
            let onCollapseButton = collapseButton.map { $0.bounds.contains($0.convert(point, from: self)) } ?? false
            let onCard = cardViews.contains { $0.bounds.contains($0.convert(point, from: self)) }
            if !onAddButton && !onCollapseButton && !onCard {
                onAdd?()
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        if isCollapsible {
            let toggle = menu.addItem(
                withTitle: isCollapsed ? "Expand \(status.title)" : "Collapse \(status.title)",
                action: #selector(toggleCollapseClicked),
                keyEquivalent: ""
            )
            toggle.target = self
        }
        let add = menu.addItem(withTitle: "New Task…", action: #selector(addClicked), keyEquivalent: "")
        add.target = self
        return menu
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = []
        if isCollapsible {
            let label = isCollapsed ? "Expand \(status.title)" : "Collapse \(status.title)"
            actions.append(
                NSAccessibilityCustomAction(name: label) { [weak self] in
                    guard let self else { return false }
                    self.onToggleCollapse?(!self.isCollapsed)
                    return true
                }
            )
        }
        actions.append(
            NSAccessibilityCustomAction(name: "New Task in \(status.title)") { [weak self] in
                self?.onAdd?()
                return true
            }
        )
        return actions
    }

    @objc private func addClicked() { onAdd?() }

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
