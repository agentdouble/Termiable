import AppKit

/// Takes the place of the project tree while CTO is open: the folders it may use, grouped by machine
/// with collapsible headers, then the CTO conversations opened inside sessions.
final class CTOSidebarView: NSView {
    struct Conversation: Equatable {
        let id: UUID
        let title: String
        let location: String
    }

    static let localMachineKey = "local"

    static func machineKey(for connectionID: UUID?) -> String {
        connectionID?.uuidString ?? localMachineKey
    }

    var onToggle: ((CTOScopeTarget) -> Void)?
    /// `nil` stands for this Mac.
    var onCreateBlankProject: ((UUID?) -> Void)?
    /// `nil` stands for this Mac.
    var onAddFolder: ((UUID?) -> Void)?
    var onForget: ((CTOScopeTarget) -> Void)?
    var onArchiveProject: ((UUID) -> Void)?
    var onRestoreProject: ((UUID) -> Void)?
    var onRemoveProject: ((UUID) -> Void)?
    var onOpenConversation: ((UUID) -> Void)?
    var onCollapsedMachinesChanged: ((Set<String>) -> Void)?

    private(set) var collapsedMachineKeys: Set<String> = []
    private(set) var isArchivedSectionExpanded = false
    private(set) var sectionHeaders: [UUID?: CTOMachineSectionHeader] = [:]
    private(set) var projectButtons: [CTOProjectButton] = []
    private(set) var archivedSectionHeader: CTOArchivedSectionHeader?
    private(set) var archivedProjectRows: [CTOArchivedProjectRow] = []
    private(set) var machineIcons: [NSImageView] = []
    private(set) var addButtons: [UUID?: WorkspaceButton] = [:]
    private(set) var conversationButtons: [SettingsNavigationButton] = []
    private let list = NSStackView()
    private let scroll = NSScrollView()
    private var sections: [CTOProjectSection]?
    private var archivedProjects: [CTOArchivedProject] = []
    private var sectionColors: [UUID?: NSColor] = [:]
    private var conversations: [Conversation] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("cto.sidebar")
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        list.setAccessibilityLabel("Projets de CTO")
        let document = ChatFlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 8),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -8),
            list.topAnchor.constraint(equalTo: document.topAnchor, constant: 8),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func isMachineCollapsed(_ connectionID: UUID?) -> Bool {
        collapsedMachineKeys.contains(Self.machineKey(for: connectionID))
    }

    func setCollapsedMachineKeys(_ keys: Set<String>) {
        guard collapsedMachineKeys != keys else { return }
        collapsedMachineKeys = keys
        if sections != nil {
            rebuild()
            syncRowsAndHeaders()
        }
    }

    func setMachineCollapsed(_ collapsed: Bool, connectionID: UUID?) {
        let key = Self.machineKey(for: connectionID)
        let changed = collapsed ? collapsedMachineKeys.insert(key).inserted : (collapsedMachineKeys.remove(key) != nil)
        guard changed else { return }
        if sections != nil {
            rebuild()
            syncRowsAndHeaders()
        }
        onCollapsedMachinesChanged?(collapsedMachineKeys)
    }

    func toggleMachineCollapsed(_ connectionID: UUID?) {
        guard let section = sections?.first(where: { $0.connectionID == connectionID }),
              !section.rows.isEmpty else { return }
        setMachineCollapsed(!isMachineCollapsed(connectionID), connectionID: connectionID)
    }

    func expandMachine(_ connectionID: UUID?) {
        setMachineCollapsed(false, connectionID: connectionID)
    }

    func removeCollapsedState(for connectionID: UUID) {
        let key = Self.machineKey(for: connectionID)
        guard collapsedMachineKeys.remove(key) != nil else { return }
        onCollapsedMachinesChanged?(collapsedMachineKeys)
    }

    func setArchivedSectionExpanded(_ expanded: Bool) {
        guard isArchivedSectionExpanded != expanded else { return }
        isArchivedSectionExpanded = expanded
        if sections != nil, !archivedProjects.isEmpty {
            rebuild()
            syncRowsAndHeaders()
        }
    }

    func toggleArchivedSection() {
        guard !archivedProjects.isEmpty else { return }
        setArchivedSectionExpanded(!isArchivedSectionExpanded)
    }

    func update(
        _ sections: [CTOProjectSection],
        archivedProjects: [CTOArchivedProject] = [],
        conversations: [Conversation],
        accent: (UUID?) -> NSColor
    ) {
        var nextColors: [UUID?: NSColor] = [:]
        for section in sections {
            nextColors[section.connectionID] = section.connectionID == nil || !section.isAvailable
                ? WorkspaceTheme.muted : accent(section.connectionID)
        }
        guard sections != self.sections
                || archivedProjects != self.archivedProjects
                || conversations != self.conversations
                || nextColors != sectionColors else { return }
        let previousLayout = self.sections.map { layout($0) }
        let nextLayout = layout(sections)
        let isSameList = previousLayout == nextLayout
            && archivedProjects == self.archivedProjects
            && conversations == self.conversations
            && nextColors == sectionColors
        self.sections = sections
        self.archivedProjects = archivedProjects
        self.sectionColors = nextColors
        self.conversations = conversations
        // Rows are reused while the visible list stays the same: the focused one keeps the keyboard.
        if !isSameList { rebuild() }
        syncRowsAndHeaders()
    }

    private func isEffectivelyCollapsed(_ section: CTOProjectSection) -> Bool {
        !section.rows.isEmpty && isMachineCollapsed(section.connectionID)
    }

    private func layout(_ sections: [CTOProjectSection]) -> [String] {
        sections.flatMap { section in
            let collapsed = isEffectivelyCollapsed(section)
            let rows = collapsed ? [] : section.rows.map { "\($0.target.directory)|\($0.isProject)" }
            return ["\(section.title)|\(section.connectionID?.uuidString ?? "")|\(section.isAvailable)|\(section.rows.isEmpty)|\(collapsed)"] + rows
        }
    }

    private func syncRowsAndHeaders() {
        let currentSections = sections ?? []
        let visibleRows = currentSections.flatMap { isEffectivelyCollapsed($0) ? [] : $0.rows }
        for (button, row) in zip(projectButtons, visibleRows) { button.show(row) }
        for section in currentSections {
            guard let header = sectionHeaders[section.connectionID] else { continue }
            header.update(
                isCollapsed: isEffectivelyCollapsed(section),
                rowCount: section.rows.count,
                enabledCount: section.rows.filter(\.isEnabled).count
            )
        }
    }

    private func rebuild() {
        let focusedMachineID: UUID?? = {
            guard let responder = window?.firstResponder as? CTOMachineToggleButton else { return nil }
            return sectionHeaders.first(where: { $0.value.toggleButton === responder })?.key
        }()

        let focusedArchivedHeader = window?.firstResponder === archivedSectionHeader

        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        sectionHeaders = [:]
        projectButtons = []
        archivedSectionHeader = nil
        archivedProjectRows = []
        machineIcons = []
        addButtons = [:]
        conversationButtons = []

        for section in sections ?? [] {
            let color = sectionColors[section.connectionID] ?? WorkspaceTheme.muted
            var add: WorkspaceButton?
            if section.isAvailable {
                let button = WorkspaceButton(symbol: "plus", help: section.connectionID == nil
                    ? "Créer un projet ou ajouter un dossier sur ce Mac" : "Créer un projet ou ajouter un dossier sur \(section.title)", symbolSize: 11.5)
                button.target = self
                button.action = #selector(openAddMenu(_:))
                addButtons[section.connectionID] = button
                add = button
            }
            let machine = MachinePresentation(name: section.title, isRemote: section.connectionID != nil, color: color)
            let header = CTOMachineSectionHeader(connectionID: section.connectionID, machine: machine, addButton: add)
            header.onToggle = { [weak self] in self?.toggleMachineCollapsed(section.connectionID) }
            sectionHeaders[section.connectionID] = header
            machineIcons.append(header.iconView)
            append(header)

            let collapsed = isEffectivelyCollapsed(section)
            header.update(
                isCollapsed: collapsed,
                rowCount: section.rows.count,
                enabledCount: section.rows.filter(\.isEnabled).count
            )

            if !collapsed {
                for row in section.rows {
                    let button = CTOProjectButton(target: row.target)
                    button.target = self
                    button.action = #selector(toggle(_:))
                    button.onForget = { [weak self] in self?.onForget?(row.target) }
                    button.onArchive = { [weak self] in self?.onArchiveProject?(row.target.id) }
                    button.onRemove = { [weak self] in self?.onRemoveProject?(row.target.id) }
                    button.show(row)
                    projectButtons.append(button)
                    append(button)
                }
            }

            if let last = list.arrangedSubviews.last {
                list.setCustomSpacing(collapsed || section.rows.isEmpty ? 4 : 12, after: last)
            }
        }

        if !archivedProjects.isEmpty {
            if let last = list.arrangedSubviews.last { list.setCustomSpacing(10, after: last) }
            let header = CTOArchivedSectionHeader(count: archivedProjects.count, isExpanded: isArchivedSectionExpanded)
            header.onPress = { [weak self] in self?.toggleArchivedSection() }
            archivedSectionHeader = header
            append(header)
            if isArchivedSectionExpanded {
                for project in archivedProjects {
                    let row = CTOArchivedProjectRow(project: project)
                    row.onRestore = { [weak self] in self?.onRestoreProject?(project.id) }
                    row.onRemove = { [weak self] in self?.onRemoveProject?(project.id) }
                    archivedProjectRows.append(row)
                    append(row)
                }
            }
            if let last = list.arrangedSubviews.last {
                list.setCustomSpacing(isArchivedSectionExpanded ? 12 : 4, after: last)
            }
        }

        if !conversations.isEmpty {
            if let last = list.arrangedSubviews.last { list.setCustomSpacing(12, after: last) }
            append(staticHeader("Autres conversations", color: WorkspaceTheme.muted))
            for (index, conversation) in conversations.enumerated() {
                let button = SettingsNavigationButton(title: conversation.title, symbol: "bubble.left")
                button.toolTip = conversation.location
                button.tag = index
                button.target = self
                button.action = #selector(openConversation(_:))
                conversationButtons.append(button)
                append(button)
            }
        }

        if let focusedMachineID, let header = sectionHeaders[focusedMachineID], header.toggleButton.isEnabled {
            window?.makeFirstResponder(header.toggleButton)
        } else if focusedArchivedHeader, let archivedSectionHeader {
            window?.makeFirstResponder(archivedSectionHeader)
        }
    }

    private func append(_ view: NSView) {
        list.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
    }

    private func staticHeader(_ title: String, color: NSColor) -> NSView {
        let header = NSView()
        let label = WorkspaceTheme.label(title, size: 11.5, color: color, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(label)
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: 26),
            label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        return header
    }

    func addMenu(for connectionID: UUID?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = NSApp.effectiveAppearance
        let create = menu.addItem(withTitle: "Nouveau projet vierge…", action: #selector(createBlankProjectFromMenu(_:)), keyEquivalent: "")
        create.target = self
        create.representedObject = connectionID as AnyObject?
        let existing = menu.addItem(withTitle: "Ajouter un dossier existant…", action: #selector(addExistingFolderFromMenu(_:)), keyEquivalent: "")
        existing.target = self
        existing.representedObject = connectionID as AnyObject?
        return menu
    }

    @objc private func toggle(_ sender: CTOProjectButton) { onToggle?(sender.scopeTarget) }
    @objc private func openAddMenu(_ sender: NSButton) {
        guard let entry = addButtons.first(where: { $0.value === sender }) else { return }
        let menu = addMenu(for: entry.key)
        let origin = NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : sender.bounds.minY - 4)
        menu.popUp(positioning: nil, at: origin, in: sender)
    }
    @objc private func createBlankProjectFromMenu(_ sender: NSMenuItem) {
        onCreateBlankProject?(sender.representedObject as? UUID)
    }
    @objc private func addExistingFolderFromMenu(_ sender: NSMenuItem) {
        onAddFolder?(sender.representedObject as? UUID)
    }
    @objc private func openConversation(_ sender: NSButton) {
        guard conversations.indices.contains(sender.tag) else { return }
        onOpenConversation?(conversations[sender.tag].id)
    }
}

