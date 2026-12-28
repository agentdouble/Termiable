import AppKit

/// Takes the place of the project tree while CTO is open: the folders it may use, machine by machine,
/// then the CTO conversations opened inside sessions.
final class CTOSidebarView: NSView {
    struct Conversation: Equatable {
        let id: UUID
        let title: String
        let location: String
    }

    var onToggle: ((CTOScopeTarget) -> Void)?
    /// `nil` stands for this Mac.
    var onAddFolder: ((UUID?) -> Void)?
    var onForget: ((CTOScopeTarget) -> Void)?
    var onOpenConversation: ((UUID) -> Void)?

    private(set) var projectButtons: [CTOProjectButton] = []
    private(set) var machineIcons: [NSImageView] = []
    private(set) var addButtons: [UUID?: WorkspaceButton] = [:]
    private(set) var conversationButtons: [SettingsNavigationButton] = []
    private let list = NSStackView()
    private let scroll = NSScrollView()
    private var sections: [CTOProjectSection]?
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

    func update(_ sections: [CTOProjectSection], conversations: [Conversation], accent: (UUID?) -> NSColor) {
        guard sections != self.sections || conversations != self.conversations else { return }
        let isSameList = self.sections.map(Self.layout) == Self.layout(sections) && conversations == self.conversations
        self.sections = sections
        self.conversations = conversations
        // Rows are reused while the list stays the same: the focused one keeps the keyboard.
        if !isSameList { rebuild(accent: accent) }
        for (button, row) in zip(projectButtons, sections.flatMap(\.rows)) { button.show(row) }
    }

    private static func layout(_ sections: [CTOProjectSection]) -> [String] {
        sections.flatMap { section in
            ["\(section.title)|\(section.connectionID?.uuidString ?? "")|\(section.isAvailable)"]
                + section.rows.map { "\($0.target.directory)|\($0.isProject)" }
        }
    }

    private func rebuild(accent: (UUID?) -> NSColor) {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        projectButtons = []
        machineIcons = []
        addButtons = [:]
        conversationButtons = []
        for section in sections ?? [] {
            let color = section.connectionID == nil || !section.isAvailable ? WorkspaceTheme.muted : accent(section.connectionID)
            var add: WorkspaceButton?
            if section.isAvailable {
                let button = WorkspaceButton(symbol: "plus", help: section.connectionID == nil
                    ? "Ajouter un dossier de ce Mac" : "Ajouter un dossier de \(section.title)", symbolSize: 11.5)
                button.target = self
                button.action = #selector(addFolder(_:))
                addButtons[section.connectionID] = button
                add = button
            }
            append(header(section.title, color: color, action: add,
                          machine: .init(name: section.title, isRemote: section.connectionID != nil, color: color)))
            for row in section.rows {
                let button = CTOProjectButton(target: row.target)
                button.target = self
                button.action = #selector(toggle(_:))
                button.onForget = { [weak self] in self?.onForget?(row.target) }
                projectButtons.append(button)
                append(button)
            }
            if let last = list.arrangedSubviews.last { list.setCustomSpacing(12, after: last) }
        }
        guard !conversations.isEmpty else { return }
        append(header("Autres conversations", color: WorkspaceTheme.muted, action: nil))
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

    private func append(_ view: NSView) {
        list.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
    }

    private func header(_ title: String, color: NSColor, action: NSButton?,
                        machine: MachinePresentation? = nil) -> NSView {
        let header = NSView()
        if let machine {
            // On the axis of the checkboxes, with the name above the folder names.
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: machine.symbol, accessibilityDescription: nil)
            icon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
            icon.contentTintColor = color
            icon.setAccessibilityElement(false)
            icon.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(icon)
            NSLayoutConstraint.activate([
                icon.centerXAnchor.constraint(equalTo: header.leadingAnchor, constant: CTOProjectButton.checkboxCenter),
                icon.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            ])
            machineIcons.append(icon)
        }
        let label = WorkspaceTheme.label(title, size: 11.5, color: color, weight: .semibold)
        if let machine { label.setAccessibilityLabel(machine.accessibilityLabel) }
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [label, action].compactMap({ $0 }) as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(child)
            child.centerYAnchor.constraint(equalTo: header.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: 26),
            label.leadingAnchor.constraint(equalTo: header.leadingAnchor,
                                           constant: machine == nil ? 8 : CTOProjectButton.titleOrigin),
            label.trailingAnchor.constraint(lessThanOrEqualTo: action?.leadingAnchor ?? header.trailingAnchor, constant: -4),
        ])
        action?.trailingAnchor.constraint(equalTo: header.trailingAnchor).isActive = true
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

/// A folder and whether CTO may use it; the whole line switches it.
final class CTOProjectButton: NSButton {
    static let checkboxCenter: CGFloat = 15
    static let titleOrigin: CGFloat = 30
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
