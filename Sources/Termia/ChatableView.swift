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
    private(set) var agentStateChangedAt = Date()
    private(set) var pendingAttachments: [ChatableImageAttachment] = []
    private(set) var queuedPrompts: [ChatableQueuedPrompt] = []
    private(set) var isPinnedToBottom = true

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
    let usageLabel = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
    private let folderBadge = NSStackView()
    private let folderIcon = NSImageView()
    private let folderLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
    let historyButton = WorkspaceButton(symbol: "clock.arrow.circlepath", help: "Historique des discussions du dossier")
    let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal")
    let resetButton = WorkspaceButton(symbol: "arrow.counterclockwise", help: "Nouvelle discussion", title: "Nouveau")

    private let scrollView = NSScrollView()
    private let documentView = ChatFlippedDocumentView()
    private let transcriptStack = NSStackView()
    let scrollToBottomButton = WorkspaceButton(symbol: "arrow.down", help: "Revenir en bas", symbolSize: 12)
    private let emptyStateView = NSStackView()
    private let emptyTitle = WorkspaceTheme.label("Chatable", size: 18, color: WorkspaceTheme.text, weight: .medium)
    private let emptyFolderLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted, weight: .regular)
    private let emptyAgentChips = NSStackView()

    private let composerOuter = NSView()
    private let composerFrame = NSView()
    private let composerContentStack = NSStackView()
    private let queueStrip = NSStackView()
    private let attachmentsStrip = NSStackView()
    private let inputScroll = NSScrollView()
    let inputView = ChatInputTextView()
    let inlineMenu = ChatableInlineMenuView()
    private var inputHeightConstraint: NSLayoutConstraint?
    let attachButton = WorkspaceButton(symbol: "paperclip", help: "Joindre une image ou un fichier (ou glisser / ⌘V)", symbolSize: 13)
    let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 10.5)
    let sendButton = WorkspaceButton(symbol: "arrow.up", help: "Envoyer (↩)", title: "", emphasized: true, symbolSize: 13)

    private var activeHandle: ChatableTurnHandle?
    private var activeAssistantMessageID: UUID?
    private weak var activeStreamRow: ChatableMessageRowView?
    private var streamingBuffer = ""
    private var streamingActivity: String?
    private var streamingLiveOutput: String?
    private var streamingActivities: [String] = []
    private var streamingPromptChoices: [ChatableQuestionPrompt] = []
    private var streamRenderWork: DispatchWorkItem?
    private var lastSubmittedPrompt: String?
    private var lastSubmittedAttachments: [ChatableImageAttachment] = []
    private var configSnapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    private var loadingConfigAgents: Set<SessionAgent> = []
    private var indexedFiles: [String] = []
    private var lastFileScanDate: Date?
    private var isScanningFiles = false
    private var slashCommands: [ChatableSlashCommand] = ChatableSlashCatalog.builtInCommands
    private var activeTrigger: ChatableAutocompleteTrigger?
    private var promptHistoryIndex: Int?
    private var savedDraftBeforeHistory = ""
    private var isUpdatingInputProgrammatically = false
    private var isProgrammaticScroll = false
    private var isPopulatingPopup = false
    private var scrollBoundsObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?

    init(
        state: ChatableTabState,
        connection: SSHConnection?,
        transcriptStore: ChatableTranscriptStore,
        agentClient: ChatableAgentRunning = ChatableCLIClient()
    ) {
        self.state = state
        self.connection = connection
        self.transcriptStore = transcriptStore
        self.agentClient = agentClient
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Chatable")
        setAccessibilityIdentifier("chatable.root.\(state.id.uuidString)")
        registerForDraggedTypes([.fileURL, .png, .tiff])
        buildLayout()
        loadTranscript()
        syncHeader()
        refreshUsageIndicator()
        refreshAgentConfig(for: state.agent)
        loadSlashCatalogAsync()
        refreshEmptyState()
        appearanceObservation = observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshThemeColors() }
        }
        if connection != nil, transcript.activeRemoteRun != nil {
            DispatchQueue.main.async { [weak self] in
                self?.resumeActiveRemoteRunIfNeeded()
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let scrollBoundsObserver {
            NotificationCenter.default.removeObserver(scrollBoundsObserver)
        }
        appearanceObservation?.invalidate()
        activeHandle?.detach()
    }

    func setIndexedFilesForTesting(_ files: [String]) {
        indexedFiles = files
        lastFileScanDate = Date()
    }

    func setSlashCommandsForTesting(_ commands: [ChatableSlashCommand]) {
        slashCommands = commands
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
        let stoppedID = activeAssistantMessageID
        activeAssistantMessageID = nil
        activeStreamRow = nil
        let wasRunning = isRunning
        isRunning = false
        let hadRemoteRun = transcript.activeRemoteRun != nil
        transcript.activeRemoteRun = nil
        if wasRunning, let stoppedID,
           let index = transcript.messages.firstIndex(where: { $0.id == stoppedID }) {
            if streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript.messages.remove(at: index)
            } else {
                transcript.messages[index].text = streamingBuffer
                transcript.messages[index].activities = streamingActivities
            }
            saveTranscript()
            archiveCurrentConversation()
        } else if hadRemoteRun {
            saveTranscript()
        }
        streamingBuffer = ""
        streamingActivity = nil
        streamingLiveOutput = nil
        streamingActivities = []
        streamingPromptChoices = []
        if wasRunning {
            setAgentState(.idle)
            updateComposerControls()
        }
    }

    /// Detaches from an in-flight remote SSH turn (e.g. when quitting Termiable) so the
    /// detached remote agent keeps running and automatically re-attaches on next launch.
    func detachCurrentTurn() {
        guard connection != nil, isRunning else {
            stopCurrentTurn()
            return
        }
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle?.detach()
        activeHandle = nil
        if let activeID = activeAssistantMessageID,
           let index = transcript.messages.firstIndex(where: { $0.id == activeID }) {
            transcript.messages[index].text = streamingBuffer
            transcript.messages[index].activities = streamingActivities
            saveTranscript()
            archiveCurrentConversation()
        }
        activeAssistantMessageID = nil
        activeStreamRow = nil
        isRunning = false
        streamingBuffer = ""
        streamingActivity = nil
        streamingLiveOutput = nil
        streamingActivities = []
        streamingPromptChoices = []
    }

    func resumeActiveRemoteRunIfNeeded() {
        guard !isRunning, let connection, let pending = transcript.activeRemoteRun else { return }
        guard let index = transcript.messages.firstIndex(where: { $0.id == pending.messageID }) else {
            transcript.activeRemoteRun = nil
            saveTranscript()
            return
        }
        let existingMessage = transcript.messages[index]
        activeAssistantMessageID = pending.messageID
        streamingBuffer = existingMessage.text
        streamingActivity = "Reprise de la session sur \(connection.name)…"
        streamingLiveOutput = nil
        streamingActivities = existingMessage.activities
        streamingPromptChoices = []
        isRunning = true
        isPinnedToBottom = true
        updateScrollToBottomButtonVisibility()
        setAgentState(.working)
        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()

        let request = ChatableTurnRequest(
            agent: pending.agent,
            prompt: "",
            conversationID: state.conversationID(for: pending.agent),
            directory: state.directory,
            connection: connection,
            model: state.modelOverride(for: pending.agent),
            effort: state.effortOverride(for: pending.agent),
            runID: pending.runID,
            resumeOffset: pending.stdoutOffset,
            initialResponseText: existingMessage.text
        )
        let targetMessageID = pending.messageID
        let requestAgent = pending.agent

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

    func selectAgent(_ agent: SessionAgent) {
        guard state.agent != agent else { return }
        let wasRunning = isRunning
        if wasRunning { stopCurrentTurn() }
        state.agent = agent
        if agentState == .error || agentState == .done {
            setAgentState(.idle)
        }
        onStateChanged?(state)
        syncHeader()
        refreshAgentConfig(for: agent)
        refreshUsageIndicator()
        if wasRunning {
            rebuildTranscript(scrollToBottom: isPinnedToBottom)
        } else {
            refreshEmptyState()
        }
        updateComposerControls()
    }

    func applyConfigSnapshot(_ snapshot: ChatableAgentConfigSnapshot) {
        configSnapshots[snapshot.agent] = snapshot
        if snapshot.agent == state.agent {
            syncModelAndEffortSelectors()
        }
    }

    private func refreshAgentConfig(for agent: SessionAgent) {
        if let cached = configSnapshots[agent], !cached.isFallback {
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
                // Keep fallback snapshots displayable without preventing retries once SSH recovers.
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
        guard !trimmed.isEmpty || !attachmentsToSend.isEmpty else { return }

        // Handle immediate slash commands even when typed manually without clicking the autocomplete menu.
        if attachmentsToSend.isEmpty, handleDirectSlashCommandIfImmediate(trimmed) {
            return
        }

        if isRunning {
            if explicitAttachments == nil {
                pendingAttachments = []
                rebuildPendingAttachmentsStrip()
            }
            enqueuePrompt(text: trimmed, attachments: attachmentsToSend)
            return
        }

        if explicitAttachments == nil {
            pendingAttachments = []
            rebuildPendingAttachmentsStrip()
        }

        let dispatchedPrompt = expandSlashPromptIfNeeded(trimmed)
        lastSubmittedPrompt = trimmed
        lastSubmittedAttachments = attachmentsToSend
        promptHistoryIndex = nil
        savedDraftBeforeHistory = ""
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
        archiveCurrentConversation()

        activeAssistantMessageID = assistantMessage.id
        streamingBuffer = ""
        streamingActivity = nil
        streamingLiveOutput = nil
        streamingActivities = []
        streamingPromptChoices = []
        isRunning = true
        isPinnedToBottom = true
        updateScrollToBottomButtonVisibility()
        setAgentState(.working)

        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()

        let request = ChatableTurnRequest(
            agent: state.agent,
            prompt: dispatchedPrompt,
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

    func enqueuePrompt(text: String, attachments: [ChatableImageAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        queuedPrompts.append(ChatableQueuedPrompt(text: trimmed, attachments: attachments))
        rebuildQueueStrip()
        updateComposerControls()
    }

    func removeQueuedPrompt(id: UUID) {
        let removed = queuedPrompts.filter { $0.id == id }
        queuedPrompts.removeAll { $0.id == id }
        cleanupUnusedAttachments(removed.flatMap(\.attachments))
        rebuildQueueStrip()
        updateComposerControls()
    }

    private func cleanupUnusedAttachments(_ candidates: [ChatableImageAttachment]) {
        guard !candidates.isEmpty else { return }
        let kept = Set(
            transcript.messages.flatMap(\.attachments).map(\.localPath)
                + pendingAttachments.map(\.localPath)
                + queuedPrompts.flatMap(\.attachments).map(\.localPath)
                + archivedConversations().flatMap(\.messages).flatMap(\.attachments).map(\.localPath)
        )
        for item in candidates where !kept.contains(item.localPath) {
            try? FileManager.default.removeItem(atPath: item.localPath)
        }
    }

    func editQueuedPrompt(id: UUID) {
        guard let idx = queuedPrompts.firstIndex(where: { $0.id == id }) else { return }
        let item = queuedPrompts.remove(at: idx)
        if !item.attachments.isEmpty {
            pendingAttachments.append(contentsOf: item.attachments)
            rebuildPendingAttachmentsStrip()
        }
        setInputTextProgrammatically(item.text)
        rebuildQueueStrip()
        updateComposerControls()
        focus()
    }

    func insertFileMention(for url: URL) {
        let token = ChatableAutocompleteParser.mentionToken(for: url, relativeTo: state.directory)
        let existing = inputView.string
        let selected = inputView.selectedRange()
        let insertLocation = min(max(0, selected.location), (existing as NSString).length)
        let needsLeadingSpace = insertLocation > 0 && !(existing as NSString).substring(with: NSRange(location: insertLocation - 1, length: 1)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let replacement = (needsLeadingSpace ? " " : "") + token + " "
        let mutable = NSMutableString(string: existing)
        mutable.replaceCharacters(in: NSRange(location: insertLocation, length: min(selected.length, mutable.length - insertLocation)), with: replacement)
        setInputTextProgrammatically(mutable as String, cursorLocation: insertLocation + (replacement as NSString).length)
    }

    func restoreConversation(_ archived: ChatableArchivedConversation) {
        if isRunning { stopCurrentTurn() }
        archiveCurrentConversation()
        var restoredUsageByAgent: [String: ChatableUsageSummary]? = nil
        if let usage = archived.usage {
            restoredUsageByAgent = [archived.agent.rawValue: usage]
        }
        transcript = ChatableTranscriptDocument(
            version: 1,
            threadID: archived.id,
            messages: archived.messages,
            usage: archived.usage,
            usageByAgent: restoredUsageByAgent
        )
        lastSubmittedPrompt = nil
        lastSubmittedAttachments = []
        state.agent = archived.agent
        state.conversationIDs = archived.conversationIDs
        state.title = archived.title
        saveTranscript()
        setAgentState(.idle)
        onStateChanged?(state)
        syncHeader()
        refreshAgentConfig(for: state.agent)
        refreshUsageIndicator()
        isPinnedToBottom = true
        rebuildTranscript(scrollToBottom: true)
        updateComposerControls()
        focus()
    }

    func archivedConversations() -> [ChatableArchivedConversation] {
        transcriptStore.conversationArchive(for: state.directory, connectionID: connection?.id).load()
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

        usageLabel.font = WorkspaceTheme.mono(10.5, weight: .medium)
        usageLabel.textColor = WorkspaceTheme.muted
        usageLabel.lineBreakMode = .byTruncatingTail
        usageLabel.isHidden = true
        usageLabel.setAccessibilityIdentifier("chatable.usage")

        let leftStack = NSStackView(views: [agentSelector, modelSelector, effortSelector, folderBadge, statusPill, usageLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.detachesHiddenViews = true
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(leftStack)

        historyButton.setAccessibilityIdentifier("chatable.history")
        historyButton.target = self
        historyButton.action = #selector(historyTapped)

        openTerminalButton.setAccessibilityIdentifier("chatable.openTerminal")
        openTerminalButton.target = self
        openTerminalButton.action = #selector(openInTerminalTapped)

        resetButton.setAccessibilityIdentifier("chatable.reset")
        resetButton.target = self
        resetButton.action = #selector(resetTapped)

        let rightStack = NSStackView(views: [historyButton, openTerminalButton, resetButton])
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
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)

        scrollBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.handleScrollBoundsChanged()
        }

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        transcriptStack.orientation = .vertical
        transcriptStack.alignment = .leading
        transcriptStack.spacing = 18
        transcriptStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(transcriptStack)

        scrollToBottomButton.translatesAutoresizingMaskIntoConstraints = false
        scrollToBottomButton.setAccessibilityIdentifier("chatable.scrollToBottom")
        scrollToBottomButton.target = self
        scrollToBottomButton.action = #selector(scrollToBottomTapped)
        scrollToBottomButton.isHidden = true
        scrollToBottomButton.wantsLayer = true
        WorkspaceTheme.fill(scrollToBottomButton, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(scrollToBottomButton, color: WorkspaceTheme.border)
        scrollToBottomButton.layer?.borderWidth = 1
        scrollToBottomButton.layer?.cornerRadius = 15
        scrollToBottomButton.shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 10
            s.shadowOffset = NSSize(width: 0, height: -2)
            s.shadowColor = NSColor.black.withAlphaComponent(0.28)
            return s
        }()
        addSubview(scrollToBottomButton)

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
        inputView.onSpecialKey = { [weak self] event in
            self?.handleInputSpecialKey(event) ?? false
        }
        inputView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            WorkspaceTheme.setBorder(self.composerFrame, color: focused ? WorkspaceTheme.accent : WorkspaceTheme.border)
            if focused {
                self.acknowledgeStatus()
            } else {
                self.inlineMenu.dismiss()
                self.activeTrigger = nil
            }
        }
        inputView.onTextChanged = { [weak self] in
            guard let self else { return }
            if !self.isUpdatingInputProgrammatically {
                self.promptHistoryIndex = nil
            }
            self.updateComposerControls()
            self.refreshAutocomplete()
        }
        inputView.onSelectionChanged = { [weak self] in
            self?.refreshAutocomplete()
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

        queueStrip.orientation = .vertical
        queueStrip.alignment = .leading
        queueStrip.spacing = 4
        queueStrip.isHidden = true
        queueStrip.translatesAutoresizingMaskIntoConstraints = false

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

        stopButton.setAccessibilityIdentifier("chatable.stop")
        stopButton.target = self
        stopButton.action = #selector(stopButtonTapped)
        stopButton.isHidden = true
        stopButton.translatesAutoresizingMaskIntoConstraints = false

        sendButton.setAccessibilityIdentifier("chatable.send")
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        let trailingControls = NSStackView(views: [stopButton, sendButton])
        trailingControls.orientation = .horizontal
        trailingControls.alignment = .centerY
        trailingControls.spacing = 4
        trailingControls.detachesHiddenViews = true
        trailingControls.translatesAutoresizingMaskIntoConstraints = false

        let inputRow = NSView()
        inputRow.translatesAutoresizingMaskIntoConstraints = false
        inputRow.addSubview(attachButton)
        inputRow.addSubview(inputScroll)
        inputRow.addSubview(trailingControls)

        composerContentStack.orientation = .vertical
        composerContentStack.alignment = .leading
        composerContentStack.spacing = 6
        composerContentStack.detachesHiddenViews = true
        composerContentStack.translatesAutoresizingMaskIntoConstraints = false
        composerContentStack.addArrangedSubview(queueStrip)
        composerContentStack.addArrangedSubview(attachmentsStrip)
        composerContentStack.addArrangedSubview(inputRow)
        composerFrame.addSubview(composerContentStack)

        inlineMenu.onSelect = { [weak self] item in
            self?.applyAutocompleteItem(item)
        }
        addSubview(inlineMenu)

        let inputHeight = inputScroll.heightAnchor.constraint(equalToConstant: 36)
        inputHeightConstraint = inputHeight

        NSLayoutConstraint.activate([
            attachButton.leadingAnchor.constraint(equalTo: inputRow.leadingAnchor),
            attachButton.bottomAnchor.constraint(equalTo: inputRow.bottomAnchor, constant: -2),
            attachButton.widthAnchor.constraint(equalToConstant: 28),
            attachButton.heightAnchor.constraint(equalToConstant: 28),

            inputScroll.leadingAnchor.constraint(equalTo: attachButton.trailingAnchor, constant: 6),
            inputScroll.trailingAnchor.constraint(equalTo: trailingControls.leadingAnchor, constant: -8),
            inputScroll.topAnchor.constraint(equalTo: inputRow.topAnchor),
            inputScroll.bottomAnchor.constraint(equalTo: inputRow.bottomAnchor),
            inputHeight,

            trailingControls.trailingAnchor.constraint(equalTo: inputRow.trailingAnchor),
            trailingControls.bottomAnchor.constraint(equalTo: inputRow.bottomAnchor, constant: -2),
            stopButton.widthAnchor.constraint(equalToConstant: 28),
            stopButton.heightAnchor.constraint(equalToConstant: 28),
            sendButton.widthAnchor.constraint(equalToConstant: 30),
            sendButton.heightAnchor.constraint(equalToConstant: 28),

            composerContentStack.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 8),
            composerContentStack.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -8),
            composerContentStack.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 6),
            composerContentStack.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -6),
            queueStrip.widthAnchor.constraint(equalTo: composerContentStack.widthAnchor),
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

            scrollToBottomButton.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -20),
            scrollToBottomButton.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -12),
            scrollToBottomButton.widthAnchor.constraint(equalToConstant: 30),
            scrollToBottomButton.heightAnchor.constraint(equalToConstant: 30),

            inlineMenu.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor),
            inlineMenu.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor),
            inlineMenu.bottomAnchor.constraint(equalTo: composerFrame.topAnchor, constant: -6),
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
        WorkspaceTheme.fill(scrollToBottomButton, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(scrollToBottomButton, color: WorkspaceTheme.border)
        WorkspaceTheme.fill(inlineMenu, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(inlineMenu, color: WorkspaceTheme.border)
        inputView.textColor = WorkspaceTheme.text
        inputView.insertionPointColor = WorkspaceTheme.spark
        inputView.typingAttributes = [
            .font: WorkspaceTheme.ui(13.5),
            .foregroundColor: WorkspaceTheme.text,
        ]
        inputView.needsDisplay = true
    }

    private func refreshUsageIndicator() {
        let modelHint = state.modelOverride(for: state.agent) ?? configSnapshots[state.agent]?.configuredModel
        if let usage = transcript.usage(for: state.agent),
           let compact = usage.compactDisplay(agent: state.agent, modelHint: modelHint) {
            usageLabel.stringValue = compact
            usageLabel.toolTip = usage.detailedTooltip(agent: state.agent, modelHint: modelHint)
            usageLabel.isHidden = false
        } else {
            usageLabel.stringValue = ""
            usageLabel.toolTip = nil
            usageLabel.isHidden = true
        }
    }

    // MARK: - Transcript & Streaming

    private func loadTranscript() {
        transcript = transcriptStore.load()
        refreshUsageIndicator()
        rebuildTranscript(scrollToBottom: true)
    }

    private func saveTranscript() {
        try? transcriptStore.save(transcript)
    }

    private func archiveCurrentConversation() {
        guard !transcript.messages.isEmpty else { return }
        let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? state.title!
            : state.tabTitle
        let snapshot = ChatableArchivedConversation(
            id: transcript.threadID,
            directory: state.directory,
            title: title,
            agent: state.agent,
            conversationIDs: state.conversationIDs,
            messages: transcript.messages,
            usage: transcript.usage(for: state.agent),
            updatedAt: Date()
        )
        transcriptStore.conversationArchive(for: state.directory, connectionID: connection?.id).upsert(snapshot)
    }

    private func rebuildTranscript(scrollToBottom: Bool) {
        activeStreamRow = nil
        for view in transcriptStack.arrangedSubviews {
            transcriptStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let lastMessageID = transcript.messages.last?.id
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
            let isLastCompletedAssistant = !isRunning && message.role == .assistant && message.id == lastMessageID
            let canRetry = isLastCompletedAssistant && message.error != nil && retryablePromptPayload() != nil
            let interactivePrompts: [ChatableQuestionPrompt]
            if isLastCompletedAssistant && message.error == nil {
                if !message.promptChoices.isEmpty {
                    interactivePrompts = message.promptChoices
                } else {
                    interactivePrompts = ChatableQuestionDetector.detectFallbackChoices(in: message.text)
                }
            } else {
                interactivePrompts = []
            }
            let row = ChatableMessageRowView(
                message: displayMessage,
                isStreaming: isStreamingThis,
                liveActivity: isStreamingThis ? streamingActivity : nil,
                liveOutput: isStreamingThis ? streamingLiveOutput : nil,
                interactivePrompts: interactivePrompts,
                canRetry: canRetry
            )
            row.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
            row.onRetry = { [weak self] in self?.retryLastPrompt() }
            row.onSelectPromptOption = { [weak self] answer in
                self?.submit(prompt: answer)
            }
            transcriptStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: transcriptStack.widthAnchor).isActive = true
            if isStreamingThis {
                activeStreamRow = row
            }
        }

        refreshEmptyState()
        if scrollToBottom && isPinnedToBottom {
            DispatchQueue.main.async { [weak self] in self?.scrollToBottom() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.updateScrollToBottomButtonVisibility() }
        }
    }

    func scrollToBottom() {
        documentView.layoutSubtreeIfNeeded()
        let contentHeight = documentView.bounds.height
        let visibleHeight = scrollView.contentView.bounds.height
        let targetY = max(0, contentHeight - visibleHeight)
        isProgrammaticScroll = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isProgrammaticScroll = false
        isPinnedToBottom = true
        updateScrollToBottomButtonVisibility()
    }

    private func handleScrollBoundsChanged() {
        guard !isProgrammaticScroll else { return }
        let contentHeight = documentView.bounds.height
        let visibleBottom = scrollView.contentView.bounds.origin.y + scrollView.contentView.bounds.height
        let distanceFromBottom = contentHeight - visibleBottom
        isPinnedToBottom = (contentHeight <= scrollView.contentView.bounds.height + 4) || (distanceFromBottom <= 28)
        updateScrollToBottomButtonVisibility()
    }

    private func updateScrollToBottomButtonVisibility() {
        let hasOverflow = documentView.bounds.height > scrollView.contentView.bounds.height + 24
        scrollToBottomButton.isHidden = isPinnedToBottom || transcript.messages.isEmpty || !hasOverflow
    }

    @objc private func scrollToBottomTapped() {
        isPinnedToBottom = true
        scrollToBottom()
    }

    private func setAgentState(_ next: TerminalProgramStatus.State) {
        let changed = (agentState != next)
        agentState = next
        if changed { agentStateChangedAt = Date() }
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
        case .usage(let usage):
            transcript.mergeUsage(usage, for: agent)
            if state.agent == agent {
                refreshUsageIndicator()
            }
        case .questionPrompts(let prompts):
            streamingPromptChoices = prompts
        case .remoteRunStarted(let runID):
            if transcript.activeRemoteRun?.runID != runID {
                transcript.activeRemoteRun = ChatableRemoteRunRef(
                    runID: runID,
                    agent: agent,
                    messageID: messageID,
                    stdoutOffset: 0
                )
                saveTranscript()
            }
        case .remoteRunProgress(let runID, let stdoutOffset):
            if var active = transcript.activeRemoteRun, active.runID == runID {
                active.stdoutOffset = max(active.stdoutOffset, stdoutOffset)
                transcript.activeRemoteRun = active
            } else {
                transcript.activeRemoteRun = ChatableRemoteRunRef(
                    runID: runID,
                    agent: agent,
                    messageID: messageID,
                    stdoutOffset: stdoutOffset
                )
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
            if self.isPinnedToBottom {
                self.scrollToBottom()
            } else {
                self.updateScrollToBottomButtonVisibility()
            }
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
        transcript.activeRemoteRun = nil

        guard let index = transcript.messages.firstIndex(where: { $0.id == messageID }) else {
            saveTranscript()
            updateComposerControls()
            return
        }

        var shouldDequeueNext = false
        switch outcome {
        case .success(let result):
            if let cid = result.conversationID, state.conversationID(for: agent) != cid {
                state.setConversationID(cid, for: agent)
                onStateChanged?(state)
            }
            if let usage = result.usage {
                transcript.mergeUsage(usage, for: agent)
                if state.agent == agent {
                    refreshUsageIndicator()
                }
            }
            transcript.messages[index].text = result.responseText
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].promptChoices = !result.promptChoices.isEmpty ? result.promptChoices : streamingPromptChoices
            transcript.messages[index].error = nil
            saveTranscript()
            archiveCurrentConversation()
            setAgentState(isActivelyViewed() ? .idle : .done)
            shouldDequeueNext = true

        case .failure(let errorMessage):
            transcript.messages[index].text = streamingBuffer
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].error = errorMessage
            saveTranscript()
            archiveCurrentConversation()
            setAgentState(.error)

        case .cancelled:
            if streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript.messages.remove(at: index)
            } else {
                transcript.messages[index].text = streamingBuffer
                transcript.messages[index].activities = streamingActivities
            }
            saveTranscript()
            archiveCurrentConversation()
            setAgentState(.idle)
        }

        streamingBuffer = ""
        streamingActivity = nil
        streamingLiveOutput = nil
        streamingActivities = []
        streamingPromptChoices = []
        rebuildTranscript(scrollToBottom: isPinnedToBottom)
        updateComposerControls()

        if shouldDequeueNext, !queuedPrompts.isEmpty {
            let next = queuedPrompts.removeFirst()
            rebuildQueueStrip()
            submit(prompt: next.text, attachments: next.attachments)
        }
    }

    // MARK: - Composer & Actions

    private func updateComposerControls() {
        let hasText = !inputView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !pendingAttachments.isEmpty
        attachButton.isEnabled = true
        stopButton.isHidden = !isRunning
        if isRunning {
            sendButton.image = WorkspaceTheme.symbol("text.append", size: 12, weight: .semibold, color: .white)
                ?? WorkspaceTheme.symbol("arrow.up", size: 13, weight: .semibold, color: .white)
            sendButton.toolTip = "Mettre en file d’attente (↩)"
            sendButton.isEnabled = hasText || hasAttachments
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

    private func rebuildQueueStrip() {
        for view in queueStrip.arrangedSubviews {
            queueStrip.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        queueStrip.isHidden = queuedPrompts.isEmpty
        for (idx, item) in queuedPrompts.enumerated() {
            let row = ChatableQueuedPromptRowView(index: idx + 1, item: item)
            row.onEdit = { [weak self] in self?.editQueuedPrompt(id: item.id) }
            row.onRemove = { [weak self] in self?.removeQueuedPrompt(id: item.id) }
            queueStrip.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: queueStrip.widthAnchor).isActive = true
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
        if !inlineMenu.isHidden, let item = inlineMenu.highlightedItem {
            applyAutocompleteItem(item)
            return
        }
        let text = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }
        inlineMenu.dismiss()
        activeTrigger = nil
        setInputTextProgrammatically("")
        updateComposerControls()
        submit(prompt: text)
    }

    private func setInputTextProgrammatically(_ text: String, cursorLocation: Int? = nil) {
        isUpdatingInputProgrammatically = true
        inputView.string = text
        let loc = cursorLocation ?? (text as NSString).length
        inputView.setSelectedRange(NSRange(location: max(0, min(loc, (text as NSString).length)), length: 0))
        inputView.needsDisplay = true
        isUpdatingInputProgrammatically = false
        updateComposerControls()
    }

    // MARK: - Autocomplete (@files, /commands) & Prompt Recall (↑/↓)

    private func loadSlashCatalogAsync() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let all = ChatableSlashCatalog.discoverAll()
            DispatchQueue.main.async {
                self?.slashCommands = all
            }
        }
    }

    private func ensureFileIndexFresh(then completion: @escaping () -> Void) {
        if let last = lastFileScanDate, Date().timeIntervalSince(last) < 15, !indexedFiles.isEmpty {
            completion()
            return
        }
        guard !isScanningFiles else { return }
        isScanningFiles = true
        let dir = state.directory
        let conn = connection
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let scanned: [String]
            if let conn {
                scanned = ChatableFileIndex.scanRemote(directory: dir, connection: conn)
            } else {
                scanned = ChatableFileIndex.scanLocal(directory: dir)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isScanningFiles = false
                self.indexedFiles = scanned
                self.lastFileScanDate = Date()
                completion()
            }
        }
    }

    func refreshAutocomplete() {
        let caret = inputView.selectedRange().location
        guard let trigger = ChatableAutocompleteParser.activeTrigger(in: inputView.string, caretLocation: caret) else {
            activeTrigger = nil
            inlineMenu.dismiss()
            return
        }
        activeTrigger = trigger
        switch trigger {
        case .slash(let query, _):
            let matched = ChatableSlashCatalog.filter(slashCommands, query: query)
            inlineMenu.update(items: matched.map(ChatableAutocompleteItem.slash))
        case .file(let query, _):
            if !indexedFiles.isEmpty {
                let matched = ChatableFileIndex.filter(indexedFiles, query: query)
                inlineMenu.update(items: matched.map(ChatableAutocompleteItem.file))
            }
            ensureFileIndexFresh { [weak self] in
                guard let self, case .file(let latestQuery, _) = self.activeTrigger else { return }
                let matched = ChatableFileIndex.filter(self.indexedFiles, query: latestQuery)
                self.inlineMenu.update(items: matched.map(ChatableAutocompleteItem.file))
            }
        }
    }

    func applyAutocompleteItem(_ item: ChatableAutocompleteItem) {
        let trigger = activeTrigger
        inlineMenu.dismiss()
        activeTrigger = nil

        switch item {
        case .file(let relativePath):
            let token = relativePath.contains(where: { $0.isWhitespace }) ? "@\"\(relativePath)\" " : "@\(relativePath) "
            let current = inputView.string as NSString
            if case .file(_, let range) = trigger, NSMaxRange(range) <= current.length {
                let mutable = NSMutableString(string: current)
                mutable.replaceCharacters(in: range, with: token)
                setInputTextProgrammatically(mutable as String, cursorLocation: range.location + (token as NSString).length)
            } else {
                setInputTextProgrammatically(inputView.string + token)
            }
            focus()

        case .slash(let cmd):
            switch cmd.action {
            case .newConversation:
                setInputTextProgrammatically("")
                resetTapped()
            case .openModelPicker:
                setInputTextProgrammatically("")
                modelSelector.performClick(nil)
            case .openEffortPicker:
                setInputTextProgrammatically("")
                effortSelector.performClick(nil)
            case .openHistory:
                setInputTextProgrammatically("")
                historyTapped()
            case .openTerminal:
                setInputTextProgrammatically("")
                openInTerminalTapped()
            case .compact:
                setInputTextProgrammatically("")
                submit(prompt: "/compact")
            case .plan:
                setInputTextProgrammatically("/plan ")
                focus()
            case .skill(let name, _):
                setInputTextProgrammatically("/\(name) ")
                focus()
            }
        }
    }

    private func handleDirectSlashCommandIfImmediate(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        switch lower {
        case "/new", "/clear":
            resetTapped()
            return true
        case "/history":
            historyTapped()
            return true
        case "/model":
            modelSelector.performClick(nil)
            return true
        case "/effort":
            effortSelector.performClick(nil)
            return true
        case "/terminal":
            openInTerminalTapped()
            return true
        default:
            return false
        }
    }

    private func expandSlashPromptIfNeeded(_ trimmed: String) -> String {
        guard trimmed.hasPrefix("/") else { return trimmed }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        let head = String(parts.first ?? "").lowercased()
        let rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""

        if head == "/compact" {
            if rest.isEmpty {
                return "Résume et compacte l’état actuel de notre travail (objectif, décisions, fichiers modifiés, prochaines étapes) pour continuer proprement."
            }
            return "Résume et compacte l’état actuel de notre travail en mettant l’accent sur : \(rest)"
        }
        if head == "/plan" {
            if rest.isEmpty {
                return "Propose un plan détaillé étape par étape avant d’implémenter."
            }
            return "Propose un plan détaillé étape par étape avant d’implémenter : \(rest)"
        }
        if let matchedSkill = slashCommands.first(where: { $0.command.lowercased() == head }),
           case .skill(let name, let path) = matchedSkill.action {
            let suffix = rest.isEmpty ? "Applique ce skill au contexte courant." : rest
            if connection != nil {
                return "Utilise le skill `\(name)`.\n\n\(suffix)"
            }
            return "Utilise le skill `\(name)` (\(path)).\n\n\(suffix)"
        }
        return trimmed
    }

    @discardableResult
    func handleInputSpecialKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let meaningfulFlags = flags.subtracting([.numericPad, .function, .capsLock])
        let keyCode = event.keyCode

        // 1. Floating @ / autocomplete navigation
        if !inlineMenu.isHidden {
            if keyCode == 125 { // Down arrow
                inlineMenu.moveSelection(by: 1)
                return true
            }
            if keyCode == 126 { // Up arrow
                inlineMenu.moveSelection(by: -1)
                return true
            }
            if keyCode == 48 || ((keyCode == 36 || keyCode == 76) && !flags.contains(.shift)) { // Tab or Return
                if let item = inlineMenu.highlightedItem {
                    applyAutocompleteItem(item)
                    return true
                }
            }
            if keyCode == 53 { // Escape
                inlineMenu.dismiss()
                activeTrigger = nil
                return true
            }
        }

        // 2. Prompt history recall via Up / Down arrows when input is empty or already browsing history
        guard meaningfulFlags.isEmpty else { return false }
        let history = transcript.messages
            .filter { $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map(\.text)

        if keyCode == 126 { // Up arrow
            guard !history.isEmpty else { return false }
            let isEmpty = inputView.string.isEmpty
            let isOnFirstLine: Bool = {
                let loc = inputView.selectedRange().location
                let prefix = (inputView.string as NSString).substring(to: min(loc, (inputView.string as NSString).length))
                return !prefix.contains("\n")
            }()
            if promptHistoryIndex == nil {
                guard isEmpty else { return false }
                savedDraftBeforeHistory = inputView.string
                promptHistoryIndex = history.count - 1
                setInputTextProgrammatically(history[history.count - 1])
                return true
            } else if let currentIdx = promptHistoryIndex, isOnFirstLine {
                let nextIdx = max(0, currentIdx - 1)
                promptHistoryIndex = nextIdx
                setInputTextProgrammatically(history[nextIdx])
                return true
            }
        }

        if keyCode == 125, let currentIdx = promptHistoryIndex { // Down arrow
            let isOnLastLine: Bool = {
                let ns = inputView.string as NSString
                let loc = min(inputView.selectedRange().location, ns.length)
                let suffix = ns.substring(from: loc)
                return !suffix.contains("\n")
            }()
            guard isOnLastLine else { return false }
            let nextIdx = currentIdx + 1
            if nextIdx >= history.count {
                promptHistoryIndex = nil
                setInputTextProgrammatically(savedDraftBeforeHistory)
            } else {
                promptHistoryIndex = nextIdx
                setInputTextProgrammatically(history[nextIdx])
            }
            return true
        }

        return false
    }

    private func retryablePromptPayload() -> (prompt: String, attachments: [ChatableImageAttachment])? {
        if let prompt = lastSubmittedPrompt {
            return (prompt, lastSubmittedAttachments)
        }
        guard transcript.messages.last?.role == .assistant,
              transcript.messages.last?.error != nil,
              transcript.messages.count >= 2 else { return nil }
        let previous = transcript.messages[transcript.messages.count - 2]
        guard previous.role == .user,
              !previous.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !previous.attachments.isEmpty else {
            return nil
        }
        return (previous.text, previous.attachments)
    }

    private func retryLastPrompt() {
        guard !isRunning, let payload = retryablePromptPayload() else { return }
        if transcript.messages.last?.role == .assistant && transcript.messages.last?.error != nil {
            transcript.messages.removeLast()
            if transcript.messages.last?.role == .user {
                transcript.messages.removeLast()
            }
            saveTranscript()
        }
        submit(prompt: payload.prompt, attachments: payload.attachments)
    }

    @objc private func attachImageTapped() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Joindre"
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self else { return }
            for url in panel.urls {
                if !self.attachImage(from: url) {
                    self.insertFileMention(for: url)
                }
            }
            self.focus()
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    // MARK: - Paste & Drag & Drop (Images & Text/Code Files)

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !isHiddenOrHasHiddenAncestor,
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
        guard hasDragPayload(sender.draggingPasteboard) else { return [] }
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.accent)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
        let pb = sender.draggingPasteboard
        var handled = false
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !fileURLs.isEmpty {
            for url in fileURLs {
                if attachImage(from: url) {
                    handled = true
                } else {
                    insertFileMention(for: url)
                    handled = true
                }
            }
        }
        if !handled {
            if let png = pb.data(forType: .png), let img = NSImage(data: png), attachImage(img, filename: "image.png") {
                handled = true
            } else if let tiff = pb.data(forType: .tiff), let img = NSImage(data: tiff), attachImage(img, filename: "image.png") {
                handled = true
            }
        }
        if handled { focus() }
        return handled
    }

    private func hasDragPayload(_ pb: NSPasteboard) -> Bool {
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !fileURLs.isEmpty {
            return true
        }
        return pb.data(forType: .png) != nil || pb.data(forType: .tiff) != nil
    }

    @objc private func stopButtonTapped() {
        stopCurrentTurn()
        rebuildTranscript(scrollToBottom: isPinnedToBottom)
    }

    @objc private func sendOrStopTapped() {
        submitOrStopFromReturn()
    }

    @objc private func historyTapped() {
        archiveCurrentConversation()
        let items = archivedConversations()
        let menu = NSMenu(title: "Historique")
        if items.isEmpty {
            let emptyItem = NSMenuItem(title: "Aucune discussion enregistrée pour ce dossier", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            for entry in items {
                let rel = formatter.localizedString(for: entry.updatedAt, relativeTo: Date())
                let msgCount = entry.messages.filter { $0.role == .user }.count
                let label = "\(entry.title)  ·  \(entry.agent.title) · \(msgCount) msg · \(rel)"
                let menuItem = NSMenuItem(title: label, action: #selector(selectArchivedConversation(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = entry
                if entry.id == transcript.threadID {
                    menuItem.state = .on
                }
                menu.addItem(menuItem)
            }
            menu.addItem(.separator())
            let clearItem = NSMenuItem(title: "Effacer l’historique de ce dossier", action: #selector(clearHistoryTapped), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: historyButton.bounds.height + 4), in: historyButton)
    }

    @objc private func selectArchivedConversation(_ sender: NSMenuItem) {
        guard let archived = sender.representedObject as? ChatableArchivedConversation else { return }
        restoreConversation(archived)
    }

    @objc private func clearHistoryTapped() {
        transcriptStore.conversationArchive(for: state.directory, connectionID: connection?.id).clear()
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
        archiveCurrentConversation()
        let droppedQueuedAttachments = queuedPrompts.flatMap(\.attachments)
        queuedPrompts = []
        rebuildQueueStrip()
        let droppedPending = pendingAttachments
        pendingAttachments = []
        rebuildPendingAttachmentsStrip()
        cleanupUnusedAttachments(droppedQueuedAttachments + droppedPending)
        lastSubmittedPrompt = nil
        lastSubmittedAttachments = []
        transcript = ChatableTranscriptDocument()
        saveTranscript()
        state.conversationIDs = [:]
        state.title = nil
        refreshUsageIndicator()
        setAgentState(.idle)
        onStateChanged?(state)
        isPinnedToBottom = true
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
private final class ChatableQueuedPromptRowView: NSView {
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

        let badge = WorkspaceTheme.label("File #\(index)", size: 10.5, color: WorkspaceTheme.accent, weight: .semibold)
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
