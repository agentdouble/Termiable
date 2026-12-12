import AppKit
import TerminalCore
import UniformTypeIdentifiers

/// Native macOS agent chat view embedded inside a dockable/splittable session tab.
final class ChatableView: NSView {
    private static let maxColumnWidth: CGFloat = 820

    var onStateChanged: ((ChatableTabState) -> Void)?
    var onStatusChanged: ((TerminalProgramStatus?) -> Void)?
    var onOpenInTerminal: ((ChatableTabState) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    var agentClient: ChatableAgentRunning = ChatableCLIClient()

    private(set) var state: ChatableTabState
    private let connection: SSHConnection?
    private let transcriptStore: ChatableTranscriptStore
    private(set) var transcript = ChatableTranscriptDocument()
    private(set) var isRunning = false
    private(set) var agentState: TerminalProgramStatus.State = .idle
    private(set) var pendingAttachments: [ChatableImageAttachment] = []

    var programStatus: TerminalProgramStatus? {
        guard agentState != .idle else { return nil }
        return TerminalProgramStatus(application: state.agent.programApplication, state: agentState)
    }

    var needsAttention: Bool {
        agentState == .done || agentState == .error
    }

    private let topBar = NSView()
    let agentSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let modelSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let effortSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let statusPill = NSStackView()
    private let statusDot = NSView()
    private let statusLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .medium)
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
    private let composerContentStack = NSStackView()
    private let attachmentsStrip = NSStackView()
    private let inputScroll = NSScrollView()
    let inputView = ChatInputTextView()
    private var inputHeightConstraint: NSLayoutConstraint?
    let attachButton = WorkspaceButton(symbol: "photo.badge.plus", help: "Joindre une image (ou glisser / ⌘V)", symbolSize: 13)
    let sendButton = WorkspaceButton(symbol: "arrow.up", help: "Envoyer (↩)", title: "", emphasized: true, symbolSize: 13)

