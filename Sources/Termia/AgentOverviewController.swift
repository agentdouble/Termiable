import AppKit

struct AgentOverviewEntry {
    let id: UUID
    let sessionID: UUID
    var title: String
    let contentView: NSView
    var onOpenInFinder: (() -> Void)? = nil

    var terminal: TerminalView? { contentView as? TerminalView }

    init(id: UUID, sessionID: UUID, title: String, terminal: TerminalView, onOpenInFinder: (() -> Void)? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.title = title
        self.contentView = terminal
        self.onOpenInFinder = onOpenInFinder
    }

    init(id: UUID, sessionID: UUID, title: String, contentView: NSView, onOpenInFinder: (() -> Void)? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.title = title
        self.contentView = contentView
        self.onOpenInFinder = onOpenInFinder
    }
}

final class AgentOverviewController: NSViewController {
    var onOpenPane: ((UUID, UUID) -> Void)?

    private let scroll = NSScrollView()
    private let grid = NSStackView()
    private var scrollTop: NSLayoutConstraint?
    private var headerInset: CGFloat = 0
    private let showHidden = WorkspaceButton(symbol: "eye", help: "Show Hidden", title: "0")
    private let empty = WorkspaceTheme.label("", size: 17, color: WorkspaceTheme.text)
    private lazy var emptyState: NSStackView = {
        let stack = NSStackView(views: [empty])
        stack.orientation = .vertical
        stack.spacing = 12
        return stack
    }()
    private var entries: [AgentOverviewEntry] = []
    private var hidden = Set<UUID>()
    private var cards: [AgentTerminalCard] = []
    private var columns = 2

    var visiblePaneIDs: Set<UUID> {
        Set(entries.lazy.filter { !self.hidden.contains($0.id) }.map(\.id))
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        empty.font = WorkspaceTheme.display(17)
        showHidden.target = self
        showHidden.action = #selector(restoreHidden)

        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false

        let document = AgentDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(grid)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let clip = scroll.contentView

        for child in [emptyState, showHidden, scroll] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        let top = scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 14)
        scrollTop = top
        NSLayoutConstraint.activate([
            top,
            showHidden.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            showHidden.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            grid.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -14),
            grid.topAnchor.constraint(equalTo: document.topAnchor),
            grid.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -14),
            emptyState.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        if isViewLoaded {
            let hiddenCount = entries.count - entries.filter { !hidden.contains($0.id) }.count
            scrollTop?.constant = (hiddenCount > 0 || headerInset > 0) ? 44 : 14
        }
    }

    func update(_ entries: [AgentOverviewEntry]) {
        self.entries = entries
        render()
    }

    func updateTitle(_ title: String, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].title = title
        cards.first(where: { $0.id == id })?.updateTitle(title)
    }

    func forgetHiddenPane(_ id: UUID) {
        hidden.remove(id)
    }

    func removePane(_ id: UUID) {
        hidden.remove(id)
        let hadEntry = entries.contains { $0.id == id }
        let hadCard = cards.contains { $0.id == id }
        guard hadEntry || hadCard else { return }
        entries.removeAll { $0.id == id }
        if isViewLoaded {
            render()
        } else {
            cards.removeAll { $0.id == id }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let availableColumns = view.bounds.width >= 680 ? 2 : 1
        guard columns != availableColumns else { return }
        columns = availableColumns
        render(reflow: true)
    }

    private func render(reflow: Bool = false) {
        _ = view
        let next = entries.filter { !hidden.contains($0.id) }
        let hiddenCount = entries.count - next.count
        showHidden.title = "\(hiddenCount)"
        showHidden.toolTip = "Show Hidden (\(hiddenCount))"
        showHidden.setAccessibilityLabel(showHidden.toolTip)
        showHidden.isHidden = hiddenCount == 0
        scrollTop?.constant = (hiddenCount > 0 || headerInset > 0) ? 44 : 14
        empty.stringValue = hiddenCount == 0 ? "No open agents" : "All agents hidden"
        emptyState.isHidden = !next.isEmpty
        scroll.isHidden = next.isEmpty

        if !reflow, cards.count == next.count, zip(cards, next).allSatisfy({
            $0.id == $1.id && $0.contentView === $1.contentView
        }) {
            for (card, entry) in zip(cards, next) { card.updateTitle(entry.title) }
            return
        }

        let focusedTerminal = view.window?.firstResponder as? TerminalView
        let previousCards = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nextCards = next.map { entry in
            if let card = previousCards[entry.id], card.contentView === entry.contentView {
                card.updateTitle(entry.title)
                card.onOpenInFinder = entry.onOpenInFinder
                return card
            }
            return AgentTerminalCard(entry: entry,
                                     open: { [weak self] in self?.onOpenPane?(entry.sessionID, entry.id) },
                                     hide: { [weak self] in self?.hide(entry.id) })
        }
        for row in grid.arrangedSubviews { row.removeFromSuperview() }
        cards = nextCards
        for index in stride(from: 0, to: cards.count, by: columns) {
            let rowCards = Array(cards[index..<min(index + columns, cards.count)])
            for card in rowCards { card.removeFromSuperview() }
            let row = NSStackView(views: rowCards)
            row.distribution = .fillEqually
            row.spacing = 12
            grid.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
            if cards.count <= columns {
                row.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor, constant: -14).isActive = true
            } else {
                row.heightAnchor.constraint(equalToConstant: 360).isActive = true
            }
        }
        if let focusedTerminal, cards.contains(where: { $0.contentView === focusedTerminal }) {
            view.window?.makeFirstResponder(focusedTerminal)
        }
    }

    private func hide(_ id: UUID) {
        hidden.insert(id)
        render()
    }

    @objc private func restoreHidden() {
        hidden.removeAll()
        render()
    }
}

