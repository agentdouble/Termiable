import AppKit

final class ProjectSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let outline = NSOutlineView()
    private let add = WorkspaceButton(symbol: "plus", help: "Add Project or Space", emphasized: true)
    private let settings = WorkspaceButton(symbol: "gearshape", help: "Settings")
    private let agents = WorkspaceButton(symbol: "square.grid.2x2", help: "Agents")
    private var selectionBeforeTab: AnyObject?
    private var document = WorkspaceDocument()
    private var rootItems: [AnyObject] = []
    private var projectsBySpace: [UUID: [WorkspaceProject]] = [:]
    private var isUpdating = false

    var onAddProject: ((WorkspaceSpace?) -> Void)?
    var onNewSpace: (() -> Void)?
    var onMoveProject: ((WorkspaceProject, WorkspaceSpace?) -> Void)?
    var onSettings: (() -> Void)?
    var onAgents: (() -> Void)?
    var onNewSession: ((WorkspaceProject) -> Void)?
    var onDeleteSession: ((SessionRecord) -> Void)?
    var onSelection: ((Any?) -> Void)?
    var presentation: ((SessionRecord) -> SessionPresentation?)?
    var sessionActionLabel: ((SessionRecord) -> String?)?
    var onSessionAction: ((SessionRecord) -> Void)?

    var selection: Any? {
        let row = outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) : nil
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.sidebar)

        let title = WorkspaceTheme.label("PROJECTS", size: 11, color: WorkspaceTheme.muted, weight: .semibold)
        add.target = self
        add.action = #selector(showAddMenu)
        settings.target = self
        settings.action = #selector(showSettings)
        agents.target = self
        agents.action = #selector(showAgents)
        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("project"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.style = .plain
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.rowHeight = 29
        outline.indentationPerLevel = 15
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Spaces, Projects and Sessions")
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        outline.menu = contextMenu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        for child in [title, add, scroll, divider, settings, agents] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 15),
            title.topAnchor.constraint(equalTo: view.topAnchor, constant: 15),
            title.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor, constant: -8),
            add.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            add.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -13),
            add.widthAnchor.constraint(equalToConstant: 24),
            add.heightAnchor.constraint(equalToConstant: 24),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -4),
            divider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            divider.bottomAnchor.constraint(equalTo: settings.topAnchor, constant: -7),
            settings.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            settings.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -7),
            settings.widthAnchor.constraint(equalToConstant: 30),
            settings.heightAnchor.constraint(equalToConstant: 28),
            agents.leadingAnchor.constraint(equalTo: settings.trailingAnchor, constant: 4),
            agents.widthAnchor.constraint(equalToConstant: 30),
            agents.heightAnchor.constraint(equalToConstant: 28),
            agents.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
        ])
    }

    func update(_ document: WorkspaceDocument, selecting item: AnyObject? = nil,
                expanding project: WorkspaceProject? = nil) {
        _ = view
        isUpdating = true
        defer { isUpdating = false }
        let firstLoad = rootItems.isEmpty
        let expandedSpaces = firstLoad ? document.spaces : self.document.spaces.filter { outline.isItemExpanded($0) }
        let expandedProjects = firstLoad ? document.projects : self.document.projects.filter { outline.isItemExpanded($0) }
        self.document = document
        rootItems = document.spaces.map { $0 as AnyObject }
        projectsBySpace.removeAll(keepingCapacity: true)
        let spaceIDs = Set(document.spaces.map(\.id))
        for project in document.projects {
            if let spaceID = project.spaceID, spaceIDs.contains(spaceID) {
                projectsBySpace[spaceID, default: []].append(project)
            } else {
                rootItems.append(project)
            }
        }
        outline.reloadData()
        for space in expandedSpaces { outline.expandItem(space) }
        for project in expandedProjects { outline.expandItem(project) }
        selectRow(for: item, expanding: project)
    }

    func select(_ item: AnyObject, expanding project: WorkspaceProject) {
        isUpdating = true
        defer { isUpdating = false }
        selectRow(for: item, expanding: project)
    }

    private func selectRow(for item: AnyObject?, expanding project: WorkspaceProject?) {
        if let space = document.space(withID: (project ?? (item as? WorkspaceProject))?.spaceID) {
            outline.expandItem(space)
        }
        if let project { outline.expandItem(project) }
        guard let item else { return }
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    func selectTab(_ tab: WorkspaceTab) {
        if let selection { selectionBeforeTab = selection as AnyObject }
        settings.emphasized = tab == .settings
        agents.emphasized = tab == .agents
        isUpdating = true
        defer { isUpdating = false }
        outline.deselectAll(nil)
    }

    func leaveTab(restoreSelection: Bool) {
        settings.emphasized = false
        agents.emphasized = false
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
        cell?.setStatus(presentation?(record))
    }

    @objc private func showAddMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Add Project", action: #selector(addProject), keyEquivalent: "").target = self
        menu.addItem(withTitle: "New Space", action: #selector(newSpace), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: add.bounds.minY - 4), in: add)
    }

    @objc private func addProject() { onAddProject?(nil) }
    @objc private func newSpace() { onNewSpace?() }
    @objc private func showSettings() { onSettings?() }
    @objc private func showAgents() { onAgents?() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0 else { return }
        switch outline.item(atRow: row) {
        case let record as SessionRecord:
            guard let label = sessionActionLabel?(record) else { return }
            let item = menu.addItem(withTitle: label, action: #selector(performSessionAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = record
        case let project as WorkspaceProject where !document.spaces.isEmpty:
            let destinations = NSMenu()
            addDestination(nil, project: project, to: destinations)
            for space in document.spaces { addDestination(space, project: project, to: destinations) }
            let item = NSMenuItem(title: "Move to Space", action: nil, keyEquivalent: "")
            item.submenu = destinations
            menu.addItem(item)
        default:
            break
        }
    }

    private struct MoveDestination {
        let project: WorkspaceProject
        let space: WorkspaceSpace?
    }

    private func addDestination(_ space: WorkspaceSpace?, project: WorkspaceProject, to menu: NSMenu) {
        let item = menu.addItem(withTitle: space?.name ?? "No Space", action: #selector(moveProject(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = MoveDestination(project: project, space: space)
        item.state = document.space(withID: project.spaceID)?.id == space?.id ? .on : .off
    }

    @objc private func moveProject(_ sender: NSMenuItem) {
        guard let destination = sender.representedObject as? MoveDestination else { return }
        onMoveProject?(destination.project, destination.space)
    }

    @objc private func performSessionAction(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? SessionRecord { onSessionAction?(record) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let space = item as? WorkspaceSpace { return projectsBySpace[space.id]?.count ?? 0 }
        if let project = item as? WorkspaceProject { return project.sessions.count }
        return item == nil ? rootItems.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let space = item as? WorkspaceSpace, let projects = projectsBySpace[space.id] { return projects[index] }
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
        WorkspaceSelectionRow()
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let space = item as? WorkspaceSpace {
            let row = SidebarRow(title: space.name, symbol: "square.stack", addLabel: "Add Project in \(space.name)")
            row.onNew = { [weak self, weak space] in
                if let space { self?.onAddProject?(space) }
            }
            return row
        }
        if let project = item as? WorkspaceProject {
            let row = SidebarRow(title: project.name, symbol: "folder", addLabel: "New Session in \(project.name)")
            row.toolTip = project.path
            row.onNew = { [weak self, weak project] in
                if let project { self?.onNewSession?(project) }
            }
            return row
        }
        if let session = item as? SessionRecord {
            let row = SidebarRow(title: session.displayTitle)
            row.setStatus(presentation?(session))
            row.onDelete = { [weak self, weak session] in
                if let session { self?.onDeleteSession?(session) }
            }
            return row
        }
        return nil
    }
}

private final class SidebarRow: NSTableCellView {
    var onNew: (() -> Void)?
    var onDelete: (() -> Void)?
    private let indicator = NSImageView()
    private let spinner = NSProgressIndicator()
    private var controlsWidth: NSLayoutConstraint?

    init(title: String, symbol: String? = nil, addLabel: String? = nil) {
        super.init(frame: .zero)
        let label = WorkspaceTheme.label(title, size: 12, weight: symbol != nil ? .semibold : .regular)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = label

        let trailing: NSView
        if let addLabel {
            let button = WorkspaceButton(symbol: "plus", help: addLabel)
            button.target = self
            button.action = #selector(performAdd)
            trailing = button
        } else {
            let slot = NSView()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isDisplayedWhenStopped = false
            spinner.isHidden = true
            for child in [indicator, spinner] as [NSView] {
                child.translatesAutoresizingMaskIntoConstraints = false
                slot.addSubview(child)
                NSLayoutConstraint.activate([
                    child.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
                    child.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
                    child.widthAnchor.constraint(equalToConstant: 14),
                    child.heightAnchor.constraint(equalToConstant: 14),
                ])
            }
            let delete = NSButton(image: NSImage(systemSymbolName: "trash", accessibilityDescription: nil) ?? NSImage(),
                                  target: self, action: #selector(deleteSession))
            delete.isBordered = false
            delete.contentTintColor = WorkspaceTheme.muted
            delete.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            delete.setAccessibilityLabel("Delete Session")
            delete.toolTip = "Delete Session"
            let controls = NSView()
            for child in [slot, delete] {
                child.translatesAutoresizingMaskIntoConstraints = false
                controls.addSubview(child)
            }
            NSLayoutConstraint.activate([
                controls.heightAnchor.constraint(equalToConstant: 22),
                slot.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
                slot.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
                slot.widthAnchor.constraint(equalToConstant: 14),
                slot.heightAnchor.constraint(equalToConstant: 14),
                delete.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
                delete.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
                delete.widthAnchor.constraint(equalToConstant: 20),
                delete.heightAnchor.constraint(equalToConstant: 22),
            ])
            trailing = controls
        }

        for child in [label, trailing] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        if let symbol {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            icon.symbolConfiguration = .init(pointSize: 14, weight: .medium)
            icon.contentTintColor = WorkspaceTheme.accent
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 17),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            ])
        } else {
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14).isActive = true
        }
        let width = trailing.widthAnchor.constraint(equalToConstant: 20)
        if addLabel == nil { controlsWidth = width }
        NSLayoutConstraint.activate([
            width,
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -6),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: addLabel == nil ? -25 : -26),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setStatus(_ status: SessionPresentation?) {
        controlsWidth?.constant = status == nil ? 20 : 38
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
        toolTip = [textField?.stringValue, status?.label].compactMap { $0 }.joined(separator: " · ")
    }

    @objc private func performAdd() { onNew?() }
    @objc private func deleteSession() { onDelete?() }
}

private final class WorkspaceSelectionRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let visibleWidth = min(bounds.width, enclosingScrollView?.contentSize.width ?? bounds.width)
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: visibleWidth, height: bounds.height)
            .insetBy(dx: 5, dy: 1)
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
        WorkspaceTheme.accent.setFill()
        NSBezierPath(rect: NSRect(x: rect.minX, y: rect.minY + 4, width: 2, height: rect.height - 8)).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}
