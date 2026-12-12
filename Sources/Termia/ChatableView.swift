import AppKit

/// Native macOS agent chat view embedded inside a dockable/splittable session tab.
final class ChatableView: NSView {
    private static let maxColumnWidth: CGFloat = 820

    var onStateChanged: ((ChatableTabState) -> Void)?
    var onOpenInTerminal: ((ChatableTabState) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    var agentClient: ChatableAgentRunning = ChatableCLIClient()

    private(set) var state: ChatableTabState
    private let connection: SSHConnection?
    private let transcriptStore: ChatableTranscriptStore
    private(set) var transcript = ChatableTranscriptDocument()
    private(set) var isRunning = false

    private let topBar = NSView()
    let agentSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let folderBadge = NSStackView()
    private let folderIcon = NSImageView()
    private let folderLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
    let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal")
    let resetButton = WorkspaceButton(symbol: "arrow.counterclockwise", help: "Nouvelle discussion", title: "Nouveau")

    private let scrollView = NSScrollView()
    private let documentView = ChatFlippedDocumentView()
    private let transcriptStack = NSStackView()
    private let emptyStateView = NSStackView()
    private let emptyTitle = WorkspaceTheme.label("Chatable", size: 18, color: WorkspaceTheme.text, weight: .medium)
    private let emptyFolderLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted, weight: .regular)
    private let emptyAgentChips = NSStackView()

    private let composerOuter = NSView()
    private let composerFrame = NSView()
    private let inputScroll = NSScrollView()
    let inputView = ChatInputTextView()
    private var inputHeightConstraint: NSLayoutConstraint?
    let sendButton = WorkspaceButton(symbol: "arrow.up", help: "Envoyer (↩)", title: "", emphasized: true, symbolSize: 13)

    private var activeHandle: ChatableTurnHandle?
    private var activeAssistantMessageID: UUID?
    private weak var activeStreamRow: ChatableMessageRowView?
    private var streamingBuffer = ""
    private var streamingActivity: String?
    private var streamingActivities: [String] = []
    private var streamRenderWork: DispatchWorkItem?
    private var lastSubmittedPrompt: String?
    private var isPopulatingPopup = false
    private var appearanceObservation: NSKeyValueObservation?

