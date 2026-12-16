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
            textColor: textColor,
            allowFileLinks: true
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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        recalculateHeight(force: true)
        textView.needsDisplay = true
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
        let target: CGFloat
        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            target = max(18, ceil(used.height) + 2)
        } else {
            let measured = KanbanMarkdownRenderer.measuredHeight(
                for: storage,
                width: width,
                inset: .zero
            )
            target = max(18, ceil(measured) + 2)
        }
        if abs((heightConstraint?.constant ?? 0) - target) > 0.5 {
            heightConstraint?.constant = target
        }
        textView.needsDisplay = true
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
            let cleanFileURL = URL(fileURLWithPath: url.path)
            if let onOpenURL {
                onOpenURL(cleanFileURL)
            } else {
                NSWorkspace.shared.open(cleanFileURL)
            }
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

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        hover = true
    }

    override func mouseExited(with event: NSEvent) {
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

        let hasContextPills = (message.targetMachineName?.isEmpty == false)
            || (message.selectedProjectName?.isEmpty == false)
            || (message.selectedSpaceName?.isEmpty == false)
        if hasContextPills {
            let pillRow = NSStackView()
            pillRow.orientation = .horizontal
            pillRow.alignment = .centerY
            pillRow.spacing = 8

            if let machineName = message.targetMachineName, !machineName.isEmpty {
                let machineLabel = WorkspaceTheme.label("@\(machineName)", size: 11, color: WorkspaceTheme.accent, weight: .semibold)
                pillRow.addArrangedSubview(machineLabel)
            }

            if let projectName = message.selectedProjectName, !projectName.isEmpty {
                let color = projectColor ?? .cobalt
                let projectPair = NSStackView()
                projectPair.orientation = .horizontal
                projectPair.alignment = .centerY
                projectPair.spacing = 5
                let dot = NSImageView(image: color.swatchImage(size: 7))
                let nameLabel = WorkspaceTheme.label(projectName, size: 11, color: color.label, weight: .semibold)
                projectPair.addArrangedSubview(dot)
                projectPair.addArrangedSubview(nameLabel)
                pillRow.addArrangedSubview(projectPair)
            } else if let spaceName = message.selectedSpaceName, !spaceName.isEmpty {
                let spacePair = NSStackView()
                spacePair.orientation = .horizontal
                spacePair.alignment = .centerY
                spacePair.spacing = 4
                if let icon = WorkspaceTheme.symbol("square.stack", size: 10, weight: .semibold, color: WorkspaceTheme.muted) {
                    spacePair.addArrangedSubview(NSImageView(image: icon))
                }
                let spaceLabel = WorkspaceTheme.label(spaceName, size: 11, color: WorkspaceTheme.muted, weight: .semibold)
                spacePair.addArrangedSubview(spaceLabel)
                pillRow.addArrangedSubview(spacePair)
            }

            stack.addArrangedSubview(pillRow)
        }

        let cleanedText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedText.isEmpty {
            let label = ChatableUserMessageLabel(text: cleanedText)
            label.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
            stack.addArrangedSubview(label)
        }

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
    var placeholderText = "Décrire une tâche… (/ espaces & projets, @ machine)" {
        didSet { needsDisplay = true }
    }
    var onSubmit: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onTextChanged: (() -> Void)?
    var onSelectionChanged: (() -> Void)?
    /// Optional key interceptor (used by the `/` inline project picker for ↑/↓/Tab/Return/Esc).
    var onSpecialKey: ((NSEvent) -> Bool)?
    /// Optional image paste interceptor (used by Chatable to attach clipboard images on ⌘V).
    var onPasteImages: (([NSImage], [URL]) -> Bool)?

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

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if let onPasteImages,
           (item.action == #selector(NSText.paste(_:)) || item.action == #selector(NSTextView.pasteAsPlainText(_:))),
           Self.pasteboardContainsImage(NSPasteboard.general) {
            _ = onPasteImages
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPasteImages != nil,
           event.type == .keyDown,
           let chars = event.charactersIgnoringModifiers?.lowercased(),
           chars == "v" {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (flags == .command || flags == .control),
               window?.firstResponder === self,
               handleImagePaste(from: NSPasteboard.general) {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        if handleImagePaste(from: NSPasteboard.general) {
            return
        }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        let pb = NSPasteboard.general
        if pb.string(forType: .string) == nil, handleImagePaste(from: pb) {
            return
        }
        super.pasteAsPlainText(sender)
    }

    static func pasteboardContainsImage(_ pb: NSPasteboard) -> Bool {
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL],
           fileURLs.contains(where: { ChatableImageAttachment.supportedExtensions.contains($0.pathExtension.lowercased()) }) {
            return true
        }
        if pb.data(forType: .png) != nil || pb.data(forType: .tiff) != nil {
            return true
        }
        if NSImage.canInit(with: pb) {
            return true
        }
        return false
    }

    @discardableResult
    func handleImagePaste(from pb: NSPasteboard) -> Bool {
        guard let onPasteImages else { return false }
        var urls: [URL] = []
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL] {
            urls = fileURLs.filter { ChatableImageAttachment.supportedExtensions.contains($0.pathExtension.lowercased()) }
        }
        var images: [NSImage] = []
        if urls.isEmpty {
            if let pngData = pb.data(forType: .png), let img = NSImage(data: pngData) {
                images = [img]
            } else if let tiffData = pb.data(forType: .tiff), let img = NSImage(data: tiffData) {
                images = [img]
            } else if let img = NSImage(pasteboard: pb) {
                images = [img]
            }
        }
        guard !urls.isEmpty || !images.isEmpty else { return false }
        return onPasteImages(images, urls)
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if onSpecialKey?(event) == true {
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if onPasteImages != nil,
           flags == .control,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           handleImagePaste(from: NSPasteboard.general) {
            return
        }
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

/// Unified item for the floating inline autocomplete menu (`/` spaces & projects, `@` machines).
enum ChatInlinePickerItem: Equatable, Sendable {
    case slash(ChatSlashProjectOption)
    case machine(ChatAtMachineOption)

    var accessibilityTitle: String {
        switch self {
        case .slash(let opt): return opt.title
        case .machine(let opt): return opt.connection == nil ? opt.title : "@\(opt.title)"
        }
    }
}

/// Floating inline autocomplete menu triggered by typing `/` (open spaces & projects) or `@` (machines).
final class ChatInlinePickerMenuView: NSView {
    var onSelect: ((ChatInlinePickerItem) -> Void)?

    private(set) var items: [ChatInlinePickerItem] = []
    private(set) var highlightedIndex: Int = 0
    private var rowViews: [ChatInlineOptionRow] = []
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
        setAccessibilityLabel("Suggestions du chat")
        setAccessibilityIdentifier("chat.inlineMenu")
        isHidden = true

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

    var highlightedItem: ChatInlinePickerItem? {
        guard items.indices.contains(highlightedIndex) else { return nil }
        return items[highlightedIndex]
    }

    func updateSlash(
        options: [ChatSlashProjectOption],
        currentSpaceID: UUID?,
        currentProjectID: UUID?,
        colorResolver: KanbanProjectPaletteResolver
    ) {
        let capped = Array(options.prefix(9))
        self.items = capped.map(ChatInlinePickerItem.slash)
        self.highlightedIndex = 0
        clearRows()

        for (index, option) in capped.enumerated() {
            let icon: NSImage
            let isCurrent: Bool
            switch option.kind {
            case .space(let space):
                icon = WorkspaceTheme.symbol("square.stack", size: 11.5, weight: .semibold, color: WorkspaceTheme.accent) ?? NSImage()
                isCurrent = currentProjectID == nil && currentSpaceID == space.id
            case .project(let project):
                icon = colorResolver.color(for: project.kanbanOption).swatchImage(size: 8)
                isCurrent = currentProjectID == project.id
            case .auto:
                icon = WorkspaceTheme.symbol("sparkles", size: 11, weight: .medium, color: WorkspaceTheme.muted) ?? NSImage()
                isCurrent = currentProjectID == nil && currentSpaceID == nil
            }
            let row = ChatInlineOptionRow(
                icon: icon,
                title: option.title,
                subtitle: option.subtitle,
                isCurrent: isCurrent
            )
            addRow(row, index: index, item: .slash(option))
        }
    }

    func updateMachines(
        options: [ChatAtMachineOption],
        connections: [SSHConnection],
        currentConnectionID: UUID?
    ) {
        let capped = Array(options.prefix(8))
        self.items = capped.map(ChatInlinePickerItem.machine)
        self.highlightedIndex = 0
        clearRows()

        for (index, option) in capped.enumerated() {
            let icon: NSImage
            if let conn = option.connection {
                let accent = WorkspaceMachineAccent.color(for: conn.id, in: connections)
                icon = WorkspaceTheme.symbol("network", size: 11.5, weight: .semibold, color: accent) ?? NSImage()
            } else {
                icon = WorkspaceTheme.symbol("desktopcomputer", size: 11.5, weight: .medium, color: WorkspaceTheme.accent) ?? NSImage()
            }
            let title = option.connection == nil ? option.title : "@\(option.title)"
            let isCurrent = option.connectionID == currentConnectionID
            let row = ChatInlineOptionRow(
                icon: icon,
                title: title,
                subtitle: option.subtitle,
                isCurrent: isCurrent
            )
            addRow(row, index: index, item: .machine(option))
        }
    }

    func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let count = items.count
        let next = ((highlightedIndex + delta) % count + count) % count
        setHighlightedIndex(next)
    }

    private func clearRows() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)
    }

    private func addRow(_ row: ChatInlineOptionRow, index: Int, item: ChatInlinePickerItem) {
        row.isHighlightedRow = (index == 0)
        row.onHover = { [weak self] in
            self?.setHighlightedIndex(index)
        }
        row.onClick = { [weak self] in
            self?.onSelect?(item)
        }
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        rowViews.append(row)
    }

    private func setHighlightedIndex(_ index: Int) {
        guard items.indices.contains(index) else { return }
        highlightedIndex = index
        for (idx, row) in rowViews.enumerated() {
            row.isHighlightedRow = (idx == index)
        }
    }
}

private final class ChatInlineOptionRow: NSView {
    var onHover: (() -> Void)?
    var onClick: (() -> Void)?
    var isHighlightedRow = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }

    init(icon: NSImage, title: String, subtitle: String?, isCurrent: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)

        let rowStack = NSStackView()
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView(image: icon)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        rowStack.addArrangedSubview(iconView)

        let titleLabel = WorkspaceTheme.label(title, size: 12.5, color: WorkspaceTheme.text, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        rowStack.addArrangedSubview(titleLabel)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rowStack.addArrangedSubview(spacer)

        if let subtitle, !subtitle.isEmpty {
            let subLabel = WorkspaceTheme.label(subtitle, size: 11, color: WorkspaceTheme.muted, weight: .regular)
            subLabel.lineBreakMode = .byTruncatingTail
            subLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            rowStack.addArrangedSubview(subLabel)
        }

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
