import AppUI
import RemoteSSH
import AgentsCore
import AppKit
import TerminalCore
import UniformTypeIdentifiers

/// Native macOS agent chat view embedded inside a dockable/splittable session tab.
public final class ChatableView: NSView {
    public var onStateChanged: ((ChatableTabState) -> Void)?
    /// Fired whenever the tab transcript (messages, usage, CTO workers) is atomically saved to disk.
    public var onTranscriptSaved: ((ChatableTranscriptDocument) -> Void)?
    public var onStatusChanged: ((TerminalProgramStatus?) -> Void)?
    /// Fired whenever the open CTO workers list or a worker's sidebar-relevant state changes.
    public var onWorkersChanged: (([CTOWorkerRecord]) -> Void)?
    /// Fired when a CTO assistant response finishes successfully.
    public var onCTOAssistantMessageFinished: ((_ messageID: UUID, _ text: String) -> Void)?
    /// Fired when a CTO worker finishes a turn (`.done` or `.error`).
    public var onCTOWorkerFinished: ((CTOWorkerRecord) -> Void)?
    public var onOpenInTerminal: ((ChatableTabState) -> Void)?
    public var onOpenWorkerInChatable: ((CTOWorkerRecord) -> Void)?
    public var onOpenWorkerInTerminal: ((CTOWorkerRecord) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    /// Called when the user clicks "Ouvrir CTO" on the floating voice overlay to bring this tab to front.
    public var onFocusTabWindow: (() -> Void)?
    /// Optional provider supplying MimpliControl environment variables (`MIMPLI_CONTROL_CONFIG`, `PATH`, etc.) for local CTO runs.
    public var controlEnvironmentProvider: (() -> [String: String])?
    /// Strategic notes of the projects, for a CTO tab. Nothing is read or written without it.
    public var ctoStrategyMemoryProvider: (() -> CTOStrategyMemory?)?
    /// Factory Studio of this Mac, for the Kanban mode. Nothing is sent to it without this.
    public var ctoFactoryStudioProvider: (() -> CTOFactoryStudioClient?)?
    public var ctoKanbanRefreshInterval: TimeInterval = 15
    /// Providers for CTO folder/remote SSH scope management.
    public var availableConnectionsProvider: (() -> [SSHConnection])? {
        didSet {
            refreshWorkerMachineColors()
        }
    }
    public var availableProjectsProvider: (() -> [(name: String, path: String, connectionID: UUID?, connectionName: String?)])?
    public var onPickRemoteFolder: ((SSHConnection, @escaping (String) -> Void) -> Void)?
    /// Debounce interval before waking CTO when one or more headless workers finish.
    public var ctoCompletionDebounceInterval: TimeInterval = 0.35
    /// Timeout for the silent internal summarization turn during CTO context compaction.
    public var ctoCompactionSummaryTimeout: TimeInterval = CTOContextCompaction.defaultSummaryTimeout

    public var agentClient: ChatableAgentRunning = ChatableCLIClient() {
        didSet {
            ctoManager?.agentClient = agentClient
        }
    }

    public internal(set) var state: ChatableTabState
    let connection: SSHConnection?
    private let transcriptStore: ChatableTranscriptStore
    public internal(set) var transcript = ChatableTranscriptDocument()
    public private(set) var isRunning = false
    public internal(set) var isCompactingContext = false
    public private(set) var agentState: TerminalProgramStatus.State = .idle
    public private(set) var agentStateChangedAt = Date()
    public private(set) var pendingAttachments: [ChatableImageAttachment] = []
    public internal(set) var queuedPrompts: [ChatableQueuedPrompt] = []
    /// True while the conversation follows its end; scrolling up lets go of it.
    public var isPinnedToBottom: Bool { transcriptView.followsEnd }
    public private(set) var ctoManager: CTOWorkerManager?
    public private(set) var ctoProjects: [CTOProjectEntry] = []
    public private(set) var ctoOrchestrationGuide: (filename: String, content: String)?
    public private(set) var voiceEngine: CTOVoiceEngine?
    public private(set) var voiceOverlay: CTOVoiceOverlayController?
    public var isRemoteTab: Bool { connection != nil }
    public var isVoiceModeActive: Bool { voiceEngine?.phase.isActive == true }
    public var liveStreamingMessageID: UUID? { isRunning ? activeAssistantMessageID : nil }
    public var liveStreamingText: String {
        isRunning ? KanbanMarkdownRenderer.strippingInternalGoalComments(from: streamingBuffer) : ""
    }
    public var liveStreamingActivity: String? { isRunning ? streamingActivity : nil }
    public var liveStreamingActivities: [String] { isRunning ? streamingActivities : [] }

    public var programStatus: TerminalProgramStatus? {
        if agentState != .idle {
            return TerminalProgramStatus(application: state.agent.programApplication, state: agentState)
        }
        if (ctoManager?.runningCount ?? 0) > 0 {
            return TerminalProgramStatus(application: state.agent.programApplication, state: .working)
        }
        return nil
    }

    public var needsAttention: Bool {
        agentState == .done || agentState == .error
    }

    /// True while this tab has an active agent turn, an ongoing compaction, or any running CTO worker.
    public var hasActiveWork: Bool {
        isRunning || isCompactingContext || (ctoManager?.runningCount ?? 0) > 0
    }

    public internal(set) var focusedWorkerID: UUID?
    public var inspectedWorkerID: UUID? { activeWorkerInspector?.worker.id ?? focusedWorkerID }

    private let topHeaderStack = NSStackView()
    private let topBar = NSView()
    let activeWorkersBar = CTOActiveWorkersBar()
    public let agentSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let modelSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let effortSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let autoCompactSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let statusPill = NSStackView()
    private let statusDot = NSView()
    private let statusLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .medium)
    public let usageLabel = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
    private let folderBadge: ChatHeaderPill
    /// CTO header: every technical setting sits behind this one button.
    let settingsPill = ChatHeaderPill(symbol: "slider.horizontal.3", truncates: false)
    let contextGauge = CTOContextGaugeView()
    let closedWorkersButton = WorkspaceButton("")
    let moreButton = WorkspaceButton(symbol: "ellipsis", help: "Plus d’actions")
    public let detailedRepliesButton = WorkspaceButton(symbol: "text.alignleft", help: "Réponses courtes par défaut (cliquer pour laisser CTO développer)")
    public let voiceModeButton = WorkspaceButton(symbol: "waveform", help: "Mode vocal local (parler avec CTO)")
    let voiceMuteButton = WorkspaceButton(symbol: "mic.fill", help: "Mettre le micro en pause", symbolSize: 12)
    let voiceOverlayButton = WorkspaceButton(symbol: "macwindow.on.rectangle", help: "Afficher ou masquer l’overlay flottant", symbolSize: 12)
    let voiceSettingsButton = WorkspaceButton(symbol: "gearshape", help: "Réglages vocaux locaux", symbolSize: 12)
    public let historyButton = WorkspaceButton(symbol: "clock.arrow.circlepath", help: "Historique des discussions du dossier")
    public let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal")
    public let resetButton = WorkspaceButton(symbol: "arrow.counterclockwise", help: "Nouvelle discussion", title: "Nouveau")