/// Collapsible machine header in the CTO sidebar: disclosure chevron, machine icon, title,
/// an optional active-project count when folded, and the trailing `+` folder button.
final class CTOMachineSectionHeader: NSView {
    static let chevronCenter: CGFloat = 8

    let connectionID: UUID?
    let toggleButton: CTOMachineToggleButton
    let addButton: WorkspaceButton?
    var onToggle: (() -> Void)? {
        get { toggleButton.onPress }
        set { toggleButton.onPress = newValue }
    }

    var iconView: NSImageView { toggleButton.iconView }
    var chevronView: NSImageView { toggleButton.chevronView }
    var activeCountBadge: CTOActiveCountBadge { toggleButton.activeCountBadge }
    var isCollapsed: Bool { toggleButton.isCollapsed }
    var enabledCount: Int { toggleButton.enabledCount }

    init(connectionID: UUID?, machine: MachinePresentation, addButton: WorkspaceButton?) {
        self.connectionID = connectionID
        self.addButton = addButton
        self.toggleButton = CTOMachineToggleButton(
            machineKey: CTOSidebarView.machineKey(for: connectionID),
            machine: machine
        )
        super.init(frame: .zero)

        toggleButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toggleButton)
        var constraints = [
            heightAnchor.constraint(equalToConstant: 26),
            toggleButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            toggleButton.topAnchor.constraint(equalTo: topAnchor),
            toggleButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        if let addButton {
            addButton.translatesAutoresizingMaskIntoConstraints = false
            addSubview(addButton)
            constraints += [
                addButton.trailingAnchor.constraint(equalTo: trailingAnchor),
                addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
                toggleButton.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -2),
            ]
        } else {
            constraints.append(toggleButton.trailingAnchor.constraint(equalTo: trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { nil }

    func update(isCollapsed: Bool, rowCount: Int, enabledCount: Int) {
        toggleButton.update(isCollapsed: isCollapsed, rowCount: rowCount, enabledCount: enabledCount)
    }
}

/// Clickable disclosure header button for one machine group in the CTO sidebar.
final class CTOMachineToggleButton: NSButton {
    let machine: MachinePresentation
    let chevronView = NSImageView()
    let iconView = NSImageView()
    let titleLabel: NSTextField
    let activeCountBadge = CTOActiveCountBadge()
    var onPress: (() -> Void)?

    private(set) var isCollapsed = false
    private(set) var rowCount = 0
    private(set) var enabledCount = 0
    private var titleToTrailing: NSLayoutConstraint?
    private var titleToBadge: NSLayoutConstraint?
    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(machineKey: String, machine: MachinePresentation) {
        self.machine = machine
        self.titleLabel = WorkspaceTheme.label(machine.name, size: 11.5, color: machine.color, weight: .semibold)
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(handlePress)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cto.sidebar.machine.\(machineKey)")

        chevronView.symbolConfiguration = .init(pointSize: 8.5, weight: .semibold)
        chevronView.contentTintColor = WorkspaceTheme.muted
        chevronView.setAccessibilityElement(false)

        // On the axis of the checkboxes, with the machine name above the folder names.
        iconView.image = NSImage(systemSymbolName: machine.symbol, accessibilityDescription: nil)
        iconView.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        iconView.contentTintColor = machine.color
        iconView.setAccessibilityElement(false)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityElement(false)

        activeCountBadge.isHidden = true
        activeCountBadge.setAccessibilityElement(false)

        for child in [chevronView, iconView, titleLabel, activeCountBadge] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }

        let toTrailing = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4)
        let toBadge = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: activeCountBadge.leadingAnchor, constant: -4)
        titleToTrailing = toTrailing
        titleToBadge = toBadge

        NSLayoutConstraint.activate([
            chevronView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: CTOMachineSectionHeader.chevronCenter),
            iconView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: CTOProjectButton.checkboxCenter),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CTOProjectButton.titleOrigin),
            activeCountBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            toTrailing,
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(isCollapsed: Bool, rowCount: Int, enabledCount: Int) {
        self.isCollapsed = isCollapsed
        self.rowCount = rowCount
        self.enabledCount = enabledCount

        let isCollapsible = rowCount > 0
        isEnabled = isCollapsible
        if !isCollapsible { isHovered = false }

        chevronView.isHidden = !isCollapsible
        if isCollapsible {
            let symbolName = isCollapsed ? "chevron.right" : "chevron.down"
            chevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }

        let showsBadge = isCollapsible && isCollapsed && enabledCount > 0
        activeCountBadge.count = enabledCount
        activeCountBadge.isHidden = !showsBadge
        titleToTrailing?.isActive = !showsBadge
        titleToBadge?.isActive = showsBadge

        let countText = enabledCount == 1 ? "1 projet autorisé" : "\(enabledCount) projets autorisés"
        if !isCollapsible {
            toolTip = nil
            setAccessibilityLabel(machine.accessibilityLabel)
        } else if isCollapsed {
            toolTip = enabledCount > 0
                ? "Afficher les projets de \(machine.name) (\(countText))"
                : "Afficher les projets de \(machine.name)"
            setAccessibilityLabel(enabledCount > 0 ? "\(machine.accessibilityLabel), \(countText)" : machine.accessibilityLabel)
        } else {
            toolTip = "Masquer les projets de \(machine.name)"
            setAccessibilityLabel(machine.accessibilityLabel)
        }
        setAccessibilityExpanded(isCollapsible && !isCollapsed)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return nil }
        return frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { if isEnabled { isHovered = true } }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, isHovered || isHighlighted else { return }
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    @objc private func handlePress() { onPress?() }
}

