import AppUI
import AppKit

public enum KanbanNavigationDirection {
    case up, down, left, right
}

/// What a card can ask the board to do.
public struct KanbanCardActions {
    /// The flag tells whether the keyboard opened the card.
    public var open: (KanbanTicket, Bool) -> Void = { _, _ in }
    public var reply: (KanbanTicket) -> Void = { _ in }
    public var setPaused: (UUID, Bool) -> Void = { _, _ in }
    public var resume: (UUID) -> Void = { _ in }
    public var move: (UUID, KanbanStatus) -> Void = { _, _ in }
    public var reorder: (UUID, Int) -> Void = { _, _ in }
    public var delete: (UUID) -> Void = { _ in }
    public var openURL: (URL) -> Void = { _ in }
    public var navigate: (UUID, KanbanNavigationDirection) -> Void = { _, _ in }
    public var keyboardMove: (UUID, KanbanNavigationDirection) -> Void = { _, _ in }
    public var compose: (KanbanStatus) -> Void = { _ in }

    public init() {}
}

extension KanbanTicket {
    /// Finished and refused tasks no longer ask for anything.
    var awaitsUser: Bool { hasAttentionState && status != .done && status != .rejected }

    /// The single sign of a task. `isHalted` is true when its project or SoftwareFactory is paused.
    func activitySign(isHalted: Bool) -> ActivitySign {
        if paused { return .paused }
        if awaitsUser { return .waiting }
        if !isHalted, jobID != nil, status == .inProgress || status == .merge { return .working }
        return .none
    }

    var webLinks: [(label: String, url: URL)] {
        effectivePRURLs.compactMap { raw in
            Self.validWebURL(raw).map { (Self.shortPRLabel(for: raw), $0) }
        }
    }
}

/// A light card: title, project, pull request and one sign. Everything else lives in the task panel.
public final class KanbanCardView: NSView, NSDraggingSource {
    public static let dragPasteboardType = NSPasteboard.PasteboardType("com.agentdouble.termia.kanban-ticket")

    public let ticket: KanbanTicket
    public var actions = KanbanCardActions()
    public let signView: ActivitySignView
    public let moreButton: WorkspaceButton
    public private(set) var prButtons: [NSButton] = []
    public private(set) var projectLabel: NSTextField?
    var isSelected = false { didSet { updateBorder() } }

    private let positionInColumn: Int
    private let columnCount: Int
    private let moreBackground = NSView()
    private var trackingArea: NSTrackingArea?
    private var hovered = false { didSet { updateBorder() } }
    private var isFocused = false { didSet { updateBorder() } }
    private var mouseDownPoint: NSPoint?
    private var didDrag = false

