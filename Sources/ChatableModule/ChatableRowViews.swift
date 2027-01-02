import AppKit
import AppUI
import AgentsCore
import RemoteSSH
import TerminalCore

// MARK: - Message Row View

/// What the user said sits in a soft bubble on the right; the agent answers in plain text over the whole column.
final class ChatableMessageRowView: NSView {
    var onOpenURL: ((URL) -> Void)?
    var onRetry: (() -> Void)?
    var onSelectPromptOption: ((String) -> Void)?

    private static let bubbleShare: CGFloat = 0.78
    private static let bubblePadding: CGFloat = 16

    private let markdownView = ChatMarkdownView(fontSize: 14, conversational: true)
    /// Labels whose wrapping only depends on the width of the row, never on their own.
    private var wrappingLabels: [(label: NSTextField, width: (CGFloat) -> CGFloat)] = []

    init(
        message: ChatableMessage,
        interactivePrompts: [ChatableQuestionPrompt] = [],
        canRetry: Bool = false,
        showsAgent: Bool = false
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        markdownView.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }

        switch message.role {
        case .user:
            buildUserLayout(message: message)
        case .assistant:
            buildAssistantLayout(message: message, interactivePrompts: interactivePrompts, canRetry: canRetry, showsAgent: showsAgent)
        case .system, .workerCard:
            buildSystemEventLayout(message: message)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        for (label, width) in wrappingLabels {
            let target = max(40, floor(width(bounds.width)))
            if label.preferredMaxLayoutWidth != target { label.preferredMaxLayoutWidth = target }
        }
        super.layout()
    }

    func updateStreaming(text: String) {
        let cleaned = KanbanMarkdownRenderer.strippingInternalGoalComments(from: text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        isHidden = cleaned.isEmpty
    }

    private func buildSystemEventLayout(message: ChatableMessage) {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if CTOContextCompaction.isCompactionSeparator(text) {
            buildCompactionSeparatorLayout(text: text)
            return
        }
        let label = WorkspaceTheme.label(text, size: 11.5, color: WorkspaceTheme.muted)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = text
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func buildCompactionSeparatorLayout(text: String) {
        setAccessibilityIdentifier("chatable.compactionSeparator")

        let leftLine = NSView()
        let rightLine = NSView()
        for line in [leftLine, rightLine] {
            line.translatesAutoresizingMaskIntoConstraints = false
            WorkspaceTheme.fill(line, color: WorkspaceTheme.border)
        }

        let label = WorkspaceTheme.label(text, size: 11, color: WorkspaceTheme.muted, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = text
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leftLine)
        addSubview(label)
        addSubview(rightLine)

        NSLayoutConstraint.activate([
            leftLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftLine.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -10),
            leftLine.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            leftLine.heightAnchor.constraint(equalToConstant: 1),

            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),

            rightLine.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
            rightLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightLine.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            rightLine.heightAnchor.constraint(equalToConstant: 1),
            rightLine.widthAnchor.constraint(equalTo: leftLine.widthAnchor),
        ])
    }

