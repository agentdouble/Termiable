import AppKit
import TerminalCore

enum SidebarAgentGroup: Int, CaseIterable {
    case waiting = 0
    case working = 1
    case idle = 2

    var title: String {
        switch self {
        case .waiting: return "Waiting"
        case .working: return "Working"
        case .idle: return "Idle"
        }
    }
}

enum SidebarAgentState: Equatable {
    case approval
    case blocked
    case error
    case done
    case working
    case idle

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

    var group: SidebarAgentGroup {
        switch self {
        case .approval, .blocked, .error, .done: return .waiting
        case .working: return .working
        case .idle: return .idle
        }
    }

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

    var statusLabel: String {
        switch self {
        case .approval: return "Action à valider"
        case .blocked: return "Waiting for input"
        case .error: return "Error"
        case .done: return "Finished · waiting for reply"
        case .working: return "Working"
        case .idle: return "Idle"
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

/// Herdr-inspired bottom sidebar panel listing live Agy, Claude, and Codex sessions
/// grouped by state (Waiting, Working, Idle) or sorted by recent activity.
final class SidebarAgentsPanel: NSView {
    static let collapsedHeight: CGFloat = 34
    static let minimumExpandedHeight: CGFloat = 96
    static let defaultExpandedHeight: CGFloat = 200

    var onSelectAgent: ((UUID, UUID) -> Void)?
    var accentColorForConnection: ((UUID?) -> NSColor)?

    private(set) var items: [SidebarAgentItem] = []
    private(set) var sortByRecent = false
    private(set) var collapsedGroups: Set<SidebarAgentGroup> = []

    let headerTitle = WorkspaceTheme.label("Agents", size: 12, color: WorkspaceTheme.muted, weight: .medium)
    let countLabel = WorkspaceTheme.label("0", size: 10.5, color: WorkspaceTheme.muted.withAlphaComponent(0.75), weight: .medium)
    let sortButton = SidebarAgentSortButton()

    private let headerBar = NSView()
    private let scrollView = NSScrollView()
    private let documentView = SidebarAgentsFlippedView()
    private let listStack = NSStackView()
    private var rowViews: [SidebarAgentRowView] = []
    private var elapsedTimer: Timer?

    var visibleRowItems: [SidebarAgentItem] {
        rowViews.map(\.item)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        elapsedTimer?.invalidate()
    }

    private func setupViews() {
        countLabel.font = WorkspaceTheme.mono(10.5, weight: .medium)
        headerTitle.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)

        sortButton.target = self
        sortButton.action = #selector(handleSortToggle)
        updateSortButtonAppearance()

        for child in [headerTitle, countLabel, sortButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            headerBar.addSubview(child)
        }
        NSLayoutConstraint.activate([
            headerTitle.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: SidebarLayout.gutter),
            headerTitle.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: headerTitle.trailingAnchor, constant: 6),
            countLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            sortButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -(SidebarLayout.gutter - 4)),
            sortButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            sortButton.widthAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
            sortButton.heightAnchor.constraint(equalToConstant: SidebarLayout.buttonSize),
        ])

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 2
        listStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(listStack)

        scrollView.documentView = documentView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.isHidden = true

