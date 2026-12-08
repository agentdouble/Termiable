import AppKit

/// Flipped document view so chat messages flow top-to-bottom naturally inside an `NSScrollView`.
final class ChatFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Auto-sizing Markdown text view backed by `KanbanMarkdownTextView` + `KanbanMarkdownRenderer`.
final class ChatMarkdownView: NSView, NSTextViewDelegate {
    var onOpenURL: ((URL) -> Void)?

    private let textView = KanbanMarkdownTextView()
    private var heightConstraint: NSLayoutConstraint?
    private var rawMarkdown = ""
    private var lastMeasuredWidth: CGFloat = 0
    private var textColor: NSColor
    private var fontSize: CGFloat

    init(fontSize: CGFloat = 13.5, textColor: NSColor = WorkspaceTheme.text) {
        self.fontSize = fontSize
        self.textColor = textColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.linkTextAttributes = [
            .foregroundColor: WorkspaceTheme.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textView)

        let height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .init(999)
        heightConstraint = height

        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setMarkdown(_ markdown: String) {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != rawMarkdown || (trimmed.isEmpty && (textView.textStorage?.length ?? 0) > 0) else {
            return
        }
        rawMarkdown = trimmed
        let style = KanbanMarkdownRenderer.Style(
            baseFontSize: fontSize,
            treatFirstLineAsTitle: false,
            textColor: textColor
        )
        let rendered = KanbanMarkdownRenderer.render(trimmed, style: style)
        textView.textStorage?.setAttributedString(rendered)
        textView.needsDisplay = true
        recalculateHeight(force: true)
    }

    override func layout() {
        super.layout()
        recalculateHeight(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let current = rawMarkdown
        rawMarkdown = ""
        setMarkdown(current)
    }

    private func recalculateHeight(force: Bool) {
        let width = bounds.width > 20 ? bounds.width : 540
        if let container = textView.textContainer, abs(container.containerSize.width - width) > 0.5 {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        guard force || abs(width - lastMeasuredWidth) > 1 else { return }
        lastMeasuredWidth = width
        guard let storage = textView.textStorage, storage.length > 0 else {
            heightConstraint?.constant = 0
            return
        }
        let measured = KanbanMarkdownRenderer.measuredHeight(
            for: storage,
            width: width,
            inset: .zero
        )
        let target = max(18, ceil(measured) + 2)
        if abs((heightConstraint?.constant ?? 0) - target) > 0.5 {
            heightConstraint?.constant = target
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url: URL?
        if let direct = link as? URL {
            url = direct
        } else if let str = link as? String {
            url = URL(string: str)
        } else {
            url = nil
        }
        guard let url else { return false }
        if KanbanTicket.validWebURL(url.absoluteString) != nil {
            onOpenURL?(url)
            return true
        }
        if url.isFileURL {
            NSWorkspace.shared.open(url)
            return true
        }
        return false
    }
}

/// Interactive inline card displayed in a Chat response for a newly created Kanban ticket.
final class ChatTicketCardView: NSView {
    let ticket: ChatCreatedTicketRef
    private let color: KanbanProjectColor
    var onOpen: ((UUID) -> Void)?

    private var hover = false { didSet { needsDisplay = true; updateOpenIcon() } }
    private var tracking: NSTrackingArea?
    private let openIcon = NSImageView()

    init(ticket: ChatCreatedTicketRef, color: KanbanProjectColor) {
        self.ticket = ticket
        self.color = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityRole(.button)
        setAccessibilityLabel("Ouvrir le ticket Kanban \(ticket.title)")
        setAccessibilityIdentifier("chat.ticketCard.\(ticket.id.uuidString)")
        toolTip = "Ouvrir dans le Kanban"

        let metaRow = NSStackView()
        metaRow.orientation = .horizontal
        metaRow.alignment = .centerY
        metaRow.spacing = 6
        metaRow.translatesAutoresizingMaskIntoConstraints = false

        let swatch = NSImageView(image: color.swatchImage(size: 8))
        swatch.setContentHuggingPriority(.required, for: .horizontal)
        metaRow.addArrangedSubview(swatch)

        let projectName = ticket.projectName ?? "Kanban"
        let projectLabel = WorkspaceTheme.label(projectName, size: 11, color: color.label, weight: .semibold)
        projectLabel.lineBreakMode = .byTruncatingTail
        metaRow.addArrangedSubview(projectLabel)

        let statusBadge = ChatBadgeLabel(text: ticket.status.shortTitle, accent: color.accent)
        metaRow.addArrangedSubview(statusBadge)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        metaRow.addArrangedSubview(spacer)

        openIcon.image = WorkspaceTheme.symbol("arrow.up.right", size: 10.5, weight: .semibold, color: WorkspaceTheme.muted)
        openIcon.setContentHuggingPriority(.required, for: .horizontal)
        metaRow.addArrangedSubview(openIcon)

        let titleLabel = WorkspaceTheme.label(ticket.title, size: 13, color: WorkspaceTheme.text, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = true

        let contentStack = NSStackView(views: [metaRow, titleLabel])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 4
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let snippet = ticket.description
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !snippet.isEmpty {
            let descLabel = WorkspaceTheme.label(snippet, size: 12, color: WorkspaceTheme.muted, weight: .regular)
            descLabel.maximumNumberOfLines = 2
            descLabel.lineBreakMode = .byTruncatingTail
            descLabel.cell?.wraps = true
            contentStack.addArrangedSubview(descLabel)
            descLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        addSubview(contentStack)
        NSLayoutConstraint.activate([
            metaRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            titleLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        hover = true
        NSCursor.pointingHand.push()
    }

    override func mouseExited(with event: NSEvent) {
        if hover { NSCursor.pop() }
        hover = false
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onOpen?(ticket.id)
        }
    }

    private func updateOpenIcon() {
        openIcon.image = WorkspaceTheme.symbol(
            "arrow.up.right",
            size: 10.5,
            weight: .semibold,
            color: hover ? color.accent : WorkspaceTheme.muted
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let cardRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: cardRect, xRadius: 8, yRadius: 8)
        color.cardFill.setFill()
        path.fill()
        (hover ? color.accent : color.cardBorder).setStroke()
        path.lineWidth = 1
        path.stroke()

        let barRect = NSRect(x: 4, y: 7, width: 3, height: max(8, bounds.height - 14))
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5)
        color.accent.setFill()
        barPath.fill()
    }
}

private final class ChatBadgeLabel: NSView {
    private let label: NSTextField
    private let accent: NSColor

    init(text: String, accent: NSColor) {
        self.accent = accent
        self.label = WorkspaceTheme.label(text, size: 10.5, color: accent, weight: .semibold)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        accent.withAlphaComponent(0.14).setFill()
        path.fill()
        accent.withAlphaComponent(0.35).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Renders one user or assistant message in the chat transcript, supporting live streaming updates.
final class ChatMessageRowView: NSView {
    let messageID: UUID
    let role: ChatMessage.Role
    var onOpenTicket: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onRetry: (() -> Void)?

    private let markdownView = ChatMarkdownView()
    private let activityLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)
    private let ticketsStack = NSStackView()
    private let errorContainer = NSView()
    private let errorLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.attention, weight: .regular)
    private let retryButton = WorkspaceButton("Réessayer")

    init(
        message: ChatMessage,
        projectColor: KanbanProjectColor?,
        colorResolver: KanbanProjectPaletteResolver,
        isStreaming: Bool = false,
        activity: String? = nil,
        canRetry: Bool = false
    ) {
        self.messageID = message.id
        self.role = message.role
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        markdownView.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }

        switch message.role {
        case .user:
            buildUserLayout(message: message, projectColor: projectColor)
        case .assistant:
            buildAssistantLayout(
                message: message,
                colorResolver: colorResolver,
                isStreaming: isStreaming,
                activity: activity,
                canRetry: canRetry
            )
        }
    }

    required init?(coder: NSCoder) { nil }

    func updateStreaming(markdown: String, activity: String?) {
        guard role == .assistant else { return }
        let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        markdownView.isHidden = cleaned.isEmpty

        if let activity, !activity.isEmpty {
            activityLabel.stringValue = activity
            activityLabel.isHidden = false
        } else if cleaned.isEmpty {
            activityLabel.stringValue = "Réflexion…"
            activityLabel.isHidden = false
        } else {
            activityLabel.stringValue = ""
            activityLabel.isHidden = true
        }
    }

    private func buildUserLayout(message: ChatMessage, projectColor: KanbanProjectColor?) {
        let bubble = NSView()
        bubble.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(bubble, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(bubble, color: WorkspaceTheme.border)
        bubble.layer?.borderWidth = 1
        bubble.layer?.cornerRadius = 10

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let projectName = message.selectedProjectName, !projectName.isEmpty {
            let color = projectColor ?? .cobalt
            let pillRow = NSStackView()
            pillRow.orientation = .horizontal
            pillRow.alignment = .centerY
            pillRow.spacing = 5
            let dot = NSImageView(image: color.swatchImage(size: 7))
            let nameLabel = WorkspaceTheme.label(projectName, size: 11, color: color.label, weight: .semibold)
            pillRow.addArrangedSubview(dot)
            pillRow.addArrangedSubview(nameLabel)
            stack.addArrangedSubview(pillRow)
        }

        markdownView.setMarkdown(message.text)
        stack.addArrangedSubview(markdownView)
        markdownView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        bubble.addSubview(stack)
        addSubview(bubble)

        let maxWidth = bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.78)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),

            bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 48),
            bubble.topAnchor.constraint(equalTo: topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
            maxWidth,
        ])
    }

    private func buildAssistantLayout(
        message: ChatMessage,
        colorResolver: KanbanProjectPaletteResolver,
        isStreaming: Bool,
        activity: String?,
        canRetry: Bool
    ) {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 7
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(dot, color: WorkspaceTheme.accent)
        dot.layer?.cornerRadius = 3.5
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])

        let agentLabel = NSTextField(labelWithString: "AGY")
        agentLabel.attributedStringValue = NSAttributedString(string: "AGY", attributes: [
            .font: WorkspaceTheme.mono(10.5, weight: .semibold),
            .foregroundColor: WorkspaceTheme.muted,
            .kern: 1.0,
        ])

        activityLabel.lineBreakMode = .byTruncatingTail
        headerRow.addArrangedSubview(dot)
        headerRow.addArrangedSubview(agentLabel)
        headerRow.addArrangedSubview(activityLabel)

        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 8
        mainStack.detachesHiddenViews = true
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        mainStack.addArrangedSubview(headerRow)

        let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        markdownView.isHidden = cleaned.isEmpty
        mainStack.addArrangedSubview(markdownView)

        if isStreaming {
            if let activity, !activity.isEmpty {
                activityLabel.stringValue = activity
                activityLabel.isHidden = false
            } else if cleaned.isEmpty {
                activityLabel.stringValue = "Réflexion…"
                activityLabel.isHidden = false
            } else {
                activityLabel.isHidden = true
            }
        } else {
            activityLabel.isHidden = true
        }

        ticketsStack.orientation = .vertical
        ticketsStack.alignment = .leading
        ticketsStack.spacing = 6
        ticketsStack.translatesAutoresizingMaskIntoConstraints = false
        for ref in message.createdTickets {
            let color: KanbanProjectColor
            if let path = ref.projectPath, !path.isEmpty {
                color = colorResolver.color(forKey: KanbanProjectPaletteResolver.projectKey(forPath: path))
            } else if let name = ref.projectName, !name.isEmpty {
                color = colorResolver.color(forKey: "name:\(name.lowercased())")
            } else {
                color = .cobalt
            }
            let card = ChatTicketCardView(ticket: ref, color: color)
            card.onOpen = { [weak self] id in self?.onOpenTicket?(id) }
            ticketsStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: ticketsStack.widthAnchor).isActive = true
        }
        ticketsStack.isHidden = message.createdTickets.isEmpty
        mainStack.addArrangedSubview(ticketsStack)