/// Quiet capsule showing how many projects are enabled inside a folded machine group.
final class CTOActiveCountBadge: NSView {
    var count: Int = 0 {
        didSet {
            guard oldValue != count else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    private var textAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: WorkspaceTheme.accent,
        ]
    }

    override var intrinsicContentSize: NSSize {
        let text = String(count) as NSString
        let size = text.size(withAttributes: textAttributes)
        return NSSize(width: max(18, ceil(size.width) + 10), height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard count > 0 else { return }
        WorkspaceTheme.accent.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let text = String(count) as NSString
        let attributes = textAttributes
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: ((bounds.width - size.width) / 2).rounded(),
                              y: ((bounds.height - size.height) / 2).rounded()),
                  withAttributes: attributes)
    }
}

/// A folder and whether CTO may use it; the whole line switches it.
final class CTOProjectButton: NSButton {
    static let checkboxCenter: CGFloat = 24
    static let titleOrigin: CGFloat = 37
    private static let actionButtonSize: CGFloat = 22
    let scopeTarget: CTOScopeTarget
    let moreButton: WorkspaceButton
    var onForget: (() -> Void)?
    var onArchive: (() -> Void)?
    var onRemove: (() -> Void)?
    private(set) var isOn = false
    private(set) var isProject = true
    private var hover = false {
        didSet {
            moreButton.alphaValue = hover ? 1 : 0
            needsDisplay = true
        }
    }
    private var tracking: NSTrackingArea?