        for child in [headerBar, scrollView] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        let clip = scrollView.contentView
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 30),

            scrollView.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.widthAnchor.constraint(equalTo: clip.widthAnchor),

            listStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            listStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            listStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel("Running Agents")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcileElapsedTimer()
    }

    func update(_ items: [SidebarAgentItem]) {
        let changed = self.items != items
        self.items = items
        countLabel.stringValue = "\(items.count)"
        scrollView.isHidden = items.isEmpty
        reconcileElapsedTimer()
        if changed {
            rebuildList()
        } else {
            refreshElapsedLabels()
        }
    }

    func toggleSortMode() {
        sortByRecent.toggle()
        updateSortButtonAppearance()
        rebuildList()
    }

    func toggleGroup(_ group: SidebarAgentGroup) {
        if collapsedGroups.contains(group) {
            collapsedGroups.remove(group)
        } else {
            collapsedGroups.insert(group)
        }
        rebuildList()
    }

    @objc private func handleSortToggle() {
        toggleSortMode()
    }

    private func updateSortButtonAppearance() {
        sortButton.isActive = sortByRecent
        let label = sortByRecent ? "Group agents by state" : "Sort agents by recent activity"
        sortButton.toolTip = label
        sortButton.setAccessibilityLabel(label)
    }

    private func rebuildList() {
        for subview in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)
        guard !items.isEmpty else { return }

        let now = Date()
        if sortByRecent {
            for item in Self.sortedByRecent(items) {
                appendRow(for: item, now: now)
            }
        } else {
            let sections = Self.grouped(items)
            for (index, section) in sections.enumerated() {
                if index > 0 {
                    let spacer = NSView()
                    spacer.translatesAutoresizingMaskIntoConstraints = false
                    listStack.addArrangedSubview(spacer)
                    spacer.heightAnchor.constraint(equalToConstant: 4).isActive = true
                }
                let isCollapsed = collapsedGroups.contains(section.group)
                let header = SidebarAgentGroupHeaderView(
                    group: section.group,
                    count: section.items.count,
                    collapsed: isCollapsed
                )
                header.onToggle = { [weak self] in
                    self?.toggleGroup(section.group)
                }
                header.translatesAutoresizingMaskIntoConstraints = false
                listStack.addArrangedSubview(header)
                NSLayoutConstraint.activate([
                    header.widthAnchor.constraint(equalTo: listStack.widthAnchor),
                    header.heightAnchor.constraint(equalToConstant: 24),
                ])

                if !isCollapsed {
                    for item in section.items {
                        appendRow(for: item, now: now)
                    }
                }
            }
        }
    }

    private func appendRow(for item: SidebarAgentItem, now: Date) {
        let accent = accentColorForConnection?(item.connectionID) ?? WorkspaceTheme.spark
        let row = SidebarAgentRowView(item: item, accentColor: accent, now: now)
        row.onSelect = { [weak self] in
            self?.onSelectAgent?(item.sessionID, item.id)
        }
        row.translatesAutoresizingMaskIntoConstraints = false
        listStack.addArrangedSubview(row)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor),
            row.heightAnchor.constraint(equalToConstant: 28),
        ])
        rowViews.append(row)
    }

    func refreshElapsedLabels(now: Date = Date()) {
        for row in rowViews {
            row.refreshElapsed(now: now)
        }
    }

    private func reconcileElapsedTimer() {
        let shouldRun = !items.isEmpty && window != nil
        if shouldRun {
            guard elapsedTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                self?.refreshElapsedLabels()
            }
            timer.tolerance = 5
            elapsedTimer = timer
        } else {
            elapsedTimer?.invalidate()
            elapsedTimer = nil
        }
    }

    static func grouped(_ items: [SidebarAgentItem]) -> [(group: SidebarAgentGroup, items: [SidebarAgentItem])] {
        SidebarAgentGroup.allCases.compactMap { group in
            let matching = items
                .filter { $0.state.group == group }
                .sorted { lhs, rhs in
                    if lhs.state.sortPriority != rhs.state.sortPriority {
                        return lhs.state.sortPriority < rhs.state.sortPriority
                    }
                    if lhs.stateChangedAt != rhs.stateChangedAt {
                        return lhs.stateChangedAt > rhs.stateChangedAt
                    }
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
            return matching.isEmpty ? nil : (group, matching)
        }
    }

    static func sortedByRecent(_ items: [SidebarAgentItem]) -> [SidebarAgentItem] {
        items.sorted { lhs, rhs in
            if lhs.stateChangedAt != rhs.stateChangedAt {
                return lhs.stateChangedAt > rhs.stateChangedAt
            }
            if lhs.state.sortPriority != rhs.state.sortPriority {
                return lhs.state.sortPriority < rhs.state.sortPriority
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    static func formatElapsed(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "<1m" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }
}

/// Thin horizontal divider between the workspace outline and the bottom Agents panel.
/// Draws a crisp 1px border line centered inside a 7px draggable hit strip.
final class SidebarHorizontalDivider: NSView {
    var isResizable = false {
        didSet {
            guard oldValue != isResizable else { return }
            window?.invalidateCursorRects(for: self)
            if !isResizable {
                isHovered = false
                isDragging = false
            }
        }
    }
    var onDragDelta: ((CGFloat) -> Void)?
    var onResetHeight: (() -> Void)?

    private var isHovered = false { didSet { needsDisplay = true } }
    private var isDragging = false { didSet { needsDisplay = true } }
    private var dragStartScreenY: CGFloat = 0
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isResizable {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        if isResizable { isHovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isResizable else { return }
        if event.clickCount == 2 {
            onResetHeight?()
            return
        }
        isDragging = true
        dragStartScreenY = NSEvent.mouseLocation.y
    }

    override func mouseDragged(with event: NSEvent) {
        guard isResizable, isDragging else { return }
        let currentY = NSEvent.mouseLocation.y
        let delta = currentY - dragStartScreenY
        guard abs(delta) >= 0.5 else { return }
        dragStartScreenY = currentY
        onDragDelta?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            isHovered = isResizable && bounds.contains(point)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor
        if isDragging {
            color = WorkspaceTheme.accent
        } else if isHovered && isResizable {
            color = WorkspaceTheme.muted.withAlphaComponent(0.65)
        } else {
            color = WorkspaceTheme.border
        }
        color.setFill()
        let lineHeight: CGFloat = isDragging ? 2 : 1
        let y = ((bounds.height - lineHeight) / 2).rounded()
        NSRect(x: 0, y: y, width: bounds.width, height: lineHeight).fill()
    }
}

private final class SidebarAgentsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class SidebarAgentSortButton: NSButton {
    var isActive = false { didSet { needsDisplay = true } }
    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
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
        if isActive || isHovered || isHighlighted {
            let alpha: CGFloat = isActive ? 1 : (isHighlighted ? 1 : 0.65)
            WorkspaceTheme.selected.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let tint: NSColor = isActive ? WorkspaceTheme.accent : (isHovered ? WorkspaceTheme.text : WorkspaceTheme.muted)
        if let icon = WorkspaceTheme.symbol("clock", size: 12.5, weight: .regular, color: tint) {
            let rect = NSRect(
                x: ((bounds.width - icon.size.width) / 2).rounded(),
                y: ((bounds.height - icon.size.height) / 2).rounded(),
                width: icon.size.width,
                height: icon.size.height
            )
            icon.draw(in: rect)
        }
    }
}

private final class SidebarAgentGroupHeaderView: NSView {
    var onToggle: (() -> Void)?
    private let group: SidebarAgentGroup
    private let titleLabel: NSTextField
    private let countLabel: NSTextField
    private let chevronView = NSImageView()
    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(group: SidebarAgentGroup, count: Int, collapsed: Bool) {
        self.group = group
        titleLabel = WorkspaceTheme.label(group.title, size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
        countLabel = WorkspaceTheme.label("\(count)", size: 10.5, color: WorkspaceTheme.muted.withAlphaComponent(0.75), weight: .regular)
        super.init(frame: .zero)
        countLabel.font = WorkspaceTheme.mono(10.5, weight: .regular)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)

        chevronView.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
        chevronView.symbolConfiguration = .init(pointSize: 9, weight: .medium)
        chevronView.contentTintColor = WorkspaceTheme.muted

        for child in [titleLabel, countLabel, chevronView] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarLayout.gutter),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 6),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 12),
            chevronView.heightAnchor.constraint(equalToConstant: 12),
        ])
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(group.title) (\(count))")
    }

    required init?(coder: NSCoder) { nil }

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
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onToggle?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            WorkspaceTheme.selected.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 4, yRadius: 4).fill()
        }
    }
}

