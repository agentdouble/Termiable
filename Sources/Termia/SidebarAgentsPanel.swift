import AppKit
import TerminalCore

enum SidebarAgentState: Equatable {
    case approval, blocked, error, done, working, paused, idle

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

    init(ctoWorkerStatus: CTOWorkerStatus) {
        switch ctoWorkerStatus {
        case .running: self = .working
        case .error: self = .error
        case .cancelled: self = .paused
        case .done: self = .done
        }
    }

    var sign: ActivitySign {
        switch self {
        case .approval, .blocked, .error, .done: return .waiting
        case .working: return .working
        case .paused: return .paused
        case .idle: return .none
        }
    }

    /// Agents that need the user come first, then the ones at work, then paused and idle ones.
    var sortPriority: Int {
        switch self {
        case .approval: return 0
        case .blocked: return 1
        case .error: return 2
        case .done: return 3
        case .working: return 4
        case .paused: return 5
        case .idle: return 6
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
        case .paused: return "Arrêté"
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
    var projectName: String? = nil
    var ctoTabID: UUID? = nil

    var isCTOWorker: Bool { ctoTabID != nil }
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
    var onSelectItem: ((SidebarAgentItem) -> Void)?
    var onCollapsedChanged: ((Bool) -> Void)?
    var accentColorForConnection: ((UUID?) -> NSColor)?
    var accentColorForItem: ((SidebarAgentItem) -> NSColor)?

    private(set) var items: [SidebarAgentItem] = []
    var isCollapsed = false { didSet { if oldValue != isCollapsed { updateHeader() } } }
    let header = SidebarAgentsHeader()

    private let scrollView = NSScrollView()
    private let documentView = SidebarAgentsFlippedView()
    private let listStack = NSStackView()
    private(set) var rowViews: [SidebarAgentRowView] = []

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

    func refreshMachineColors() {
        for row in rowViews {
            row.accentColor = resolveAccentColor(for: row.item)
        }
    }

    private func resolveAccentColor(for item: SidebarAgentItem) -> NSColor {
        if let accentColorForItem {
            return accentColorForItem(item)
        }
        if let accentColorForConnection {
            return accentColorForConnection(item.connectionID)
        }
        return WorkspaceMachineAccent.color(
            forConnectionID: item.connectionID,
            name: item.machineName,
            in: []
        )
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
            let accent = resolveAccentColor(for: item)
            let row = SidebarAgentRowView(item: item, accentColor: accent)
            row.onSelect = { [weak self] in
                if let onSelectItem = self?.onSelectItem {
                    onSelectItem(item)
                } else {
                    self?.onSelectAgent?(item.sessionID, item.id)
                }
            }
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

final class SidebarAgentRowView: NSView {
    let item: SidebarAgentItem
    var onSelect: (() -> Void)?
    var accentColor: NSColor { didSet { needsDisplay = true } }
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
        title.maximumNumberOfLines = 1
        title.cell?.usesSingleLineMode = true
        let projectSuffix: String? = item.projectName.flatMap { name -> String? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !item.title.localizedCaseInsensitiveContains(trimmed) else { return nil }
            return trimmed
        }
        if let projectSuffix {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let attributed = NSMutableAttributedString(string: item.title, attributes: [
                .font: WorkspaceTheme.ui(12.5, weight: item.isSelected ? .medium : .regular),
                .foregroundColor: WorkspaceTheme.text,
                .paragraphStyle: paragraph,
            ])
            attributed.append(NSAttributedString(string: " · \(projectSuffix)", attributes: [
                .font: WorkspaceTheme.ui(12, weight: .regular),
                .foregroundColor: WorkspaceTheme.muted,
                .paragraphStyle: paragraph,
            ]))
            title.attributedStringValue = attributed
        }
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sign = ActivitySignView(item.state.sign)

        let trailingStack = NSStackView()
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 5
        trailingStack.detachesHiddenViews = true
        if item.isCTOWorker {
            trailingStack.addArrangedSubview(SidebarAgentCTOBadge())
        }
        trailingStack.addArrangedSubview(sign)

        for child in [icon, title, trailingStack] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarLayout.gutter),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: SidebarLayout.titleGap),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -SidebarLayout.titleGap),
            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
        ])

        let displayTitle = projectSuffix.map { "\(item.title) · \($0)" } ?? item.title
        let origin = [item.isCTOWorker ? "CTO" : nil, item.agent.title, item.machineName]
            .compactMap { $0 }
            .joined(separator: " · ")
        toolTip = [displayTitle, origin, item.subtitle, item.state.statusLabel].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel([displayTitle, origin, item.state.statusLabel].joined(separator: ", "))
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
        let pill = bounds.insetBy(dx: 6, dy: 1)
        let isNight = InterfaceColorScheme(appearance: effectiveAppearance) == .night
        let fillAlpha: CGFloat
        let borderAlpha: CGFloat
        let barAlpha: CGFloat
        if item.isSelected {
            fillAlpha = isNight ? 0.16 : 0.12
            borderAlpha = isNight ? 0.48 : 0.38
            barAlpha = 1.0
        } else if isHovered {
            fillAlpha = isNight ? 0.13 : 0.095
            borderAlpha = isNight ? 0.36 : 0.28
            barAlpha = 0.95
        } else {
            fillAlpha = isNight ? 0.075 : 0.055
            borderAlpha = isNight ? 0.20 : 0.16
            barAlpha = isNight ? 0.80 : 0.85
        }

        let path = NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6)
        accentColor.withAlphaComponent(fillAlpha).setFill()
        path.fill()
        let borderPath = NSBezierPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5)
        borderPath.lineWidth = 1
        accentColor.withAlphaComponent(borderAlpha).setStroke()
        borderPath.stroke()

        let barHeight: CGFloat = item.isSelected ? 14 : 12
        accentColor.withAlphaComponent(barAlpha).setFill()
        NSBezierPath(
            roundedRect: NSRect(x: pill.minX + 1.5, y: pill.midY - barHeight / 2, width: 2.5, height: barHeight),
            xRadius: 1.25,
            yRadius: 1.25
        ).fill()
    }
}

private final class SidebarAgentCTOBadge: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.borderWidth = 1
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        let label = NSTextField(labelWithString: "CTO")
        label.font = WorkspaceTheme.mono(9, weight: .semibold)
        label.textColor = WorkspaceTheme.muted
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 15),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }
}