        if let err = message.error, !err.isEmpty {
            WorkspaceTheme.fill(errorContainer, color: WorkspaceTheme.sidebar)
            WorkspaceTheme.setBorder(errorContainer, color: WorkspaceTheme.attention.withAlphaComponent(0.45))
            errorContainer.layer?.borderWidth = 1
            errorContainer.layer?.cornerRadius = 8
            errorContainer.translatesAutoresizingMaskIntoConstraints = false

            errorLabel.stringValue = err
            errorLabel.maximumNumberOfLines = 4
            errorLabel.lineBreakMode = .byWordWrapping
            errorLabel.cell?.wraps = true
            errorLabel.translatesAutoresizingMaskIntoConstraints = false

            retryButton.target = self
            retryButton.action = #selector(retryTapped)
            retryButton.isHidden = !canRetry
            retryButton.setContentHuggingPriority(.required, for: .horizontal)

            let errRow = NSStackView(views: [errorLabel, retryButton])
            errRow.orientation = .horizontal
            errRow.alignment = .centerY
            errRow.spacing = 10
            errRow.detachesHiddenViews = true
            errRow.translatesAutoresizingMaskIntoConstraints = false
            errorContainer.addSubview(errRow)
            NSLayoutConstraint.activate([
                errRow.leadingAnchor.constraint(equalTo: errorContainer.leadingAnchor, constant: 10),
                errRow.trailingAnchor.constraint(equalTo: errorContainer.trailingAnchor, constant: -10),
                errRow.topAnchor.constraint(equalTo: errorContainer.topAnchor, constant: 8),
                errRow.bottomAnchor.constraint(equalTo: errorContainer.bottomAnchor, constant: -8),
            ])
            mainStack.addArrangedSubview(errorContainer)
            errorContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }

        addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainStack.topAnchor.constraint(equalTo: topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            markdownView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            ticketsStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
    }

    @objc private func retryTapped() {
        onRetry?()
    }
}

/// Multiline composer input view: Return submits, Shift+Return inserts a newline, placeholder draws cleanly.
final class ChatInputTextView: NSTextView {
    var placeholderText = "Décrire une tâche… (/ pour choisir un projet)" {
        didSet { needsDisplay = true }
    }
    var onSubmit: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onTextChanged: (() -> Void)?
    var onSelectionChanged: (() -> Void)?
    /// Optional key interceptor (used by the `/` inline project picker for ↑/↓/Tab/Return/Esc).
    var onSpecialKey: ((NSEvent) -> Bool)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChanged?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChanged?(false) }
        return ok
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChanged?()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !stillSelectingFlag {
            onSelectionChanged?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if onSpecialKey?(event) == true {
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderText.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(13.5),
            .foregroundColor: WorkspaceTheme.muted,
        ]
        let origin = NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
            y: textContainerInset.height
        )
        (placeholderText as NSString).draw(at: origin, withAttributes: attrs)
    }
}

/// Floating inline project autocomplete menu triggered by typing `/` in the Chat input bar.
final class ChatSlashProjectMenuView: NSView {
    var onSelect: ((ChatSlashProjectOption) -> Void)?