private final class SidebarAgentRowView: NSView {
    let item: SidebarAgentItem
    var onSelect: (() -> Void)?

    private let accentColor: NSColor
    private let iconView = NSImageView()
    private let titleLabel: NSTextField
    private let elapsedLabel: NSTextField
    private let statusView: SidebarAgentStatusView
    private var isHovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(item: SidebarAgentItem, accentColor: NSColor, now: Date) {
        self.item = item
        self.accentColor = accentColor
        titleLabel = WorkspaceTheme.label(
            item.title,
            size: 12,
            color: WorkspaceTheme.text,
            weight: item.isSelected ? .medium : .regular
        )
        elapsedLabel = WorkspaceTheme.label(
            SidebarAgentsPanel.formatElapsed(since: item.stateChangedAt, now: now),
            size: 10.5,
            color: WorkspaceTheme.muted.withAlphaComponent(0.85),
            weight: .regular
        )
        statusView = SidebarAgentStatusView(state: item.state)
        super.init(frame: .zero)

        iconView.image = SessionAgentIcons.image(for: item.agent)
        iconView.imageScaling = .scaleProportionallyDown
        if SessionAgentIcons.isTemplate(item.agent) {
            iconView.contentTintColor = .labelColor
        }

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        elapsedLabel.font = WorkspaceTheme.mono(10.5, weight: .regular)
        elapsedLabel.alignment = .right
        elapsedLabel.setContentHuggingPriority(.required, for: .horizontal)
        elapsedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        for child in [iconView, titleLabel, elapsedLabel, statusView] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarLayout.gutter),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: SidebarLayout.titleGap),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: elapsedLabel.leadingAnchor, constant: -6),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            elapsedLabel.trailingAnchor.constraint(equalTo: statusView.leadingAnchor, constant: -6),
            elapsedLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            statusView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
            statusView.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusView.widthAnchor.constraint(equalToConstant: 14),
            statusView.heightAnchor.constraint(equalToConstant: 14),
        ])

        updateTooltip(now: now)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(item.agent.title) · \(item.title) · \(item.state.statusLabel)")
    }

    required init?(coder: NSCoder) { nil }

    func refreshElapsed(now: Date) {
        elapsedLabel.stringValue = SidebarAgentsPanel.formatElapsed(since: item.stateChangedAt, now: now)
        updateTooltip(now: now)
    }

    private func updateTooltip(now: Date) {
        let elapsed = SidebarAgentsPanel.formatElapsed(since: item.stateChangedAt, now: now)
        let header = [item.agent.title, item.machineName].compactMap { $0 }.joined(separator: " · ")
        toolTip = [header, item.title, item.subtitle, "\(item.state.statusLabel) · \(elapsed)"]
            .compactMap { $0 }
            .joined(separator: "\n")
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
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onSelect?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let pill = bounds.insetBy(dx: 6, dy: 1)
        if item.isSelected {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
            accentColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: pill.minX, y: pill.midY - 7, width: 2.5, height: 14),
                         xRadius: 1, yRadius: 1).fill()
        } else if isHovered {
            WorkspaceTheme.selected.withAlphaComponent(0.6).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
        }
    }
}

