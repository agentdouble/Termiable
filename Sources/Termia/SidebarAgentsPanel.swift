import AppKit
import TerminalCore

enum SidebarAgentState: Equatable {
    case approval, blocked, error, done, working, idle

    init(programState: TerminalProgramStatus.State, needsApproval: Bool = false) {
        if needsApproval {
            self = .approval
            return
        }
        switch programState {
        case .blocked: self = .blocked
        case .error: self = .error
        case .done: self = .done
        case .working: self = .working
        case .idle: self = .idle
        }
    }

    var sign: ActivitySign {
        switch self {
        case .approval, .blocked, .error, .done: return .waiting
        case .working: return .working
        case .idle: return .none
        }
    }

    /// Agents that need the user come first, then the ones at work, then the idle ones.
    var sortPriority: Int {
        switch self {
        case .approval: return 0
        case .blocked: return 1
        case .error: return 2
        case .done: return 3
        case .working: return 4
        case .idle: return 5
        }
    }

    /// Spoken and shown in the tooltip only; the row itself carries a wordless sign.
    var statusLabel: String {
        switch self {
        case .approval: return "Action à valider"
        case .blocked: return "Attend une réponse"
        case .error: return "Erreur"
        case .done: return "Réponse terminée"
        case .working: return "Au travail"
        case .idle: return "Inactif"
        }
    }
}

struct SidebarAgentItem: Equatable {
    let id: UUID
    let sessionID: UUID
    let agent: SessionAgent
    let title: String
    let subtitle: String?
    let machineName: String?
    let connectionID: UUID?
    let state: SidebarAgentState
    let stateChangedAt: Date
    let isSelected: Bool
}

/// Flat list of the running agents, waiting ones first, under a header that folds it.
final class SidebarAgentsPanel: NSView {
    static let collapsedHeight: CGFloat = 34
    static let minimumExpandedHeight: CGFloat = 96
    static let defaultExpandedHeight: CGFloat = 200
    private static let rowHeight: CGFloat = 28
    private static let rowSpacing: CGFloat = 2
    private static let bottomInset: CGFloat = 6

    var onSelectAgent: ((UUID, UUID) -> Void)?
    var onCollapsedChanged: ((Bool) -> Void)?
    var accentColorForConnection: ((UUID?) -> NSColor)?

    private(set) var items: [SidebarAgentItem] = []
    var isCollapsed = false { didSet { if oldValue != isCollapsed { updateHeader() } } }
    let header = SidebarAgentsHeader()

    private let scrollView = NSScrollView()
    private let documentView = SidebarAgentsFlippedView()
    private let listStack = NSStackView()
    private var rowViews: [SidebarAgentRowView] = []

    var visibleRowItems: [SidebarAgentItem] { isCollapsed ? [] : rowViews.map(\.item) }

    /// Height at which every row is visible without scrolling.
    var fittingListHeight: CGFloat {
        Self.collapsedHeight + CGFloat(items.count) * (Self.rowHeight + Self.rowSpacing) + Self.bottomInset
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) { nil }