    init(
        state: ChatableTabState,
        connection: SSHConnection?,
        transcriptStore: ChatableTranscriptStore
    ) {
        self.state = state
        self.connection = connection
        self.transcriptStore = transcriptStore
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Chatable")
        setAccessibilityIdentifier("chatable.root.\(state.id.uuidString)")
        buildLayout()
        loadTranscript()
        syncHeader()
        refreshEmptyState()
        appearanceObservation = observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshThemeColors() }
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        appearanceObservation?.invalidate()
        stopCurrentTurn()
    }

    func focus() {
        window?.makeFirstResponder(inputView)
    }

    func stopCurrentTurn() {
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle?.cancel()
        activeHandle = nil
        if isRunning {
            isRunning = false
            updateComposerControls()
        }
    }

    func selectAgent(_ agent: SessionAgent) {
        guard state.agent != agent else { return }
        if isRunning { stopCurrentTurn() }
        state.agent = agent
        onStateChanged?(state)
        syncHeader()
        refreshEmptyState()
        updateComposerControls()
    }

    func submit(prompt rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }

        lastSubmittedPrompt = trimmed
        let userMessage = ChatableMessage(role: .user, agent: state.agent, text: trimmed)
        let assistantMessage = ChatableMessage(role: .assistant, agent: state.agent, text: "")
        transcript.messages.append(userMessage)
        transcript.messages.append(assistantMessage)

        if state.title == nil {
            let firstLine = trimmed.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !firstLine.isEmpty {
                let short = firstLine.count > 24 ? String(firstLine.prefix(24)) + "…" : firstLine
                state.title = short
                onStateChanged?(state)
            }
        }
        saveTranscript()

        activeAssistantMessageID = assistantMessage.id
        streamingBuffer = ""
        streamingActivity = nil
        streamingActivities = []
        isRunning = true

        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()

        let request = ChatableTurnRequest(
            agent: state.agent,
            prompt: trimmed,
            conversationID: state.conversationID(for: state.agent),
            directory: state.directory,
            connection: connection
        )
        let targetMessageID = assistantMessage.id
        let requestAgent = state.agent

        activeHandle = agentClient.runTurn(
            request,
            onUpdate: { [weak self] update in
                DispatchQueue.main.async {
                    self?.handleStreamUpdate(update, messageID: targetMessageID, agent: requestAgent)
                }
            },
            onComplete: { [weak self] outcome in
                DispatchQueue.main.async {
                    self?.handleTurnOutcome(outcome, messageID: targetMessageID, agent: requestAgent)
                }
            }
        )
    }

    // MARK: - Layout

    private func buildLayout() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)

        // Top bar (38pt)
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)

        let topDivider = NSView()
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topDivider)

        agentSelector.toolTip = "Agent IA"
        agentSelector.setAccessibilityLabel("Agent IA")
        agentSelector.setAccessibilityIdentifier("chatable.agentSelector")
        agentSelector.target = self
        agentSelector.action = #selector(changeAgentFromPopup)
        agentSelector.setContentHuggingPriority(.required, for: .horizontal)
        agentSelector.setContentCompressionResistancePriority(.required, for: .horizontal)
        populateAgentSelector()

        folderIcon.image = WorkspaceTheme.symbol(
            connection == nil ? "folder" : "network",
            size: 11.5,
            weight: .medium,
            color: WorkspaceTheme.muted
        )
        folderIcon.setContentHuggingPriority(.required, for: .horizontal)

        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        folderBadge.orientation = .horizontal
        folderBadge.alignment = .centerY
        folderBadge.spacing = 5
        folderBadge.addArrangedSubview(folderIcon)
        folderBadge.addArrangedSubview(folderLabel)
        folderBadge.translatesAutoresizingMaskIntoConstraints = false

        let leftStack = NSStackView(views: [agentSelector, folderBadge])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 10
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(leftStack)

        openTerminalButton.setAccessibilityIdentifier("chatable.openTerminal")
        openTerminalButton.target = self
        openTerminalButton.action = #selector(openInTerminalTapped)

        resetButton.setAccessibilityIdentifier("chatable.reset")
        resetButton.target = self
        resetButton.action = #selector(resetTapped)

        let rightStack = NSStackView(views: [openTerminalButton, resetButton])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 6
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(rightStack)

        // Transcript ScrollView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        transcriptStack.orientation = .vertical
        transcriptStack.alignment = .leading
        transcriptStack.spacing = 18
        transcriptStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(transcriptStack)

        // Empty state
        emptyTitle.font = WorkspaceTheme.display(18)
        emptyFolderLabel.lineBreakMode = .byTruncatingMiddle

        emptyAgentChips.orientation = .horizontal
        emptyAgentChips.alignment = .centerY
        emptyAgentChips.spacing = 8
        emptyAgentChips.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.orientation = .vertical
        emptyStateView.alignment = .centerX
        emptyStateView.spacing = 10
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addArrangedSubview(emptyTitle)
        emptyStateView.addArrangedSubview(emptyFolderLabel)
        emptyStateView.addArrangedSubview(emptyAgentChips)
        addSubview(emptyStateView)

        // Composer
        composerOuter.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(composerOuter, color: WorkspaceTheme.canvas)
        addSubview(composerOuter)

        let composerDivider = NSView()
        WorkspaceTheme.fill(composerDivider, color: WorkspaceTheme.border)
        composerDivider.translatesAutoresizingMaskIntoConstraints = false
        composerOuter.addSubview(composerDivider)

        composerFrame.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(composerFrame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
        composerFrame.layer?.borderWidth = 1
        composerFrame.layer?.cornerRadius = 10
        composerOuter.addSubview(composerFrame)

        inputView.frame = NSRect(x: 0, y: 0, width: 420, height: 36)
        inputView.autoresizingMask = [.width]
        inputView.isEditable = true
        inputView.isSelectable = true
        inputView.isRichText = false
        inputView.importsGraphics = false
        inputView.allowsUndo = true
        inputView.isAutomaticQuoteSubstitutionEnabled = false
        inputView.isAutomaticDashSubstitutionEnabled = false
        inputView.drawsBackground = false
        inputView.backgroundColor = .clear
        inputView.font = WorkspaceTheme.ui(13.5)
        inputView.textColor = WorkspaceTheme.text
        inputView.typingAttributes = [
            .font: WorkspaceTheme.ui(13.5),
            .foregroundColor: WorkspaceTheme.text,
        ]
        inputView.insertionPointColor = WorkspaceTheme.spark
        inputView.textContainerInset = NSSize(width: 6, height: 7)
        inputView.textContainer?.lineFragmentPadding = 4
        inputView.textContainer?.containerSize = NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude)
        inputView.textContainer?.widthTracksTextView = true
        inputView.isHorizontallyResizable = false
        inputView.isVerticallyResizable = true
        inputView.minSize = NSSize(width: 0, height: 34)
        inputView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        inputView.setAccessibilityLabel("Message pour l’agent")
        inputView.setAccessibilityIdentifier("chatable.input")
        inputView.onSubmit = { [weak self] in self?.submitOrStopFromReturn() }
        inputView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            WorkspaceTheme.setBorder(self.composerFrame, color: focused ? WorkspaceTheme.accent : WorkspaceTheme.border)
        }
        inputView.onTextChanged = { [weak self] in
            self?.updateComposerControls()
        }

        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.hasHorizontalScroller = false
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        inputScroll.documentView = inputView
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        composerFrame.addSubview(inputScroll)

        sendButton.setAccessibilityIdentifier("chatable.send")
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        composerFrame.addSubview(sendButton)

        let inputHeight = inputScroll.heightAnchor.constraint(equalToConstant: 36)
        inputHeightConstraint = inputHeight

        // Keep preferred column widths strictly below windowSizeStayPut (500) so split panes and fullscreen never fight,
        // while staying above NSStackView's default hugging priority (250) so the chat column fills available space up to 820pt.
        let transcriptMaxWidth = transcriptStack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxColumnWidth)
        let transcriptPreferredWidth = transcriptStack.widthAnchor.constraint(equalTo: documentView.widthAnchor, constant: -48)
        transcriptPreferredWidth.priority = .init(450)

        let composerMaxWidth = composerFrame.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxColumnWidth)
        let composerPreferredWidth = composerFrame.widthAnchor.constraint(equalTo: composerOuter.widthAnchor, constant: -48)
        composerPreferredWidth.priority = .init(450)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 38),

            topDivider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            topDivider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            leftStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),
            leftStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),

            rightStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: composerOuter.topAnchor),

            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            transcriptStack.centerXAnchor.constraint(equalTo: documentView.centerXAnchor),
            transcriptStack.leadingAnchor.constraint(greaterThanOrEqualTo: documentView.leadingAnchor, constant: 24),
            transcriptStack.trailingAnchor.constraint(lessThanOrEqualTo: documentView.trailingAnchor, constant: -24),
            transcriptMaxWidth,
            transcriptPreferredWidth,
            transcriptStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 20),
            transcriptStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -20),

            emptyStateView.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor, constant: -12),
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            composerOuter.leadingAnchor.constraint(equalTo: leadingAnchor),
            composerOuter.trailingAnchor.constraint(equalTo: trailingAnchor),
            composerOuter.bottomAnchor.constraint(equalTo: bottomAnchor),

            composerDivider.leadingAnchor.constraint(equalTo: composerOuter.leadingAnchor),
            composerDivider.trailingAnchor.constraint(equalTo: composerOuter.trailingAnchor),
            composerDivider.topAnchor.constraint(equalTo: composerOuter.topAnchor),
            composerDivider.heightAnchor.constraint(equalToConstant: 1),

            composerFrame.centerXAnchor.constraint(equalTo: composerOuter.centerXAnchor),
            composerFrame.leadingAnchor.constraint(greaterThanOrEqualTo: composerOuter.leadingAnchor, constant: 24),
            composerFrame.trailingAnchor.constraint(lessThanOrEqualTo: composerOuter.trailingAnchor, constant: -24),
            composerMaxWidth,
            composerPreferredWidth,
            composerFrame.topAnchor.constraint(equalTo: composerOuter.topAnchor, constant: 10),
            composerFrame.bottomAnchor.constraint(equalTo: composerOuter.bottomAnchor, constant: -14),

            inputScroll.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 10),
            inputScroll.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            inputScroll.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 6),
            inputScroll.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -6),
            inputHeight,

            sendButton.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -8),
            sendButton.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -7),
            sendButton.widthAnchor.constraint(equalToConstant: 30),
            sendButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    // MARK: - Header & Empty State

    private func populateAgentSelector() {
        isPopulatingPopup = true
        defer { isPopulatingPopup = false }
        agentSelector.removeAllItems()
        let ordered: [SessionAgent] = [.agy, .claude, .codex]
        for agent in ordered {
            agentSelector.addItem(withTitle: agent.title)
            if let item = agentSelector.lastItem {
                item.representedObject = agent.rawValue
                if let icon = Self.agentMenuIcon(for: agent) {
                    item.image = icon
                }
            }
        }
        selectAgentInPopup(state.agent)
    }

    private func selectAgentInPopup(_ agent: SessionAgent) {
        isPopulatingPopup = true
        defer { isPopulatingPopup = false }
        if let idx = agentSelector.itemArray.firstIndex(where: { ($0.representedObject as? String) == agent.rawValue }) {
            agentSelector.selectItem(at: idx)
        }
    }

    private static func agentMenuIcon(for agent: SessionAgent) -> NSImage? {
        if let url = Bundle.main.url(forResource: agent.rawValue, withExtension: "pdf", subdirectory: "AgentIcons"),
           let image = NSImage(contentsOf: url) {
            let sized = image.copy() as? NSImage ?? image
            sized.size = NSSize(width: 13, height: 13)
            sized.isTemplate = (agent == .codex || agent == .agy)
            return sized
        }
        return nil
    }

    private func syncHeader() {
        selectAgentInPopup(state.agent)
        if let connection {
            folderLabel.stringValue = "\(connection.name) · \(state.folderName)"
            folderBadge.toolTip = "\(connection.name): \(state.directory)"
        } else {
            folderLabel.stringValue = state.folderName
            folderBadge.toolTip = state.directory
        }
        inputView.placeholderText = "Demander à \(state.agent.title)…"
        updateComposerControls()
    }

    private func refreshEmptyState() {
        let isEmpty = transcript.messages.isEmpty
        emptyStateView.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
        resetButton.isEnabled = !isEmpty || isRunning

        guard isEmpty else { return }
        emptyTitle.stringValue = state.folderName
        if let connection {
            emptyFolderLabel.stringValue = "\(connection.name) · \(state.directory)"
        } else {
            emptyFolderLabel.stringValue = state.directory
        }

        for view in emptyAgentChips.arrangedSubviews {
            emptyAgentChips.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for agent in [SessionAgent.agy, .claude, .codex] {
            let button = WorkspaceButton(
                agent.title,
                emphasized: agent == state.agent
            )
            button.target = self
            button.action = #selector(emptyAgentChipTapped(_:))
            button.identifier = NSUserInterfaceItemIdentifier(agent.rawValue)
            emptyAgentChips.addArrangedSubview(button)
        }
    }

    private func refreshThemeColors() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        WorkspaceTheme.fill(composerOuter, color: WorkspaceTheme.canvas)
        WorkspaceTheme.fill(composerFrame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
        inputView.textColor = WorkspaceTheme.text
        inputView.insertionPointColor = WorkspaceTheme.spark
        inputView.typingAttributes = [
            .font: WorkspaceTheme.ui(13.5),
            .foregroundColor: WorkspaceTheme.text,
        ]
        inputView.needsDisplay = true
    }

    // MARK: - Transcript & Streaming

    private func loadTranscript() {
        transcript = transcriptStore.load()
        rebuildTranscript(scrollToBottom: true)
    }

    private func saveTranscript() {
        try? transcriptStore.save(transcript)
    }

    private func rebuildTranscript(scrollToBottom: Bool) {
        activeStreamRow = nil
        for view in transcriptStack.arrangedSubviews {
            transcriptStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        for message in transcript.messages {
            let isStreamingThis = isRunning && message.id == activeAssistantMessageID
            let displayMessage: ChatableMessage
            if isStreamingThis {
                var copy = message
                copy.text = streamingBuffer
                copy.activities = streamingActivities
                displayMessage = copy
            } else {
                displayMessage = message
            }
            let canRetry = !isRunning && message.role == .assistant && message.error != nil
                && message.id == transcript.messages.last?.id && lastSubmittedPrompt != nil
            let row = ChatableMessageRowView(
                message: displayMessage,
                isStreaming: isStreamingThis,
                liveActivity: isStreamingThis ? streamingActivity : nil,
                canRetry: canRetry
            )
            row.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
            row.onRetry = { [weak self] in self?.retryLastPrompt() }
            transcriptStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: transcriptStack.widthAnchor).isActive = true
            if isStreamingThis {
                activeStreamRow = row
            }
        }

        refreshEmptyState()
        if scrollToBottom {
            DispatchQueue.main.async { [weak self] in self?.scrollToBottom() }
        }
    }

    private func scrollToBottom() {
        documentView.layoutSubtreeIfNeeded()
        let contentHeight = documentView.bounds.height
        let visibleHeight = scrollView.contentView.bounds.height
        let targetY = max(0, contentHeight - visibleHeight)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func handleStreamUpdate(_ update: ChatableStreamUpdate, messageID: UUID, agent: SessionAgent) {
        guard activeAssistantMessageID == messageID else { return }
        switch update {
        case .conversationID(let cid):
            if state.conversationID(for: agent) != cid {
                state.setConversationID(cid, for: agent)
                onStateChanged?(state)
            }
        case .textDelta(let delta):
            streamingBuffer.append(delta)
            scheduleStreamRender()
        case .activity(let label):
            streamingActivity = label
            scheduleStreamRender()
        case .activityLog(let entry):
            if streamingActivities.last != entry {
                streamingActivities.append(entry)
                scheduleStreamRender()
            }
        }
    }

    private func scheduleStreamRender() {
        guard streamRenderWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.streamRenderWork = nil
            self.activeStreamRow?.updateStreaming(
                text: self.streamingBuffer,
                liveActivity: self.streamingActivity,
                activities: self.streamingActivities
            )
            self.scrollToBottom()
        }
        streamRenderWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func handleTurnOutcome(_ outcome: ChatableTurnOutcome, messageID: UUID, agent: SessionAgent) {
        guard activeAssistantMessageID == messageID else { return }
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle = nil
        activeAssistantMessageID = nil
        isRunning = false

        guard let index = transcript.messages.firstIndex(where: { $0.id == messageID }) else {
            updateComposerControls()
            return
        }

        switch outcome {
        case .success(let result):
            if let cid = result.conversationID, state.conversationID(for: agent) != cid {
                state.setConversationID(cid, for: agent)
                onStateChanged?(state)
            }
            transcript.messages[index].text = result.responseText
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].error = nil
            saveTranscript()

        case .failure(let errorMessage):
            transcript.messages[index].text = streamingBuffer
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].error = errorMessage
            saveTranscript()

        case .cancelled:
            if streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript.messages.remove(at: index)
            } else {
                transcript.messages[index].text = streamingBuffer
                transcript.messages[index].activities = streamingActivities
            }
            saveTranscript()
        }

        streamingBuffer = ""
        streamingActivity = nil
        streamingActivities = []
        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()
    }

    // MARK: - Composer & Actions

    private func updateComposerControls() {
        let hasText = !inputView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isRunning {
            sendButton.image = WorkspaceTheme.symbol("stop.fill", size: 11, weight: .semibold, color: .white)
            sendButton.toolTip = "Arrêter"
            sendButton.isEnabled = true
        } else {
            sendButton.image = WorkspaceTheme.symbol("arrow.up", size: 13, weight: .semibold, color: .white)
            sendButton.toolTip = "Envoyer (↩)"
            sendButton.isEnabled = hasText
        }

        if let layoutManager = inputView.layoutManager, let container = inputView.textContainer {
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            let target = min(160, max(36, ceil(used) + 16))
            if abs((inputHeightConstraint?.constant ?? 36) - target) > 0.5 {
                inputHeightConstraint?.constant = target
            }
        }
    }

    private func submitOrStopFromReturn() {
        guard !isRunning else { return }
        let text = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        inputView.string = ""
        inputView.needsDisplay = true
        updateComposerControls()
        submit(prompt: text)
    }

    private func retryLastPrompt() {
        guard !isRunning, let prompt = lastSubmittedPrompt else { return }
        if transcript.messages.last?.role == .assistant && transcript.messages.last?.error != nil {
            transcript.messages.removeLast()
            if transcript.messages.last?.role == .user {
                transcript.messages.removeLast()
            }
            saveTranscript()
        }
        submit(prompt: prompt)
    }

    @objc private func sendOrStopTapped() {
        if isRunning {
            stopCurrentTurn()
            rebuildTranscript(scrollToBottom: true)
        } else {
            submitOrStopFromReturn()
        }
    }

    @objc private func changeAgentFromPopup() {
        guard !isPopulatingPopup,
              let raw = agentSelector.selectedItem?.representedObject as? String,
              let agent = SessionAgent(rawValue: raw) else { return }
        selectAgent(agent)
    }

    @objc private func emptyAgentChipTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let agent = SessionAgent(rawValue: raw) else { return }
        selectAgent(agent)
        focus()
    }

    @objc private func resetTapped() {
        stopCurrentTurn()
        transcript = ChatableTranscriptDocument()
        saveTranscript()
        state.conversationIDs = [:]
        state.title = nil
        onStateChanged?(state)
        rebuildTranscript(scrollToBottom: false)
        focus()
    }

    @objc private func openInTerminalTapped() {
        onOpenInTerminal?(state)
    }
}