    private(set) var options: [ChatSlashProjectOption] = []
    private(set) var highlightedIndex: Int = 0
    private var rowViews: [ChatSlashOptionRow] = []
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 14
            s.shadowOffset = NSSize(width: 0, height: -4)
            s.shadowColor = NSColor.black.withAlphaComponent(0.28)
            return s
        }()

        setAccessibilityRole(.menu)
        setAccessibilityLabel("Choisir un projet")
        setAccessibilityIdentifier("chat.slashMenu")

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { nil }

    var highlightedOption: ChatSlashProjectOption? {
        guard options.indices.contains(highlightedIndex) else { return nil }
        return options[highlightedIndex]
    }

    func update(
        options: [ChatSlashProjectOption],
        currentProjectID: UUID?,
        colorResolver: KanbanProjectPaletteResolver
    ) {
        let capped = Array(options.prefix(8))
        self.options = capped
        self.highlightedIndex = 0

        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)

        for (index, option) in capped.enumerated() {
            let color: KanbanProjectColor? = option.project.map { colorResolver.color(for: $0.kanbanOption) }
            let isCurrent = option.projectID == currentProjectID
            let row = ChatSlashOptionRow(option: option, color: color, isCurrent: isCurrent)
            row.isHighlightedRow = (index == 0)
            row.onHover = { [weak self] in
                self?.setHighlightedIndex(index)
            }
            row.onClick = { [weak self] in
                self?.onSelect?(option)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            rowViews.append(row)
        }
    }

    func moveSelection(by delta: Int) {
        guard !options.isEmpty else { return }
        let count = options.count
        let next = ((highlightedIndex + delta) % count + count) % count
        setHighlightedIndex(next)
    }

    private func setHighlightedIndex(_ index: Int) {
        guard options.indices.contains(index) else { return }
        highlightedIndex = index
        for (idx, row) in rowViews.enumerated() {
            row.isHighlightedRow = (idx == index)
        }
    }
}

