import AppKit
import AppUI
import AgentsCore
import RemoteSSH
import TerminalCore

// MARK: - Message Row View

final class ChatableMessageRowView: NSView {
    var onOpenURL: ((URL) -> Void)?
    var onRetry: (() -> Void)?
    var onSelectPromptOption: ((String) -> Void)?

    private let markdownView = ChatMarkdownView()
    private let activityLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)
    private let liveOutputContainer = NSView()
    private let liveOutputLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)

    init(
        message: ChatableMessage,
        isStreaming: Bool,
        liveActivity: String?,
        liveOutput: String?,
        interactivePrompts: [ChatableQuestionPrompt],
        canRetry: Bool
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        markdownView.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }

        switch message.role {
        case .user:
            buildUserLayout(message: message)
        case .assistant:
            buildAssistantLayout(
                message: message,
                isStreaming: isStreaming,
                liveActivity: liveActivity,
                liveOutput: liveOutput,
                interactivePrompts: interactivePrompts,
                canRetry: canRetry
            )
        case .system:
            buildSystemEventLayout(message: message)
        case .workerCard:
            buildSystemEventLayout(message: message)
        }
    }

    required init?(coder: NSCoder) { nil }

    func updateStreaming(text: String, liveActivity: String?, liveOutput: String?) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        markdownView.isHidden = cleaned.isEmpty

        if let liveActivity, !liveActivity.isEmpty {
            activityLabel.stringValue = liveActivity
            activityLabel.isHidden = false
        } else if cleaned.isEmpty {
            activityLabel.stringValue = "Réflexion…"
            activityLabel.isHidden = false
        } else {
            activityLabel.isHidden = true
        }
        updateLiveOutput(liveOutput, isStreaming: true)
    }

    private func buildSystemEventLayout(message: ChatableMessage) {
        let leftLine = NSView()
        let rightLine = NSView()
        for line in [leftLine, rightLine] {
            line.translatesAutoresizingMaskIntoConstraints = false
            WorkspaceTheme.fill(line, color: WorkspaceTheme.border)
            addSubview(line)
        }

        let label = WorkspaceTheme.label(
            message.text.trimmingCharacters(in: .whitespacesAndNewlines),
            size: 11,
            color: WorkspaceTheme.muted,
            weight: .medium
        )
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            leftLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftLine.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -10),
            leftLine.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            leftLine.heightAnchor.constraint(equalToConstant: 1),

            rightLine.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
            rightLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightLine.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            rightLine.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    private func buildUserLayout(message: ChatableMessage) {
        let bubble = NSView()
        bubble.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(bubble, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(bubble, color: WorkspaceTheme.border)
        bubble.layer?.borderWidth = 1
        bubble.layer?.cornerRadius = 14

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
            let label = ChatableUserMessageLabel(text: cleanedText)
            label.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
            contentStack.addArrangedSubview(label)
        }

        bubble.addSubview(contentStack)
        addSubview(bubble)

        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -14),
            contentStack.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
            contentStack.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),

            bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 48),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.78),
            bubble.topAnchor.constraint(equalTo: topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func buildAssistantLayout(
        message: ChatableMessage,
        isStreaming: Bool,
        liveActivity: String?,
        liveOutput: String?,
        interactivePrompts: [ChatableQuestionPrompt],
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

        let agentName = (message.agent ?? .agy).title.uppercased()
        let agentLabel = NSTextField(labelWithString: agentName)
        agentLabel.attributedStringValue = NSAttributedString(string: agentName, attributes: [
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
        mainStack.spacing = 7
        mainStack.detachesHiddenViews = true
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        mainStack.addArrangedSubview(headerRow)

        // Live working output card: visible ONLY while the agent is actively running a turn.
        WorkspaceTheme.fill(liveOutputContainer, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(liveOutputContainer, color: WorkspaceTheme.border)
        liveOutputContainer.layer?.borderWidth = 1
        liveOutputContainer.layer?.cornerRadius = 8
        liveOutputContainer.translatesAutoresizingMaskIntoConstraints = false

        liveOutputLabel.font = WorkspaceTheme.mono(11.5)
        liveOutputLabel.textColor = WorkspaceTheme.muted
        liveOutputLabel.lineBreakMode = .byWordWrapping
        liveOutputLabel.maximumNumberOfLines = 6
        liveOutputLabel.cell?.wraps = true
        liveOutputLabel.translatesAutoresizingMaskIntoConstraints = false
        liveOutputContainer.addSubview(liveOutputLabel)
        NSLayoutConstraint.activate([
            liveOutputLabel.leadingAnchor.constraint(equalTo: liveOutputContainer.leadingAnchor, constant: 10),
            liveOutputLabel.trailingAnchor.constraint(equalTo: liveOutputContainer.trailingAnchor, constant: -10),
            liveOutputLabel.topAnchor.constraint(equalTo: liveOutputContainer.topAnchor, constant: 7),
            liveOutputLabel.bottomAnchor.constraint(equalTo: liveOutputContainer.bottomAnchor, constant: -7),
        ])
        updateLiveOutput(liveOutput, isStreaming: isStreaming)
        mainStack.addArrangedSubview(liveOutputContainer)

        let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        markdownView.isHidden = cleaned.isEmpty
        mainStack.addArrangedSubview(markdownView)

        if !interactivePrompts.isEmpty && !isStreaming {
            let promptsStack = NSStackView()
            promptsStack.orientation = .vertical
            promptsStack.alignment = .leading
            promptsStack.spacing = 6
            promptsStack.translatesAutoresizingMaskIntoConstraints = false

            for prompt in interactivePrompts {
                if let q = prompt.question?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                    let qLabel = WorkspaceTheme.label(q, size: 12, color: WorkspaceTheme.muted, weight: .medium)
                    qLabel.lineBreakMode = .byWordWrapping
                    qLabel.maximumNumberOfLines = 3
                    qLabel.cell?.wraps = true
                    promptsStack.addArrangedSubview(qLabel)
                }
                var currentRow: [ChatablePromptOption] = []
                var currentChars = 0
                var rows: [[ChatablePromptOption]] = []
                for option in prompt.options.prefix(5) {
                    if !currentRow.isEmpty && (currentChars + option.label.count > 52 || currentRow.count >= 3) {
                        rows.append(currentRow)
                        currentRow = [option]
                        currentChars = option.label.count
                    } else {
                        currentRow.append(option)
                        currentChars += option.label.count + 4
                    }
                }
                if !currentRow.isEmpty { rows.append(currentRow) }

                for rowOptions in rows {
                    let buttonsStack = NSStackView()
                    buttonsStack.orientation = .horizontal
                    buttonsStack.alignment = .centerY
                    buttonsStack.spacing = 6
                    buttonsStack.translatesAutoresizingMaskIntoConstraints = false
                    for option in rowOptions {
                        let btn = WorkspaceButton(option.label, emphasized: option.isRecommended)
                        btn.setAccessibilityIdentifier("chatable.choice.\(option.label)")
                        btn.target = self
                        btn.action = #selector(choiceButtonTapped(_:))
                        btn.identifier = NSUserInterfaceItemIdentifier(option.value)
                        buttonsStack.addArrangedSubview(btn)
                    }
                    promptsStack.addArrangedSubview(buttonsStack)
                }
            }
            mainStack.addArrangedSubview(promptsStack)
        }

        if isStreaming {
            if let liveActivity, !liveActivity.isEmpty {
                activityLabel.stringValue = liveActivity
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

        if let err = message.error, !err.isEmpty {
            let errorContainer = NSView()
            WorkspaceTheme.fill(errorContainer, color: WorkspaceTheme.sidebar)
            WorkspaceTheme.setBorder(errorContainer, color: WorkspaceTheme.attention.withAlphaComponent(0.45))
            errorContainer.layer?.borderWidth = 1
            errorContainer.layer?.cornerRadius = 8
            errorContainer.translatesAutoresizingMaskIntoConstraints = false

            let errorLabel = WorkspaceTheme.label(err, size: 12, color: WorkspaceTheme.text, weight: .regular)
            errorLabel.maximumNumberOfLines = 4
            errorLabel.lineBreakMode = .byWordWrapping
            errorLabel.cell?.wraps = true

            let retryButton = WorkspaceButton("Réessayer")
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
            liveOutputContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            markdownView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
    }

    private func updateLiveOutput(_ output: String?, isStreaming: Bool) {
        if isStreaming, let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            liveOutputLabel.stringValue = output
            liveOutputContainer.isHidden = false
        } else {
            liveOutputLabel.stringValue = ""
            liveOutputContainer.isHidden = true
        }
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

    init(index: Int, item: ChatableQueuedPrompt) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 7

        let badge = WorkspaceTheme.label("Fichier \(index)", size: 10.5, color: WorkspaceTheme.accent, weight: .semibold)
        badge.setContentHuggingPriority(.required, for: .horizontal)

        let previewSource = item.text.isEmpty ? "Image jointe (\(item.attachments.count))" : item.text
        let singleLine = previewSource.replacingOccurrences(of: "\n", with: " ")
        let previewLabel = WorkspaceTheme.label(singleLine, size: 11.5, color: WorkspaceTheme.text, weight: .regular)
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let editBtn = WorkspaceButton(symbol: "arrow.up.left", help: "Modifier ce message", symbolSize: 10)
        editBtn.target = self
        editBtn.action = #selector(editTapped)
        editBtn.setContentHuggingPriority(.required, for: .horizontal)

        let removeBtn = WorkspaceButton(symbol: "xmark", help: "Retirer de la file", symbolSize: 10)
        removeBtn.target = self
        removeBtn.action = #selector(removeTapped)
        removeBtn.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [badge, previewLabel, editBtn, removeBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func editTapped() { onEdit?() }
    @objc private func removeTapped() { onRemove?() }
}

/// Selectable, naturally wrapping text label for user bubbles that sizes tightly to short messages
/// and wraps smoothly up to the bubble's maximum width on longer prompts.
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
        font = WorkspaceTheme.ui(13.5)
        textColor = WorkspaceTheme.text

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.lineBreakMode = .byWordWrapping
        attributedStringValue = NSAttributedString(
            string: text.trimmingCharacters(in: .whitespacesAndNewlines),
            attributes: [
                .font: WorkspaceTheme.ui(13.5),
                .foregroundColor: WorkspaceTheme.text,
                .paragraphStyle: paragraph,
            ]
        )
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = bounds.width
        if width > 10, abs(preferredMaxLayoutWidth - width) > 0.5 {
            preferredMaxLayoutWidth = width
            invalidateIntrinsicContentSize()
        }
    }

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
        imageView.imageScaling = .scaleProportionallyUpOrDown
        if let image = NSImage(contentsOfFile: attachment.localPath) {
            imageView.image = image
        } else {
            imageView.image = WorkspaceTheme.symbol("photo", size: 18, weight: .regular, color: WorkspaceTheme.muted)
            imageView.imageScaling = .scaleProportionallyDown
        }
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
