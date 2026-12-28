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
    var onAddFolder: ((UUID?) -> Void)?
    var onForget: ((CTOScopeTarget) -> Void)?
    var onOpenConversation: ((UUID) -> Void)?
    var onCollapsedMachinesChanged: ((Set<String>) -> Void)?

    private(set) var collapsedMachineKeys: Set<String> = []
    private(set) var sectionHeaders: [UUID?: CTOMachineSectionHeader] = [:]
    private(set) var projectButtons: [CTOProjectButton] = []
    private(set) var machineIcons: [NSImageView] = []
    private(set) var addButtons: [UUID?: WorkspaceButton] = [:]
    private(set) var conversationButtons: [SettingsNavigationButton] = []
    private let list = NSStackView()
    private let scroll = NSScrollView()
    private var sections: [CTOProjectSection]?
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

    func update(_ sections: [CTOProjectSection], conversations: [Conversation], accent: (UUID?) -> NSColor) {
        var nextColors: [UUID?: NSColor] = [:]
        for section in sections {
            nextColors[section.connectionID] = section.connectionID == nil || !section.isAvailable
                ? WorkspaceTheme.muted : accent(section.connectionID)
        }
        guard sections != self.sections || conversations != self.conversations || nextColors != sectionColors else { return }
        let previousLayout = self.sections.map { layout($0) }
        let nextLayout = layout(sections)
        let isSameList = previousLayout == nextLayout && conversations == self.conversations && nextColors == sectionColors
        self.sections = sections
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

        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        sectionHeaders = [:]
        projectButtons = []
        machineIcons = []
        addButtons = [:]
        conversationButtons = []

        for section in sections ?? [] {
            let color = sectionColors[section.connectionID] ?? WorkspaceTheme.muted
            var add: WorkspaceButton?
            if section.isAvailable {
                let button = WorkspaceButton(symbol: "plus", help: section.connectionID == nil
                    ? "Ajouter un dossier de ce Mac" : "Ajouter un dossier de \(section.title)", symbolSize: 11.5)
                button.target = self
                button.action = #selector(addFolder(_:))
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
                    button.show(row)
                    projectButtons.append(button)
                    append(button)
                }
            }

            if let last = list.arrangedSubviews.last {
                list.setCustomSpacing(collapsed || section.rows.isEmpty ? 4 : 12, after: last)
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

    @objc private func toggle(_ sender: CTOProjectButton) { onToggle?(sender.scopeTarget) }
    @objc private func addFolder(_ sender: NSButton) {
        guard let entry = addButtons.first(where: { $0.value === sender }) else { return }
        onAddFolder?(entry.key)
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
    let scopeTarget: CTOScopeTarget
    var onForget: (() -> Void)?
    private(set) var isOn = false
    private var isProject = true
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(target: CTOScopeTarget) {
        scopeTarget = target
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryPushIn)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityRole(.checkBox)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ row: CTOProjectSection.Row) {
        title = row.target.nameWithoutMachine
        toolTip = row.target.displaySubtitle
        isOn = row.isEnabled
        isProject = row.isProject
        setAccessibilityLabel(row.target.label)
        setAccessibilityValue(isOn ? 1 : 0)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isProject else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Retirer de la liste", action: #selector(forget), keyEquivalent: "").target = self
        return menu
    }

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
        (title as NSString).draw(in: NSRect(x: Self.titleOrigin, y: ((bounds.height - size.height) / 2).rounded(),
                                            width: max(0, bounds.width - Self.titleOrigin - 8), height: size.height), withAttributes: attributes)
    }
}
