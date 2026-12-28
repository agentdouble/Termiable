import AppKit
import AppUI

/// Past CTO conversations, most recent first: pick one to reopen and continue, or forget old ones.
final class CTOHistoryPopoverController: NSViewController {
    var onSelect: ((ChatableArchivedConversation) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onClearAll: (() -> Void)?

    private static let width: CGFloat = 360
    private static let maxListHeight: CGFloat = 340

    private(set) var rows: [CTOHistoryRow] = []
    let clearButton = WorkspaceButton("Tout effacer")
    let emptyLabel = WorkspaceTheme.label("Aucune conversation enregistrée", size: 12, color: WorkspaceTheme.muted)

    private var conversations: [ChatableArchivedConversation]
    private var currentThreadID: UUID
    private var isConfirmingClear = false
    private let list = NSStackView()
    private let scrollView = NSScrollView()
    private var listHeight: NSLayoutConstraint?

    init(conversations: [ChatableArchivedConversation], currentThreadID: UUID) {
        self.conversations = conversations
        self.currentThreadID = currentThreadID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        root.setAccessibilityIdentifier("chatable.cto.history.popover")
        view = root

        clearButton.outlined = false
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        clearButton.setAccessibilityIdentifier("chatable.cto.history.clear")
        let header = CTOSettingsRow.line([CTOSettingsRow.title("Historique"), NSView(), clearButton])
        header.translatesAutoresizingMaskIntoConstraints = false

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        let document = ChatFlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = document
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.setAccessibilityIdentifier("chatable.cto.history.empty")

        root.addSubview(header)
        root.addSubview(scrollView)
        root.addSubview(emptyLabel)
        let listHeight = scrollView.heightAnchor.constraint(equalToConstant: 0)
        self.listHeight = listHeight
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.width),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            listHeight,
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
            emptyLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
        ])
        render()
    }

    func update(conversations: [ChatableArchivedConversation], currentThreadID: UUID) {
        guard conversations != self.conversations || currentThreadID != self.currentThreadID else { return }
        self.conversations = conversations
        self.currentThreadID = currentThreadID
        if isViewLoaded { render() }
    }

    private func render() {
        rows.forEach { $0.removeFromSuperview() }
        rows = conversations.map { conversation in
            let isCurrent = conversation.id == currentThreadID
            let row = CTOHistoryRow(conversation: conversation, isCurrent: isCurrent)
            row.onPress = { [weak self] in self?.onSelect?(conversation) }
            row.onRemove = { [weak self] in self?.onRemove?(conversation.id) }
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            return row
        }
        let isEmpty = conversations.isEmpty
        clearButton.isHidden = isEmpty
        emptyLabel.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
        setConfirmingClear(false)
        listHeight?.constant = isEmpty ? 36 : min(Self.maxListHeight, list.fittingSize.height)
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    private func setConfirmingClear(_ confirming: Bool) {
        isConfirmingClear = confirming
        clearButton.title = confirming ? "Confirmer l’effacement" : "Tout effacer"
    }

    @objc private func clearTapped() {
        if isConfirmingClear { onClearAll?() } else { setConfirmingClear(true) }
    }
}

final class CTOHistoryRow: CTOWorkerSurface {
    let conversation: ChatableArchivedConversation
    let isCurrent: Bool
    var onRemove: (() -> Void)?

    let titleLabel: NSTextField
    let dateLabel: NSTextField
    let removeButton = WorkspaceButton(symbol: "trash", help: "Supprimer de l’historique", symbolSize: 11)

    init(conversation: ChatableArchivedConversation, isCurrent: Bool) {
        self.conversation = conversation
        self.isCurrent = isCurrent
        let displayTitle = conversation.displayTitle
        self.titleLabel = WorkspaceTheme.label(displayTitle, size: 12.5, color: WorkspaceTheme.text, weight: isCurrent ? .medium : .regular)
        let age = Self.relativeDateString(for: conversation.updatedAt)
        self.dateLabel = WorkspaceTheme.label(age, size: 11, color: WorkspaceTheme.muted)
        super.init(cornerRadius: 7)

        let icon = NSImageView()
        icon.image = WorkspaceTheme.symbol(
            isCurrent ? "checkmark" : "bubble.left",
            size: isCurrent ? 11 : 12,
            color: isCurrent ? WorkspaceTheme.accent : WorkspaceTheme.muted
        )
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        dateLabel.setContentHuggingPriority(.required, for: .horizontal)

        removeButton.isHidden = isCurrent
        removeButton.alphaValue = 0
        removeButton.target = self
        removeButton.action = #selector(removeTapped)

        let row = NSStackView(views: [icon, titleLabel, NSView(), dateLabel, removeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.detachesHiddenViews = false
        row.setCustomSpacing(8, after: icon)
        row.setCustomSpacing(8, after: titleLabel)
        row.setCustomSpacing(4, after: dateLabel)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            icon.widthAnchor.constraint(equalToConstant: 14),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        toolTip = "\(displayTitle)\n\(Self.fullDateString(for: conversation.updatedAt)) · \(conversation.agent.title)"
        setAccessibilityIdentifier("chatable.cto.history.row.\(conversation.id.uuidString)")
        setAccessibilityLabel(isCurrent ? "\(displayTitle), en cours, \(age)" : "\(displayTitle), \(age)")
        setAccessibilityChildren(isCurrent ? [] : [removeButton])
    }

    required init?(coder: NSCoder) { nil }

    override func hoverChanged() {
        WorkspaceTheme.fill(self, color: isHovered ? WorkspaceTheme.selected : .clear)
        if !isCurrent {
            removeButton.alphaValue = isHovered ? 1 : 0
        }
    }

    @objc private func removeTapped() { onRemove?() }

    static func relativeDateString(for date: Date, now: Date = Date()) -> String {
        if date.timeIntervalSince(now) > -60 {
            return "à l’instant"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: date, relativeTo: now)
    }

    private static func fullDateString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
