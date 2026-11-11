import AppKit

struct AgentOverviewEntry {
    let id: UUID
    let title: String
    let pane: TerminalPane
}

final class AgentOverviewWindow: NSWindowController, NSWindowDelegate {
    private let overview = AgentOverviewController()

    init(openSession: @escaping (UUID) -> Void) {
        let size = NSSize(width: 1000, height: 660)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentViewController = overview
        window.setContentSize(size)
        window.contentMinSize = NSSize(width: 620, height: 360)
        window.title = "Agents"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
        overview.onOpenSession = openSession
    }

    required init?(coder: NSCoder) { nil }

    func update(_ entries: [AgentOverviewEntry]) { overview.update(entries) }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        overview.redrawPreviews()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

private final class AgentOverviewController: NSViewController {
    var onOpenSession: ((UUID) -> Void)?

    private let scroll = NSScrollView()
    private let grid = NSStackView()
    private var scrollTop: NSLayoutConstraint?
    private let showHidden = WorkspaceButton()
    private let empty = WorkspaceTheme.label("", size: 14, color: WorkspaceTheme.muted)
    private var entries: [AgentOverviewEntry] = []
    private var hidden = Set<UUID>()
    private var visible: [AgentOverviewEntry] = []
    private var cards: [AgentPreviewCard] = []

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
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

        for child in [showHidden, scroll, empty] as [NSView] {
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
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    func update(_ entries: [AgentOverviewEntry]) {
        self.entries = entries
        render()
    }

    func redrawPreviews() {
        for card in cards { card.preview.needsDisplay = true }
    }

    private func render() {
        _ = view
        let next = entries.filter { !hidden.contains($0.id) }
        let hiddenCount = entries.count - next.count
        showHidden.title = "Show Hidden (\(hiddenCount))"
        showHidden.isHidden = hiddenCount == 0
        scrollTop?.constant = hiddenCount == 0 ? 14 : 44
        empty.stringValue = hiddenCount == 0 ? "No open agents" : "All agents hidden"
        empty.isHidden = !next.isEmpty
        scroll.isHidden = next.isEmpty

        if visible.count == next.count, zip(visible, next).allSatisfy({
            $0.id == $1.id && $0.pane === $1.pane
        }) {
            for (card, entry) in zip(cards, next) { card.title.stringValue = entry.title }
            visible = next
            return
        }

        for row in grid.arrangedSubviews { row.removeFromSuperview() }
        visible = next
        cards = next.map { entry in
            AgentPreviewCard(entry: entry,
                             open: { [weak self] in self?.onOpenSession?(entry.id) },
                             hide: { [weak self] in self?.hide(entry.id) })
        }
        for index in stride(from: 0, to: cards.count, by: 2) {
            let pair = Array(cards[index..<min(index + 2, cards.count)])
            let row = NSStackView(views: pair)
            row.distribution = .fillEqually
            row.spacing = 12
            grid.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
            if cards.count <= 2 {
                row.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor, constant: -14).isActive = true
            } else {
                row.heightAnchor.constraint(equalToConstant: 360).isActive = true
            }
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

private final class AgentPreviewCard: NSView {
    let title: NSTextField
    let preview: TerminalView
    private let open: () -> Void
    private let hide: () -> Void

    init(entry: AgentOverviewEntry, open: @escaping () -> Void, hide: @escaping () -> Void) {
        title = WorkspaceTheme.label(entry.title, weight: .semibold)
        preview = entry.pane.makePreview()
        self.open = open
        self.hide = hide
        super.init(frame: .zero)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        layer?.borderColor = WorkspaceTheme.border.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 4
        layer?.masksToBounds = true

        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let openButton = WorkspaceButton("Open")
        openButton.target = self
        openButton.action = #selector(openTerminal)
        let hideButton = WorkspaceButton("Hide")
        hideButton.target = self
        hideButton.action = #selector(hideTerminal)
        let actions = NSStackView(views: [openButton, hideButton])
        actions.spacing = 6

        for child in [title, actions, preview] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            title.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),
            title.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            actions.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            preview.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 6),
            preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            preview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            preview.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func openTerminal() { open() }
    @objc private func hideTerminal() { hide() }
}
