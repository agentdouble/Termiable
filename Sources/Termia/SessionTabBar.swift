import AppKit

/// Shared terminal, agent, CTO, browser and tools tab strip.
final class SessionTabBar: NSView {
    struct Item: Equatable {
        let id: UUID
        var title: String
        var symbol = "terminal"
        var canClose = true
        var needsAttention = false
    }

    static let preferredTabWidth: CGFloat = 148
    static let minimumTabWidth: CGFloat = 100
    static let compactSingleTabWidth: CGFloat = 76

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onCloseOthers: ((UUID, [UUID]) -> Void)?
    var onCloseToRight: ((UUID, [UUID]) -> Void)?
    var canCloseBatch: (([UUID], UUID) -> Bool)?
    var onOpenInFinder: ((UUID) -> Void)?
    var onNewTerminal: (() -> Void)?
    var onNewChatable: (() -> Void)?
    var onNewCTO: (() -> Void)?
    var onNewChrome: (() -> Void)?
    var onFileExplorer: (() -> Void)?
    var onGitDiff: (() -> Void)?
    var dragSessionID: UUID?
    var allowsSingleTabClose = true
    var browserAvailable = true
    private let scroll = TabBarScrollView()
    private let tabs = NSStackView()
    private let leadingDivider = NSView()
    private var scrollLeading: NSLayoutConstraint?
    private(set) var leadingInset: CGFloat = 0
    let addButton = WorkspaceButton(symbol: "plus", help: "Nouvel onglet")
    private(set) var items: [Item] = []
    private(set) var selectedID: UUID?
    private var revealSelection = false
    private var currentTabWidth: CGFloat = SessionTabBar.preferredTabWidth

