import AppKit

/// One line of the project tree: a title, a quiet trailing state, and actions revealed on hover.
final class SidebarRow: NSTableCellView {
    enum Kind { case machine, space, project, session }

    private static let gap: CGFloat = 4

    var onNew: (() -> Void)?
    var onMore: (() -> Void)?
    var onToggleCTO: (() -> Void)?
    var ctoMembership: CTOScopeMembership? {
        get { ctoControl?.membership }
        set {
            guard newValue != ctoMembership else { return }
            let control = ctoControl ?? addCTOControl()
            control.membership = newValue
            updateTrailingLayout()
        }
    }
    private(set) var ctoControl: SidebarCTOControl?
    let signView = ActivitySignView()
    let countLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted)
    private let isolationIndicator = NSImageView()
    private let accessories: NSStackView
    private var titleTrailing: NSLayoutConstraint?
    private var accessoriesTrailing: NSLayoutConstraint?
    private var ctoTrailing: NSLayoutConstraint?
    private static let readableTitleWidth: CGFloat = 60
    private let hoveredActionsInset: CGFloat
    private var isHovered = false
    private var hoverActions: [WorkspaceButton] = []
    private var hoverTracking: NSTrackingArea?

    init(kind: Kind, title: String, addLabel: String? = nil, moreLabel: String) {
        let actionCount = addLabel == nil ? 1 : 2
        hoveredActionsInset = SidebarLayout.gutter + CGFloat(actionCount) * SidebarLayout.buttonSize + CGFloat(actionCount - 1) * 2
        accessories = NSStackView(views: [isolationIndicator, countLabel, signView])
        super.init(frame: .zero)

        let isHeading = kind == .space || kind == .machine
        let label = WorkspaceTheme.label(title, size: isHeading ? 11.5 : 12.5,
                                         color: isHeading ? WorkspaceTheme.muted : WorkspaceTheme.text,
                                         weight: kind == .session ? .regular : .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = label

        accessories.spacing = Self.gap
        accessories.detachesHiddenViews = true
        isolationIndicator.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Copie isolée")
        isolationIndicator.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        isolationIndicator.contentTintColor = WorkspaceTheme.muted
        isolationIndicator.isHidden = true
        countLabel.isHidden = true

        let more = WorkspaceButton(symbol: "ellipsis", help: moreLabel)
        more.action = #selector(performMore)
        hoverActions.append(more)
        if let addLabel {
            let add = WorkspaceButton(symbol: "plus", help: addLabel)
            add.action = #selector(performAdd)
            hoverActions.append(add)
        }
        for child in [label, accessories] + hoverActions as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        // The options stay on the outer edge so they never move between a project and its sessions.
        var trailing = trailingAnchor
        var offset = -SidebarLayout.gutter
        for action in hoverActions {
            action.target = self
            action.alphaValue = 0
            NSLayoutConstraint.activate([
                action.trailingAnchor.constraint(equalTo: trailing, constant: offset),
                action.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
                action.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            ])
            trailing = action.leadingAnchor
            offset = -2
        }
        let titleTrailing = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter)
        let accessoriesTrailing = accessories.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter)
        self.titleTrailing = titleTrailing
        self.accessoriesTrailing = accessoriesTrailing
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor), titleTrailing, accessoriesTrailing,
            isolationIndicator.widthAnchor.constraint(equalToConstant: ActivitySignView.size),
            isolationIndicator.heightAnchor.constraint(equalToConstant: ActivitySignView.size),
            signView.widthAnchor.constraint(equalToConstant: ActivitySignView.size),
            signView.heightAnchor.constraint(equalToConstant: ActivitySignView.size),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// Created with the first CTO only. It keeps one place, hovered or not, so a click never misses it.
    /// In a row too narrow for the title and three buttons it only marks the project at rest; the menu offers the action.
    private func addCTOControl() -> SidebarCTOControl {
        let control = SidebarCTOControl()
        control.isRowHovered = isHovered
        control.onToggle = { [weak self] in self?.onToggleCTO?() }
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(control)
        let trailing = control.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(hoveredActionsInset + 2))
        ctoTrailing = trailing
        NSLayoutConstraint.activate([
            trailing,
            control.centerYAnchor.constraint(equalTo: centerYAnchor),
            control.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            control.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
        ])
        ctoControl = control
        return control
    }

    /// The state is wordless on screen; its words live in the tooltip and the accessibility label.
    func setSession(_ record: SessionRecord, status: SessionPresentation?) {
        let title = record.displayTitle
        textField?.stringValue = title
        signView.sign = status?.sign ?? .none
        isolationIndicator.isHidden = record.workspace == nil
        let agents = record.agentKinds.isEmpty ? nil : record.agentKinds.map(\.title).joined(separator: " · ")
        toolTip = [title, agents, status?.label, record.workspace == nil ? nil : "Copie isolée",
                   record.workspace?.branch, record.workspace?.path].compactMap { $0 }.joined(separator: "\n")
        textField?.setAccessibilityLabel([title, agents, status?.label].compactMap { $0 }.joined(separator: ", "))
        updateTrailingLayout()
    }

    /// What a folded container still tells: someone waits, or how many sessions it holds.
    func setSummary(sign: ActivitySign, count: Int?, description: String?) {
        signView.sign = sign
        countLabel.stringValue = count.map(String.init) ?? ""
        countLabel.isHidden = count == nil
        if let title = textField?.stringValue {
            textField?.setAccessibilityLabel([title, description].compactMap { $0 }.joined(separator: ", "))
        }
        updateTrailingLayout()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changesWidth = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changesWidth, ctoControl != nil { updateTrailingLayout() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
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
        isHovered = hovered
        for action in hoverActions { action.alphaValue = hovered ? 1 : 0 }
        ctoControl?.isRowHovered = hovered
        updateTrailingLayout()
    }

    private func updateTrailingLayout() {
        let widths = [isolationIndicator.isHidden ? 0 : ActivitySignView.size,
                      countLabel.isHidden ? 0 : ceil(countLabel.intrinsicContentSize.width),
                      signView.isHidden ? 0 : ActivitySignView.size].filter { $0 > 0 }
        accessories.isHidden = widths.isEmpty
        let actionsInset = hoveredActionsInset + (ctoMembership == nil ? 0 : SidebarLayout.buttonSize + 2)
        let isMarked = ctoControl?.isMarked == true
        let isNarrow = ctoMembership != nil && bounds.width > 0
            && bounds.width - actionsInset - SidebarLayout.titleGap < Self.readableTitleWidth
        ctoControl?.givesWayToActions = isNarrow && (isHovered || !isMarked)
        let markInset = SidebarLayout.gutter - SidebarLayout.symbolInset
        ctoTrailing?.constant = -(isNarrow ? markInset : hoveredActionsInset + 2)
        let edge: CGFloat
        if isHovered { edge = isNarrow ? hoveredActionsInset : actionsInset }
        else if isNarrow, isMarked { edge = markInset + SidebarLayout.buttonSize + 2 }
        else { edge = SidebarLayout.gutter }
        let accessoryEdge = isHovered ? edge + Self.gap : edge
        accessoriesTrailing?.constant = -accessoryEdge
        if widths.isEmpty {
            titleTrailing?.constant = -(isHovered ? edge + SidebarLayout.titleGap : edge)
        } else {
            let content = widths.reduce(0, +) + CGFloat(widths.count - 1) * Self.gap
            titleTrailing?.constant = -(accessoryEdge + content + SidebarLayout.titleGap)
        }
        if !isHovered, !isNarrow, isMarked, let titleTrailing {
            titleTrailing.constant = min(titleTrailing.constant, -(actionsInset + SidebarLayout.titleGap))
        }
    }

    @objc private func performAdd() { onNew?() }
    @objc private func performMore() { onMore?() }
}

final class WorkspaceSelectionRow: NSTableRowView {
    var indicatorColor: NSColor = WorkspaceTheme.spark {
        didSet { needsDisplay = true }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let visibleWidth = min(bounds.width, enclosingScrollView?.contentSize.width ?? bounds.width)
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: visibleWidth, height: bounds.height)
            .insetBy(dx: 6, dy: 1)
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        // Crisp vertical indicator in the active machine's accent color.
        indicatorColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.midY - 7, width: 2.5, height: 14),
                     xRadius: 1, yRadius: 1).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}