    init(target: CTOScopeTarget) {
        scopeTarget = target
        moreButton = WorkspaceButton(symbol: "ellipsis", help: "Options du projet", symbolSize: 11.5)
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryPushIn)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityRole(.checkBox)

        moreButton.target = self
        moreButton.action = #selector(openOptionsMenu)
        moreButton.alphaValue = 0
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(moreButton)
        NSLayoutConstraint.activate([
            moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            moreButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            moreButton.widthAnchor.constraint(equalToConstant: Self.actionButtonSize),
            moreButton.heightAnchor.constraint(equalToConstant: Self.actionButtonSize),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ row: CTOProjectSection.Row) {
        title = row.target.nameWithoutMachine
        toolTip = row.target.displaySubtitle
        isOn = row.isEnabled
        isProject = row.isProject
        moreButton.toolTip = row.isProject ? "Options du projet" : "Options du dossier"
        moreButton.setAccessibilityLabel(row.isProject ? "Options de \(title)" : "Options du dossier \(title)")
        setAccessibilityLabel(row.target.label)
        setAccessibilityValue(isOn ? 1 : 0)
        needsDisplay = true
    }

    func setHovered(_ hovered: Bool) {
        hover = hovered
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = NSApp.effectiveAppearance
        if isProject {
            menu.addItem(withTitle: "Archiver le projet", action: #selector(archiveProject), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Retirer le projet…", action: #selector(removeProject), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Retirer de la liste", action: #selector(forget), keyEquivalent: "").target = self
        }
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu()
    }

    @objc private func openOptionsMenu() {
        let menu = contextMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: moreButton.frame.minX, y: moreButton.frame.minY), in: self)
    }