    public init(
        ticket: KanbanTicket,
        showProject: Bool,
        projectColor: KanbanProjectColor? = nil,
        isHalted: Bool = false,
        positionInColumn: Int = 0,
        columnCount: Int = 1
    ) {
        self.ticket = ticket
        self.positionInColumn = positionInColumn
        self.columnCount = columnCount
        signView = ActivitySignView(ticket.activitySign(isHalted: isHalted))
        moreButton = WorkspaceButton(symbol: "ellipsis", help: "Autres actions")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        let title = WorkspaceTheme.label(
            ticket.title, size: 13, color: ticket.paused ? WorkspaceTheme.muted : WorkspaceTheme.text, weight: .medium
        )
        title.maximumNumberOfLines = 3
        title.usesSingleLineMode = false
        title.cell?.wraps = true
        title.cell?.truncatesLastVisibleLine = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [title])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        title.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let details = makeDetails(showProject: showProject, projectColor: projectColor) {
            stack.addArrangedSubview(details)
            details.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        moreButton.setAccessibilityLabel("Autres actions pour \(ticket.title)")
        moreButton.target = self
        moreButton.action = #selector(showMore)
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(moreBackground, color: WorkspaceTheme.sidebar)
        moreBackground.layer?.cornerRadius = 5
        moreBackground.translatesAutoresizingMaskIntoConstraints = false
        moreBackground.addSubview(moreButton)
        addSubview(moreBackground)

        let stackTrailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
        stackTrailing.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stackTrailing,
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
            moreBackground.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            moreBackground.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            moreButton.leadingAnchor.constraint(equalTo: moreBackground.leadingAnchor),
            moreButton.trailingAnchor.constraint(equalTo: moreBackground.trailingAnchor),
            moreButton.topAnchor.constraint(equalTo: moreBackground.topAnchor),
            moreButton.bottomAnchor.constraint(equalTo: moreBackground.bottomAnchor),
        ])
        updateBorder()

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityRoleDescription("Tâche")
        setAccessibilityLabel(ticket.title)
        setAccessibilityValue(Self.accessibilitySummary(for: ticket, showProject: showProject))
        setAccessibilityHelp("Entrée ouvre la tâche. Les flèches parcourent le tableau, Option et les flèches la déplacent.")
        setAccessibilityIdentifier("kanban.card.\(ticket.id.uuidString)")
        toolTip = [ticket.title, ticket.error ?? ticket.progress, ticket.displayProjectName]
            .compactMap { KanbanTicket.cleanedOptional($0) }
            .joined(separator: "\n")
    }

    public required init?(coder: NSCoder) { nil }

    private func makeDetails(showProject: Bool, projectColor: KanbanProjectColor?) -> NSView? {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        if showProject, let name = ticket.displayProjectName {
            if let projectColor {
                let swatch = NSImageView(image: projectColor.tileImage(size: 8))
                swatch.setAccessibilityElement(false)
                swatch.setContentHuggingPriority(.required, for: .horizontal)
                swatch.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(swatch)
            }
            let label = WorkspaceTheme.label(name, size: 12, color: WorkspaceTheme.muted)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(label)
            projectLabel = label
        }
        for link in ticket.webLinks.prefix(2) {
            let button = KanbanLinkButton(title: link.label.replacingOccurrences(of: "PR #", with: "#"), url: link.url, size: 12)
            button.onOpen = { [weak self] in self?.actions.openURL($0) }
            prButtons.append(button)
            row.addArrangedSubview(button)
        }
        guard !row.arrangedSubviews.isEmpty || signView.sign != .none else { return nil }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(signView)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 16).isActive = true
        return row
    }

    public static func accessibilitySummary(for ticket: KanbanTicket, showProject: Bool) -> String {
        var parts = [ticket.status.title]
        if ticket.paused { parts.append("en pause") }
        if ticket.awaitsUser {
            parts.append(ticket.error.map { "en attente de réponse : \($0)" } ?? "en attente de réponse")
        } else if let progress = KanbanTicket.cleanedOptional(ticket.progress) {
            parts.append(progress)
        }
        if showProject, let project = ticket.displayProjectName { parts.append("projet \(project)") }
        parts += ticket.webLinks.map(\.label)
        return parts.joined(separator: ", ")
    }

    // MARK: - Focus and hover

    public override var acceptsFirstResponder: Bool { true }
    public override var canBecomeKeyView: Bool { true }
    public override var focusRingMaskBounds: NSRect { bounds }

    public override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
    }

    public override func becomeFirstResponder() -> Bool {
        isFocused = true
        scrollToVisible(bounds)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        isFocused = false
        return true
    }

    private func updateBorder() {
        layer?.borderWidth = isFocused ? 1.5 : 1
        let resting = hovered || isSelected ? WorkspaceTheme.muted : WorkspaceTheme.border
        WorkspaceTheme.setBorder(self, color: isFocused ? WorkspaceTheme.spark : resting)
        moreBackground.alphaValue = hovered || isFocused ? 1 : 0
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        trackingArea = area
        addTrackingArea(area)
    }

    public override func mouseEntered(with event: NSEvent) { hovered = true }
    public override func mouseExited(with event: NSEvent) { hovered = false }

    // MARK: - Mouse and keyboard

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didDrag = false
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let origin = mouseDownPoint, !didDrag else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= 5 else { return }
        didDrag = true

        let item = NSPasteboardItem()
        item.setString(ticket.id.uuidString, forType: Self.dragPasteboardType)
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(rep)
            dragItem.setDraggingFrame(bounds, contents: image)
        } else {
            dragItem.setDraggingFrame(bounds, contents: nil)
        }
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    public override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil; didDrag = false }
        guard mouseDownPoint != nil, !didDrag, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        actions.open(ticket, false)
    }

    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    public override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if modifiers.isEmpty, isReturn || event.keyCode == 49 { return actions.open(ticket, true) }
        if modifiers == .control, isReturn { return showMore() }
        if let direction = Self.arrowDirection(for: event.keyCode) {
            if modifiers.isEmpty { return actions.navigate(ticket.id, direction) }
            if modifiers == .option { return actions.keyboardMove(ticket.id, direction) }
        }
        if modifiers == .command, event.keyCode == 51 || event.keyCode == 117 { return actions.delete(ticket.id) }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "o", let link = ticket.webLinks.first {
            return actions.openURL(link.url)
        }
        if modifiers.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "n" { return actions.compose(ticket.status) }
        super.keyDown(with: event)
    }

    private static func arrowDirection(for keyCode: UInt16) -> KanbanNavigationDirection? {
        switch keyCode {
        case 126: return .up
        case 125: return .down
        case 123: return .left
        case 124: return .right
        default: return nil
        }
    }

    // MARK: - Actions

    @objc private func showMore() {
        let menu = makeContextMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: moreButton)
    }

    public override func menu(for event: NSEvent) -> NSMenu? { makeContextMenu() }

    public func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        let ticket = self.ticket, actions = self.actions
        menu.addItem(ActionMenuItem("Répondre") { actions.reply(ticket) })
        if let pause = pauseAction { menu.addItem(ActionMenuItem(pause.title, handler: pause.run)) }
        let move = menu.addItem(withTitle: "Déplacer vers", action: nil, keyEquivalent: "")
        move.submenu = NSMenu(title: "Déplacer vers")
        for status in KanbanStatus.allCases where status != ticket.status {
            move.submenu?.addItem(ActionMenuItem(status.title) { actions.move(ticket.id, status) })
        }
        for link in ticket.webLinks {
            menu.addItem(ActionMenuItem("Ouvrir \(link.label)") { actions.openURL(link.url) })
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Supprimer…") { actions.delete(ticket.id) })
        return menu
    }

    /// A blocked task resumes its agent; any other active task toggles its own pause.
    private var pauseAction: (title: String, run: () -> Void)? {
        let ticket = self.ticket, actions = self.actions
        if ticket.canResumeBlocked { return ("Reprendre", { actions.resume(ticket.id) }) }
        guard ticket.supportsCardPause else { return nil }
        return (ticket.paused ? "Reprendre" : "Mettre en pause", { actions.setPaused(ticket.id, !ticket.paused) })
    }

    public override func accessibilityPerformPress() -> Bool {
        actions.open(ticket, true)
        return true
    }

    public override func accessibilityPerformShowMenu() -> Bool {
        showMore()
        return true
    }

    public override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let ticket = self.ticket, actions = self.actions
        func action(_ name: String, _ run: @escaping () -> Void) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: name) { run(); return true }
        }
        var result = [action("Répondre") { actions.reply(ticket) }]
        if let pause = pauseAction { result.append(action(pause.title, pause.run)) }
        for status in KanbanStatus.allCases where status != ticket.status {
            result.append(action("Déplacer vers \(status.title)") { actions.move(ticket.id, status) })
        }
        if positionInColumn > 0 {
            let target = positionInColumn - 1
            result.append(action("Monter") { actions.reorder(ticket.id, target) })
        }
        if positionInColumn + 1 < columnCount {
            let target = positionInColumn + 1
            result.append(action("Descendre") { actions.reorder(ticket.id, target) })
        }
        for link in ticket.webLinks { result.append(action("Ouvrir \(link.label)") { actions.openURL(link.url) }) }
        result.append(action("Supprimer") { actions.delete(ticket.id) })
        return result
    }
}

/// Plain text link that underlines on hover.
final class KanbanLinkButton: NSButton {
    var onOpen: ((URL) -> Void)?
    private let url: URL
    private let size: CGFloat
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, url: URL, size: CGFloat) {
        self.url = url
        self.size = size
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = url.absoluteString
        setAccessibilityRole(.link)
        setAccessibilityLabel("Ouvrir \(title)")
        target = self
        action = #selector(open)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    private var attributes: [NSAttributedString.Key: Any] {
        [.font: WorkspaceTheme.ui(size), .foregroundColor: hovered ? WorkspaceTheme.text : WorkspaceTheme.muted,
         .underlineStyle: hovered ? NSUnderlineStyle.single.rawValue : 0]
    }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: attributes)
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        (title as NSString).draw(at: .zero, withAttributes: attributes)
    }

    @objc private func open() { onOpen?(url) }
}
