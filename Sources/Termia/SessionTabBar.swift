import AppKit

/// Shared terminal and browser tab strip.
final class SessionTabBar: NSView {
    struct Item: Equatable {
        let id: UUID
        var title: String
        var symbol = "terminal"
        var canClose = true
        var needsAttention = false
    }

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onOpenInFinder: ((UUID) -> Void)?
    var onNewTerminal: (() -> Void)?
    var onNewChatable: (() -> Void)?
    var onNewChrome: (() -> Void)?
    var onFileExplorer: (() -> Void)?
    var onGitDiff: (() -> Void)?
    var onBrowser: (() -> Void)?
    var dragSessionID: UUID?
    var allowsSingleTabClose = false
    var browserAvailable = true { didSet { refreshBrowserButton() } }
    private let browserButton = WorkspaceButton(symbol: "globe", help: "Show Agent Browser")
    private var browserObserver: NSObjectProtocol?
    private let scroll = TabBarScrollView()
    private let tabs = NSStackView()
    private let leadingDivider = NSView()
    private var scrollLeading: NSLayoutConstraint?
    private(set) var leadingInset: CGFloat = 0
    let addButton = WorkspaceButton(symbol: "plus", help: "New Tab")
    private var items: [Item] = []
    private var selectedID: UUID?
    private var revealSelection = false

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
        browserButton.target = self
        browserButton.action = #selector(showBrowser)
        browserButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(browserButton)
        let bottomDivider = NSView()
        WorkspaceTheme.fill(bottomDivider, color: WorkspaceTheme.border)
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomDivider)
        WorkspaceTheme.fill(leadingDivider, color: WorkspaceTheme.border)
        leadingDivider.translatesAutoresizingMaskIntoConstraints = false
        leadingDivider.isHidden = true
        addSubview(leadingDivider)
        refreshBrowserButton()
        browserObserver = NotificationCenter.default.addObserver(forName: AgentBrowserCoordinator.changed, object: nil, queue: .main) { [weak self] _ in self?.refreshBrowserButton() }
        let leading = scroll.leadingAnchor.constraint(equalTo: leadingAnchor)
        scrollLeading = leading
        NSLayoutConstraint.activate([
            leading,
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),
            scroll.trailingAnchor.constraint(equalTo: browserButton.leadingAnchor, constant: -4),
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
            browserButton.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -4),
            browserButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            browserButton.widthAnchor.constraint(equalToConstant: 28),
            browserButton.heightAnchor.constraint(equalToConstant: 28),
            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { nil }
    deinit { if let browserObserver { NotificationCenter.default.removeObserver(browserObserver) } }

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

    private func refreshBrowserButton() { browserButton.isHidden = !browserAvailable || !UserDefaults.standard.bool(forKey: "agentBrowserEnabled") }
    @objc private func showBrowser() { onBrowser?() }

    func update(_ items: [Item], selectedID: UUID) {
        guard self.items != items || self.selectedID != selectedID else { return }
        self.items = items
        self.selectedID = selectedID
        for view in tabs.arrangedSubviews { tabs.removeArrangedSubview(view); view.removeFromSuperview() }
        for item in items {
            let tab = SessionTabControl(item: item, selected: item.id == selectedID, canClose: (items.count > 1 || allowsSingleTabClose) && item.canClose)
            if let dragSessionID { tab.dragPayload = DockDrag(session: dragSessionID, tab: item.id) }
            tab.onSelect = { [weak self] in self?.onSelect?(item.id) }
            tab.onClose = { [weak self] in self?.onClose?(item.id) }
            tab.onOpenInFinder = browserAvailable ? { [weak self] in self?.onOpenInFinder?(item.id) } : nil
            tabs.addArrangedSubview(tab)
        }
        revealSelection = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard revealSelection, bounds.width > 100 else { return }
        revealSelection = false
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
        let browser = menu.addItem(withTitle: "Chrome", action: #selector(newChrome), keyEquivalent: "")
        browser.target = self
        browser.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        browser.isEnabled = browserAvailable
        browser.toolTip = browserAvailable ? "Open Chrome in this agent session" : "Chrome tabs are available for local agent sessions."
        let explorer = menu.addItem(withTitle: "File Explorer", action: #selector(showFileExplorer), keyEquivalent: "")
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
    @objc private func newChrome() { onNewChrome?() }
    @objc private func showFileExplorer() { onFileExplorer?() }
    @objc private func showGitDiff() { onGitDiff?() }
}

private final class SessionTabControl: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onOpenInFinder: (() -> Void)?
    private let canClose: Bool
    private let select: DraggableTabButton
    var dragPayload: DockDrag? {
        get { select.dragPayload }
        set { select.dragPayload = newValue }
    }
    private let close = WorkspaceButton(symbol: "xmark", help: "Close Tab", symbolSize: 10)

    init(item: SessionTabBar.Item, selected: Bool, canClose: Bool) {
        self.canClose = canClose
        select = DraggableTabButton(title: item.title, target: nil, action: nil)
        super.init(frame: .zero)
        select.makeMenu = { [weak self] in self?.contextMenu() }
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.masksToBounds = true
        WorkspaceTheme.fill(self, color: selected ? WorkspaceTheme.canvas : .clear)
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
        select.isBordered = false
        select.setButtonType(.momentaryPushIn)
        select.font = WorkspaceTheme.ui(12, weight: selected ? .medium : .regular)
        select.contentTintColor = item.needsAttention ? WorkspaceTheme.attention : (selected ? WorkspaceTheme.text : WorkspaceTheme.muted)
        select.image = NSImage(systemSymbolName: item.needsAttention ? "exclamationmark.circle.fill" : item.symbol, accessibilityDescription: nil)
        if item.needsAttention { select.setAccessibilityHelp("Action de l’agent à valider") }
        select.imagePosition = .imageLeading
        select.imageScaling = .scaleProportionallyDown
        select.cell?.lineBreakMode = .byTruncatingTail
        select.setAccessibilityLabel(item.title)
        select.setAccessibilityValue(selected ? "Selected" : "")
        select.toolTip = item.title
        select.target = self
        select.action = #selector(selectTab)
        close.target = self
        close.action = #selector(closeTab)
        close.setAccessibilityLabel("Close \(item.title)")
        close.toolTip = "Close \(item.title)"
        close.isHidden = !canClose
        for view in [select, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 148),
            heightAnchor.constraint(equalToConstant: 28),
            select.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            select.topAnchor.constraint(equalTo: topAnchor),
            select.bottomAnchor.constraint(equalTo: bottomAnchor),
            select.trailingAnchor.constraint(equalTo: trailingAnchor, constant: canClose ? -28 : -8),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 24),
            close.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    required init?(coder: NSCoder) { nil }
    func updateTitle(_ title: String) {
        select.title = title
        select.toolTip = title
        select.setAccessibilityLabel(title)
        close.toolTip = "Close \(title)"
        close.setAccessibilityLabel("Close \(title)")
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu() ?? super.menu(for: event)
    }

    private func contextMenu() -> NSMenu? {
        guard onOpenInFinder != nil || canClose else { return nil }
        let menu = NSMenu()
        if onOpenInFinder != nil {
            let open = menu.addItem(withTitle: "Open in Finder", action: #selector(openInFinder), keyEquivalent: "")
            open.target = self
            open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        }
        if canClose {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let closeItem = menu.addItem(withTitle: "Close Tab", action: #selector(closeTab), keyEquivalent: "")
            closeItem.target = self
        }
        return menu
    }

    @objc private func selectTab() { onSelect?() }
    @objc private func closeTab() { onClose?() }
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