    @objc private func archiveProject() { onArchive?() }
    @objc private func removeProject() { onRemove?() }
    @objc private func forget() { onForget?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        if hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let symbol = WorkspaceTheme.symbol(isOn ? "checkmark.square.fill" : "square", size: 13, color: WorkspaceTheme.muted)
        // Deux couleurs : la coche se découpe dans la case pleine.
        let checked = NSImage.SymbolConfiguration(paletteColors: [WorkspaceTheme.canvas, WorkspaceTheme.accent])
        if let image = isOn ? symbol?.withSymbolConfiguration(checked) : symbol {
            image.draw(in: NSRect(x: (Self.checkboxCenter - image.size.width / 2).rounded(), y: ((bounds.height - image.size.height) / 2).rounded(),
                                  width: image.size.width, height: image.size.height))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(13, weight: isOn ? .medium : .regular),
            .foregroundColor: isOn || hover ? WorkspaceTheme.text : WorkspaceTheme.muted, .paragraphStyle: paragraph,
        ]
        let size = (title as NSString).size(withAttributes: attributes)
        let trailingInset: CGFloat = hover ? (Self.actionButtonSize + 8) : 8
        (title as NSString).draw(in: NSRect(x: Self.titleOrigin, y: ((bounds.height - size.height) / 2).rounded(),
                                            width: max(0, bounds.width - Self.titleOrigin - trailingInset), height: size.height), withAttributes: attributes)
    }
}