private final class AgentDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class AgentTerminalCard: NSView {
    let id: UUID
    private let title: NSTextField
    let contentView: NSView
    private let open: () -> Void
    private let hide: () -> Void
    var onOpenInFinder: (() -> Void)?

    init(entry: AgentOverviewEntry, open: @escaping () -> Void, hide: @escaping () -> Void) {
        id = entry.id
        title = WorkspaceTheme.label(entry.title, weight: .semibold)
        contentView = entry.contentView
        self.open = open
        self.hide = hide
        onOpenInFinder = entry.onOpenInFinder
        super.init(frame: .zero)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        contentView.removeFromSuperview()
        contentView.setAccessibilityLabel(entry.title)
        if let terminal = contentView as? TerminalView {
            terminal.onFocusChanged = { [weak self] focused in
                guard let self else { return }
                WorkspaceTheme.setBorder(self, color: focused ? WorkspaceTheme.spark : WorkspaceTheme.border)
            }
        }

        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let openButton = WorkspaceButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Open")
        openButton.target = self
        openButton.action = #selector(openTerminal)
        let hideButton = WorkspaceButton(symbol: "eye.slash", help: "Hide")
        hideButton.target = self
        hideButton.action = #selector(hideTerminal)
        let actions = NSStackView(views: [openButton, hideButton])
        actions.spacing = 6

        for child in [title, actions, contentView] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            title.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),
            title.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            actions.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            contentView.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 6),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func updateTitle(_ name: String) {
        guard title.stringValue != name else { return }
        title.stringValue = name
        contentView.setAccessibilityLabel(name)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let openItem = menu.addItem(withTitle: "Open Session", action: #selector(openTerminal), keyEquivalent: "")
        openItem.target = self
        if onOpenInFinder != nil {
            let finder = menu.addItem(withTitle: "Open in Finder", action: #selector(openInFinder), keyEquivalent: "")
            finder.target = self
            finder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        }
        menu.addItem(.separator())
        let hideItem = menu.addItem(withTitle: "Hide", action: #selector(hideTerminal), keyEquivalent: "")
        hideItem.target = self
        return menu
    }

    @objc private func openTerminal() { open() }
    @objc private func openInFinder() { onOpenInFinder?() }
    @objc private func hideTerminal() { hide() }
}
