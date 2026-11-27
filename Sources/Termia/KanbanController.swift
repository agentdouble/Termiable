import AppKit

final class KanbanController: NSViewController {
    var onCreateTicket: ((KanbanTicketDraft) -> Void)?
    var onUpdateTicket: ((UUID, KanbanTicketDraft) -> Void)?
    var onMoveTicket: ((UUID, KanbanStatus, Int?) -> Void)?
    var onDeleteTicket: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    private(set) var tickets: [KanbanTicket] = []
    private(set) var projects: [KanbanProjectOption] = []
    private(set) var selectedProjectID: UUID?
    var defaultCreateProjectID: UUID?

    private let topBar = NSView()
    private let projectFilter = NSPopUpButton()
    private let newButton = WorkspaceButton(symbol: "plus", help: "New Ticket", title: "New", emphasized: true)
    private let boardScroll = NSScrollView()
    private let boardContent = KanbanFlippedView()
    private let columnsStack = NSStackView()
    private var columnViews: [KanbanStatus: KanbanColumnView] = [:]

    override func loadView() {
        let root = NSView()
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        // Top bar: Project filter on the left, New ticket button on the right
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(divider)

        projectFilter.setAccessibilityLabel("Filter by project")
        projectFilter.target = self
        projectFilter.action = #selector(changeProjectFilter)
        projectFilter.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(projectFilter)

        newButton.target = self
        newButton.action = #selector(openNewTicketSheet)
        newButton.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(newButton)

        // Board columns inside horizontal scroll view (fills width when wide, scrolls cleanly when narrow)
        columnsStack.orientation = .horizontal
        columnsStack.distribution = .fillEqually
        columnsStack.alignment = .top
        columnsStack.spacing = 10
        columnsStack.translatesAutoresizingMaskIntoConstraints = false

        for status in KanbanStatus.allCases {
            let column = KanbanColumnView(status: status, showAdd: status == .todo)
            column.onAdd = { [weak self] in self?.presentEditor(existing: nil, status: status) }
            column.onDropTicket = { [weak self] ticketID, targetStatus, index in
                self?.onMoveTicket?(ticketID, targetStatus, index)
            }
            columnViews[status] = column
            columnsStack.addArrangedSubview(column)
            column.widthAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        }

        boardContent.translatesAutoresizingMaskIntoConstraints = false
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
        fitWidth.priority = .defaultHigh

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
            projectFilter.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
            projectFilter.widthAnchor.constraint(lessThanOrEqualToConstant: 280),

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
        rebuildFilterMenu()
        renderColumns()
    }

    func update(tickets: [KanbanTicket], projects: [KanbanProjectOption]) {
        self.tickets = tickets
        self.projects = projects
        if let selectedProjectID, !projects.contains(where: { $0.id == selectedProjectID }) {
            self.selectedProjectID = nil
        }
        guard isViewLoaded else { return }
        rebuildFilterMenu()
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
        renderColumns()
    }

    var filteredTickets: [KanbanTicket] {
        guard let selectedProjectID else { return tickets }
        let selectedPath = projects.first(where: { $0.id == selectedProjectID }).map { KanbanTicket.standardizedPath($0.path) }
        return tickets.filter { ticket in
            if ticket.projectID == selectedProjectID { return true }
            if let selectedPath, let path = ticket.projectPath,
               KanbanTicket.standardizedPath(path) == selectedPath {
                return true
            }
            return false
        }
    }

    func cards(in status: KanbanStatus) -> [KanbanTicket] {
        filteredTickets.filter { $0.status == status }
    }