/// Collapsible disclosure header for archived projects at the bottom of the CTO project list.
final class CTOArchivedSectionHeader: NSButton {
    let chevronView = NSImageView()
    let iconView = NSImageView()
    let titleLabel: NSTextField
    let count: Int
    let isExpanded: Bool
    var onPress: (() -> Void)?

    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(count: Int, isExpanded: Bool) {
        self.count = count
        self.isExpanded = isExpanded
        let labelText = "Archivés (\(count))"
        self.titleLabel = WorkspaceTheme.label(labelText, size: 11.5, color: WorkspaceTheme.muted, weight: .semibold)
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(handlePress)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cto.sidebar.archived")
        setAccessibilityLabel(labelText)
        setAccessibilityExpanded(isExpanded)
        toolTip = isExpanded ? "Masquer les projets archivés" : "Afficher les projets archivés"

        chevronView.image = NSImage(systemSymbolName: isExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        chevronView.symbolConfiguration = .init(pointSize: 8.5, weight: .semibold)
        chevronView.contentTintColor = WorkspaceTheme.muted
        chevronView.setAccessibilityElement(false)

        iconView.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
        iconView.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        iconView.contentTintColor = WorkspaceTheme.muted
        iconView.setAccessibilityElement(false)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityElement(false)

        for child in [chevronView, iconView, titleLabel] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            chevronView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: CTOMachineSectionHeader.chevronCenter),
            iconView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: CTOProjectButton.checkboxCenter),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CTOProjectButton.titleOrigin),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered || isHighlighted else { return }
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    @objc private func handlePress() { onPress?() }
}