private final class SidebarAgentStatusView: NSView {
    private let state: SidebarAgentState
    private let spinner = NSProgressIndicator()
    private let symbolView = NSImageView()

    init(state: SidebarAgentState) {
        self.state = state
        super.init(frame: .zero)
        switch state {
        case .working:
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isDisplayedWhenStopped = false
            spinner.translatesAutoresizingMaskIntoConstraints = false
            addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
                spinner.widthAnchor.constraint(equalToConstant: 12),
                spinner.heightAnchor.constraint(equalToConstant: 12),
            ])
            spinner.startAnimation(nil)
        case .approval, .blocked, .error:
            let symbolName: String
            switch state {
            case .approval: symbolName = "exclamationmark.circle.fill"
            case .blocked: symbolName = "questionmark.circle.fill"
            case .error: symbolName = "exclamationmark.triangle.fill"
            default: symbolName = "circle.fill"
            }
            symbolView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: state.statusLabel)
            symbolView.symbolConfiguration = .init(pointSize: 10.5, weight: .semibold)
            symbolView.contentTintColor = WorkspaceTheme.attention
            symbolView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(symbolView)
            NSLayoutConstraint.activate([
                symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
                symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        case .done, .idle:
            break
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        switch state {
        case .idle:
            let diameter: CGFloat = 8
            let rect = NSRect(
                x: (bounds.width - diameter) / 2,
                y: (bounds.height - diameter) / 2,
                width: diameter,
                height: diameter
            )
            let path = NSBezierPath(ovalIn: rect)
            path.lineWidth = 1.4
            WorkspaceTheme.muted.withAlphaComponent(0.65).setStroke()
            path.stroke()
        case .done:
            let diameter: CGFloat = 7.5
            let rect = NSRect(
                x: (bounds.width - diameter) / 2,
                y: (bounds.height - diameter) / 2,
                width: diameter,
                height: diameter
            )
            WorkspaceTheme.attention.setFill()
            NSBezierPath(ovalIn: rect).fill()
        case .working, .approval, .blocked, .error:
            break
        }
    }
}