    let transcriptView = ChatTranscriptView()
    private var renderedRows: [UUID: RenderedRow] = [:]
    /// Only the end of a long conversation has views: every row takes part in the same Auto Layout engine, whose
    /// cost grows much faster than their number. Earlier messages come back when scrolling up to them.
    static let transcriptPageSize = 60
    private static let transcriptPageSlack = 20
    private var firstRenderedMessageID: UUID?
    private var earlierRowsRequested = false
    public let scrollToBottomButton = WorkspaceButton(symbol: "arrow.down", help: "Revenir en bas", symbolSize: 12)
    private let emptyStateView = NSStackView()
    private let emptyTitle = WorkspaceTheme.label("Chatable", size: 18, color: WorkspaceTheme.text, weight: .medium)
    private let emptyFolderLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted, weight: .regular)
    private let emptyProjectsRow = NSStackView()
    private let emptyAgentChips = NSStackView()

    private let composerOuter = NSView()
    private let composerOuterStack = NSStackView()
    let ctoVoiceBar = CTOVoiceBarView()
    private let composerFrame = NSView()
    private let composerContentStack = NSStackView()
    private let queueStrip = NSStackView()
    private let attachmentsStrip = NSStackView()
    private let inputScroll = NSScrollView()
    public let inputView = ChatInputTextView()
    public let inlineMenu = ChatableInlineMenuView()
    private var inputHeightConstraint: NSLayoutConstraint?
    private var headerLeading: NSLayoutConstraint?
    public let attachButton = WorkspaceButton(symbol: "paperclip", help: "Joindre une image ou un fichier (ou glisser / ⌘V)", symbolSize: 13)
    public let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 10.5)
    public let sendButton = WorkspaceButton(symbol: "arrow.up", help: "Envoyer (↩)", title: "", emphasized: true, symbolSize: 13)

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
    private(set) var configSnapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    private var loadingConfigAgents: Set<SessionAgent> = []
    /// Agents that cannot run on this machine; `nil` until checked.
    var unavailableAgents: Set<SessionAgent>?
    var isLoadingAgentAvailability = false
    /// Replaced in tests, which must not depend on the agents installed.
    var inspectAgentAvailability: @Sendable (SSHConnection?) -> Set<SessionAgent> = { ChatableAgentAvailability.unavailableAgents(connection: $0) }
    private var indexedFiles: [String] = []
    private var lastFileScanDate: Date?
    private var isScanningFiles = false
    private var slashCommands: [ChatableSlashCommand] = ChatableSlashCatalog.builtInCommands
    private var activeTrigger: ChatableAutocompleteTrigger?
    private var promptHistoryIndex: Int?
    private var savedDraftBeforeHistory = ""
    private var isUpdatingInputProgrammatically = false
    var isPopulatingPopup = false
    private var appearanceObservation: NSKeyValueObservation?
    var ctoSystemPromptSentForAgents: Set<SessionAgent> = []
    private var ctoGoalModeActive = false
    var pendingCTOWorkerCompletions: [CTOWorkerRecord] = []
    /// Changes of the followed tickets, announced when CTO is free.
    var pendingKanbanEvents: [CTOKanbanEvent] = []
    let kanbanWatch = CTOKanbanWatch()
    private var ctoCompletionDebounceWork: DispatchWorkItem?
    private var ctoLastRunningCount = 0
    var activeCompactionHandle: ChatableTurnHandle?
    var compactionTimeoutWork: DispatchWorkItem?
    var activeCompactionToken: UUID?
    var activeTurnHandoff: CTOContextCompactionHandoff?
    var activeWorkerPopover: NSPopover?
    weak var activeWorkerInspector: CTOWorkerInspectorController?
    var workerPopoverDelegate: NSObject?
    private var activeVoiceSettingsPopover: NSPopover?
    private var activeScopePopover: NSPopover?
    var activeSettingsPopover: NSPopover?
    var activeClosedWorkersPopover: NSPopover?
    var activeHistoryPopover: NSPopover?
    var activeWorkerCardRows: [UUID: [CTOWorkerCardRowView]] = [:]
    private var lastReportedWorkerSignature: [WorkerSidebarSignature] = []

    public init(
        state: ChatableTabState,
        connection: SSHConnection?,
        transcriptStore: ChatableTranscriptStore,
        agentClient: ChatableAgentRunning = ChatableCLIClient()
    ) {
        self.state = state
        self.connection = connection
        self.transcriptStore = transcriptStore
        self.agentClient = agentClient
        self.slashCommands = ChatableSlashCatalog.builtInCommands(for: state.mode)
        folderBadge = ChatHeaderPill(symbol: connection == nil ? "folder" : MachinePresentation.remoteSymbol)
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityLabel(state.mode == .cto ? "CTO" : "Chatable")
        setAccessibilityIdentifier("chatable.root.\(state.id.uuidString)")
        registerForDraggedTypes([.fileURL, .png, .tiff])
        buildLayout()
        loadTranscriptData()
        configureCTOIfNeeded()
        refreshUsageIndicator()
        rebuildTranscript()
        syncHeader()
        refreshAgentConfig(for: state.agent)
        loadSlashCatalogAsync()
        refreshEmptyState()
        syncKanbanWatch()
        appearanceObservation = observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshThemeColors() }
        }
        if connection != nil, transcript.activeRemoteRun != nil {
            DispatchQueue.main.async { [weak self] in
                self?.resumeActiveRemoteRunIfNeeded()
            }
        }
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        appearanceObservation?.invalidate()
        ctoCompletionDebounceWork?.cancel()
        compactionTimeoutWork?.cancel()
        activeCompactionHandle?.cancel()
        voiceOverlay?.hide()
        voiceEngine?.stop()
        ctoManager?.detachAll()
        activeHandle?.detach()
    }

    public func setIndexedFilesForTesting(_ files: [String]) {
        indexedFiles = files
        lastFileScanDate = Date()
    }

    public func setSlashCommandsForTesting(_ commands: [ChatableSlashCommand]) {
        slashCommands = commands
    }

    /// Room for the window controls when the chat reaches the window's top left corner.
    public func setHeaderInset(_ inset: CGFloat) {
        headerLeading?.constant = max(12, inset)
    }

    public func focus() {
        acknowledgeStatus()
        window?.makeFirstResponder(inputView)
    }

    public func acknowledgeStatus() {
        if agentState == .done {
            setAgentState(.idle)
        }
    }

    public func stopCurrentTurn() {
        cancelCTOContextCompaction()
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle?.cancel()
        activeHandle = nil
        let stoppedID = activeAssistantMessageID
        activeAssistantMessageID = nil
        activeStreamRow = nil
        let usedHandoff = activeTurnHandoff
        activeTurnHandoff = nil
        let wasRunning = isRunning
        isRunning = false
        let hadRemoteRun = transcript.activeRemoteRun != nil
        transcript.activeRemoteRun = nil
        if let usedHandoff, state.conversationID(for: state.agent) == nil, transcript.pendingCompactionHandoff == nil {
            transcript.pendingCompactionHandoff = usedHandoff
        }
        if wasRunning, let stoppedID,
           let index = transcript.messages.firstIndex(where: { $0.id == stoppedID }) {
            let cleaned = KanbanMarkdownRenderer.strippingInternalGoalComments(from: streamingBuffer)
            if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript.messages.remove(at: index)
            } else {
                transcript.messages[index].text = cleaned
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
            updateLiveStatus()
            updateComposerControls()
        }
    }

    public func stopAllWorkers() {
        ctoCompletionDebounceWork?.cancel()
        ctoCompletionDebounceWork = nil
        pendingCTOWorkerCompletions.removeAll()
        kanbanWatch.stop()
        voiceOverlay?.hide()
        voiceEngine?.stop()
        ctoManager?.stopAll()
    }

    /// Detaches from an in-flight remote SSH turn (e.g. when quitting Termiable) so the
    /// detached remote agent keeps running and automatically re-attaches on next launch.
    public func detachCurrentTurn() {
        cancelCTOContextCompaction()
        ctoCompletionDebounceWork?.cancel()
        ctoCompletionDebounceWork = nil
        let hadCTO = ctoManager != nil
        ctoManager?.suspendAll()
        if let manager = ctoManager {
            transcript.ctoWorkers = manager.workers.isEmpty ? nil : manager.workers
        }
        guard connection != nil, isRunning else {
            let wasRunning = isRunning
            stopCurrentTurn()
            if hadCTO, !wasRunning {
                saveTranscript()
            }
            return
        }
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle?.detach()
        activeHandle = nil
        if let activeID = activeAssistantMessageID,
           let index = transcript.messages.firstIndex(where: { $0.id == activeID }) {
            transcript.messages[index].text = KanbanMarkdownRenderer.strippingInternalGoalComments(from: streamingBuffer)
            transcript.messages[index].activities = streamingActivities
            saveTranscript()
            archiveCurrentConversation()
        } else if hadCTO {
            saveTranscript()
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

    public func resumeActiveRemoteRunIfNeeded() {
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
        voiceEngine?.setCTOThinking(true)
        setAgentState(.working)
        rebuildTranscript()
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

    public func selectAgent(_ agent: SessionAgent) {
        guard state.agent != agent else { return }
        let wasRunning = isRunning || isCompactingContext
        if wasRunning { stopCurrentTurn() }
        state.agent = agent
        if agentState == .error || agentState == .done {
            setAgentState(.idle)
        }
        onStateChanged?(state)
        syncHeader()
        refreshAgentConfig(for: agent, reloading: connection == nil && (agent == .codex || agent == .claude))
        refreshUsageIndicator()
        if wasRunning {
            rebuildTranscript()
        } else {
            refreshEmptyState()
        }
        updateComposerControls()
    }

    public func applyConfigSnapshot(_ snapshot: ChatableAgentConfigSnapshot) {
        configSnapshots[snapshot.agent] = snapshot
        if snapshot.agent == state.agent {
            syncModelAndEffortSelectors()
        }
        refreshSettingsPopover()
    }

    /// `reloading` reads the model list again, keeping the known one on screen meanwhile.
    func refreshAgentConfig(for agent: SessionAgent, reloading: Bool = false) {
        if !reloading, let cached = configSnapshots[agent], !cached.isFallback {
            syncModelAndEffortSelectors()
            return
        }
        // Populate immediately from local config files (no subprocess wait) when local, then enrich asynchronously.
        let needsCLIDiscovery = agent == .agy || agent == .opencode || agent == .pi
        if connection == nil, !(reloading && needsCLIDiscovery && configSnapshots[agent] != nil) {
            let quick = ChatableAgentConfigResolver.loadLocal(for: agent, includeCLIDiscovery: false)
            configSnapshots[agent] = quick
            syncModelAndEffortSelectors()
            guard needsCLIDiscovery, !loadingConfigAgents.contains(agent) else { return }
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
                // A failed discovery never hides a list already known.
                if full.hasModelCatalog || self.configSnapshots[agent]?.hasModelCatalog != true {
                    self.configSnapshots[agent] = full
                }
                if self.state.agent == agent {
                    self.syncModelAndEffortSelectors()
                }
                self.refreshSettingsPopover()
            }
        }
    }

    @discardableResult
    public func attachImage(from url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ChatableImageAttachment.supportedExtensions.contains(ext),
              let attachment = try? transcriptStore.copyAttachmentFile(from: url) else { return false }
        pendingAttachments.append(attachment)
        rebuildPendingAttachmentsStrip()
        updateComposerControls()
        return true
    }

    @discardableResult
    public func attachImage(_ image: NSImage, filename: String = "image.png") -> Bool {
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

    /// Copies images into this conversation and leaves the composer's own attachments alone.
    public func storeAttachments(from urls: [URL]) throws -> [ChatableImageAttachment] {
        var stored: [ChatableImageAttachment] = []
        do {
            for url in urls { stored.append(try transcriptStore.copyAttachmentFile(from: url)) }
            return stored
        } catch {
            for attachment in stored { try? FileManager.default.removeItem(atPath: attachment.localPath) }
            throw error
        }
    }

    public func removePendingAttachment(id: UUID) {
        if let idx = pendingAttachments.firstIndex(where: { $0.id == id }) {
            let removed = pendingAttachments.remove(at: idx)
            try? FileManager.default.removeItem(atPath: removed.localPath)
            rebuildPendingAttachmentsStrip()
            updateComposerControls()
        }
    }

    public func submit(prompt rawText: String, attachments explicitAttachments: [ChatableImageAttachment]? = nil) {
        submit(prompt: rawText, attachments: explicitAttachments, showsEnd: true)
    }

    /// `showsEnd` is false for a queued message, sent while the user may be reading something else.
    func submit(prompt rawText: String, attachments explicitAttachments: [ChatableImageAttachment]?, showsEnd: Bool) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentsToSend = explicitAttachments ?? pendingAttachments
        guard !trimmed.isEmpty || !attachmentsToSend.isEmpty else { return }

        // Handle immediate slash commands even when typed manually without clicking the autocomplete menu.
        if attachmentsToSend.isEmpty, handleDirectSlashCommandIfImmediate(trimmed) {
            return
        }

        // In CTO mode, `/compact` triggers a real transparent rotation onto a fresh CLI thread.
        if state.mode == .cto, attachmentsToSend.isEmpty,
           let manualCompactFocus = CTOContextCompaction.parseManualCommand(trimmed) {
            if isRunning || isCompactingContext {
                enqueuePrompt(text: trimmed, attachments: [])
            } else {
                startCTOContextCompaction(agent: state.agent, focus: manualCompactFocus)
            }
            return
        }

        if isRunning || isCompactingContext {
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

        // Pre-turn auto-compaction safeguard (e.g. if user lowered the threshold or resumed a heavy thread).
        if state.mode == .cto, shouldAutoCompactCTO(for: state.agent) {
            queuedPrompts.insert(ChatableQueuedPrompt(text: trimmed, attachments: attachmentsToSend), at: 0)
            rebuildQueueStrip()
            updateComposerControls()
            startCTOContextCompaction(agent: state.agent, focus: nil)
            return
        }

        let expandedPrompt = expandSlashPromptIfNeeded(trimmed)
        let dispatchedPrompt: String
        let consumedHandoff: CTOContextCompactionHandoff?
        if state.mode == .cto {
            let parsedGoal = CTOGoalCommand.parse(trimmed)
            let isGoalTurn = parsedGoal.isGoal
            ctoGoalModeActive = isGoalTurn
            let promptBodyForCTO: String
            if isGoalTurn {
                promptBodyForCTO = parsedGoal.body.isEmpty
                    ? "Applique le mode Goal à l’objectif courant."
                    : parsedGoal.body
            } else {
                promptBodyForCTO = expandedPrompt
            }
            if ctoProjects.isEmpty && connection == nil && !state.ctoProjectsOnly {
                ctoProjects = CTOScopeResolver.discoverLocalProjects(in: state.directory)
            }
            if ctoOrchestrationGuide == nil && connection == nil && !state.ctoProjectsOnly {
                ctoOrchestrationGuide = CTOScopeResolver.loadLocalOrchestrationGuide(in: state.directory)
            }
            let isFreshThread = state.conversationID(for: state.agent) == nil
            let needsSystemPrompt = isFreshThread
                || !ctoSystemPromptSentForAgents.contains(state.agent)
            ctoSystemPromptSentForAgents.insert(state.agent)
            if isFreshThread, let pendingHandoff = transcript.pendingCompactionHandoff {
                consumedHandoff = pendingHandoff
                transcript.pendingCompactionHandoff = nil
            } else {
                consumedHandoff = nil
            }
            let peekabooStatus = state.screenAccessMode == .off ? nil : CTOPeekabooStatus.inspect()
            dispatchedPrompt = CTOPromptBuilder.wrapUserPrompt(
                promptBodyForCTO,
                tabID: state.id,
                rootDirectory: state.directory,
                projects: ctoProjects,
                targets: state.ctoTargets ?? [],
                projectsOnly: state.ctoProjectsOnly,
                workers: ctoManager?.workers ?? [],
                isRemoteSSH: connection != nil,
                includeFullSystemInstructions: needsSystemPrompt,
                orchestrationGuide: ctoOrchestrationGuide,
                voiceMode: isVoiceModeActive,
                detailedReplies: state.ctoDetailedReplies,
                goalMode: isGoalTurn,
                screenAccessMode: state.screenAccessMode,
                peekabooStatus: peekabooStatus,
                computerUseSettings: state.ctoComputerUseSettings,
                workerDirective: ctoWorkerDirective,
                strategyIndex: ctoStrategyIndex(),
                kanbanTickets: ctoKanbanTickets,
                compactionHandoff: consumedHandoff
            )
        } else {
            dispatchedPrompt = expandedPrompt
            consumedHandoff = nil
        }
        activeTurnHandoff = consumedHandoff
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
                state.title = state.mode == .cto ? "CTO · \(short)" : short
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
        if showsEnd { transcriptView.followsEnd = true }
        voiceEngine?.setCTOThinking(true)
        setAgentState(.working)

        rebuildTranscript()
        updateComposerControls()

        let request = ChatableTurnRequest(
            agent: state.agent,
            prompt: dispatchedPrompt,
            conversationID: state.conversationID(for: state.agent),
            directory: state.directory,
            connection: connection,
            imagePaths: attachmentsToSend.map(\.localPath),
            additionalDirectories: ctoReadableDirectories,
            model: state.modelOverride(for: state.agent),
            effort: state.effortOverride(for: state.agent),
            extraEnvironment: buildExtraEnvironment()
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

    public func enqueuePrompt(text: String, attachments: [ChatableImageAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        queuedPrompts.append(ChatableQueuedPrompt(text: trimmed, attachments: attachments))
        rebuildQueueStrip()
        updateComposerControls()
    }

    public func removeQueuedPrompt(id: UUID) {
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

    public func editQueuedPrompt(id: UUID) {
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

    public func insertFileMention(for url: URL) {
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

    public func restoreConversation(_ archived: ChatableArchivedConversation) {
        activeHistoryPopover?.close()
        if archived.id == transcript.threadID {
            focus()
            return
        }
        if isRunning || isCompactingContext { stopCurrentTurn() }
        activeTurnHandoff = nil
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
            usageByAgent: restoredUsageByAgent,
            ctoWorkers: transcript.ctoWorkers
        )
        lastSubmittedPrompt = nil
        lastSubmittedAttachments = []
        activeTurnHandoff = nil
        ctoSystemPromptSentForAgents.removeAll()
        ctoGoalModeActive = false
        state.agent = archived.agent
        state.conversationIDs = archived.conversationIDs
        state.title = archived.title
        saveTranscript()
        setAgentState(.idle)
        onStateChanged?(state)
        syncHeader()
        refreshAgentConfig(for: state.agent)
        refreshUsageIndicator()
        transcriptView.followsEnd = true
        rebuildTranscript()
        updateComposerControls()
        focus()
    }

    public func archivedConversations() -> [ChatableArchivedConversation] {
        transcriptStore.conversationArchive(for: state.directory, connectionID: connection?.id).load()
    }

    public func removeArchivedConversation(id: UUID) {
        transcriptStore.conversationArchive(for: state.directory, connectionID: connection?.id).remove(id: id)
    }

    // MARK: - Layout

    private func buildLayout() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)

        // Top header stack (topBar + optional activeWorkersBar)
        topHeaderStack.orientation = .vertical
        topHeaderStack.alignment = .leading
        topHeaderStack.spacing = 0
        topHeaderStack.detachesHiddenViews = true
        topHeaderStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topHeaderStack)

        // Top bar (38pt)
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topHeaderStack.addArrangedSubview(topBar)

        configureActiveWorkersBar()
        topHeaderStack.addArrangedSubview(activeWorkersBar)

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

        if state.mode == .cto {
            folderBadge.onPress = { [weak self] in self?.showCTOScope() }
            folderBadge.accessibilityName = "Dossiers du CTO"
            folderBadge.setAccessibilityIdentifier("chatable.cto.scopeButton")
        }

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

        let isCTO = state.mode == .cto
        let leftStack = NSStackView(views: isCTO
            ? [folderBadge]
            : [agentSelector, modelSelector, effortSelector, folderBadge, statusPill, usageLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.detachesHiddenViews = true
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(leftStack)
        let leftStackLeading = leftStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12)
        headerLeading = leftStackLeading

        configureCTOHeaderControls()

        voiceModeButton.setAccessibilityIdentifier("chatable.voice.toggle")
        voiceModeButton.target = self
        voiceModeButton.action = #selector(toggleVoiceModeTapped)

        voiceMuteButton.setAccessibilityIdentifier("chatable.voice.mute")
        voiceMuteButton.target = self
        voiceMuteButton.action = #selector(toggleVoiceMuteTapped)
        voiceMuteButton.isHidden = true

        voiceOverlayButton.setAccessibilityIdentifier("chatable.voice.overlay")
        voiceOverlayButton.target = self
        voiceOverlayButton.action = #selector(toggleVoiceOverlayTapped)
        voiceOverlayButton.isHidden = true

        voiceSettingsButton.setAccessibilityIdentifier("chatable.voice.settings")
        voiceSettingsButton.target = self
        voiceSettingsButton.action = #selector(openVoiceSettingsTapped)
        voiceSettingsButton.isHidden = true

        let voiceControlsStack = NSStackView(views: [voiceModeButton, voiceMuteButton, voiceOverlayButton, voiceSettingsButton])
        voiceControlsStack.orientation = .horizontal
        voiceControlsStack.alignment = .centerY
        voiceControlsStack.spacing = 2
        voiceControlsStack.detachesHiddenViews = true

        historyButton.setAccessibilityIdentifier("chatable.history")
        historyButton.target = self
        historyButton.action = #selector(historyTapped)

        openTerminalButton.setAccessibilityIdentifier("chatable.openTerminal")
        openTerminalButton.target = self
        openTerminalButton.action = #selector(openInTerminalTapped)

        resetButton.setAccessibilityIdentifier("chatable.reset")
        resetButton.target = self
        resetButton.action = #selector(resetTapped)

        let rightStack = NSStackView(views: isCTO
            ? [closedWorkersButton, historyButton, detailedRepliesButton, voiceControlsStack, contextGauge, settingsPill, moreButton]
            : [historyButton, openTerminalButton, resetButton])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 6
        rightStack.detachesHiddenViews = true
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(rightStack)

        transcriptView.onPositionChanged = { [weak self] in
            self?.updateScrollToBottomButtonVisibility()
            self?.requestEarlierRowsIfNeeded()
        }
        addSubview(transcriptView)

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

        emptyProjectsRow.orientation = .horizontal
        emptyProjectsRow.alignment = .centerY
        emptyProjectsRow.spacing = 6
        emptyProjectsRow.isHidden = true
        emptyProjectsRow.translatesAutoresizingMaskIntoConstraints = false

        emptyAgentChips.orientation = .horizontal
        emptyAgentChips.alignment = .centerY
        emptyAgentChips.spacing = 8
        emptyAgentChips.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.orientation = .vertical
        emptyStateView.alignment = .centerX
        emptyStateView.spacing = 10
        emptyStateView.detachesHiddenViews = true
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addArrangedSubview(emptyTitle)
        emptyStateView.addArrangedSubview(emptyFolderLabel)
        emptyStateView.addArrangedSubview(emptyProjectsRow)
        emptyStateView.addArrangedSubview(emptyAgentChips)
        addSubview(emptyStateView)

        // Composer
        composerOuter.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(composerOuter, color: WorkspaceTheme.canvas)
        addSubview(composerOuter)

        composerFrame.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(composerFrame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
        composerFrame.layer?.borderWidth = 1
        composerFrame.layer?.cornerRadius = 16
        composerFrame.layer?.cornerCurve = .continuous

        ctoVoiceBar.isHidden = true
        ctoVoiceBar.onInterruptSpeech = { [weak self] in self?.voiceEngine?.interruptAssistantSpeech() }

        composerOuterStack.orientation = .vertical
        composerOuterStack.alignment = .leading
        composerOuterStack.spacing = 8
        composerOuterStack.detachesHiddenViews = true
        composerOuterStack.translatesAutoresizingMaskIntoConstraints = false
        composerOuterStack.addArrangedSubview(ctoVoiceBar)
        composerOuterStack.addArrangedSubview(composerFrame)
        composerOuter.addSubview(composerOuterStack)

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
            guard let self, !self.isUpdatingInputProgrammatically else { return }
            self.refreshAutocomplete()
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

        inlineMenu.machineColorProvider = { [weak self] connectionID, connectionName in
            WorkspaceMachineAccent.color(
                forConnectionID: connectionID,
                name: connectionName,
                in: self?.availableConnectionsProvider?() ?? []
            )
        }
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
        // while staying above NSStackView's default hugging priority (250) so the composer keeps the width of the conversation.
        let composerMaxWidth = composerOuterStack.widthAnchor.constraint(lessThanOrEqualToConstant: ChatTranscriptView.maxColumnWidth)
        let composerPreferredWidth = composerOuterStack.widthAnchor.constraint(equalTo: composerOuter.widthAnchor, constant: -48)
        composerPreferredWidth.priority = .init(450)

        NSLayoutConstraint.activate([
            topHeaderStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            topHeaderStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            topHeaderStack.topAnchor.constraint(equalTo: topAnchor),

            topBar.widthAnchor.constraint(equalTo: topHeaderStack.widthAnchor),
            topBar.heightAnchor.constraint(equalToConstant: WorkspaceTheme.topBarHeight),
            activeWorkersBar.widthAnchor.constraint(equalTo: topHeaderStack.widthAnchor),

            topDivider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            topDivider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            leftStackLeading,
            leftStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),

            rightStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            transcriptView.leadingAnchor.constraint(equalTo: leadingAnchor),
            transcriptView.trailingAnchor.constraint(equalTo: trailingAnchor),
            transcriptView.topAnchor.constraint(equalTo: topHeaderStack.bottomAnchor),
            transcriptView.bottomAnchor.constraint(equalTo: composerOuter.topAnchor),

            emptyStateView.centerXAnchor.constraint(equalTo: transcriptView.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: transcriptView.centerYAnchor, constant: -12),
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            composerOuter.leadingAnchor.constraint(equalTo: leadingAnchor),
            composerOuter.trailingAnchor.constraint(equalTo: trailingAnchor),
            composerOuter.bottomAnchor.constraint(equalTo: bottomAnchor),

            composerOuterStack.centerXAnchor.constraint(equalTo: composerOuter.centerXAnchor),
            composerOuterStack.leadingAnchor.constraint(greaterThanOrEqualTo: composerOuter.leadingAnchor, constant: 24),
            composerOuterStack.trailingAnchor.constraint(lessThanOrEqualTo: composerOuter.trailingAnchor, constant: -24),
            composerMaxWidth,
            composerPreferredWidth,
            composerOuterStack.topAnchor.constraint(equalTo: composerOuter.topAnchor, constant: 6),
            composerOuterStack.bottomAnchor.constraint(equalTo: composerOuter.bottomAnchor, constant: -16),
            ctoVoiceBar.widthAnchor.constraint(equalTo: composerOuterStack.widthAnchor),
            composerFrame.widthAnchor.constraint(equalTo: composerOuterStack.widthAnchor),

            scrollToBottomButton.trailingAnchor.constraint(equalTo: transcriptView.trailingAnchor, constant: -20),
            scrollToBottomButton.bottomAnchor.constraint(equalTo: transcriptView.bottomAnchor, constant: -12),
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
        ChatableAgentSelectors.populateAgents(agentSelector, selected: state.agent.rawValue)
    }

    private func selectAgentInPopup(_ agent: SessionAgent) {
        isPopulatingPopup = true
        defer { isPopulatingPopup = false }
        if let idx = agentSelector.itemArray.firstIndex(where: { ($0.representedObject as? String) == agent.rawValue }) {
            agentSelector.selectItem(at: idx)
        }
    }

    private func syncHeader() {
        updateSettingsPill()
        updateDetailedRepliesButtonAppearance()
        updateVoiceButtonAppearance()
        selectAgentInPopup(state.agent)
        syncModelAndEffortSelectors()
        syncAutoCompactSelector()
        let extraTargets = state.ctoTargets ?? []
        let extraSuffix = (state.mode == .cto && !extraTargets.isEmpty) ? " (+\(extraTargets.count))" : ""
        if let connection {
            folderBadge.title = "\(connection.name) · \(state.folderName)\(extraSuffix)"
            folderBadge.toolTip = state.mode == .cto
                ? "\(connection.name): \(state.directory)\nModifier les dossiers du CTO"
                : "\(connection.name): \(state.directory)"
        } else if state.ctoProjectsOnly {
            folderBadge.title = ctoProjectsTitle
            folderBadge.toolTip = ctoProjectsTooltip
        } else {
            folderBadge.title = "\(state.folderName)\(extraSuffix)"
            folderBadge.toolTip = state.mode == .cto
                ? "\(state.directory)\nModifier les dossiers du CTO"
                : state.directory
        }
        inputView.placeholderText = state.mode == .cto
            ? "Confier une tâche à CTO (\(state.agent.title))…"
            : "Demander à \(state.agent.title)…"
        updateComposerControls()
    }

    private func syncModelAndEffortSelectors() {
        isPopulatingPopup = true
        defer { isPopulatingPopup = false }

        let snapshot = configSnapshots[state.agent]
        let modelOverride = state.modelOverride(for: state.agent)
        ChatableAgentSelectors.populateModels(modelSelector, snapshot: snapshot, selected: modelOverride)
        modelSelector.isHidden = snapshot?.configuredModel == nil
            && (snapshot?.availableModels ?? []).isEmpty
            && modelOverride == nil
        ChatableAgentSelectors.populateEfforts(
            effortSelector,
            agent: state.agent,
            model: modelOverride,
            snapshot: snapshot,
            selected: state.effortOverride(for: state.agent)
        )
        // The model decides the context window, hence the effective threshold.
        refreshContextGauge()
        refreshSettingsPopover()
    }

    private func refreshEmptyState() {
        let isEmpty = transcript.messages.isEmpty
        emptyStateView.isHidden = !isEmpty
        transcriptView.isHidden = isEmpty
        resetButton.isEnabled = !isEmpty || isRunning || isCompactingContext

        guard isEmpty else { return }
        emptyTitle.stringValue = state.mode == .cto ? "Que veux-tu faire avancer ?" : state.folderName
        if let connection {
            emptyFolderLabel.stringValue = "\(connection.name) · \(state.directory)"
        } else {
            emptyFolderLabel.stringValue = state.ctoProjectsOnly ? Self.noProjectHint : state.directory
        }
        emptyFolderLabel.isHidden = state.ctoProjectsOnly && state.ctoTargets?.isEmpty == false

        for view in emptyProjectsRow.arrangedSubviews {
            emptyProjectsRow.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let configuredTargets = state.ctoTargets ?? []
        if state.mode == .cto && (!ctoProjects.isEmpty || !configuredTargets.isEmpty) {
            emptyProjectsRow.isHidden = false
            var pills: [(label: String, isRemote: Bool)] = ctoProjects.prefix(5).map { ($0.name, false) }
            for target in configuredTargets.prefix(4) {
                pills.append((target.label, target.isRemote))
            }
            for item in pills {
                let pill = NSView()
                pill.translatesAutoresizingMaskIntoConstraints = false
                pill.wantsLayer = true
                pill.layer?.cornerRadius = 10
                pill.layer?.borderWidth = 1
                WorkspaceTheme.fill(pill, color: WorkspaceTheme.sidebar)
                WorkspaceTheme.setBorder(pill, color: item.isRemote ? WorkspaceTheme.accent.withAlphaComponent(0.4) : WorkspaceTheme.border)
                let label = WorkspaceTheme.label(item.label, size: 11, color: item.isRemote ? WorkspaceTheme.accent : WorkspaceTheme.muted, weight: .medium)
                label.translatesAutoresizingMaskIntoConstraints = false
                pill.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                    label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                    label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 3),
                    label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -3),
                ])
                emptyProjectsRow.addArrangedSubview(pill)
            }
            let totalCount = ctoProjects.count + configuredTargets.count
            if totalCount > pills.count {
                let more = WorkspaceTheme.label("+\(totalCount - pills.count)", size: 11, color: WorkspaceTheme.muted, weight: .medium)
                emptyProjectsRow.addArrangedSubview(more)
            }
        } else {
            emptyProjectsRow.isHidden = true
        }

        for view in emptyAgentChips.arrangedSubviews {
            emptyAgentChips.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if state.mode == .cto {
            // The agent is already chosen in the settings; what matters here is starting the conversation.
            let talk = WorkspaceButton("Parler à CTO", emphasized: true)
            talk.target = self
            talk.action = #selector(startTalkingTapped)
            talk.setAccessibilityIdentifier("chatable.cto.talk")
            let briefing = WorkspaceButton("Faire le point", emphasized: false)
            briefing.target = self
            briefing.action = #selector(briefingTapped)
            briefing.setAccessibilityIdentifier("chatable.cto.briefing")
            emptyAgentChips.addArrangedSubview(talk)
            emptyAgentChips.addArrangedSubview(briefing)
            return
        }
        for agent in CTOWorkerSettings.selectableAgents {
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
        voiceOverlay?.refreshThemeColors()
        WorkspaceTheme.fill(composerOuter, color: WorkspaceTheme.canvas)
        WorkspaceTheme.fill(composerFrame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
        WorkspaceTheme.fill(scrollToBottomButton, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(scrollToBottomButton, color: WorkspaceTheme.border)
        inlineMenu.refreshAppearance()
        inputView.textColor = WorkspaceTheme.text
        inputView.insertionPointColor = WorkspaceTheme.spark
        inputView.typingAttributes = [
            .font: WorkspaceTheme.ui(13.5),
            .foregroundColor: WorkspaceTheme.text,
        ]
        inputView.needsDisplay = true
    }

    func refreshUsageIndicator() {
        let modelHint = effectiveModelHint(for: state.agent)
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
        refreshContextGauge()
        refreshSettingsPopover()
    }

    // MARK: - Transcript & Streaming

    private func loadTranscriptData() {
        let loaded = transcriptStore.load()
        let normalized = loaded.normalizedForRelaunch(isRemoteTab: connection != nil)
        transcript = normalized
        if normalized != loaded {
            saveTranscript()
        }
    }

    func saveTranscript() {
        transcriptStore.saveLater(transcript)
        onTranscriptSaved?(transcript)
    }

    func archiveCurrentConversation() {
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
        transcriptStore.conversationArchive(for: state.directory, connectionID: connection?.id).upsertLater(snapshot)
    }

    /// What a row shows: it is kept as is until one of these changes.
    private struct RowContent: Equatable {
        var message: ChatableMessage
        var isWorkerCard = false
        var isStreaming = false
        var interactivePrompts: [ChatableQuestionPrompt] = []
        var canRetry = false
        var showsAgent = false
    }

    private struct RenderedRow {
        let content: RowContent
        let view: NSView
    }

    var renderedMessageCount: Int { renderedRows.count }

    private var firstRenderedIndex: Int {
        let messages = transcript.messages
        return firstRenderedMessageID.flatMap { id in messages.lastIndex { $0.id == id } }
            ?? max(0, messages.count - Self.transcriptPageSize)
    }

    /// While the reader is away from the end, the first row stays: removing it would move the text.
    private func trimEarlierRows() {
        let messages = transcript.messages
        var first = firstRenderedIndex
        if transcriptView.followsEnd, transcriptView.fillsSeveralScreens,
           messages.count - first > Self.transcriptPageSize + Self.transcriptPageSlack {
            first = messages.count - Self.transcriptPageSize
        }
        firstRenderedMessageID = messages.indices.contains(first) ? messages[first].id : nil
    }

    private func requestEarlierRowsIfNeeded() {
        guard !earlierRowsRequested, transcriptView.isNearBeginning, firstRenderedIndex > 0 else { return }
        earlierRowsRequested = true
        // Never from inside a layout pass, whose sizes may not be final.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            earlierRowsRequested = false
            guard transcriptView.isNearBeginning else { return }
            renderRows(from: firstRenderedIndex - Self.transcriptPageSize)
        }
    }

    private func renderRows(from index: Int) {
        guard firstRenderedIndex > 0, !transcript.messages.isEmpty else { return }
        firstRenderedMessageID = transcript.messages[max(0, index)].id
        rebuildTranscript(trimming: false)
    }

    /// Makes sure that the last card of a worker has a view, however old it is.
    func renderWorkerCard(id: UUID) {
        guard let index = transcript.messages.lastIndex(where: { $0.role == .workerCard && $0.workerID == id }),
              index < firstRenderedIndex else { return }
        renderRows(from: index - Self.transcriptPageSize / 4)
    }

    func rebuildTranscript(trimming: Bool = true) {
        if trimming { trimEarlierRows() }
        let firstRendered = firstRenderedIndex
        activeStreamRow = nil
        activeWorkerCardRows.removeAll()
        let messages = transcript.messages
        var next: [UUID: RenderedRow] = [:]
        var rows: [ChatTranscriptView.Row] = []
        var previousAgent: SessionAgent?
        for (index, message) in messages.enumerated() {
            guard index >= firstRendered else {
                if message.role == .assistant { previousAgent = message.agent ?? previousAgent }
                continue
            }
            let worker = message.role == .workerCard ? message.workerID.flatMap { ctoManager?.worker(id: $0) } : nil
            var content = RowContent(message: message, isWorkerCard: worker != nil)
            if message.role == .assistant {
                content.isStreaming = isRunning && message.id == activeAssistantMessageID
                // Layout already tells who speaks; only a change of agent needs a name.
                content.showsAgent = previousAgent != nil && message.agent != previousAgent
                previousAgent = message.agent ?? previousAgent
                if !isRunning, index == messages.count - 1 {
                    if message.error != nil {
                        content.canRetry = retryablePromptPayload() != nil
                    } else {
                        content.interactivePrompts = !message.promptChoices.isEmpty
                            ? message.promptChoices
                            : ChatableQuestionDetector.detectFallbackChoices(in: message.text)
                    }
                }
            }
            let view: NSView
            if let known = renderedRows[message.id], known.content == content {
                view = known.view
            } else if let worker {
                view = makeWorkerCard(worker)
            } else {
                view = makeMessageRow(content)
            }
            if let worker, let card = view as? CTOWorkerCardRowView {
                card.updateIfChanged(worker: worker, machineColor: machineAccentColor(for: worker))
                activeWorkerCardRows[worker.id, default: []].append(card)
            }
            if content.isStreaming, let row = view as? ChatableMessageRowView {
                row.updateStreaming(text: streamingBuffer)
                activeStreamRow = row
            }
            next[message.id] = RenderedRow(content: content, view: view)
            let following = index + 1 < messages.count ? messages[index + 1].role : nil
            rows.append(.init(
                id: message.id, view: view,
                spacingAfter: Self.spacing(after: message.role, before: following),
                resizesItself: content.isWorkerCard
            ))
        }
        renderedRows = next
        refreshEmptyState()
        updateLiveStatus()
        transcriptView.setRows(rows)
    }

    private static func spacing(after role: ChatableMessage.Role, before next: ChatableMessage.Role?) -> CGFloat {
        switch (role, next) {
        case (.workerCard, .workerCard): return 10
        case (.system, _): return 14
        case (.assistant, _), (_, .user): return 34
        default: return 24
        }
    }

    private func makeWorkerCard(_ worker: CTOWorkerRecord) -> CTOWorkerCardRowView {
        let card = CTOWorkerCardRowView(worker: worker, machineColor: machineAccentColor(for: worker))
        card.onInspect = { [weak self] latest, anchor in self?.presentWorkerInspector(for: latest, relativeTo: anchor) }
        card.onStop = { [weak self] id in _ = try? self?.ctoStopWorker(id: id) }
        card.onOpenInChatable = { [weak self] latest in self?.onOpenWorkerInChatable?(latest) }
        card.onOpenInTerminal = { [weak self] latest in self?.onOpenWorkerInTerminal?(latest) }
        card.onOpenURL = { [weak self] url in self?.openLinkURL(url) }
        return card
    }

    private func makeMessageRow(_ content: RowContent) -> ChatableMessageRowView {
        let row = ChatableMessageRowView(
            message: content.message,
            interactivePrompts: content.interactivePrompts,
            canRetry: content.canRetry,
            showsAgent: content.showsAgent
        )
        row.onOpenURL = { [weak self] url in self?.openLinkURL(url) }
        row.onRetry = { [weak self] in self?.retryLastPrompt() }
        row.onSelectPromptOption = { [weak self] answer in self?.submit(prompt: answer) }
        return row
    }

    func updateLiveStatus() {
        transcriptView.status.update(
            isRunning: isRunning || isCompactingContext,
            hasText: isRunning && streamingBuffer.nilIfBlank != nil,
            activity: isCompactingContext ? "Compaction du contexte…" : streamingActivity,
            output: isCompactingContext ? nil : streamingLiveOutput
        )
    }

    public func scrollToBottom() {
        transcriptView.scrollToEnd()
    }

    func updateScrollToBottomButtonVisibility() {
        let hidden = isPinnedToBottom || transcript.messages.isEmpty || !transcriptView.hasOverflow
        if scrollToBottomButton.isHidden != hidden { scrollToBottomButton.isHidden = hidden }
    }

    @objc private func scrollToBottomTapped() {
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

    /// Time taken by the last rendering of the reply being streamed.
    private var streamRenderCost: TimeInterval = 0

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
        case .model:
            break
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
            let start = ProcessInfo.processInfo.systemUptime
            self.activeStreamRow?.updateStreaming(text: self.streamingBuffer)
            self.streamRenderCost = ProcessInfo.processInfo.systemUptime - start
            self.updateLiveStatus()
            if self.state.mode == .cto, self.isVoiceModeActive {
                self.voiceEngine?.speakAssistantReply(self.streamingBuffer, isComplete: false)
            }
        }
        streamRenderWork = work
        // The whole reply is rendered again each time: the longer it takes, the less often it happens.
        DispatchQueue.main.asyncAfter(deadline: .now() + min(0.25, max(0.05, streamRenderCost * 8)), execute: work)
    }

    private func handleTurnOutcome(_ outcome: ChatableTurnOutcome, messageID: UUID, agent: SessionAgent) {
        guard activeAssistantMessageID == messageID else { return }
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle = nil
        activeAssistantMessageID = nil
        let usedHandoff = activeTurnHandoff
        activeTurnHandoff = nil
        isRunning = false
        transcript.activeRemoteRun = nil

        guard let index = transcript.messages.firstIndex(where: { $0.id == messageID }) else {
            if let usedHandoff, state.conversationID(for: agent) == nil, transcript.pendingCompactionHandoff == nil {
                transcript.pendingCompactionHandoff = usedHandoff
            }
            saveTranscript()
            updateComposerControls()
            return
        }

        var shouldDequeueNext = false
        var completedRawResponseText: String?
        var completedResponseText: String?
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
            let cleanedText = KanbanMarkdownRenderer.strippingInternalGoalComments(from: result.responseText)
            completedRawResponseText = result.responseText
            completedResponseText = cleanedText
            transcript.messages[index].text = cleanedText
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].promptChoices = !result.promptChoices.isEmpty ? result.promptChoices : streamingPromptChoices
            transcript.messages[index].error = nil
            saveTranscript()
            archiveCurrentConversation()
            let hasRunningWorkers = (ctoManager?.runningCount ?? 0) > 0
            setAgentState((isActivelyViewed() || hasRunningWorkers) ? .idle : .done)
            shouldDequeueNext = true

        case .failure(let errorMessage):
            if let usedHandoff, state.conversationID(for: agent) == nil, transcript.pendingCompactionHandoff == nil {
                transcript.pendingCompactionHandoff = usedHandoff
            }
            transcript.messages[index].text = KanbanMarkdownRenderer.strippingInternalGoalComments(from: streamingBuffer)
            transcript.messages[index].activities = streamingActivities
            transcript.messages[index].error = errorMessage
            saveTranscript()
            archiveCurrentConversation()
            setAgentState(.error)

        case .cancelled:
            if let usedHandoff, state.conversationID(for: agent) == nil, transcript.pendingCompactionHandoff == nil {
                transcript.pendingCompactionHandoff = usedHandoff
            }
            voiceEngine?.cancelCurrentReply()
            let cleaned = KanbanMarkdownRenderer.strippingInternalGoalComments(from: streamingBuffer)
            if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript.messages.remove(at: index)
            } else {
                transcript.messages[index].text = cleaned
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
        rebuildTranscript()
        updateComposerControls()

        if state.mode == .cto, let rawText = completedRawResponseText {
            executeCTOActionDirectives(in: rawText)
            if let text = completedResponseText {
                onCTOAssistantMessageFinished?(messageID, text)
            }
        }

        voiceEngine?.setCTOThinking(false)
        if state.mode == .cto, isVoiceModeActive, let text = completedResponseText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            voiceEngine?.speakAssistantReply(text, isComplete: true)
        }

        if shouldDequeueNext, state.mode == .cto, shouldAutoCompactCTO(for: agent) {
            startCTOContextCompaction(agent: agent, focus: nil)
            return
        }

        if shouldDequeueNext, !queuedPrompts.isEmpty {
            let next = queuedPrompts.removeFirst()
            rebuildQueueStrip()
            submit(prompt: next.text, attachments: next.attachments, showsEnd: false)
        } else if shouldDequeueNext, state.mode == .cto {
            dispatchPendingCTOEvents()
        }
    }

    // MARK: - Composer & Actions

    func updateComposerControls() {
        let hasText = !inputView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !pendingAttachments.isEmpty
        let busy = isRunning || isCompactingContext
        attachButton.isEnabled = true
        stopButton.isHidden = !busy
        if busy {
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

    func rebuildQueueStrip() {
        for view in queueStrip.arrangedSubviews {
            queueStrip.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        queueStrip.isHidden = queuedPrompts.isEmpty
        for item in queuedPrompts {
            let row = ChatableQueuedPromptRowView(item: item)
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
        let mode = state.mode
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let all = ChatableSlashCatalog.discoverAll(mode: mode)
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
        let projectDirectories = state.ctoProjectsOnly ? ctoReadableDirectories : nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let scanned: [String]
            if let projectDirectories {
                scanned = ChatableFileIndex.scanLocal(directories: projectDirectories)
            } else if let conn {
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

    public func refreshAutocomplete() {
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
            if state.mode == .cto {
                let matched = ChatableProjectMentionCatalog.filter(ctoAutocompleteProjects, query: query)
                inlineMenu.update(items: matched.map(ChatableAutocompleteItem.project))
                return
            }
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

    public func applyAutocompleteItem(_ item: ChatableAutocompleteItem) {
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

        case .project(let project):
            let token = "\(project.mentionToken) "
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
            case .goal:
                setInputTextProgrammatically("/goal ")
                focus()
            case .newConversation:
                setInputTextProgrammatically("")
                resetTapped()
            case .openModelPicker:
                setInputTextProgrammatically("")
                openModelPicker()
            case .openEffortPicker:
                setInputTextProgrammatically("")
                openEffortPicker()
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
            openModelPicker()
            return true
        case "/effort":
            openEffortPicker()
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
    public func handleInputSpecialKey(_ event: NSEvent) -> Bool {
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

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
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

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasDragPayload(sender.draggingPasteboard) else { return [] }
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.accent)
        return .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        WorkspaceTheme.setBorder(composerFrame, color: WorkspaceTheme.border)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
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
        rebuildTranscript()
    }

    @objc private func sendOrStopTapped() {
        submitOrStopFromReturn()
    }

    @objc func historyTapped() {
        if state.mode == .cto {
            presentCTOHistory()
            return
        }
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

    @objc func clearHistoryTapped() {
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
              let selected = modelSelector.selectedItem?.representedObject as? String else { return }
        guard let raw = ChatableAgentSelectors.chosenModel(selected) else { return syncModelAndEffortSelectors() }
        let value = raw.isEmpty ? nil : raw
        state.setModelOverride(value, for: state.agent)
        if let existingEffort = state.effortOverride(for: state.agent) {
            let snapshot = configSnapshots[state.agent]
            let allowed = CTOWorkerProfile.efforts(of: value ?? snapshot?.configuredModel, agent: state.agent, snapshot: snapshot)
            if !allowed.isEmpty || state.agent == .claude,
               !allowed.contains(where: { $0.caseInsensitiveCompare(existingEffort) == .orderedSame }) {
                state.setEffortOverride(nil, for: state.agent)
            }
        }
        syncModelAndEffortSelectors()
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

    @objc func resetTapped() {
        stopCurrentTurn()
        activeWorkerPopover?.close()
        activeHistoryPopover?.close()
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
        activeTurnHandoff = nil
        ctoSystemPromptSentForAgents.removeAll()
        ctoGoalModeActive = false
        ctoCompletionDebounceWork?.cancel()
        ctoCompletionDebounceWork = nil
        pendingCTOWorkerCompletions.removeAll()
        voiceEngine?.cancelCurrentReply()
        voiceEngine?.setCTOThinking(false)
        // In CTO mode, `/new` starts a fresh orchestrator conversation while preserving
        // active and recent workers so running tasks stay attached, visible, and resumable.
        let preservedWorkers: [CTOWorkerRecord]
        if state.mode == .cto {
            preservedWorkers = ctoManager?.workers ?? transcript.ctoWorkers ?? []
        } else {
            stopAllWorkers()
            ctoManager?.replaceWorkers([])
            preservedWorkers = []
        }
        transcript = ChatableTranscriptDocument(
            ctoWorkers: preservedWorkers.isEmpty ? nil : preservedWorkers
        )
        saveTranscript()
        state.conversationIDs = [:]
        state.title = nil
        refreshUsageIndicator()
        setAgentState(.idle)
        if state.mode == .cto {
            syncWorkerViews(preservedWorkers)
            onStatusChanged?(programStatus)
            onWorkersChanged?(preservedWorkers)
        }
        onStateChanged?(state)
        transcriptView.followsEnd = true
        rebuildTranscript()
        focus()
    }

    @objc func openInTerminalTapped() {
        onOpenInTerminal?(state)
    }

    // MARK: - CTO Orchestrator Support

    private func configureCTOIfNeeded() {
        guard state.mode == .cto else { return }
        let manager = CTOWorkerManager(
            tabID: state.id,
            rootDirectory: state.directory,
            connection: connection,
            agentClient: agentClient,
            initialWorkers: transcript.ctoWorkers ?? []
        )
        manager.targets = state.ctoTargets ?? []
        manager.projectsOnly = state.ctoProjectsOnly
        manager.connectionResolver = { [weak self] connID in
            self?.availableConnectionsProvider?().first(where: { $0.id == connID })
        }
        manager.screenAccessModeProvider = { [weak self] in
            self?.state.screenAccessMode ?? .off
        }
        manager.peekabooStatusProvider = {
            CTOPeekabooStatus.inspect()
        }
        manager.workerExtraEnvironmentProvider = { [weak self] in
            self?.buildExtraEnvironment() ?? [:]
        }
        manager.onWorkersChanged = { [weak self] workers, persist in
            self?.handleCTOWorkersChanged(workers, persist: persist)
        }
        manager.onWorkerFinished = { [weak self] worker in
            self?.handleCTOWorkerFinished(worker)
        }
        ctoManager = manager
        lastReportedWorkerSignature = WorkerSidebarSignature.open(from: manager.workers)
        syncWorkerViews(manager.workers)
        let normalizedWorkers = manager.workers.isEmpty ? nil : manager.workers
        if transcript.ctoWorkers != normalizedWorkers {
            transcript.ctoWorkers = normalizedWorkers
            saveTranscript()
        }
        // The SSH connections of the additional folders are only known once the tab is set up.
        DispatchQueue.main.async { [weak manager] in
            manager?.reattachRemoteRuns()
            manager?.readMissingUsedModels()
        }
        discoverCTOProjectsAsync()
        loadCTOWorkerConfigs()
    }

    private func discoverCTOProjectsAsync() {
        guard state.mode == .cto, !state.ctoProjectsOnly else { return }
        let dir = state.directory
        let conn = connection
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let discovered: [CTOProjectEntry]
            let guide: (filename: String, content: String)?
            if let conn {
                discovered = CTOScopeResolver.discoverRemoteProjects(in: dir, connection: conn)
                guide = CTOScopeResolver.loadRemoteOrchestrationGuide(in: dir, connection: conn)
            } else {
                discovered = CTOScopeResolver.discoverLocalProjects(in: dir)
                guide = CTOScopeResolver.loadLocalOrchestrationGuide(in: dir)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.ctoProjects = discovered
                self.ctoOrchestrationGuide = guide
                self.syncVoiceVocabulary()
                self.refreshEmptyState()
            }
        }
    }

    func buildExtraEnvironment() -> [String: String] {
        guard state.mode == .cto, connection == nil else { return [:] }
        var env = controlEnvironmentProvider?() ?? [:]
        env["MIMPLI_CTO_TAB_ID"] = state.id.uuidString
        return env
    }

    private func handleCTOWorkersChanged(_ workers: [CTOWorkerRecord], persist: Bool) {
        transcript.ctoWorkers = workers.isEmpty ? nil : workers
        if persist {
            saveTranscript()
        }
        syncWorkerViews(workers)
        // Several updates arrive per second while a single worker is running: the others keep their card.
        for worker in workers {
            for card in activeWorkerCardRows[worker.id] ?? [] where card.worker != worker {
                card.update(worker: worker, machineColor: machineAccentColor(for: worker))
            }
        }
        resetButton.isEnabled = !transcript.messages.isEmpty || isRunning
        if let inspector = activeWorkerInspector,
           let latest = workers.first(where: { $0.id == inspector.worker.id }) {
            inspector.update(worker: latest)
        } else if activeWorkerInspector != nil {
            activeWorkerPopover?.close()
        }
        let runningNow = workers.filter { $0.status == .running }.count
        voiceOverlay?.updateActiveWorkersCount(runningNow)
        syncVoiceVocabulary()
        if (runningNow > 0) != (ctoLastRunningCount > 0) {
            ctoLastRunningCount = runningNow
            onStatusChanged?(programStatus)
        } else {
            ctoLastRunningCount = runningNow
        }
        let signature = WorkerSidebarSignature.open(from: workers)
        if signature != lastReportedWorkerSignature {
            lastReportedWorkerSignature = signature
            onWorkersChanged?(workers)
        }
    }

    private func handleCTOWorkerFinished(_ worker: CTOWorkerRecord) {
        guard state.mode == .cto else { return }
        if worker.status == .done || worker.status == .error {
            onCTOWorkerFinished?(worker)
        }
        pendingCTOWorkerCompletions.removeAll { $0.id == worker.id }
        pendingCTOWorkerCompletions.append(worker)
        ctoCompletionDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.ctoCompletionDebounceWork = nil
            guard !self.isRunning, !self.isCompactingContext, !self.pendingCTOWorkerCompletions.isEmpty else { return }
            self.dispatchPendingCTOEvents()
        }
        ctoCompletionDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, ctoCompletionDebounceInterval), execute: work)
    }

    /// Wakes CTO up with the workers that finished and the tickets that moved since its last turn.
    func dispatchPendingCTOEvents() {
        guard state.mode == .cto, !isRunning, !isCompactingContext,
              !pendingCTOWorkerCompletions.isEmpty || !pendingKanbanEvents.isEmpty else { return }
        if shouldAutoCompactCTO(for: state.agent) {
            startCTOContextCompaction(agent: state.agent, focus: nil)
            return
        }
        let batch = pendingCTOWorkerCompletions
        pendingCTOWorkerCompletions.removeAll()
        let kanbanEvents = takeKanbanEvents()

        var eventSummaries: [String] = []
        if batch.isEmpty {
            // Only tickets moved.
        } else if batch.count == 1, let only = batch.first {
            let verb = only.status == .error ? "en erreur" : "terminé"
            eventSummaries.append("↳ \(only.name) (\(only.agent.title)) \(verb)")
        } else {
            let names = batch.map(\.name).joined(separator: ", ")
            eventSummaries.append("↳ \(batch.count) agents terminés : \(names)")
        }
        eventSummaries += kanbanEvents.map { "↳ Ticket \($0.summary)" }

        let systemMessage = ChatableMessage(role: .system, agent: nil, text: eventSummaries.joined(separator: "\n"))
        let assistantMessage = ChatableMessage(role: .assistant, agent: state.agent, text: "")
        transcript.messages.append(systemMessage)
        transcript.messages.append(assistantMessage)

        let isFreshThread = state.conversationID(for: state.agent) == nil
        let needsSystemPrompt = isFreshThread || !ctoSystemPromptSentForAgents.contains(state.agent)
        ctoSystemPromptSentForAgents.insert(state.agent)
        let consumedHandoff: CTOContextCompactionHandoff?
        if isFreshThread, let pendingHandoff = transcript.pendingCompactionHandoff {
            consumedHandoff = pendingHandoff
            transcript.pendingCompactionHandoff = nil
        } else {
            consumedHandoff = nil
        }
        activeTurnHandoff = consumedHandoff

        saveTranscript()
        archiveCurrentConversation()

        var reports: [String] = []
        if !batch.isEmpty {
            reports.append(CTOPromptBuilder.workerCompletionPrompt(
                completedWorkers: batch,
                allWorkers: ctoManager?.workers ?? batch,
                tabID: state.id,
                voiceMode: isVoiceModeActive,
                detailedReplies: state.ctoDetailedReplies,
                goalMode: ctoGoalModeActive,
                workerDirective: ctoWorkerDirective,
                hasStrategyMemory: ctoStrategyMemory != nil
            ))
        }
        if !kanbanEvents.isEmpty {
            reports.append(CTOPromptBuilder.kanbanEventPrompt(
                kanbanEvents,
                tabID: state.id,
                voiceMode: isVoiceModeActive,
                detailedReplies: state.ctoDetailedReplies,
                goalMode: ctoGoalModeActive,
                hasStrategyMemory: ctoStrategyMemory != nil
            ))
        }
        var promptParts: [String] = []
        if needsSystemPrompt {
            if ctoProjects.isEmpty && connection == nil && !state.ctoProjectsOnly {
                ctoProjects = CTOScopeResolver.discoverLocalProjects(in: state.directory)
            }
            if ctoOrchestrationGuide == nil && connection == nil && !state.ctoProjectsOnly {
                ctoOrchestrationGuide = CTOScopeResolver.loadLocalOrchestrationGuide(in: state.directory)
            }
            let peekabooStatus = state.screenAccessMode == .off ? nil : CTOPeekabooStatus.inspect()
            promptParts.append(CTOPromptBuilder.systemInstructions(
                tabID: state.id,
                rootDirectory: state.directory,
                projects: ctoProjects,
                targets: state.ctoTargets ?? [],
                projectsOnly: state.ctoProjectsOnly,
                workers: ctoManager?.workers ?? batch,
                isRemoteSSH: connection != nil,
                orchestrationGuide: ctoOrchestrationGuide,
                voiceMode: isVoiceModeActive,
                detailedReplies: state.ctoDetailedReplies,
                goalMode: ctoGoalModeActive,
                screenAccessMode: state.screenAccessMode,
                peekabooStatus: peekabooStatus,
                computerUseSettings: state.ctoComputerUseSettings,
                workerDirective: ctoWorkerDirective,
                strategyIndex: ctoStrategyIndex(),
                kanbanTickets: ctoKanbanTickets
            ))
        }
        if let consumedHandoff {
            promptParts.append(CTOContextCompaction.formatHandoffSection(consumedHandoff))
        }
        promptParts += reports
        let wakeupPrompt = promptParts.joined(separator: "\n\n")

        activeAssistantMessageID = assistantMessage.id
        streamingBuffer = ""
        streamingActivity = "Synthèse du résultat…"
        streamingLiveOutput = nil
        streamingActivities = []
        streamingPromptChoices = []
        isRunning = true
        voiceEngine?.setCTOThinking(true)
        setAgentState(.working)
        rebuildTranscript()
        updateComposerControls()

        let request = ChatableTurnRequest(
            agent: state.agent,
            prompt: wakeupPrompt,
            conversationID: state.conversationID(for: state.agent),
            directory: state.directory,
            connection: connection,
            additionalDirectories: ctoReadableDirectories,
            model: state.modelOverride(for: state.agent),
            effort: state.effortOverride(for: state.agent),
            extraEnvironment: buildExtraEnvironment()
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

    private func executeCTOActionDirectives(in responseText: String) {
        guard ctoManager != nil else { return }
        let directives = CTOActionBlockParser.parse(from: responseText)
        guard !directives.isEmpty else { return }
        var notes: [String] = []
        for directive in directives {
            do {
                switch directive {
                case .spawn(let name, let path, let prompt, let agent, let model, let effort, let isolated, let targetID):
                    let launch = ctoWorkerLaunch(agent: agent, model: model, effort: effort)
                    _ = try ctoSpawnWorker(CTOWorkerSpawnOptions(
                        name: name,
                        path: path,
                        prompt: prompt,
                        agent: launch.agent,
                        model: launch.model,
                        effort: launch.effort,
                        notice: launch.notice,
                        isolated: isolated,
                        targetID: targetID
                    ))
                case .send(let workerID, let prompt, let agent, let model, let effort):
                    _ = try ctoSendToWorker(id: workerID, prompt: prompt, agent: agent, model: model, effort: effort)
                case .stop(let workerID):
                    let worker = try ctoStopWorker(id: workerID)
                    notes.append("Agent arrêté : \(worker.name)")
                }
            } catch {
                notes.append("Action CTO refusée : \(error.localizedDescription)")
            }
        }
        if !notes.isEmpty {
            transcript.messages.append(ChatableMessage(role: .system, text: notes.joined(separator: " · ")))
            saveTranscript()
            rebuildTranscript()
        }
    }

    private func insertInlineWorkerCard(for worker: CTOWorkerRecord) {
        let cardMessage = ChatableMessage(
            role: .workerCard,
            agent: worker.agent,
            text: worker.name,
            workerID: worker.id
        )
        if isRunning, let activeID = activeAssistantMessageID,
           let idx = transcript.messages.firstIndex(where: { $0.id == activeID }) {
            transcript.messages.insert(cardMessage, at: idx)
        } else {
            transcript.messages.append(cardMessage)
        }
        saveTranscript()
        rebuildTranscript()
    }

    // MARK: - CTO Folder & Remote SSH Scope Configuration

    private func showCTOScope() {
        guard state.mode == .cto else { return }
        activeScopePopover?.close()
        let connections = availableConnectionsProvider?() ?? []
        let projects = (availableProjectsProvider?() ?? []).map {
            CTOScopePopoverController.ExistingProjectOption(
                name: $0.name,
                path: $0.path,
                connectionID: $0.connectionID,
                connectionName: $0.connectionName
            )
        }
        let controller = CTOScopePopoverController(
            primaryDirectory: state.ctoProjectsOnly ? nil : state.directory,
            primaryConnectionName: connection?.name,
            targets: state.ctoTargets ?? [],
            connections: connections,
            existingProjects: projects
        )
        controller.onChangePrimaryLocalDirectory = { [weak self] newPath in
            self?.setCTODirectory(newPath)
        }
        controller.onAddTarget = { [weak self] target in
            self?.addCTOTarget(target) ?? false
        }
        controller.onRemoveTarget = { [weak self] targetID in
            self?.removeCTOTarget(id: targetID)
        }
        controller.onPickRemoteFolder = { [weak self] conn, done in
            self?.activeScopePopover?.close()
            self?.onPickRemoteFolder?(conn, done)
        }
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 420, height: 320)
        popover.show(relativeTo: folderBadge.bounds, of: folderBadge, preferredEdge: .minY)
        activeScopePopover = popover
    }

    public func setCTODirectory(_ newDirectory: String) {
        let trimmed = newDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state.mode == .cto, !state.ctoProjectsOnly, !trimmed.isEmpty, state.directory != trimmed else { return }
        state.directory = trimmed
        ctoManager?.rootDirectory = trimmed
        ctoProjects = []
        ctoOrchestrationGuide = nil
        ctoSystemPromptSentForAgents.removeAll()
        onStateChanged?(state)
        syncHeader()
        discoverCTOProjectsAsync()
        refreshEmptyState()
    }

    @discardableResult
    public func addCTOTarget(_ target: CTOScopeTarget) -> Bool {
        updateCTOTargets { $0.addCTOTarget(target, primaryConnectionID: connection?.id) }
    }

    public func removeCTOTarget(id: UUID) {
        updateCTOTargets { $0.removeCTOTargets { $0.id == id } }
    }

    @discardableResult
    public func removeCTOTargets(where predicate: (CTOScopeTarget) -> Bool) -> Bool {
        updateCTOTargets { $0.removeCTOTargets(where: predicate) }
    }

    /// Adds the folder to the CTO, or removes it when it is already attached.
    @discardableResult
    public func toggleCTOTarget(_ target: CTOScopeTarget) -> Bool {
        updateCTOTargets { $0.toggleCTOTarget(target, primaryConnectionID: connection?.id) }
    }

    @discardableResult
    private func updateCTOTargets(_ change: (inout ChatableTabState) -> Bool) -> Bool {
        guard change(&state) else { return false }
        ctoManager?.targets = state.ctoTargets ?? []
        if state.ctoProjectsOnly {
            // The files suggested after `@` come from the enabled projects.
            indexedFiles = []
            lastFileScanDate = nil
            syncVoiceVocabulary()
        }
        onStateChanged?(state)
        syncHeader()
        refreshEmptyState()
        if activeTrigger != nil {
            refreshAutocomplete()
        }
        return true
    }

    func applyCTOWorkerSettings(_ settings: CTOWorkerSettings) {
        state.ctoWorkerSettings = settings
        // Instructions already sent describe the previous settings.
        ctoSystemPromptSentForAgents.removeAll()
        onStateChanged?(state)
    }

    func applyCTOComputerUseSettings(_ settings: CTOComputerUseSettings) {
        state.ctoComputerUseSettings = settings
        ctoSystemPromptSentForAgents.removeAll()
        onStateChanged?(state)
    }

    func applyCTOKanban(_ change: (inout CTOKanbanSettings) -> Void) {
        let previous = state.ctoKanban
        change(&state.ctoKanban)
        guard state.ctoKanban != previous else { return }
        // Instructions already sent describe the other way to delegate.
        if state.ctoKanban.isEnabled != previous.isEnabled { ctoSystemPromptSentForAgents.removeAll() }
        onStateChanged?(state)
    }

    func applyCTOScreenAccessMode(_ mode: CTOScreenAccessMode) {
        state.screenAccessMode = mode
        onStateChanged?(state)
    }

    func applyCTODetailedReplies(_ enabled: Bool) {
        state.ctoDetailedReplies = enabled
        onStateChanged?(state)
    }

    // MARK: - Local Voice Mode (CTO)

    @objc private func startTalkingTapped() { setVoiceModeEnabled(true) }

    @objc private func briefingTapped() { submit(prompt: CTOPromptBuilder.briefingRequest) }

    @objc private func toggleVoiceModeTapped() {
        setVoiceModeEnabled(!isVoiceModeActive)
    }

    @objc private func toggleVoiceMuteTapped() {
        voiceEngine?.toggleMute()
        updateVoiceButtonAppearance()
    }

    @objc private func toggleVoiceOverlayTapped() {
        toggleVoiceOverlayVisibility()
    }

    @objc private func openVoiceSettingsTapped() {
        presentVoiceSettings(relativeTo: voiceSettingsButton)
    }

    public func setVoiceModeEnabled(_ enabled: Bool) {
        guard state.mode == .cto else { return }
        if enabled {
            let engine = voiceEngine ?? makeVoiceEngine()
            voiceEngine = engine
            syncVoiceVocabulary()
            engine.start()
            engine.setCTOThinking(isRunning)
            ctoVoiceBar.isHidden = !CTOVoiceBarView.shouldBeVisible(for: engine.phase)
            let overlay = voiceOverlay ?? makeVoiceOverlay()
            voiceOverlay = overlay
            overlay.updateDictationIntent(engine.activeDictationIntent)
            overlay.update(phase: engine.phase, isMuted: engine.isMuted)
            overlay.updateActiveWorkersCount(ctoManager?.runningCount ?? 0)
            overlay.show()
            updateVoiceButtonAppearance()
        } else {
            activeVoiceSettingsPopover?.close()
            voiceOverlay?.hide()
            voiceEngine?.stop()
            ctoVoiceBar.isHidden = true
            updateVoiceButtonAppearance()
        }
    }

    private func toggleVoiceOverlayVisibility() {
        guard let engine = voiceEngine, isVoiceModeActive else { return }
        let overlay = voiceOverlay ?? makeVoiceOverlay()
        voiceOverlay = overlay
        let nextVisible = !overlay.isVisible
        var prefs = engine.preferences
        prefs.showFloatingOverlay = nextVisible
        engine.updatePreferences(prefs)
        if nextVisible {
            overlay.update(phase: engine.phase, isMuted: engine.isMuted)
            overlay.updateActiveWorkersCount(ctoManager?.runningCount ?? 0)
            overlay.show()
        } else {
            overlay.hide()
        }
        updateVoiceButtonAppearance()
    }

    private func syncVoiceVocabulary() {
        guard let engine = voiceEngine else { return }
        var terms: [String] = [state.folderName]
        terms.append(contentsOf: ctoProjects.map(\.name))
        if let targets = state.ctoTargets {
            for t in targets {
                terms.append(t.label)
                if let conn = t.connectionName { terms.append(conn) }
            }
        }
        if let workers = ctoManager?.workers {
            terms.append(contentsOf: workers.map(\.name))
        }
        if let conns = availableConnectionsProvider?() {
            terms.append(contentsOf: conns.map(\.name))
        }
        engine.dynamicVocabularyTerms = terms
    }

    private func makeVoiceOverlay() -> CTOVoiceOverlayController {
        let overlay = CTOVoiceOverlayController()
        overlay.onSendDraft = { [weak self] editedText in
            guard let self else { return }
            self.voiceEngine?.isSuspendingHotkeys = false
            self.ctoVoiceBar.updateTranscript("")
            self.submit(prompt: editedText)
        }
        overlay.onCancelDraft = { [weak self] in
            self?.voiceEngine?.isSuspendingHotkeys = false
            self?.ctoVoiceBar.updateTranscript("")
            self?.voiceOverlay?.hide()
        }
        overlay.onCancelRecording = { [weak self] in
            self?.voiceEngine?.cancelActiveDictation()
        }
        overlay.onDraftEditingChanged = { [weak self] editing in
            self?.voiceEngine?.isSuspendingHotkeys = editing
        }
        overlay.isOnStage = voiceEngine?.isOnStage ?? true
        overlay.onPendingDraftChanged = { [weak self] isPending in
            self?.voiceEngine?.hasDraftInReview = isPending
        }
        overlay.onCountdownChanged = { [weak self] isCounting in
            self?.voiceEngine?.isDraftAboutToBeSent = isCounting
        }
        overlay.onInterruptSpeech = { [weak self] in
            self?.voiceEngine?.interruptAssistantSpeech()
        }
        overlay.onFocusCTO = { [weak self] in
            self?.onFocusTabWindow?()
        }
        overlay.onHideOverlay = { [weak self] in
            guard let self else { return }
            if let engine = self.voiceEngine {
                var prefs = engine.preferences
                prefs.showFloatingOverlay = false
                engine.updatePreferences(prefs)
            }
            self.updateVoiceButtonAppearance()
        }
        return overlay
    }

    private func makeVoiceEngine() -> CTOVoiceEngine {
        let engine = CTOVoiceEngine()
        engine.tabVisibility = { [weak self] in
            guard let self, self.isActivelyViewed() else { return .hidden }
            let focused = self.window?.firstResponder as? NSView
            return focused?.isDescendant(of: self) == true ? .focused : .visible
        }
        engine.onStageChanged = { [weak self] in self?.voiceOverlay?.isOnStage = $0 }
        engine.onPreferencesAdopted = { [weak self] in self?.syncVoiceOverlayWithPreferences() }
        engine.onPhaseChanged = { [weak self, weak engine] phase in
            guard let self, let engine else { return }
            self.ctoVoiceBar.update(phase: phase, isMuted: engine.isMuted)
            self.ctoVoiceBar.updateIntent(engine.activeDictationIntent)
            self.ctoVoiceBar.isHidden = !CTOVoiceBarView.shouldBeVisible(for: phase)
            self.voiceOverlay?.updateDictationIntent(engine.activeDictationIntent)
            self.voiceOverlay?.update(phase: phase, isMuted: engine.isMuted)
            if !phase.isActive {
                self.voiceOverlay?.hide()
            } else {
                let alwaysShowForRecording = (phase == .userSpeaking || phase == .dictationLocked)
                let shouldShow: Bool
                switch phase {
                case .userSpeaking, .dictationLocked:
                    shouldShow = alwaysShowForRecording
                case .transcribing, .assistantSpeaking:
                    shouldShow = engine.preferences.showFloatingOverlay
                default:
                    shouldShow = false
                }
                if shouldShow {
                    let overlay = self.voiceOverlay ?? self.makeVoiceOverlay()
                    self.voiceOverlay = overlay
                    overlay.updateDictationIntent(engine.activeDictationIntent)
                    overlay.update(phase: phase, isMuted: engine.isMuted)
                    overlay.show()
                }
            }
            self.updateVoiceButtonAppearance()
        }
        engine.onDictationCancelled = { [weak self] in
            guard let self else { return }
            self.voiceEngine?.isSuspendingHotkeys = false
            self.ctoVoiceBar.updateTranscript("")
            self.voiceOverlay?.cancelCurrentDraft()
            self.voiceOverlay?.hide()
        }
        engine.onDictationIntentChanged = { [weak self] intent in
            self?.ctoVoiceBar.updateIntent(intent)
            self?.voiceOverlay?.updateDictationIntent(intent)
        }
        engine.onLiveTranscriptChanged = { [weak self] text in
            self?.ctoVoiceBar.updateTranscript(text)
            self?.voiceOverlay?.updateLiveTranscript(text)
        }
        engine.onAudioLevelChanged = { [weak self] level in
            self?.ctoVoiceBar.updateLevel(level)
            self?.voiceOverlay?.updateLevel(level)
        }
        engine.onSpeechLevelChanged = { [weak self] level in
            self?.ctoVoiceBar.updateSpeechLevel(level)
            self?.voiceOverlay?.updateSpeechLevel(level)
        }
        engine.onUtteranceReady = { [weak self] spokenText in
            guard let self else { return }
            self.submit(prompt: spokenText)
        }
        engine.onIntentDraftReadyForReview = { [weak self] draftText, mode, intent in
            guard let self else { return }
            if self.voiceEngine?.preferences.showFloatingOverlay != false {
                let overlay = self.voiceOverlay ?? self.makeVoiceOverlay()
                self.voiceOverlay = overlay
                overlay.presentEditableDraft(draftText, mode: mode, intent: intent)
                self.updateVoiceButtonAppearance()
            } else if mode == .manual {
                self.setInputTextProgrammatically(CTOVoiceEngine.formattedUtterance(draftText, intent: intent))
                self.focus()
            } else {
                self.submit(prompt: CTOVoiceEngine.formattedUtterance(draftText, intent: intent))
            }
        }
        engine.onDraftReadyForReview = { [weak self] draftText, mode in
            guard let self else { return }
            if self.voiceEngine?.preferences.showFloatingOverlay != false {
                let overlay = self.voiceOverlay ?? self.makeVoiceOverlay()
                self.voiceOverlay = overlay
                overlay.presentEditableDraft(draftText, mode: mode)
                self.updateVoiceButtonAppearance()
            } else if mode == .manual {
                self.setInputTextProgrammatically(draftText)
                self.focus()
            } else {
                self.submit(prompt: draftText)
            }
        }
        return engine
    }

    private func syncVoiceOverlayWithPreferences() {
        guard let engine = voiceEngine, isVoiceModeActive else { return }
        if engine.preferences.showFloatingOverlay {
            let overlay = voiceOverlay ?? makeVoiceOverlay()
            voiceOverlay = overlay
            overlay.update(phase: engine.phase, isMuted: engine.isMuted)
            overlay.updateActiveWorkersCount(ctoManager?.runningCount ?? 0)
            overlay.show()
        } else {
            voiceOverlay?.hide()
        }
        updateVoiceButtonAppearance()
    }

    func updateVoiceButtonAppearance(forceActiveForPreview: Bool = false) {
        let active = forceActiveForPreview || isVoiceModeActive
        let isMuted = voiceEngine?.isMuted ?? false
        let overlayActive = voiceEngine?.preferences.showFloatingOverlay ?? true

        voiceModeButton.contentTintColor = active ? WorkspaceTheme.accent : WorkspaceTheme.muted
        voiceModeButton.toolTip = active ? "Désactiver le mode vocal local" : "Activer le mode vocal local"
        voiceModeButton.wantsLayer = true
        if active {
            WorkspaceTheme.fill(voiceModeButton, color: WorkspaceTheme.accent.withAlphaComponent(0.16))
        } else {
            voiceModeButton.layer?.backgroundColor = NSColor.clear.cgColor
        }

        voiceMuteButton.isHidden = !active
        voiceOverlayButton.isHidden = !active
        voiceSettingsButton.isHidden = !active

        voiceMuteButton.symbolName = isMuted ? "mic.slash.fill" : "mic.fill"
        voiceMuteButton.contentTintColor = isMuted ? WorkspaceTheme.attention : WorkspaceTheme.muted
        voiceMuteButton.toolTip = isMuted ? "Reprendre le micro" : "Mettre le micro en pause"
        voiceOverlayButton.contentTintColor = overlayActive ? WorkspaceTheme.accent : WorkspaceTheme.muted
    }

    func presentVoiceSettings(relativeTo anchor: NSView) {
        activeVoiceSettingsPopover?.close()
        let engine = voiceEngine ?? makeVoiceEngine()
        voiceEngine = engine
        let controller = CTOVoiceSettingsController(preferences: engine.preferences, capabilities: engine.capabilities)
        controller.onPreferencesChanged = { [weak self, weak engine] updated in
            guard let self, let engine else { return }
            engine.updatePreferences(updated)
            self.syncVoiceOverlayWithPreferences()
        }
        controller.onKeyCaptureActiveChanged = { [weak engine] capturing in
            engine?.isSuspendingHotkeys = capturing
        }
        controller.onPreviewVoice = { [weak engine] in engine?.previewVoice() }
        controller.canPreviewVoice = isVoiceModeActive
        controller.onInstallRuntime = { [weak engine] onProgress, onComplete in
            engine?.installLocalRuntime(onProgress: onProgress, onComplete: onComplete)
        }
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = CTOVoiceSettingsController.preferredSize
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        activeVoiceSettingsPopover = popover
    }

    // MARK: - CTO Control API (used by MimpliControl)

    @discardableResult
    public func ctoSpawnWorker(_ options: CTOWorkerSpawnOptions) throws -> CTOWorkerRecord {
        guard let manager = ctoManager else {
            throw CTOWorkerError.workerNotFound(state.id)
        }
        let worker = try manager.spawnWorker(options)
        insertInlineWorkerCard(for: worker)
        return worker
    }

    @discardableResult
    public func ctoSendToWorker(
        id: UUID,
        prompt: String,
        agent: SessionAgent? = nil,
        model: String? = nil,
        effort: String? = nil
    ) throws -> CTOWorkerRecord {
        guard let manager = ctoManager else {
            throw CTOWorkerError.workerNotFound(id)
        }
        let launch = manager.worker(id: id).map {
            ctoWorkerResumeLaunch(for: $0, agent: agent, model: model, effort: effort)
        }
        let worker = try manager.sendToWorker(id: id, prompt: prompt, launch: launch)
        insertInlineWorkerCard(for: worker)
        return worker
    }

    public func ctoListWorkers() -> [CTOWorkerRecord] {
        ctoManager?.workers ?? []
    }

    public func ctoReadWorker(id: UUID) throws -> CTOWorkerRecord {
        guard let worker = ctoManager?.worker(id: id) else {
            throw CTOWorkerError.workerNotFound(id)
        }
        return worker
    }

    @discardableResult
    public func ctoStopWorker(id: UUID) throws -> CTOWorkerRecord {
        guard let manager = ctoManager else {
            throw CTOWorkerError.workerNotFound(id)
        }
        return try manager.stopWorker(id: id)
    }

    public func ctoRemoveWorker(id: UUID) throws {
        guard let manager = ctoManager else {
            throw CTOWorkerError.workerNotFound(id)
        }
        try manager.removeWorker(id: id)
        rebuildTranscript()
    }

    @discardableResult
    public func ctoCloseWorker(id: UUID) throws -> CTOWorkerRecord {
        guard let manager = ctoManager else {
            throw CTOWorkerError.workerNotFound(id)
        }
        return try manager.closeWorker(id: id)
    }

    /// Puts a closed, failed or stopped worker back to work in its own conversation.
    @discardableResult
    public func ctoRelaunchWorker(id: UUID, followUp: String = "") throws -> CTOWorkerRecord {
        guard let manager = ctoManager else {
            throw CTOWorkerError.workerNotFound(id)
        }
        let worker = try manager.relaunchWorker(id: id, followUp: followUp)
        insertInlineWorkerCard(for: worker)
        return worker
    }

    public func ctoRemoveClosedWorkers() {
        ctoManager?.removeClosedWorkers()
        rebuildTranscript()
    }

    /// Detaches from any in-flight remote run without cancelling work on the remote host.
    public var sshConnectionID: UUID? { connection?.id }

    public func detachForRemovedConnection() {
        voiceOverlay?.hide()
        voiceEngine?.stop()
        detachCurrentTurn()
    }

    /// Removes CTO targets and detaches/removes CTO workers pointing to a deleted SSH connection,
    /// leaving any running remote processes untouched.
    public func removeConnectionReferences(_ connectionID: UUID) {
        guard state.mode == .cto else { return }
        _ = updateCTOTargets { $0.removeCTOTargets { $0.connectionID == connectionID } }
        if let removed = ctoManager?.detachAndRemoveWorkers(forConnectionID: connectionID), removed > 0 {
            rebuildTranscript()
        }
    }

    /// Updates cached machine names on CTO targets after an SSH connection is renamed.
    public func renameConnectionReferences(_ connectionID: UUID, newName: String) {
        guard state.mode == .cto, var targets = state.ctoTargets else { return }
        var changed = false
        for index in targets.indices where targets[index].connectionID == connectionID {
            let suffix = targets[index].nameWithoutMachine
            if targets[index].connectionName != newName || targets[index].label != "\(newName):\(suffix)" {
                targets[index].connectionName = newName
                targets[index].label = "\(newName):\(suffix)"
                changed = true
            }
        }
        guard changed else { return }
        state.ctoTargets = targets
        ctoManager?.targets = targets
        onStateChanged?(state)
        syncHeader()
    }
}


extension ChatableView: DockFocusablePane {}