    private func setupViews() {
        header.target = self
        header.action = #selector(toggleCollapsed)

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = Self.rowSpacing
        listStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(listStack)

        scrollView.documentView = documentView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        for child in [header, scrollView] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        let clip = scrollView.contentView
        // The panel folds to nothing when agents are hidden in Settings.
        let listBottom = scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomInset)
        listBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 30),

            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            listBottom,

            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.widthAnchor.constraint(equalTo: clip.widthAnchor),

            listStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            listStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            listStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agents en cours")
        updateHeader()
    }

    func update(_ items: [SidebarAgentItem]) {
        guard self.items != items else { return }
        self.items = items
        rebuildList()
        updateHeader()
    }

    @objc func toggleCollapsed() {
        guard !items.isEmpty else { return }
        isCollapsed.toggle()
        onCollapsedChanged?(isCollapsed)
    }

    private func updateHeader() {
        scrollView.isHidden = items.isEmpty || isCollapsed
        let waiting = items.filter { $0.state.sign == .waiting }.count
        // Folding the list must not hide that someone waits.
        header.signView.sign = isCollapsed && waiting > 0 ? .waiting : .none
        header.isEnabled = !items.isEmpty
        header.toolTip = items.isEmpty ? "Aucun agent en cours" : (isCollapsed ? "Déplier les agents" : "Replier les agents")
        var label = "Agents, \(items.count) en cours"
        if waiting > 0 { label += ", \(waiting) en attente" }
        header.setAccessibilityLabel(label)
        header.setAccessibilityExpanded(!isCollapsed && !items.isEmpty)
    }

    private func rebuildList() {
        for row in rowViews {
            listStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)
        for item in Self.ordered(items) {
            let accent = accentColorForConnection?(item.connectionID) ?? WorkspaceTheme.spark
            let row = SidebarAgentRowView(item: item, accentColor: accent)
            row.onSelect = { [weak self] in self?.onSelectAgent?(item.sessionID, item.id) }
            row.translatesAutoresizingMaskIntoConstraints = false
            listStack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: listStack.widthAnchor),
                row.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            ])
            rowViews.append(row)
        }
    }

    static func ordered(_ items: [SidebarAgentItem]) -> [SidebarAgentItem] {
        items.sorted { lhs, rhs in
            if lhs.state.sortPriority != rhs.state.sortPriority {
                return lhs.state.sortPriority < rhs.state.sortPriority
            }
            if lhs.stateChangedAt != rhs.stateChangedAt {
                return lhs.stateChangedAt > rhs.stateChangedAt
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }
}

private final class SidebarAgentsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The whole band folds and unfolds the list.
final class SidebarAgentsHeader: NSButton {
    let signView = ActivitySignView()
    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = "Agents"
        isBordered = false
        setButtonType(.momentaryPushIn)
        signView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(signView)
        NSLayoutConstraint.activate([
            signView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
            signView.centerYAnchor.constraint(equalTo: centerYAnchor),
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

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (isHovered || isHighlighted) {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(12.5, weight: .semibold),
            .foregroundColor: isEnabled ? WorkspaceTheme.text : WorkspaceTheme.muted,
        ]
        let label = title as NSString
        let size = label.size(withAttributes: attributes)
        label.draw(at: NSPoint(x: SidebarLayout.gutter, y: ((bounds.height - size.height) / 2).rounded()),
                   withAttributes: attributes)
    }
}

private final class SidebarAgentRowView: NSView {
    let item: SidebarAgentItem
    var onSelect: (() -> Void)?
    private let accentColor: NSColor
    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(item: SidebarAgentItem, accentColor: NSColor) {
        self.item = item
        self.accentColor = accentColor
        super.init(frame: .zero)

        let icon = NSImageView()
        icon.image = SessionAgentIcons.image(for: item.agent)
        icon.imageScaling = .scaleProportionallyDown
        if SessionAgentIcons.isTemplate(item.agent) { icon.contentTintColor = .labelColor }
        let title = WorkspaceTheme.label(item.title, size: 12.5, weight: item.isSelected ? .medium : .regular)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sign = ActivitySignView(item.state.sign)

        for child in [icon, title, sign] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarLayout.gutter),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: SidebarLayout.titleGap),
            title.trailingAnchor.constraint(lessThanOrEqualTo: sign.leadingAnchor, constant: -SidebarLayout.titleGap),
            sign.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
        ])

        let origin = [item.agent.title, item.machineName].compactMap { $0 }.joined(separator: " · ")
        toolTip = [item.title, origin, item.subtitle, item.state.statusLabel].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel([item.title, origin, item.state.statusLabel].joined(separator: ", "))
    }

    required init?(coder: NSCoder) { nil }

    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInActiveApp], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onSelect?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard item.isSelected || isHovered else { return }
        let pill = bounds.insetBy(dx: 6, dy: 1)
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
        if item.isSelected {
            accentColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: pill.minX, y: pill.midY - 7, width: 2.5, height: 14),
                         xRadius: 1, yRadius: 1).fill()
        }
    }
}
