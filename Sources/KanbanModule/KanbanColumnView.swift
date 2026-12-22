import AppUI
import AppKit

/// A frameless column. Empty ones shrink to a strip that still accepts cards and opens on click.
final class KanbanColumnView: NSView {
    static let stripWidth: CGFloat = 34
    static let minimumWidth: CGFloat = 184
    static let maximumWidth: CGFloat = 380

    let status: KanbanStatus
    var onCompose: (() -> Void)?
    var onOpen: (() -> Void)?
    var onDropTicket: ((UUID, KanbanStatus, Int?) -> Void)?

    private(set) var isNarrow = false
    private(set) var cardViews: [KanbanCardView] = []
    let strip: KanbanColumnStrip
    private(set) var composer: NSView?
    private let header = NSView()
    private let countLabel = WorkspaceTheme.label("", size: 13, color: WorkspaceTheme.muted)
    private let scroll = KanbanColumnScrollView()
    private let documentView = KanbanDoubleClickView()
    private let cardsStack = NSStackView()
    private var wideConstraints: [NSLayoutConstraint] = []
    private var narrowConstraints: [NSLayoutConstraint] = []
    private var isDropHighlighted = false { didSet { updateBorder() } }

    var bodyDocumentView: NSView { documentView }

    init(status: KanbanStatus) {
        self.status = status
        strip = KanbanColumnStrip(title: status.title)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        updateBorder()
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("kanban.column.\(status.rawValue)")

        let title = WorkspaceTheme.label(status.title, size: 13, color: WorkspaceTheme.text, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        cardsStack.orientation = .vertical
        cardsStack.alignment = .leading
        cardsStack.spacing = 8
        documentView.shouldIgnoreDoubleClick = { [weak self] point in
            guard let self else { return false }
            return self.cardsStack.arrangedSubviews.contains { $0.bounds.contains($0.convert(point, from: self.documentView)) }
        }
        documentView.onDoubleClick = { [weak self] in self?.onCompose?() }
        scroll.documentView = documentView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        strip.target = self
        strip.action = #selector(open)
        strip.setAccessibilityIdentifier("kanban.column.\(status.rawValue).open")

        for (child, parent) in [(header, self), (title, header), (countLabel, header), (scroll, self),
                                (cardsStack, documentView), (strip, self)] as [(NSView, NSView)] {
            child.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(child)
        }
        documentView.translatesAutoresizingMaskIntoConstraints = false

        let clip = scroll.contentView
        let fitHeight = documentView.heightAnchor.constraint(equalTo: scroll.heightAnchor)
        fitHeight.priority = NSLayoutConstraint.Priority(200)
        let cardsTrailing = cardsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor)
        cardsTrailing.priority = NSLayoutConstraint.Priority(999)
        let documentWidth = documentView.widthAnchor.constraint(equalTo: clip.widthAnchor)
        documentWidth.priority = NSLayoutConstraint.Priority(999)
        wideConstraints = [
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 2),
            title.topAnchor.constraint(equalTo: header.topAnchor, constant: 5),
            countLabel.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 7),
            countLabel.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            countLabel.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -2),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentWidth,
            documentView.heightAnchor.constraint(greaterThanOrEqualTo: scroll.heightAnchor),
            fitHeight,
            cardsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            cardsTrailing,
            cardsStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            cardsStack.bottomAnchor.constraint(lessThanOrEqualTo: documentView.bottomAnchor, constant: -10),
        ]
        narrowConstraints = [
            strip.leadingAnchor.constraint(equalTo: leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: trailingAnchor),
            strip.topAnchor.constraint(equalTo: topAnchor),
            strip.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        applyNarrow()
        registerForDraggedTypes([KanbanCardView.dragPasteboardType])
    }

    required init?(coder: NSCoder) { nil }

    func setNarrow(_ narrow: Bool) {
        guard narrow != isNarrow else { return }
        isNarrow = narrow
        applyNarrow()
    }

    func setComposer(_ view: NSView?) {
        composer?.removeFromSuperview()
        composer = view
        guard let view else { return }
        cardsStack.insertArrangedSubview(view, at: 0)
        fillWidth(view)
    }

    func update(cards: [KanbanCardView]) {
        cardViews.forEach { $0.removeFromSuperview() }
        cardViews = cards
        for card in cards {
            cardsStack.addArrangedSubview(card)
            fillWidth(card)
        }
        countLabel.stringValue = cards.isEmpty ? "" : "\(cards.count)"
        let count = cards.count == 1 ? "1 tâche" : "\(cards.count) tâches"
        countLabel.setAccessibilityLabel(count)
        setAccessibilityLabel("\(status.title), \(count)")
    }

    private func fillWidth(_ view: NSView) {
        let width = view.widthAnchor.constraint(equalTo: cardsStack.widthAnchor)
        width.priority = NSLayoutConstraint.Priority(999)
        width.isActive = true
    }

    private func applyNarrow() {
        header.isHidden = isNarrow
        scroll.isHidden = isNarrow
        strip.isHidden = !isNarrow
        NSLayoutConstraint.deactivate(isNarrow ? wideConstraints : narrowConstraints)
        NSLayoutConstraint.activate(isNarrow ? narrowConstraints : wideConstraints)
    }

    private func updateBorder() {
        layer?.borderWidth = isDropHighlighted ? 2 : 0
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.spark)
    }

    @objc private func open() { onOpen?() }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, !isNarrow {
            onCompose?()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        menu.addItem(ActionMenuItem("Nouvelle tâche") { [weak self] in self?.onCompose?() })
        return menu
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "Nouvelle tâche dans \(status.title)") { [weak self] in
            self?.onCompose?()
            return true
        }]
    }

    // MARK: - Drag and drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard ticketID(from: sender) != nil else { return [] }
        isDropHighlighted = true
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        ticketID(from: sender) != nil ? .move : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { isDropHighlighted = false }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { isDropHighlighted = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropHighlighted = false
        guard let id = ticketID(from: sender) else { return false }
        if isNarrow {
            onDropTicket?(id, status, nil)
            return true
        }
        let point = cardsStack.convert(sender.draggingLocation, from: nil)
        let flipped = cardsStack.isFlipped
        var target = cardViews.firstIndex { flipped ? point.y < $0.frame.midY : point.y > $0.frame.midY }
        if let rawIndex = target, let source = cardViews.firstIndex(where: { $0.ticket.id == id }), source < rawIndex {
            target = rawIndex - 1
        }
        onDropTicket?(id, status, target)
        return true
    }

    private func ticketID(from info: NSDraggingInfo) -> UUID? {
        info.draggingPasteboard.string(forType: KanbanCardView.dragPasteboardType).flatMap(UUID.init(uuidString:))
    }
}

/// The narrow form of an empty column, with its title running downwards.
final class KanbanColumnStrip: NSButton {
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = "Déplier \(title)"
        setAccessibilityLabel("Déplier \(title)")
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: KanbanColumnView.stripWidth, height: NSView.noIntrinsicMetric) }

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
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        WorkspaceTheme.sidebar.setFill()
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        shape.fill()
        if hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            shape.fill()
        }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(12), .foregroundColor: hover ? WorkspaceTheme.text : WorkspaceTheme.muted,
        ]
        let size = (title as NSString).size(withAttributes: attributes)
        context.saveGState()
        context.translateBy(x: bounds.midX, y: isFlipped ? 11 : bounds.maxY - 11)
        context.rotate(by: isFlipped ? .pi / 2 : -.pi / 2)
        (title as NSString).draw(at: NSPoint(x: 0, y: -size.height / 2), withAttributes: attributes)
        context.restoreGState()
    }
}