    private func buildUserLayout(message: ChatableMessage) {
        let bubble = NSView()
        bubble.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(bubble, color: WorkspaceTheme.messageFill)
        bubble.layer?.cornerRadius = 18
        bubble.layer?.cornerCurve = .continuous

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        if !message.attachments.isEmpty {
            let thumbs = NSStackView()
            thumbs.orientation = .horizontal
            thumbs.alignment = .centerY
            thumbs.spacing = 8
            for attachment in message.attachments {
                let thumb = ChatableAttachmentThumbView(attachment: attachment, removable: false, size: NSSize(width: 120, height: 84))
                thumb.onOpen = {
                    NSWorkspace.shared.open(URL(fileURLWithPath: attachment.localPath))
                }
                thumbs.addArrangedSubview(thumb)
            }
            contentStack.addArrangedSubview(thumbs)
        }

        let cleanedText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedText.isEmpty {
            let parsedGoal = CTOGoalCommand.parse(cleanedText)
            if parsedGoal.isGoal {
                let badge = Self.makeGoalBadgeView()
                contentStack.addArrangedSubview(badge)
                if !parsedGoal.body.isEmpty {
                    let label = ChatableUserMessageLabel(text: parsedGoal.body)
                    label.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
                    contentStack.addArrangedSubview(label)
                    wrappingLabels.append((label, { $0 * Self.bubbleShare - Self.bubblePadding * 2 }))
                }
            } else {
                let label = ChatableUserMessageLabel(text: cleanedText)
                label.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
                contentStack.addArrangedSubview(label)
                wrappingLabels.append((label, { $0 * Self.bubbleShare - Self.bubblePadding * 2 }))
            }
        }

        bubble.addSubview(contentStack)
        addSubview(bubble)

        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: Self.bubblePadding),
            contentStack.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -Self.bubblePadding),
            contentStack.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 10),
            contentStack.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -10),

            bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: Self.bubbleShare),
            bubble.topAnchor.constraint(equalTo: topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private static func makeGoalBadgeView() -> NSView {
        let pill = CTOVoiceGoalBadgeView(title: "/goal")
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.setAccessibilityIdentifier("chatable.userBubble.goalBadge")
        return pill
    }

    private func buildAssistantLayout(
        message: ChatableMessage,
        interactivePrompts: [ChatableQuestionPrompt],
        canRetry: Bool,
        showsAgent: Bool
    ) {
        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 14
        mainStack.detachesHiddenViews = true
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        if showsAgent, let agent = message.agent {
            let label = WorkspaceTheme.label(agent.title, size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
            mainStack.addArrangedSubview(label)
            mainStack.setCustomSpacing(6, after: label)
        }

        let cleaned = KanbanMarkdownRenderer.strippingInternalGoalComments(from: message.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        markdownView.isHidden = cleaned.isEmpty && message.error?.isEmpty == false
        mainStack.addArrangedSubview(markdownView)

        for prompt in interactivePrompts { addChoices(prompt, to: mainStack) }
        if let error = message.error, !error.isEmpty { addError(error, canRetry: canRetry, to: mainStack) }
        // An empty reply takes no room: the live status already says that the agent is thinking.
        isHidden = cleaned.isEmpty && interactivePrompts.isEmpty && message.error?.isEmpty != false

        addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainStack.topAnchor.constraint(equalTo: topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            markdownView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
    }

    private func addChoices(_ prompt: ChatableQuestionPrompt, to mainStack: NSStackView) {
        if let question = prompt.question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty {
            let label = wrappingLabel(question, size: 13, color: WorkspaceTheme.muted, lines: 3) { $0 }
            mainStack.addArrangedSubview(label)
            mainStack.setCustomSpacing(10, after: label)
        }
        var rows: [[ChatablePromptOption]] = []
        var currentChars = 0
        for option in prompt.options.prefix(5) {
            if let last = rows.last, last.count < 3, currentChars + option.label.count <= 52 {
                rows[rows.count - 1].append(option)
                currentChars += option.label.count + 4
            } else {
                rows.append([option])
                currentChars = option.label.count
            }
        }
        for options in rows {
            let buttons = NSStackView(views: options.map { option in
                let button = ChatChoiceButton(option.label, isRecommended: option.isRecommended)
                button.setAccessibilityIdentifier("chatable.choice.\(option.label)")
                button.target = self
                button.action = #selector(choiceButtonTapped(_:))
                button.identifier = NSUserInterfaceItemIdentifier(option.value)
                return button
            })
            buttons.orientation = .horizontal
            buttons.alignment = .centerY
            buttons.spacing = 8
            mainStack.addArrangedSubview(buttons)
            buttons.widthAnchor.constraint(lessThanOrEqualTo: mainStack.widthAnchor).isActive = true
            mainStack.setCustomSpacing(8, after: buttons)
        }
    }

    private func addError(_ error: String, canRetry: Bool, to mainStack: NSStackView) {
        let icon = NSImageView()
        icon.image = WorkspaceTheme.symbol("exclamationmark.circle.fill", size: 13, color: WorkspaceTheme.attention)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        let label = wrappingLabel(error, size: 13, color: WorkspaceTheme.text, lines: 4) { $0 - 30 }
        label.toolTip = error
        let row = NSStackView(views: [icon, label])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        mainStack.addArrangedSubview(row)
        guard canRetry else { return }
        let retry = ChatChoiceButton("Réessayer")
        retry.setAccessibilityIdentifier("chatable.retry")
        retry.target = self
        retry.action = #selector(retryTapped)
        mainStack.addArrangedSubview(retry)
    }

    private func wrappingLabel(_ text: String, size: CGFloat, color: NSColor, lines: Int, width: @escaping (CGFloat) -> CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = WorkspaceTheme.ui(size)
        label.textColor = color
        label.maximumNumberOfLines = lines
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        wrappingLabels.append((label, width))
        return label
    }

    @objc private func retryTapped() {
        onRetry?()
    }

    @objc private func choiceButtonTapped(_ sender: NSButton) {
        guard let value = sender.identifier?.rawValue, !value.isEmpty else { return }
        onSelectPromptOption?(value)
    }
}

/// Compact row shown above the composer for each prompt queued while an agent turn is running.
final class ChatableQueuedPromptRowView: NSView {
    var onEdit: (() -> Void)?
    var onRemove: (() -> Void)?

    init(item: ChatableQueuedPrompt) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        WorkspaceTheme.fill(self, color: WorkspaceTheme.messageFill)
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        setAccessibilityElement(true)
        setAccessibilityIdentifier("chatable.queuedPrompt")

        let hasText = !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let previewText = item.previewText
        let leadingSymbol = hasText ? "arrow.turn.down.right" : "photo"
        let leadingIcon = NSImageView()
        leadingIcon.image = WorkspaceTheme.symbol(leadingSymbol, size: 10.5, weight: .medium, color: WorkspaceTheme.muted)
        leadingIcon.setContentHuggingPriority(.required, for: .horizontal)
        leadingIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let previewLabel = WorkspaceTheme.label(previewText, size: 12, color: WorkspaceTheme.text, weight: .regular)
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.maximumNumberOfLines = 1
        previewLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.setAccessibilityIdentifier("chatable.queuedPrompt.preview")
        if !previewText.isEmpty {
            previewLabel.toolTip = hasText ? item.text.trimmingCharacters(in: .whitespacesAndNewlines) : previewText
            toolTip = previewLabel.toolTip
        }

        let editBtn = WorkspaceButton(symbol: "arrow.up.left", help: "Modifier ce message", symbolSize: 10)
        editBtn.setAccessibilityIdentifier("chatable.queuedPrompt.edit")
        editBtn.target = self
        editBtn.action = #selector(editTapped)
        editBtn.setContentHuggingPriority(.required, for: .horizontal)

        let removeBtn = WorkspaceButton(symbol: "xmark", help: "Retirer de la file", symbolSize: 10)
        removeBtn.setAccessibilityIdentifier("chatable.queuedPrompt.remove")
        removeBtn.target = self
        removeBtn.action = #selector(removeTapped)
        removeBtn.setContentHuggingPriority(.required, for: .horizontal)

        let actionsStack = NSStackView(views: [editBtn, removeBtn])
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 2
        actionsStack.setContentHuggingPriority(.required, for: .horizontal)

        var rowViews: [NSView] = [leadingIcon, previewLabel]
        if hasText && !item.attachments.isEmpty {
            let attachmentBadge = NSStackView()
            attachmentBadge.orientation = .horizontal
            attachmentBadge.alignment = .centerY
            attachmentBadge.spacing = 3
            attachmentBadge.setContentHuggingPriority(.required, for: .horizontal)
            let photoIcon = NSImageView()
            photoIcon.image = WorkspaceTheme.symbol("photo", size: 10.5, weight: .regular, color: WorkspaceTheme.muted)
            attachmentBadge.addArrangedSubview(photoIcon)
            if item.attachments.count > 1 {
                let countLabel = WorkspaceTheme.label("\(item.attachments.count)", size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
                attachmentBadge.addArrangedSubview(countLabel)
            }
            attachmentBadge.toolTip = item.attachments.count == 1
                ? "1 image jointe"
                : "\(item.attachments.count) images jointes"
            rowViews.append(attachmentBadge)
        }
        rowViews.append(actionsStack)

        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func editTapped() { onEdit?() }
    @objc private func removeTapped() { onRemove?() }
}

/// Selectable, naturally wrapping text label for user bubbles that sizes tightly to short messages
/// and wraps up to the `preferredMaxLayoutWidth` given by its row on longer prompts.
final class ChatableUserMessageLabel: NSTextField {
    var onOpenURL: ((URL) -> Void)?

    init(text: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isEditable = false
        isSelectable = true
        isBordered = false
        isBezeled = false
        drawsBackground = false
        backgroundColor = .clear
        focusRingType = .none
        maximumNumberOfLines = 0
        lineBreakMode = .byWordWrapping
        cell?.wraps = true
        cell?.usesSingleLineMode = false
        font = WorkspaceTheme.ui(14)
        textColor = WorkspaceTheme.text

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3.5
        paragraph.lineBreakMode = .byWordWrapping
        attributedStringValue = NSAttributedString(
            string: text.trimmingCharacters(in: .whitespacesAndNewlines),
            attributes: [
                .font: WorkspaceTheme.ui(14),
                .foregroundColor: WorkspaceTheme.text,
                .paragraphStyle: paragraph,
            ]
        )
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let url = detectedURL(at: convert(event.locationInWindow, from: nil)) {
            if let onOpenURL {
                onOpenURL(url)
            } else {
                TerminalLinks.open(url)
            }
            return
        }
        super.mouseDown(with: event)
    }

    private func detectedURL(at localPoint: NSPoint) -> URL? {
        let attributed = attributedStringValue
        guard attributed.length > 0, bounds.width > 4 else { return nil }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: bounds.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: localPoint,
            in: container,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: container
        )
        guard glyphRect.insetBy(dx: -4, dy: -4).contains(localPoint) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length else { return nil }
        let ns = storage.string as NSString
        let lineRange = ns.lineRange(for: NSRange(location: charIndex, length: 0))
        let lineText = ns.substring(with: lineRange)
        return TerminalLinks.detected(in: lineText, at: charIndex - lineRange.location)
    }
}

/// Clickable rounded thumbnail card for attached images (in the composer strip and user bubbles).
final class ChatableAttachmentThumbView: NSView {
    var onRemove: (() -> Void)?
    var onOpen: (() -> Void)?

    init(
        attachment: ChatableImageAttachment,
        removable: Bool,
        size: NSSize = NSSize(width: 56, height: 56)
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        toolTip = attachment.filename
        setAccessibilityLabel(attachment.filename)

        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        ChatThumbnail.load(attachment.localPath, size: size, symbolSize: 18, into: imageView)
        addSubview(imageView)

        let click = NSClickGestureRecognizer(target: self, action: #selector(openTapped))
        imageView.addGestureRecognizer(click)

        var constraints: [NSLayoutConstraint] = [
            widthAnchor.constraint(equalToConstant: size.width),
            heightAnchor.constraint(equalToConstant: size.height),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]

        if removable {
            let removeButton = NSButton()
            removeButton.translatesAutoresizingMaskIntoConstraints = false
            removeButton.isBordered = false
            removeButton.wantsLayer = true
            removeButton.layer?.cornerRadius = 8
            removeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
            removeButton.image = WorkspaceTheme.symbol("xmark", size: 8.5, weight: .bold, color: .white)
            removeButton.toolTip = "Retirer \(attachment.filename)"
            removeButton.setAccessibilityLabel("Retirer \(attachment.filename)")
            removeButton.target = self
            removeButton.action = #selector(removeTapped)
            addSubview(removeButton)
            constraints += [
                removeButton.topAnchor.constraint(equalTo: topAnchor, constant: 3),
                removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
                removeButton.widthAnchor.constraint(equalToConstant: 16),
                removeButton.heightAnchor.constraint(equalToConstant: 16),
            ]
        }

        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func removeTapped() { onRemove?() }
    @objc private func openTapped() { onOpen?() }
}