    var tabControls: [SessionTabControl] {
        tabs.arrangedSubviews.compactMap { $0 as? SessionTabControl }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        tabs.orientation = .horizontal
        tabs.spacing = 4
        tabs.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = tabs
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addButton.target = self
        addButton.action = #selector(showCreationMenu)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(addButton)
        let bottomDivider = NSView()
        WorkspaceTheme.fill(bottomDivider, color: WorkspaceTheme.border)
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomDivider)
        WorkspaceTheme.fill(leadingDivider, color: WorkspaceTheme.border)
        leadingDivider.translatesAutoresizingMaskIntoConstraints = false
        leadingDivider.isHidden = true
        addSubview(leadingDivider)
        let leading = scroll.leadingAnchor.constraint(equalTo: leadingAnchor)
        scrollLeading = leading
        NSLayoutConstraint.activate([
            leading,
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),
            scroll.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -4),
            leadingDivider.trailingAnchor.constraint(equalTo: scroll.leadingAnchor),
            leadingDivider.topAnchor.constraint(equalTo: topAnchor),
            leadingDivider.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),
            leadingDivider.widthAnchor.constraint(equalToConstant: 1),
            tabs.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            tabs.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            tabs.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 28),
            addButton.heightAnchor.constraint(equalToConstant: 28),
            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { isAtWindowTop }

    override func mouseDown(with event: NSEvent) {
        guard isAtWindowTop else { super.mouseDown(with: event); return }
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }

    fileprivate var isAtWindowTop: Bool {
        guard let content = window?.contentView else { return false }
        let frameInWindow = convert(bounds, to: nil)
        return frameInWindow.maxY >= content.bounds.height - 2
    }

    func setLeadingInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        leadingInset = clamped
        scrollLeading?.constant = clamped
        leadingDivider.isHidden = clamped <= 0
    }

    func update(_ items: [Item], selectedID: UUID) {
        guard self.items != items || self.selectedID != selectedID else { return }
        self.items = items
        self.selectedID = selectedID
        for view in tabs.arrangedSubviews { tabs.removeArrangedSubview(view); view.removeFromSuperview() }
        let width = computedTabWidth()
        currentTabWidth = width
        for (index, item) in items.enumerated() {
            let canClose = (items.count > 1 || allowsSingleTabClose) && item.canClose
            let tab = SessionTabControl(item: item, selected: item.id == selectedID, canClose: canClose, width: width)
            if let dragSessionID { tab.dragPayload = DockDrag(session: dragSessionID, tab: item.id) }
            let otherIDs = items.enumerated().filter { $0.offset != index }.map(\.element.id)
            let rightIDs = items.dropFirst(index + 1).map(\.id)
            tab.onSelect = { [weak self] in self?.onSelect?(item.id) }
            tab.onClose = { [weak self] in self?.onClose?(item.id) }
            tab.onCloseOthers = { [weak self] in self?.onCloseOthers?(item.id, otherIDs) }
            tab.onCloseToRight = { [weak self] in self?.onCloseToRight?(item.id, rightIDs) }
            tab.canCloseOthers = { [weak self] in
                guard let self, !otherIDs.isEmpty else { return false }
                return self.canCloseBatch?(otherIDs, item.id) ?? true
            }
            tab.canCloseToRight = { [weak self] in
                guard let self, !rightIDs.isEmpty else { return false }
                return self.canCloseBatch?(rightIDs, item.id) ?? true
            }
            tab.onOpenInFinder = browserAvailable ? { [weak self] in self?.onOpenInFinder?(item.id) } : nil
            tabs.addArrangedSubview(tab)
        }
        revealSelection = true
        needsLayout = true
    }

    private func computedTabWidth() -> CGFloat {
        guard !items.isEmpty else { return Self.preferredTabWidth }
        let available = scroll.bounds.width - tabs.edgeInsets.left - tabs.edgeInsets.right
        guard available > 1 else { return Self.preferredTabWidth }
        if items.count == 1 {
            return max(Self.compactSingleTabWidth, min(Self.preferredTabWidth, floor(available)))
        }
        let spacing = tabs.spacing * CGFloat(items.count - 1)
        let share = floor((available - spacing) / CGFloat(items.count))
        let minimum = min(Self.minimumTabWidth, max(Self.compactSingleTabWidth, floor(available)))
        return max(minimum, min(Self.preferredTabWidth, share))
    }

    override func layout() {
        super.layout()
        let targetWidth = computedTabWidth()
        if abs(currentTabWidth - targetWidth) > 0.5 {
            currentTabWidth = targetWidth
            for control in tabControls {
                control.setTabWidth(targetWidth)
            }
            super.layout()
        }
        guard revealSelection, bounds.width > 100 else { return }
        revealSelection = false
        tabs.layoutSubtreeIfNeeded()
        if let index = items.firstIndex(where: { $0.id == selectedID }), index < tabs.arrangedSubviews.count {
            tabs.arrangedSubviews[index].scrollToVisible(tabs.arrangedSubviews[index].bounds)
        }
    }

    func updateTitle(_ title: String, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].title != title,
              index < tabs.arrangedSubviews.count,
              let control = tabs.arrangedSubviews[index] as? SessionTabControl else { return }
        items[index].title = title
        control.updateTitle(title)
    }

    func insertionIndex(at windowPoint: NSPoint) -> Int {
        let point = tabs.convert(windowPoint, from: nil)
        return tabs.arrangedSubviews.firstIndex { point.x < $0.frame.midX } ?? items.count
    }

    func creationMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let terminal = menu.addItem(withTitle: "Terminal", action: #selector(newTerminal), keyEquivalent: "")
        terminal.target = self
        terminal.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        let chatable = menu.addItem(withTitle: "Chatable", action: #selector(newChatable), keyEquivalent: "")
        chatable.target = self
        chatable.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)
        let cto = menu.addItem(withTitle: "CTO", action: #selector(newCTO), keyEquivalent: "")
        cto.target = self
        cto.image = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil)
        let browser = menu.addItem(withTitle: "Navigateur", action: #selector(newChrome), keyEquivalent: "")
        browser.target = self
        browser.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        browser.isEnabled = browserAvailable
        browser.toolTip = browserAvailable ? nil : "Le navigateur est disponible dans les sessions locales."
        let explorer = menu.addItem(withTitle: "Explorateur de fichiers", action: #selector(showFileExplorer), keyEquivalent: "")
        explorer.target = self
        explorer.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        let gitDiff = menu.addItem(withTitle: "Git Diff", action: #selector(showGitDiff), keyEquivalent: "")
        gitDiff.target = self
        gitDiff.image = NSImage(systemSymbolName: "plus.forwardslash.minus", accessibilityDescription: nil)
        return menu
    }

    @objc private func showCreationMenu() {
        creationMenu().popUp(positioning: nil, at: NSPoint(x: addButton.frame.minX, y: bounds.minY), in: self)
    }

    @objc private func newTerminal() { onNewTerminal?() }
    @objc private func newChatable() { onNewChatable?() }
    @objc private func newCTO() { onNewCTO?() }
    @objc private func newChrome() { onNewChrome?() }
    @objc private func showFileExplorer() { onFileExplorer?() }
    @objc private func showGitDiff() { onGitDiff?() }
}

final class SessionTabControl: NSView {
    let itemID: UUID
    let isSelected: Bool
    let canClose: Bool
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onCloseOthers: (() -> Void)?
    var onCloseToRight: (() -> Void)?
    var canCloseOthers: (() -> Bool)?
    var canCloseToRight: (() -> Bool)?
    var onOpenInFinder: (() -> Void)?
    let selectButton: DraggableTabButton
    let closeButton = WorkspaceButton(symbol: "xmark", help: "Fermer l’onglet", symbolSize: 10)
    private(set) var isHovered = false
    private var hoverTracking: NSTrackingArea?
    private var trackingMiddleClick = false
    private var widthConstraint: NSLayoutConstraint?

    var dragPayload: DockDrag? {
        get { selectButton.dragPayload }
        set { selectButton.dragPayload = newValue }
    }

    private var showsCloseButton: Bool { canClose && (isSelected || isHovered) }

    init(item: SessionTabBar.Item, selected: Bool, canClose: Bool, width: CGFloat = SessionTabBar.preferredTabWidth) {
        itemID = item.id
        isSelected = selected
        self.canClose = canClose
        selectButton = DraggableTabButton(title: item.title, target: nil, action: nil)
        super.init(frame: .zero)
        selectButton.makeMenu = { [weak self] in self?.contextMenu() }
        selectButton.onMiddleClick = { [weak self] in self?.closeTabIfAllowed() }
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.masksToBounds = true
        if selected {
            layer?.borderWidth = 1
            WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
            let indicator = NSView()
            WorkspaceTheme.fill(indicator, color: WorkspaceTheme.spark)
            indicator.translatesAutoresizingMaskIntoConstraints = false
            addSubview(indicator)
            NSLayoutConstraint.activate([
                indicator.leadingAnchor.constraint(equalTo: leadingAnchor),
                indicator.trailingAnchor.constraint(equalTo: trailingAnchor),
                indicator.bottomAnchor.constraint(equalTo: bottomAnchor),
                indicator.heightAnchor.constraint(equalToConstant: 2),
            ])
        }
        selectButton.isBordered = false
        selectButton.setButtonType(.momentaryPushIn)
        selectButton.alignment = .left
        selectButton.font = WorkspaceTheme.ui(12, weight: selected ? .medium : .regular)
        selectButton.contentTintColor = item.needsAttention ? WorkspaceTheme.attention : (selected ? WorkspaceTheme.text : WorkspaceTheme.muted)
        selectButton.image = NSImage(systemSymbolName: item.needsAttention ? "exclamationmark.circle.fill" : item.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        if item.needsAttention { selectButton.setAccessibilityHelp("Action de l’agent à valider") }
        selectButton.imagePosition = .imageLeading
        selectButton.imageScaling = .scaleProportionallyDown
        selectButton.cell?.lineBreakMode = .byTruncatingTail
        selectButton.setAccessibilityLabel(item.title)
        selectButton.setAccessibilityValue(selected ? "Sélectionné" : "")
        selectButton.toolTip = item.title
        selectButton.target = self
        selectButton.action = #selector(selectTab)
        closeButton.target = self
        closeButton.action = #selector(closeTab)
        closeButton.setAccessibilityLabel("Fermer \(item.title)")
        closeButton.toolTip = "Fermer \(item.title)"
        closeButton.isHidden = !canClose
        for view in [selectButton, closeButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let widthConstraint = widthAnchor.constraint(equalToConstant: width)
        self.widthConstraint = widthConstraint
        NSLayoutConstraint.activate([
            widthConstraint,
            heightAnchor.constraint(equalToConstant: 28),
            selectButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            selectButton.topAnchor.constraint(equalTo: topAnchor),
            selectButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            // Constant trailing inset keeps the title stationary when hover reveals the close button.
            selectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: canClose ? -24 : -6),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
        ])
        updateSurface()
    }

    required init?(coder: NSCoder) { nil }

    func setTabWidth(_ width: CGFloat) {
        widthConstraint?.constant = width
    }

    func updateTitle(_ title: String) {
        selectButton.title = title
        selectButton.toolTip = title
        selectButton.setAccessibilityLabel(title)
        closeButton.toolTip = "Fermer \(title)"
        closeButton.setAccessibilityLabel("Fermer \(title)")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInActiveApp], owner: self)
        hoverTracking = area
        addTrackingArea(area)
        if let window {
            setHovered(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
        }
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateSurface()
    }

    private func updateSurface() {
        closeButton.alphaValue = showsCloseButton ? 1 : 0
        if isSelected {
            WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        } else {
            WorkspaceTheme.fill(self, color: isHovered ? WorkspaceTheme.selected : .clear)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit === closeButton && !showsCloseButton { return selectButton }
        return hit
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseDown(with: event); return }
        trackingMiddleClick = true
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseUp(with: event); return }
        let shouldFire = trackingMiddleClick && bounds.contains(convert(event.locationInWindow, from: nil))
        trackingMiddleClick = false
        if shouldFire { closeTabIfAllowed() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu() ?? super.menu(for: event)
    }

    func contextMenu() -> NSMenu? {
        guard onOpenInFinder != nil || canClose else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = NSApp.effectiveAppearance
        if canClose {
            let closeItem = menu.addItem(withTitle: "Fermer", action: #selector(closeTab), keyEquivalent: "")
            closeItem.target = self
            let closeOthers = menu.addItem(withTitle: "Fermer les autres", action: #selector(closeOtherTabs), keyEquivalent: "")
            closeOthers.target = self
            closeOthers.isEnabled = canCloseOthers?() ?? false
            let closeRight = menu.addItem(withTitle: "Fermer les onglets à droite", action: #selector(closeTabsToRight), keyEquivalent: "")
            closeRight.target = self
            closeRight.isEnabled = canCloseToRight?() ?? false
        }
        if onOpenInFinder != nil {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let open = menu.addItem(withTitle: "Ouvrir dans le Finder", action: #selector(openInFinder), keyEquivalent: "")
            open.target = self
            open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        }
        return menu
    }

    private func closeTabIfAllowed() {
        if canClose { onClose?() }
    }

    @objc private func selectTab() { onSelect?() }
    @objc private func closeTab() { closeTabIfAllowed() }
    @objc private func closeOtherTabs() { onCloseOthers?() }
    @objc private func closeTabsToRight() { onCloseToRight?() }
    @objc private func openInFinder() { onOpenInFinder?() }
}

private final class TabBarScrollView: NSScrollView {
    private var isAtWindowTop: Bool {
        (superview as? SessionTabBar)?.isAtWindowTop == true
    }

    override var mouseDownCanMoveWindow: Bool { isAtWindowTop }

    override func mouseDown(with event: NSEvent) {
        guard isAtWindowTop else { super.mouseDown(with: event); return }
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }
}