    private func rebuildFilterMenu() {
        projectFilter.removeAllItems()
        projectFilter.addItem(withTitle: "All Projects")
        projectFilter.lastItem?.representedObject = nil
        if !projects.isEmpty {
            projectFilter.menu?.addItem(.separator())
            for project in projects {
                projectFilter.addItem(withTitle: project.name)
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
        let showProject = selectedProjectID == nil
        for status in KanbanStatus.allCases {
            let statusTickets = cards(in: status)
            columnViews[status]?.update(
                tickets: statusTickets,
                showProject: showProject,
                onEdit: { [weak self] ticket in self?.presentEditor(existing: ticket, status: ticket.status) },
                onMove: { [weak self] id, destination in self?.onMoveTicket?(id, destination, nil) },
                onDelete: { [weak self] id in self?.onDeleteTicket?(id) },
                onOpenURL: { [weak self] url in self?.onOpenURL?(url) }
            )
        }
    }

    @objc private func changeProjectFilter() {
        selectedProjectID = projectFilter.selectedItem?.representedObject as? UUID
        renderColumns()
    }

    @objc private func openNewTicketSheet() {
        presentEditor(existing: nil, status: .todo)
    }

    func presentEditor(existing: KanbanTicket?, status: KanbanStatus) {
        guard view.window?.attachedSheet == nil else { return }
        let preferredProject = existing?.projectID ?? selectedProjectID ?? defaultCreateProjectID
        let sheet = KanbanTicketSheet(
            existing: existing,
            projects: projects,
            defaultStatus: status,
            defaultProjectID: preferredProject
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
            self?.onDeleteTicket?(id)
        }
        sheet.onOpenURL = { [weak self] url in
            self?.onOpenURL?(url)
        }
        presentAsSheet(sheet)
    }
}

private final class KanbanFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class KanbanColumnView: NSView {
    let status: KanbanStatus
    var onAdd: (() -> Void)?
    var onDropTicket: ((UUID, KanbanStatus, Int?) -> Void)?

    private let countLabel = WorkspaceTheme.label("0", size: 11, color: WorkspaceTheme.muted, weight: .medium)
    private let scroll = NSScrollView()
    private let documentView = KanbanFlippedView()
    private let cardsStack = NSStackView()
    private var isDropHighlighted = false { didSet { updateBorder() } }

    init(status: KanbanStatus, showAdd: Bool) {
        self.status = status
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        layer?.borderWidth = 1
        layer?.cornerRadius = 10
        updateBorder()

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let title = WorkspaceTheme.heading(status.title)
        title.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)

        countLabel.font = WorkspaceTheme.mono(11, weight: .medium)
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(countLabel)

        var headerConstraints: [NSLayoutConstraint] = [
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 6),
            countLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ]

        if showAdd {
            let addButton = WorkspaceButton(symbol: "plus", help: "New Ticket", symbolSize: 11)
            addButton.target = self
            addButton.action = #selector(addClicked)
            addButton.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(addButton)
            headerConstraints += [
                addButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -6),
                addButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                addButton.widthAnchor.constraint(equalToConstant: 24),
                addButton.heightAnchor.constraint(equalToConstant: 24),
                countLabel.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -6),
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
        documentView.addSubview(cardsStack)

        scroll.documentView = documentView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let clip = scroll.contentView
        NSLayoutConstraint.activate(headerConstraints + [
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentView.widthAnchor.constraint(equalTo: clip.widthAnchor),

            cardsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            cardsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8),
            cardsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 8),
            cardsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -10),
        ])

        registerForDraggedTypes([KanbanCardView.dragPasteboardType])
    }

    required init?(coder: NSCoder) { nil }

    func update(
        tickets: [KanbanTicket],
        showProject: Bool,
        onEdit: @escaping (KanbanTicket) -> Void,
        onMove: @escaping (UUID, KanbanStatus) -> Void,
        onDelete: @escaping (UUID) -> Void,
        onOpenURL: @escaping (URL) -> Void
    ) {
        countLabel.stringValue = "\(tickets.count)"
        for child in cardsStack.arrangedSubviews {
            cardsStack.removeArrangedSubview(child)
            child.removeFromSuperview()
        }
        for ticket in tickets {
            let card = KanbanCardView(ticket: ticket, showProject: showProject)
            card.onEdit = onEdit
            card.onMove = onMove
            card.onDelete = onDelete
            card.onOpenURL = onOpenURL
            cardsStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: cardsStack.widthAnchor).isActive = true
        }
    }

    private func updateBorder() {
        WorkspaceTheme.setBorder(self, color: isDropHighlighted ? WorkspaceTheme.spark : WorkspaceTheme.border)
    }

    @objc private func addClicked() { onAdd?() }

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
        let point = cardsStack.convert(sender.draggingLocation, from: nil)
        let flipped = cardsStack.isFlipped
        let index = cardsStack.arrangedSubviews.firstIndex { flipped ? point.y < $0.frame.midY : point.y > $0.frame.midY }
        onDropTicket?(id, status, index)
        return true
    }

    private func ticketID(from info: NSDraggingInfo) -> UUID? {
        guard let raw = info.draggingPasteboard.string(forType: KanbanCardView.dragPasteboardType) else { return nil }
        return UUID(uuidString: raw)
    }
}
