import AppUI
import RemoteSSH
import AppKit

/// Takes the place of the project tree while the Kanban is open: its machine, then one row per project.
public final class KanbanFilterView: NSView {
    struct Row {
        let id: UUID?
        let name: String
        let color: NSColor
        let sign: ActivitySign
    }

    var onSelect: ((UUID?) -> Void)?
    var menuForProject: ((UUID) -> NSMenu?)?
    public let machineSelector: NSPopUpButton = WorkspacePopUpButton()
    public private(set) var rowButtons: [KanbanFilterButton] = []
    private let list = NSStackView()
    private let scroll = NSScrollView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("kanban.filter")
        machineSelector.toolTip = "Machine du Kanban"
        machineSelector.setAccessibilityLabel("Machine du Kanban")
        machineSelector.setAccessibilityIdentifier("kanban.machineSelector")
        machineSelector.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        list.setAccessibilityLabel("Projets du Kanban")
        let document = ChatFlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let content = NSStackView(views: [machineSelector, scroll])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.detachesHiddenViews = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            machineSelector.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
        ])
    }

    public required init?(coder: NSCoder) { nil }

    func update(_ rows: [Row], selected: UUID?) {
        // Rows are reused while the projects stay the same: the focused one keeps the keyboard.
        if rowButtons.map(\.projectID) != rows.map(\.id) {
            rowButtons.forEach { $0.removeFromSuperview() }
            rowButtons = rows.map { row in
                let button = KanbanFilterButton(projectID: row.id)
                button.target = self
                button.action = #selector(choose(_:))
                button.menuProvider = { [weak self] in row.id.flatMap { self?.menuForProject?($0) } }
                list.addArrangedSubview(button)
                button.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
                return button
            }
        }
        for (button, row) in zip(rowButtons, rows) { button.show(row, selected: row.id == selected) }
    }

    @objc private func choose(_ sender: KanbanFilterButton) { onSelect?(sender.projectID) }
}

public final class KanbanFilterButton: NSButton {
    public let projectID: UUID?
    public let signView = ActivitySignView()
    public private(set) var isSelected = false
    var menuProvider: (() -> NSMenu?)?
    private var color = NSColor.clear
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(projectID: UUID?) {
        self.projectID = projectID
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryPushIn)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        signView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(signView)
        NSLayoutConstraint.activate([
            signView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            signView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ row: KanbanFilterView.Row, selected: Bool) {
        title = row.name
        color = row.color
        signView.sign = row.sign
        isSelected = selected
        let state: String
        switch row.sign {
        case .waiting: state = ", une tâche attend une réponse"
        case .paused: state = ", en pause"
        case .working, .none: state = ""
        }
        toolTip = row.name + state
        setAccessibilityLabel(row.name + state)
        setAccessibilityValue(selected ? 1 : 0)
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 30) }

    public override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    public override func mouseEntered(with event: NSEvent) { hover = true }
    public override func mouseExited(with event: NSEvent) { hover = false }

    public override var focusRingMaskBounds: NSRect { bounds }
    public override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    public override func draw(_ dirtyRect: NSRect) {
        if isSelected || hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 8, y: bounds.midY - 4.5, width: 9, height: 9), xRadius: 3, yRadius: 3).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(13, weight: isSelected ? .semibold : .regular),
            .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph,
        ]
        let size = (title as NSString).size(withAttributes: attributes)
        let trailing: CGFloat = signView.sign == .none ? 8 : 26
        (title as NSString).draw(in: NSRect(x: 25, y: ((bounds.height - size.height) / 2).rounded(),
                                            width: max(0, bounds.width - 25 - trailing), height: size.height),
                                 withAttributes: attributes)
    }
}