    private var activeHandle: ChatableTurnHandle?
    private var activeAssistantMessageID: UUID?
    private weak var activeStreamRow: ChatableMessageRowView?
    private var streamingBuffer = ""
    private var streamingActivity: String?
    private var streamingLiveOutput: String?
    private var streamingActivities: [String] = []
    private var streamRenderWork: DispatchWorkItem?
    private var lastSubmittedPrompt: String?
    private var lastSubmittedAttachments: [ChatableImageAttachment] = []
    private var configSnapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    private var loadingConfigAgents: Set<SessionAgent> = []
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
        registerForDraggedTypes([.fileURL, .png, .tiff])
        buildLayout()
        loadTranscript()
        syncHeader()
        refreshAgentConfig(for: state.agent)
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
        acknowledgeStatus()
        window?.makeFirstResponder(inputView)
    }

    func acknowledgeStatus() {
        if agentState == .done {
            setAgentState(.idle)
        }
    }

    func stopCurrentTurn() {
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle?.cancel()
        activeHandle = nil
        if isRunning {
            isRunning = false
            setAgentState(.idle)
            updateComposerControls()
        }
    }

    func selectAgent(_ agent: SessionAgent) {
        guard state.agent != agent else { return }
        if isRunning { stopCurrentTurn() }
        state.agent = agent
        if agentState == .error || agentState == .done {
            setAgentState(.idle)
        }
        onStateChanged?(state)
        syncHeader()
        refreshAgentConfig(for: agent)
        refreshEmptyState()
        updateComposerControls()
    }

    func applyConfigSnapshot(_ snapshot: ChatableAgentConfigSnapshot) {
        configSnapshots[snapshot.agent] = snapshot
        if snapshot.agent == state.agent {
            syncModelAndEffortSelectors()
        }
    }

    private func refreshAgentConfig(for agent: SessionAgent) {
        if configSnapshots[agent] != nil {
            syncModelAndEffortSelectors()
            return
        }
        // Populate immediately from local config files (no subprocess wait) when local, then enrich asynchronously.
        if connection == nil {
            let quick = ChatableAgentConfigResolver.loadLocal(for: agent, includeCLIDiscovery: false)
            configSnapshots[agent] = quick
            syncModelAndEffortSelectors()
            guard agent == .agy, !loadingConfigAgents.contains(agent) else { return }
        } else {
            syncModelAndEffortSelectors()
            guard !loadingConfigAgents.contains(agent) else { return }
        }

        loadingConfigAgents.insert(agent)
        let conn = connection
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let full: ChatableAgentConfigSnapshot
            if let conn {
                full = ChatableAgentConfigResolver.loadRemote(for: agent, connection: conn)
            } else {
                full = ChatableAgentConfigResolver.loadLocal(for: agent, includeCLIDiscovery: true)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.loadingConfigAgents.remove(agent)
                self.configSnapshots[agent] = full
                if self.state.agent == agent {
                    self.syncModelAndEffortSelectors()
                }
            }
        }
    }

    @discardableResult
    func attachImage(from url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ChatableImageAttachment.supportedExtensions.contains(ext),
              let attachment = try? transcriptStore.copyAttachmentFile(from: url) else { return false }
        pendingAttachments.append(attachment)
        rebuildPendingAttachmentsStrip()
        updateComposerControls()
        return true
    }

    @discardableResult
    func attachImage(_ image: NSImage, filename: String = "image.png") -> Bool {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]),
              let attachment = try? transcriptStore.saveAttachmentData(png, filename: filename, fileExtension: "png") else {
            return false
        }
        pendingAttachments.append(attachment)
        rebuildPendingAttachmentsStrip()
        updateComposerControls()
        return true
    }

    func removePendingAttachment(id: UUID) {
        if let idx = pendingAttachments.firstIndex(where: { $0.id == id }) {
            let removed = pendingAttachments.remove(at: idx)
            try? FileManager.default.removeItem(atPath: removed.localPath)
            rebuildPendingAttachmentsStrip()
            updateComposerControls()
        }
    }

    func submit(prompt rawText: String, attachments explicitAttachments: [ChatableImageAttachment]? = nil) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentsToSend = explicitAttachments ?? pendingAttachments
        guard (!trimmed.isEmpty || !attachmentsToSend.isEmpty), !isRunning else { return }

        if explicitAttachments == nil {
            pendingAttachments = []
            rebuildPendingAttachmentsStrip()
        }

        lastSubmittedPrompt = trimmed
        lastSubmittedAttachments = attachmentsToSend
        let userMessage = ChatableMessage(
            role: .user,
            agent: state.agent,
            text: trimmed,
            attachments: attachmentsToSend
        )
        let assistantMessage = ChatableMessage(role: .assistant, agent: state.agent, text: "")
        transcript.messages.append(userMessage)
        transcript.messages.append(assistantMessage)

        if state.title == nil {
            let firstLine = trimmed.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackTitle = !firstLine.isEmpty ? firstLine : (attachmentsToSend.first?.filename ?? "")
            if !fallbackTitle.isEmpty {
                let short = fallbackTitle.count > 24 ? String(fallbackTitle.prefix(24)) + "…" : fallbackTitle
                state.title = short
                onStateChanged?(state)
            }
        }
        saveTranscript()

        activeAssistantMessageID = assistantMessage.id
        streamingBuffer = ""
        streamingActivity = nil
        streamingLiveOutput = nil
        streamingActivities = []
        isRunning = true
        setAgentState(.working)

        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()

        let request = ChatableTurnRequest(
            agent: state.agent,
            prompt: trimmed,
            conversationID: state.conversationID(for: state.agent),
            directory: state.directory,
            connection: connection,
            imagePaths: attachmentsToSend.map(\.localPath),
            model: state.modelOverride(for: state.agent),
            effort: state.effortOverride(for: state.agent)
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

        modelSelector.toolTip = "Modèle de l’agent"
        modelSelector.setAccessibilityLabel("Modèle")
        modelSelector.setAccessibilityIdentifier("chatable.modelSelector")
        modelSelector.target = self
        modelSelector.action = #selector(changeModelFromPopup)
        modelSelector.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        modelSelector.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        effortSelector.toolTip = "Effort de raisonnement"
        effortSelector.setAccessibilityLabel("Effort")
        effortSelector.setAccessibilityIdentifier("chatable.effortSelector")
        effortSelector.target = self
        effortSelector.action = #selector(changeEffortFromPopup)
        effortSelector.setContentHuggingPriority(.required, for: .horizontal)
        effortSelector.setContentCompressionResistancePriority(.required, for: .horizontal)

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

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
        ])
        statusLabel.lineBreakMode = .byTruncatingTail
        statusPill.orientation = .horizontal
        statusPill.alignment = .centerY
        statusPill.spacing = 5
        statusPill.addArrangedSubview(statusDot)
        statusPill.addArrangedSubview(statusLabel)
        statusPill.isHidden = true

        let leftStack = NSStackView(views: [agentSelector, modelSelector, effortSelector, folderBadge, statusPill])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.detachesHiddenViews = true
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
            if focused {
                self.acknowledgeStatus()
            }
        }
        inputView.onTextChanged = { [weak self] in
            self?.updateComposerControls()
        }
        inputView.onPasteImages = { [weak self] images, urls in
            guard let self else { return false }
            var attached = false
            for url in urls where self.attachImage(from: url) {
                attached = true
            }
            for (index, img) in images.enumerated() {
                let name = images.count == 1 ? "capture.png" : "capture-\(index + 1).png"
                if self.attachImage(img, filename: name) {
                    attached = true
                }
            }
            return attached
        }

        attachmentsStrip.orientation = .horizontal
        attachmentsStrip.alignment = .centerY
        attachmentsStrip.spacing = 8
        attachmentsStrip.isHidden = true
        attachmentsStrip.translatesAutoresizingMaskIntoConstraints = false

        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.hasHorizontalScroller = false
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        inputScroll.documentView = inputView
        inputScroll.translatesAutoresizingMaskIntoConstraints = false

        attachButton.setAccessibilityIdentifier("chatable.attachImage")
        attachButton.target = self
        attachButton.action = #selector(attachImageTapped)
        attachButton.translatesAutoresizingMaskIntoConstraints = false

        sendButton.setAccessibilityIdentifier("chatable.send")
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        let inputRow = NSView()
        inputRow.translatesAutoresizingMaskIntoConstraints = false
        inputRow.addSubview(attachButton)
        inputRow.addSubview(inputScroll)
        inputRow.addSubview(sendButton)

        composerContentStack.orientation = .vertical
        composerContentStack.alignment = .leading
        composerContentStack.spacing = 6
        composerContentStack.detachesHiddenViews = true
        composerContentStack.translatesAutoresizingMaskIntoConstraints = false
        composerContentStack.addArrangedSubview(attachmentsStrip)
        composerContentStack.addArrangedSubview(inputRow)
        composerFrame.addSubview(composerContentStack)

        let inputHeight = inputScroll.heightAnchor.constraint(equalToConstant: 36)
        inputHeightConstraint = inputHeight

        NSLayoutConstraint.activate([
            attachButton.leadingAnchor.constraint(equalTo: inputRow.leadingAnchor),
            attachButton.bottomAnchor.constraint(equalTo: inputRow.bottomAnchor, constant: -2),
            attachButton.widthAnchor.constraint(equalToConstant: 28),
            attachButton.heightAnchor.constraint(equalToConstant: 28),

            inputScroll.leadingAnchor.constraint(equalTo: attachButton.trailingAnchor, constant: 6),
            inputScroll.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            inputScroll.topAnchor.constraint(equalTo: inputRow.topAnchor),
            inputScroll.bottomAnchor.constraint(equalTo: inputRow.bottomAnchor),
            inputHeight,

            sendButton.trailingAnchor.constraint(equalTo: inputRow.trailingAnchor),
            sendButton.bottomAnchor.constraint(equalTo: inputRow.bottomAnchor, constant: -2),
            sendButton.widthAnchor.constraint(equalToConstant: 30),
            sendButton.heightAnchor.constraint(equalToConstant: 28),

            composerContentStack.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 8),
            composerContentStack.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -8),
            composerContentStack.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 6),
            composerContentStack.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -6),
            inputRow.widthAnchor.constraint(equalTo: composerContentStack.widthAnchor),
        ])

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
        syncModelAndEffortSelectors()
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

    private func syncModelAndEffortSelectors() {
        isPopulatingPopup = true
        defer { isPopulatingPopup = false }

        let snapshot = configSnapshots[state.agent]
        let defaultModel = snapshot?.configuredModel
        let currentModelOverride = state.modelOverride(for: state.agent)

        modelSelector.removeAllItems()
        let defaultModelTitle = defaultModel ?? "Modèle par défaut"
        modelSelector.addItem(withTitle: defaultModelTitle)
        modelSelector.lastItem?.representedObject = ""

        let options = snapshot?.availableModels ?? []
        var addedIDs = Set<String>()
        for opt in options {
            if let def = defaultModel,
               opt.id.caseInsensitiveCompare(def) == .orderedSame
                || opt.label.caseInsensitiveCompare(def) == .orderedSame {
                continue
            }
            guard addedIDs.insert(opt.id.lowercased()).inserted else { continue }
            modelSelector.addItem(withTitle: opt.label)
            modelSelector.lastItem?.representedObject = opt.id
        }
        if let override = currentModelOverride,
           !modelSelector.itemArray.contains(where: { ($0.representedObject as? String)?.caseInsensitiveCompare(override) == .orderedSame }) {
            modelSelector.addItem(withTitle: override)
            modelSelector.lastItem?.representedObject = override
        }

        if let override = currentModelOverride,
           let idx = modelSelector.itemArray.firstIndex(where: { ($0.representedObject as? String)?.caseInsensitiveCompare(override) == .orderedSame }) {
            modelSelector.selectItem(at: idx)
        } else {
            modelSelector.selectItem(at: 0)
        }
        modelSelector.isHidden = (defaultModel == nil && options.isEmpty && currentModelOverride == nil)

        // Effort selector
        let defaultEffort = snapshot?.configuredEffort
        let currentEffortOverride = state.effortOverride(for: state.agent)
        let efforts = snapshot?.availableEfforts ?? ChatableAgentConfigResolver.defaultEfforts(for: state.agent)

        effortSelector.removeAllItems()
        let defaultEffortTitle = defaultEffort.map(Self.displayEffort) ?? "Effort défaut"
        effortSelector.addItem(withTitle: defaultEffortTitle)
        effortSelector.lastItem?.representedObject = ""
        for level in efforts {
            if let def = defaultEffort, def.caseInsensitiveCompare(level) == .orderedSame { continue }
            effortSelector.addItem(withTitle: Self.displayEffort(level))
            effortSelector.lastItem?.representedObject = level
        }
        if let override = currentEffortOverride,
           let idx = effortSelector.itemArray.firstIndex(where: { ($0.representedObject as? String)?.caseInsensitiveCompare(override) == .orderedSame }) {
            effortSelector.selectItem(at: idx)
        } else {
            effortSelector.selectItem(at: 0)
        }
    }

    private static func displayEffort(_ raw: String) -> String {
        switch raw.lowercased() {
        case "none": return "Aucun"
        case "minimal": return "Minimal"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        default: return raw
        }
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
                liveOutput: isStreamingThis ? streamingLiveOutput : nil,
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

    private func setAgentState(_ next: TerminalProgramStatus.State) {
        let changed = (agentState != next)
        agentState = next
        refreshStatusIndicator()
        if changed {
            onStatusChanged?(programStatus)
        }
    }

    private func refreshStatusIndicator() {
        switch agentState {
        case .working:
            WorkspaceTheme.fill(statusDot, color: WorkspaceTheme.accent)
            statusLabel.stringValue = streamingActivity ?? "En cours…"
            statusLabel.textColor = WorkspaceTheme.accent
            statusPill.isHidden = false
        case .done:
            WorkspaceTheme.fill(statusDot, color: WorkspaceTheme.attention)
            statusLabel.stringValue = "Terminé"
            statusLabel.textColor = WorkspaceTheme.attention
            statusPill.isHidden = false
        case .error:
            WorkspaceTheme.fill(statusDot, color: WorkspaceTheme.attention)
            statusLabel.stringValue = "Erreur"
            statusLabel.textColor = WorkspaceTheme.attention
            statusPill.isHidden = false
        default:
            statusPill.isHidden = true
        }
    }

    private func isActivelyViewed() -> Bool {
        guard let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else { return false }
        return true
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
            refreshStatusIndicator()
            scheduleStreamRender()
        case .liveOutput(let output):
            streamingLiveOutput = output
            scheduleStreamRender()
        case .activityLog(let entry):
            if streamingActivities.last != entry {
                streamingActivities.append(entry)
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
                liveOutput: self.streamingLiveOutput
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
            setAgentState(isActivelyViewed() ? .idle : .done)

        case .failure(let errorMessage):
            transcript.messages[index].text = streamingBuffer
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].error = errorMessage
            saveTranscript()
            setAgentState(.error)

        case .cancelled:
            if streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript.messages.remove(at: index)
            } else {
                transcript.messages[index].text = streamingBuffer
                transcript.messages[index].activities = streamingActivities
            }
            saveTranscript()
            setAgentState(.idle)
        }

        streamingBuffer = ""
        streamingActivity = nil
        streamingLiveOutput = nil
        streamingActivities = []
        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()
    }

    // MARK: - Composer & Actions

    private func updateComposerControls() {
        let hasText = !inputView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !pendingAttachments.isEmpty
        attachButton.isEnabled = !isRunning
        if isRunning {
            sendButton.image = WorkspaceTheme.symbol("stop.fill", size: 11, weight: .semibold, color: .white)
            sendButton.toolTip = "Arrêter"
            sendButton.isEnabled = true
        } else {
            sendButton.image = WorkspaceTheme.symbol("arrow.up", size: 13, weight: .semibold, color: .white)
            sendButton.toolTip = "Envoyer (↩)"
            sendButton.isEnabled = hasText || hasAttachments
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

    private func rebuildPendingAttachmentsStrip() {
        for view in attachmentsStrip.arrangedSubviews {
            attachmentsStrip.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        attachmentsStrip.isHidden = pendingAttachments.isEmpty
        for item in pendingAttachments {
            let chip = ChatableAttachmentThumbView(attachment: item, removable: true)
            chip.onRemove = { [weak self] in self?.removePendingAttachment(id: item.id) }
            chip.onOpen = {
                NSWorkspace.shared.open(URL(fileURLWithPath: item.localPath))
            }
            attachmentsStrip.addArrangedSubview(chip)
        }
    }

    private func submitOrStopFromReturn() {
        guard !isRunning else { return }
        let text = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }
        inputView.string = ""
        inputView.needsDisplay = true
        updateComposerControls()
        submit(prompt: text)
    }

    private func retryLastPrompt() {
        guard !isRunning, let prompt = lastSubmittedPrompt else { return }
        let attachments = lastSubmittedAttachments
        if transcript.messages.last?.role == .assistant && transcript.messages.last?.error != nil {
            transcript.messages.removeLast()
            if transcript.messages.last?.role == .user {
                transcript.messages.removeLast()
            }
            saveTranscript()
        }
        submit(prompt: prompt, attachments: attachments)
    }

    @objc private func attachImageTapped() {
        guard !isRunning else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.prompt = "Joindre"
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self else { return }
            for url in panel.urls {
                _ = self.attachImage(from: url)
            }
            self.focus()
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    // MARK: - Paste & Drag & Drop Images

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !isRunning,
           !isHiddenOrHasHiddenAncestor,
           event.type == .keyDown,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let responder = window?.firstResponder
            let targetsChatable = (responder === window) || ((responder as? NSView)?.isDescendant(of: self) == true)
            if (flags == .command || flags == .control),
               targetsChatable,
               inputView.handleImagePaste(from: NSPasteboard.general) {
                focus()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !isRunning, hasImageDragPayload(sender.draggingPasteboard) else { return [] }
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.accent)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
        guard !isRunning else { return false }
        let pb = sender.draggingPasteboard
        var attached = false
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in fileURLs where attachImage(from: url) {
                attached = true
            }
        }
        if !attached {
            if let png = pb.data(forType: .png), let img = NSImage(data: png), attachImage(img, filename: "image.png") {
                attached = true
            } else if let tiff = pb.data(forType: .tiff), let img = NSImage(data: tiff), attachImage(img, filename: "image.png") {
                attached = true
            }
        }
        if attached { focus() }
        return attached
    }

    private func hasImageDragPayload(_ pb: NSPasteboard) -> Bool {
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           fileURLs.contains(where: { ChatableImageAttachment.supportedExtensions.contains($0.pathExtension.lowercased()) }) {
            return true
        }
        return pb.data(forType: .png) != nil || pb.data(forType: .tiff) != nil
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

    @objc private func changeModelFromPopup() {
        guard !isPopulatingPopup,
              let raw = modelSelector.selectedItem?.representedObject as? String else { return }
        let value = raw.isEmpty ? nil : raw
        state.setModelOverride(value, for: state.agent)
        onStateChanged?(state)
    }

    @objc private func changeEffortFromPopup() {
        guard !isPopulatingPopup,
              let raw = effortSelector.selectedItem?.representedObject as? String else { return }
        let value = raw.isEmpty ? nil : raw
        state.setEffortOverride(value, for: state.agent)
        onStateChanged?(state)
    }

    @objc private func emptyAgentChipTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let agent = SessionAgent(rawValue: raw) else { return }
        selectAgent(agent)
        focus()
    }

    @objc private func resetTapped() {
        stopCurrentTurn()
        for item in pendingAttachments {
            try? FileManager.default.removeItem(atPath: item.localPath)
        }
        pendingAttachments = []
        rebuildPendingAttachmentsStrip()
        transcript = ChatableTranscriptDocument()
        saveTranscript()
        state.conversationIDs = [:]
        state.title = nil
        setAgentState(.idle)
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
    private let liveOutputContainer = NSView()
    private let liveOutputLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)

    init(
        message: ChatableMessage,
        isStreaming: Bool,
        liveActivity: String?,
        liveOutput: String?,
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
                canRetry: canRetry
            )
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
}

/// Selectable, naturally wrapping text label for user bubbles that sizes tightly to short messages
/// and wraps smoothly up to the bubble's maximum width on longer prompts.
private final class ChatableUserMessageLabel: NSTextField {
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
private final class ChatableAttachmentThumbView: NSView {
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