private final class ChatSlashOptionRow: NSView {
    let option: ChatSlashProjectOption
    private let color: KanbanProjectColor?
    private let isCurrent: Bool
    var onHover: (() -> Void)?
    var onClick: (() -> Void)?
    var isHighlightedRow = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }

    init(option: ChatSlashProjectOption, color: KanbanProjectColor?, isCurrent: Bool) {
        self.option = option
        self.color = color
        self.isCurrent = isCurrent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(option.title)

        let rowStack = NSStackView()
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        let iconView: NSImageView
        if let color {
            iconView = NSImageView(image: color.swatchImage(size: 8))
        } else {
            let sparkle = WorkspaceTheme.symbol("sparkles", size: 11, weight: .medium, color: WorkspaceTheme.muted) ?? NSImage()
            iconView = NSImageView(image: sparkle)
        }
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        rowStack.addArrangedSubview(iconView)

        let titleLabel = WorkspaceTheme.label(option.title, size: 12.5, color: WorkspaceTheme.text, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        rowStack.addArrangedSubview(titleLabel)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rowStack.addArrangedSubview(spacer)

        if isCurrent, let check = WorkspaceTheme.symbol("checkmark", size: 10.5, weight: .semibold, color: WorkspaceTheme.accent) {
            let checkView = NSImageView(image: check)
            checkView.setContentHuggingPriority(.required, for: .horizontal)
            rowStack.addArrangedSubview(checkView)
        }

        addSubview(rowStack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            rowStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlightedRow else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        WorkspaceTheme.selected.setFill()
        path.fill()
    }
}

/// Clickable project chip displayed in the Chat empty state to pre-select a project in the input bar.
final class ChatProjectChipButton: NSButton {
    let projectID: UUID
    private let color: KanbanProjectColor
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(project: ChatProjectContext, color: KanbanProjectColor) {
        self.projectID = project.id
        self.color = color
        super.init(frame: .zero)
        title = project.name
        isBordered = false
        setButtonType(.momentaryPushIn)
        font = WorkspaceTheme.ui(12, weight: .medium)
        toolTip = project.path
        setAccessibilityLabel("Sélectionner le projet \(project.name)")
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let textWidth = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.ui(12, weight: .medium)]).width
        return NSSize(width: ceil(textWidth) + 32, height: 28)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        (hover ? WorkspaceTheme.selected : WorkspaceTheme.sidebar).setFill()
        path.fill()
        (hover ? color.accent : WorkspaceTheme.border).setStroke()
        path.lineWidth = 1
        path.stroke()

        let dotRect = NSRect(x: 10, y: ((bounds.height - 7) / 2).rounded(), width: 7, height: 7)
        color.accent.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(12, weight: .medium),
            .foregroundColor: WorkspaceTheme.text,
        ]
        let label = title as NSString
        let size = label.size(withAttributes: attrs)
        label.draw(
            at: NSPoint(x: 22, y: ((bounds.height - size.height) / 2).rounded()),
            withAttributes: attrs
        )
    }
}
