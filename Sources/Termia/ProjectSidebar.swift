import AppKit

final class ProjectSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let outline = NSOutlineView()
    private let add = WorkspaceButton("+", compact: true, emphasized: true)
    private var projects: [WorkspaceProject] = []

    var onAddProject: (() -> Void)?
    var onNewSession: ((WorkspaceProject) -> Void)?
    var onSelection: ((Any?) -> Void)?
    var presentation: ((SessionRecord) -> SessionPresentation)?

    var selection: Any? {
        let row = outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) : nil
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.sidebar)

        let title = WorkspaceTheme.label("PROJECTS", size: 11, color: WorkspaceTheme.muted, weight: .semibold)
        add.setAccessibilityLabel("Add Project")
        add.toolTip = "Add Project"
        add.target = self
        add.action = #selector(addProject)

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
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Projects and Sessions")

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        for child in [title, add, scroll] as [NSView] {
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
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
        ])
    }

    func update(_ projects: [WorkspaceProject], selecting item: AnyObject? = nil,
                expanding project: WorkspaceProject? = nil) {
        _ = view
        let expanded = self.projects.filter { outline.isItemExpanded($0) }
        let firstLoad = self.projects.isEmpty
        self.projects = projects
        outline.reloadData()
        for entry in firstLoad ? projects : expanded { outline.expandItem(entry) }
        if let project { outline.expandItem(project) }
        if let item {
            let row = outline.row(forItem: item)
            if row >= 0 {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
        }
    }

    func refresh(_ record: SessionRecord) {
        let row = outline.row(forItem: record)
        guard row >= 0 else { return }
        let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRow
        cell?.setStatus(presentation?(record))
    }

    @objc private func addProject() { onAddProject?() }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? WorkspaceProject)?.sessions.count ?? (item == nil ? projects.count : 0)
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let project = item as? WorkspaceProject { return project.sessions[index] }
        return projects[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let project = item as? WorkspaceProject else { return false }
        return !project.sessions.isEmpty
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { onSelection?(selection) }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        WorkspaceSelectionRow()
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let project = item as? WorkspaceProject {
            let row = SidebarRow(title: project.name, symbol: "folder", project: true)
            row.toolTip = project.path
            row.onNew = { [weak self, weak project] in
                if let project { self?.onNewSession?(project) }
            }
            return row
        }
        if let session = item as? SessionRecord {
            let row = SidebarRow(title: session.title, symbol: "terminal", project: false)
            row.setStatus(presentation?(session))
            return row
        }
        return nil
    }
}

private final class SidebarRow: NSTableCellView {
    var onNew: (() -> Void)?
    private let indicator = NSImageView()

    init(title: String, symbol: String, project: Bool) {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: project ? 14 : 11, weight: .medium)
        icon.contentTintColor = project ? WorkspaceTheme.accent : WorkspaceTheme.muted
        let label = WorkspaceTheme.label(title, size: 12, weight: project ? .semibold : .regular)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = label

        let trailing: NSView
        if project {
            let button = WorkspaceButton("+", compact: true)
            button.toolTip = "New Session in \(title)"
            button.setAccessibilityLabel("New Session in \(title)")
            button.target = self
            button.action = #selector(createSession)
            trailing = button
        } else {
            trailing = indicator
        }

        for child in [icon, label, trailing] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 17),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -6),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: project ? -26 : -41),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.widthAnchor.constraint(equalToConstant: project ? 20 : 14),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setStatus(_ status: SessionPresentation?) {
        indicator.image = status.flatMap {
            NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.label)
        }
        indicator.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        indicator.contentTintColor = status?.color
        toolTip = [textField?.stringValue, status?.label].compactMap { $0 }.joined(separator: " · ")
    }

    @objc private func createSession() { onNew?() }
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