// MARK: - Message Row View

private final class ChatableMessageRowView: NSView {
    var onOpenURL: ((URL) -> Void)?
    var onRetry: (() -> Void)?

    private let markdownView = ChatMarkdownView()
    private let activityLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)
    private let traceLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)

    init(
        message: ChatableMessage,
        isStreaming: Bool,
        liveActivity: String?,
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
                canRetry: canRetry
            )
        }
    }

    required init?(coder: NSCoder) { nil }

    func updateStreaming(text: String, liveActivity: String?, activities: [String]) {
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
        updateTrace(activities)
    }

    private func buildUserLayout(message: ChatableMessage) {
        let bubble = NSView()
        bubble.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(bubble, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(bubble, color: WorkspaceTheme.border)
        bubble.layer?.borderWidth = 1
        bubble.layer?.cornerRadius = 14

        let label = ChatableUserMessageLabel(text: message.text)
        bubble.addSubview(label)
        addSubview(bubble)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),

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

        traceLabel.lineBreakMode = .byTruncatingTail
        traceLabel.maximumNumberOfLines = 2
        traceLabel.cell?.wraps = true
        updateTrace(message.activities)
        mainStack.addArrangedSubview(traceLabel)

        let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        markdownView.setMarkdown(cleaned)
        markdownView.isHidden = cleaned.isEmpty
        mainStack.addArrangedSubview(markdownView)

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
            traceLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            markdownView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
    }

    private func updateTrace(_ activities: [String]) {
        if activities.isEmpty {
            traceLabel.stringValue = ""
            traceLabel.isHidden = true
        } else {
            let preview = activities.suffix(3).joined(separator: "  ·  ")
            traceLabel.stringValue = activities.count > 3 ? "…  ·  \(preview)" : preview
            traceLabel.isHidden = false
        }
    }

    @objc private func retryTapped() {
        onRetry?()
    }
}

/// Selectable, naturally wrapping text label for user bubbles that sizes tightly to short messages
/// and wraps smoothly up to the bubble's maximum width on longer prompts.
private final class ChatableUserMessageLabel: NSTextField {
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
}