/// One archived project row inside the CTO sidebar with one-click restore and remove actions.
final class CTOArchivedProjectRow: NSView {
    private static let actionButtonSize: CGFloat = 22
    let project: CTOArchivedProject
    let iconView = NSImageView()
    let titleLabel: NSTextField
    let restoreButton: WorkspaceButton
    let removeButton: WorkspaceButton
    var onRestore: (() -> Void)?
    var onRemove: (() -> Void)?

    private var isHovered = false {
        didSet {
            titleLabel.textColor = isHovered ? WorkspaceTheme.text : WorkspaceTheme.muted
            restoreButton.alphaValue = isHovered ? 1 : 0.72
            removeButton.alphaValue = isHovered ? 1 : 0.72
            needsDisplay = true
        }
    }
    private var tracking: NSTrackingArea?

    init(project: CTOArchivedProject) {
        self.project = project
        self.titleLabel = WorkspaceTheme.label(project.name, size: 12.5, color: WorkspaceTheme.muted, weight: .regular)
        self.restoreButton = WorkspaceButton(symbol: "arrow.uturn.backward", help: "Restaurer \(project.name)", symbolSize: 11)
        self.removeButton = WorkspaceButton(symbol: "trash", help: "Retirer \(project.name)…", symbolSize: 11)
        super.init(frame: .zero)
        toolTip = project.subtitle
        setAccessibilityIdentifier("cto.sidebar.archived.\(project.id.uuidString)")

        iconView.image = NSImage(
            systemSymbolName: project.connectionID == nil ? "archivebox" : "server.rack",
            accessibilityDescription: nil
        )
        iconView.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        iconView.contentTintColor = WorkspaceTheme.muted
        iconView.setAccessibilityElement(false)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        restoreButton.target = self
        restoreButton.action = #selector(restoreProject)
        restoreButton.alphaValue = 0.72
        restoreButton.setAccessibilityLabel("Restaurer \(project.name)")

        removeButton.target = self
        removeButton.action = #selector(removeProject)
        removeButton.alphaValue = 0.72
        removeButton.setAccessibilityLabel("Retirer \(project.name)")

        for child in [iconView, titleLabel, restoreButton, removeButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            iconView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: CTOProjectButton.checkboxCenter),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CTOProjectButton.titleOrigin),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: restoreButton.leadingAnchor, constant: -4),
            restoreButton.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -2),
            restoreButton.widthAnchor.constraint(equalToConstant: Self.actionButtonSize),
            restoreButton.heightAnchor.constraint(equalToConstant: Self.actionButtonSize),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            removeButton.widthAnchor.constraint(equalToConstant: Self.actionButtonSize),
            removeButton.heightAnchor.constraint(equalToConstant: Self.actionButtonSize),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = NSApp.effectiveAppearance
        menu.addItem(withTitle: "Restaurer le projet", action: #selector(restoreProject), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Retirer le projet…", action: #selector(removeProject), keyEquivalent: "").target = self
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered else { return }
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    @objc private func restoreProject() { onRestore?() }
    @objc private func removeProject() { onRemove?() }
}
