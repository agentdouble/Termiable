import AppKit

private final class ChatPickerEntry: NSObject {
    enum Target {
        case auto
        case space(UUID)
        case project(UUID)
    }
    let target: Target
    init(_ target: Target) { self.target = target }
}

final class ChatController: NSViewController {
    var onSelectMachine: ((UUID?) -> Void)?
    var onCreateKanbanTickets: (([KanbanTicketDraft], KanbanMachineTarget, @escaping ([KanbanTicket]) -> Void) -> Void)?
    var onOpenKanban: ((UUID?, KanbanMachineTarget) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    var agentClient: ChatAgentRunning = AgyChatClient()
    private var store: ChatStore?

    private(set) var document = ChatDocument()
    private(set) var spaces: [ChatSpaceContext] = []
    private(set) var projects: [ChatProjectContext] = []
    private(set) var usesOpenSpaces = false
    private(set) var openTickets: [KanbanTicket] = []
    private(set) var colorResolver = KanbanProjectPaletteResolver()
    private(set) var connections: [SSHConnection] = []
    private(set) var machineTarget: KanbanMachineTarget = .local
    private(set) var isRunning = false

    let topBar = NSView()
    private let leftControls = NSStackView()
    private var leftControlsLeading: NSLayoutConstraint?
    private var headerInset: CGFloat = 0
    let machineSelector: NSPopUpButton = WorkspacePopUpButton()
    private let scopeBadge = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
    let openKanbanButton = WorkspaceButton(symbol: "rectangle.split.3x1", help: "Ouvrir le Kanban", title: "Kanban")
    let resetButton = WorkspaceButton(symbol: "arrow.counterclockwise", help: "Nouvelle discussion", title: "Nouveau")

    private let scrollView = NSScrollView()
    private let documentView = ChatFlippedDocumentView()
    private let transcriptStack = NSStackView()
    private let emptyStateView = NSStackView()
    private let emptyTitle = WorkspaceTheme.label("Chat", size: 18, color: WorkspaceTheme.text, weight: .medium)
    private let emptyChipsStack = NSStackView()

    private let composerOuter = NSView()
    private let composerFrame = NSView()
    private let inputScroll = NSScrollView()
    let inputView = ChatInputTextView()
    private var inputHeightConstraint: NSLayoutConstraint?
    let projectPicker: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let sendButton = WorkspaceButton(symbol: "arrow.up", help: "Envoyer (↩)", title: "", emphasized: true, symbolSize: 13)
    let inlineMenu = ChatInlinePickerMenuView()

    private enum ActiveInlineTrigger: Equatable {
        case slash(NSRange)
        case machine(NSRange)

        var range: NSRange {
            switch self {
            case .slash(let r), .machine(let r): return r
            }
        }
    }

    private var activeInlineTrigger: ActiveInlineTrigger?
    private var suppressedTriggerRange: NSRange?

    private var activeHandle: ChatAgentTurnHandle?
    private var activeAssistantMessageID: UUID?
    private weak var activeStreamRow: ChatMessageRowView?
    private var streamingBuffer = ""
    private var streamingActivity: String?
    private var streamRenderWork: DispatchWorkItem?
    private var lastSubmittedUserMessage: String?
    private var isPopulatingPopups = false
    private var appearanceObservation: NSKeyValueObservation?

    deinit {
        appearanceObservation?.invalidate()
        stopCurrentTurn()
    }

    var selectedProject: ChatProjectContext? {
        guard let id = document.selectedProjectID else { return nil }
        return projects.first { $0.id == id }
    }

    var selectedSpace: ChatSpaceContext? {
        guard document.selectedProjectID == nil, let id = document.selectedSpaceID else { return nil }
        return spaces.first { $0.id == id }
    }

    override func loadView() {
        let root = NSView()
        root.setAccessibilityRole(.group)
        root.setAccessibilityLabel("Chat")
        root.setAccessibilityIdentifier("chat.root")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        // Top bar (44pt, matching Kanban and SoftwareFactory)
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        let topDivider = NSView()
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topDivider)

        machineSelector.toolTip = "Machine cible (suit la machine connectée ou @machine)"
        machineSelector.setAccessibilityLabel("Machine cible")
        machineSelector.setAccessibilityIdentifier("chat.machineSelector")
        machineSelector.target = self
        machineSelector.action = #selector(changeMachineSelector)
        machineSelector.setContentHuggingPriority(.required, for: .horizontal)
        machineSelector.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        scopeBadge.lineBreakMode = .byTruncatingTail
        scopeBadge.setAccessibilityIdentifier("chat.scopeBadge")

        leftControls.orientation = .horizontal
        leftControls.alignment = .centerY
        leftControls.spacing = 10
        leftControls.detachesHiddenViews = true
        leftControls.translatesAutoresizingMaskIntoConstraints = false
        leftControls.addArrangedSubview(machineSelector)
        leftControls.addArrangedSubview(scopeBadge)
        topBar.addSubview(leftControls)

        openKanbanButton.setAccessibilityIdentifier("chat.openKanban")
        openKanbanButton.target = self
        openKanbanButton.action = #selector(openKanbanTapped)

        resetButton.setAccessibilityIdentifier("chat.reset")
        resetButton.target = self
        resetButton.action = #selector(resetTapped)

        let rightControls = NSStackView(views: [openKanbanButton, resetButton])
        rightControls.orientation = .horizontal
        rightControls.alignment = .centerY
        rightControls.spacing = 8
        rightControls.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(rightControls)

        // Transcript ScrollView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        transcriptStack.orientation = .vertical
        transcriptStack.alignment = .leading
        transcriptStack.spacing = 18
        transcriptStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(transcriptStack)

        // Empty state (clean centered title + clickable project chips)
        emptyTitle.font = WorkspaceTheme.display(18)
        emptyChipsStack.orientation = .horizontal
        emptyChipsStack.alignment = .centerY
        emptyChipsStack.spacing = 8
        emptyChipsStack.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.orientation = .vertical
        emptyStateView.alignment = .centerX
        emptyStateView.spacing = 14
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addArrangedSubview(emptyTitle)
        emptyStateView.addArrangedSubview(emptyChipsStack)
        root.addSubview(emptyStateView)

        // Composer area at bottom
        composerOuter.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(composerOuter, color: WorkspaceTheme.canvas)
        root.addSubview(composerOuter)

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

        inputView.frame = NSRect(x: 0, y: 0, width: 480, height: 36)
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
        inputView.textContainer?.containerSize = NSSize(width: 480, height: CGFloat.greatestFiniteMagnitude)
        inputView.textContainer?.widthTracksTextView = true
        inputView.isHorizontallyResizable = false
        inputView.isVerticallyResizable = true
        inputView.minSize = NSSize(width: 0, height: 34)
        inputView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        inputView.setAccessibilityLabel("Message pour l’agent")
        inputView.setAccessibilityIdentifier("chat.input")
        inputView.onSubmit = { [weak self] in self?.submitOrStopFromReturn() }
        inputView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            WorkspaceTheme.setBorder(self.composerFrame, color: focused ? WorkspaceTheme.accent : WorkspaceTheme.border)
            if !focused {
                self.hideInlineMenu()
            }
        }
        inputView.onTextChanged = { [weak self] in
            self?.suppressedTriggerRange = nil
            self?.updateComposerMetricsAndButtons()
            self?.refreshInlineMenu()
        }
        inputView.onSelectionChanged = { [weak self] in
            self?.refreshInlineMenu()
        }
        inputView.onSpecialKey = { [weak self] event in
            self?.handleInlineMenuKey(event) ?? false
        }

        inlineMenu.isHidden = true
        inlineMenu.onSelect = { [weak self] item in
            self?.applyInlineItem(item)
        }
        root.addSubview(inlineMenu)

        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.hasHorizontalScroller = false
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        inputScroll.documentView = inputView
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        composerFrame.addSubview(inputScroll)

        projectPicker.controlSize = .small
        projectPicker.font = WorkspaceTheme.ui(11.5, weight: .medium)
        projectPicker.toolTip = "Espace ou projet cible (/ dans le champ)"
        projectPicker.setAccessibilityLabel("Espace ou projet cible")
        projectPicker.setAccessibilityIdentifier("chat.projectPicker")
        projectPicker.target = self
        projectPicker.action = #selector(changeProjectPicker)
        projectPicker.setContentHuggingPriority(.required, for: .horizontal)
        projectPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectPicker.translatesAutoresizingMaskIntoConstraints = false

        sendButton.setAccessibilityIdentifier("chat.sendButton")
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        let composerBar = NSStackView()
        composerBar.orientation = .horizontal
        composerBar.alignment = .centerY
        composerBar.spacing = 8
        composerBar.translatesAutoresizingMaskIntoConstraints = false
        composerBar.addArrangedSubview(projectPicker)

        let barSpacer = NSView()
        barSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        composerBar.addArrangedSubview(barSpacer)
        composerBar.addArrangedSubview(sendButton)
        composerFrame.addSubview(composerBar)

        let leading = leftControls.leadingAnchor.constraint(
            equalTo: topBar.leadingAnchor,
            constant: max(14, headerInset > 0 ? headerInset + 10 : 14)
        )
        leftControlsLeading = leading

        let inputHeight = inputScroll.heightAnchor.constraint(equalToConstant: 36)
        inputHeightConstraint = inputHeight

        let transcriptMaxWidth = transcriptStack.widthAnchor.constraint(lessThanOrEqualToConstant: 820)
        let transcriptPreferredWidth = transcriptStack.widthAnchor.constraint(equalTo: documentView.widthAnchor, constant: -48)
        // Must stay strictly below `.windowSizeStayPut` (500) so `<= 820` never caps the NSWindow width in fullscreen.
        transcriptPreferredWidth.priority = .init(450)

        let composerMaxWidth = composerFrame.widthAnchor.constraint(lessThanOrEqualToConstant: 820)
        let composerPreferredWidth = composerFrame.widthAnchor.constraint(equalTo: composerOuter.widthAnchor, constant: -48)
        composerPreferredWidth.priority = .init(450)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),

            topDivider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            topDivider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            leading,
            leftControls.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            leftControls.trailingAnchor.constraint(lessThanOrEqualTo: rightControls.leadingAnchor, constant: -12),

            rightControls.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            rightControls.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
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
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor, constant: 24),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor, constant: -24),

            composerOuter.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            composerOuter.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            composerOuter.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            composerDivider.leadingAnchor.constraint(equalTo: composerOuter.leadingAnchor),
            composerDivider.trailingAnchor.constraint(equalTo: composerOuter.trailingAnchor),
            composerDivider.topAnchor.constraint(equalTo: composerOuter.topAnchor),
            composerDivider.heightAnchor.constraint(equalToConstant: 1),

            composerFrame.centerXAnchor.constraint(equalTo: composerOuter.centerXAnchor),
            composerFrame.leadingAnchor.constraint(greaterThanOrEqualTo: composerOuter.leadingAnchor, constant: 24),
            composerFrame.trailingAnchor.constraint(lessThanOrEqualTo: composerOuter.trailingAnchor, constant: -24),
            composerMaxWidth,
            composerPreferredWidth,
            composerFrame.topAnchor.constraint(equalTo: composerOuter.topAnchor, constant: 12),
            composerFrame.bottomAnchor.constraint(equalTo: composerOuter.bottomAnchor, constant: -14),

            inputScroll.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 8),
            inputScroll.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -8),
            inputScroll.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 6),
            inputHeight,

            composerBar.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 10),
            composerBar.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -10),
            composerBar.topAnchor.constraint(equalTo: inputScroll.bottomAnchor, constant: 4),
            composerBar.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -8),

            projectPicker.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            sendButton.widthAnchor.constraint(equalToConstant: 28),
            sendButton.heightAnchor.constraint(equalToConstant: 28),

            inlineMenu.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor),
            inlineMenu.bottomAnchor.constraint(equalTo: composerFrame.topAnchor, constant: -6),
            inlineMenu.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
            inlineMenu.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            inlineMenu.trailingAnchor.constraint(lessThanOrEqualTo: composerFrame.trailingAnchor),
        ])

        view = root

        appearanceObservation = NSApp?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            guard let self else { return }
            self.inputView.textColor = WorkspaceTheme.text
            self.inputView.typingAttributes = [
                .font: WorkspaceTheme.ui(13.5),
                .foregroundColor: WorkspaceTheme.text,
            ]
            self.inputView.needsDisplay = true
            self.rebuildProjectPicker()
            self.rebuildEmptyChips()
        }

        rebuildMachineMenu()
        rebuildProjectPicker()
        rebuildTranscript()
        updateComposerMetricsAndButtons()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        syncInputViewGeometry()
    }

    private func syncInputViewGeometry() {
        let contentSize = inputScroll.contentSize
        guard contentSize.width > 10 else { return }
        let targetMinHeight = max(34, contentSize.height)
        if abs(inputView.minSize.height - targetMinHeight) > 0.5 {
            inputView.minSize = NSSize(width: 0, height: targetMinHeight)
        }
        if abs(inputView.frame.width - contentSize.width) > 0.5 || inputView.frame.height < targetMinHeight {
            inputView.setFrameSize(NSSize(width: contentSize.width, height: max(inputView.frame.height, targetMinHeight)))
        }
        if let container = inputView.textContainer {
            let insetWidth = inputView.textContainerInset.width * 2
            let expectedContainerWidth = max(20, contentSize.width - insetWidth)
            if abs(container.containerSize.width - expectedContainerWidth) > 0.5 {
                container.containerSize = NSSize(width: expectedContainerWidth, height: CGFloat.greatestFiniteMagnitude)
            }
        }
    }

    func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        leftControlsLeading?.constant = max(14, headerInset > 0 ? headerInset + 10 : 14)
    }

    func load(store: ChatStore) {
        self.store = store
        if let loaded = try? store.load() {
            document = loaded
        } else {
            document = ChatDocument()
        }
        if isViewLoaded {
            rebuildProjectPicker()
            rebuildTranscript()
            updateComposerMetricsAndButtons()
            scrollToBottom()
        }
    }

    func updateMachines(_ connections: [SSHConnection], selected: KanbanMachineTarget) {
        self.connections = connections
        self.machineTarget = selected
        guard isViewLoaded else { return }
        rebuildMachineMenu()
    }

    func updateContext(
        scope: ChatProjectResolver.ResolvedScope,
        tickets: [KanbanTicket],
        projectColors: [String: KanbanProjectColor]
    ) {
        self.spaces = scope.spaces
        self.projects = scope.projects
        self.usesOpenSpaces = scope.usesOpenSpaces
        self.openTickets = tickets
        self.colorResolver = KanbanProjectPaletteResolver(
            projects: scope.projects.map(\.kanbanOption),
            tickets: tickets,
            overrides: projectColors
        )
        var changed = false
        if let selectedID = document.selectedProjectID,
           !projects.contains(where: { $0.id == selectedID }) {
            document.selectedProjectID = nil
            changed = true
        }
        if let selectedSpaceID = document.selectedSpaceID,
           !spaces.contains(where: { $0.id == selectedSpaceID }) {
            document.selectedSpaceID = nil
            changed = true
        }
        if changed { persistDocument() }

        guard isViewLoaded else { return }
        updateScopeBadge()
        rebuildProjectPicker()
        rebuildEmptyChips()
        if !inlineMenu.isHidden {
            refreshInlineMenu()
        }
    }

    func updateContext(
        projects: [ChatProjectContext],
        tickets: [KanbanTicket],
        projectColors: [String: KanbanProjectColor]
    ) {
        updateContext(
            scope: ChatProjectResolver.ResolvedScope(spaces: [], projects: projects, usesOpenSpaces: false),
            tickets: tickets,
            projectColors: projectColors
        )
    }

    func selectProject(id: UUID?) {
        let validID = id.flatMap { target in projects.contains(where: { $0.id == target }) ? target : nil }
        document.selectedProjectID = validID
        if validID != nil {
            document.selectedSpaceID = nil
        }
        persistDocument()
        if isViewLoaded {
            rebuildProjectPicker()
        }
    }

    func selectSpace(id: UUID?) {
        let validID = id.flatMap { target in spaces.contains(where: { $0.id == target }) ? target : nil }
        document.selectedSpaceID = validID
        document.selectedProjectID = nil
        persistDocument()
        if isViewLoaded {
            rebuildProjectPicker()
        }
    }

    func selectAuto() {
        document.selectedProjectID = nil
        document.selectedSpaceID = nil
        persistDocument()
        if isViewLoaded {
            rebuildProjectPicker()
        }
    }

    func focusInput() {
        guard isViewLoaded else { return }
        view.window?.makeFirstResponder(inputView)
    }

    func sendMessage(_ rawText: String? = nil) {
        hideInlineMenu()
        let initialText = (rawText ?? inputView.string).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !initialText.isEmpty, !isRunning else { return }

        // 1. Extract an inline `@machine` tag (e.g. `@radis ...`) and switch target before resolving `/` projects.
        let machineTag = ChatAtMachineMatcher.extractMachineTag(from: initialText, connections: connections)
        if machineTag.matched, let target = machineTag.target {
            if target != machineTarget {
                onSelectMachine?(target.connectionID)
            }
        }
        let afterMachine = machineTag.remainingText
        guard !afterMachine.isEmpty else {
            if rawText == nil {
                inputView.string = ""
                updateComposerMetricsAndButtons()
            }
            return
        }

        // 2. Extract an optional leading `/<space-or-project> <message>` prefix on the active machine.
        let prefix = ChatSlashProjectMatcher.extractLeadingProjectPrefix(
            from: afterMachine,
            spaces: spaces,
            projects: projects
        )
        if prefix.matched {
            if let project = prefix.project {
                selectProject(id: project.id)
            } else if let space = prefix.space {
                selectSpace(id: space.id)
            } else {
                selectAuto()
            }
        }
        let text = prefix.remainingText
        guard !text.isEmpty else { return }

        if rawText == nil {
            inputView.string = ""
            updateComposerMetricsAndButtons()
        }

        lastSubmittedUserMessage = text
        let turnTarget = machineTarget
        let chosenProject = selectedProject
        let chosenSpace = selectedSpace
        let turnProjects: [ChatProjectContext]
        if let chosenSpace {
            let scoped = projects.filter { $0.spaceID == chosenSpace.id }
            turnProjects = scoped.isEmpty ? projects : scoped
        } else {
            turnProjects = projects
        }

        let userMessage = ChatMessage(
            role: .user,
            text: text,
            targetMachineName: turnTarget.isRemote ? turnTarget.displayName : nil,
            selectedSpaceName: chosenProject == nil ? chosenSpace?.name : nil,
            selectedProjectID: chosenProject?.id,
            selectedProjectName: chosenProject?.name,
            selectedProjectPath: chosenProject?.path
        )
        let assistantMessage = ChatMessage(role: .assistant, text: "")
        let isFirstTurn = document.conversationID == nil

        document.messages.append(userMessage)
        document.messages.append(assistantMessage)
        persistDocument()

        isRunning = true
        activeAssistantMessageID = assistantMessage.id
        streamingBuffer = ""
        streamingActivity = "Réflexion…"
        updateComposerMetricsAndButtons()

        if isViewLoaded {
            appendRow(for: userMessage, isStreaming: false)
            let streamRow = appendRow(for: assistantMessage, isStreaming: true, activity: streamingActivity)
            activeStreamRow = streamRow
            emptyStateView.isHidden = true
            scrollToBottom()
        }

        let prompt = ChatPromptBuilder.buildPrompt(
            userMessage: text,
            isFirstTurn: isFirstTurn,
            machineLabel: turnTarget.displayName,
            spaces: spaces,
            projects: projects,
            selectedSpace: chosenSpace,
            selectedProject: chosenProject,
            openTickets: openTickets
        )

        let workingDirectory: URL
        if let local = chosenProject?.localPath {
            workingDirectory = URL(fileURLWithPath: local, isDirectory: true)
        } else if let firstLocal = turnProjects.compactMap(\.localPath).first {
            workingDirectory = URL(fileURLWithPath: firstLocal, isDirectory: true)
        } else {
            workingDirectory = FileManager.default.homeDirectoryForCurrentUser
        }

        let additionalDirs = turnProjects.compactMap(\.localPath)
        let request = AgyChatTurnRequest(
            prompt: prompt,
            conversationID: document.conversationID,
            workingDirectory: workingDirectory,
            additionalDirectories: additionalDirs
        )

        let assistantID = assistantMessage.id
        activeHandle = agentClient.runTurn(
            request,
            onUpdate: { [weak self] update in
                DispatchQueue.main.async { [weak self] in
                    self?.handleStreamUpdate(update, for: assistantID)
                }
            },
            onComplete: { [weak self] outcome in
                DispatchQueue.main.async { [weak self] in
                    self?.handleTurnCompletion(
                        outcome,
                        for: assistantID,
                        selectedProject: chosenProject,
                        availableProjects: turnProjects,
                        target: turnTarget
                    )
                }
            }
        )
    }

    func stopCurrentTurn() {
        streamRenderWork?.cancel()
        streamRenderWork = nil
        let handle = activeHandle
        activeHandle = nil
        handle?.cancel()
        let stoppedID = activeAssistantMessageID
        activeAssistantMessageID = nil
        activeStreamRow = nil
        let wasRunning = isRunning
        isRunning = false
        if wasRunning, let stoppedID,
           let index = document.messages.firstIndex(where: { $0.id == stoppedID }) {
            let partial = Self.streamingPreview(from: streamingBuffer).visibleMarkdown
            if partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                document.messages.remove(at: index)
            } else {
                document.messages[index].text = partial
            }
            persistDocument()
        }
        streamingBuffer = ""
        streamingActivity = nil
        if wasRunning, isViewLoaded {
            rebuildTranscript()
            updateComposerMetricsAndButtons()
        }
    }

    func resetConversation() {
        stopCurrentTurn()
        activeAssistantMessageID = nil
        activeStreamRow = nil
        streamingBuffer = ""
        streamingActivity = nil
        lastSubmittedUserMessage = nil
        document.conversationID = nil
        document.messages = []
        persistDocument()
        if isViewLoaded {
            rebuildTranscript()
            updateComposerMetricsAndButtons()
            focusInput()
        }
    }

    // MARK: - Streaming & Completion

    private func handleStreamUpdate(_ update: AgyChatStreamUpdate, for assistantID: UUID) {
        guard activeAssistantMessageID == assistantID else { return }
        switch update {
        case .conversationID(let cid):
            if document.conversationID != cid {
                document.conversationID = cid
                persistDocument()
            }
        case .textDelta(let delta):
            streamingBuffer.append(delta)
            scheduleStreamRender()
        case .activity(let label):
            streamingActivity = label
            scheduleStreamRender()
        }
    }

    private func scheduleStreamRender() {
        guard streamRenderWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.streamRenderWork = nil
            self.renderStreamingPreview()
        }
        streamRenderWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045, execute: work)
    }

    private func renderStreamingPreview() {
        guard let row = activeStreamRow else { return }
        let preview = Self.streamingPreview(from: streamingBuffer)
        let activity = preview.isCreatingTickets ? "Création des tickets Kanban…" : streamingActivity
        row.updateStreaming(markdown: preview.visibleMarkdown, activity: activity)
        if isNearBottom() {
            scrollToBottom()
        }
    }

    static func streamingPreview(from raw: String) -> (visibleMarkdown: String, isCreatingTickets: Bool) {
        let markers = [
            "```kanban-todo", "```kanban_todo", "```kanban-todos", "```kanban-ticket", "```kanban-tickets", "```kanban",
            "~~~kanban-todo", "~~~kanban_todo", "~~~kanban-todos", "~~~kanban-ticket", "~~~kanban-tickets", "~~~kanban",
        ]
        var earliest: String.Index?
        for marker in markers {
            if let range = raw.range(of: marker, options: .caseInsensitive) {
                if earliest == nil || range.lowerBound < earliest! {
                    earliest = range.lowerBound
                }
            }
        }
        guard let cut = earliest else {
            return (raw, false)
        }
        let prefix = String(raw[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (prefix, true)
    }

    private func handleTurnCompletion(
        _ outcome: AgyChatTurnOutcome,
        for assistantID: UUID,
        selectedProject: ChatProjectContext?,
        availableProjects: [ChatProjectContext],
        target: KanbanMachineTarget
    ) {
        guard activeAssistantMessageID == assistantID else { return }
        streamRenderWork?.cancel()
        streamRenderWork = nil
        activeHandle = nil
        activeAssistantMessageID = nil
        activeStreamRow = nil
        isRunning = false

        guard let index = document.messages.firstIndex(where: { $0.id == assistantID }) else {
            updateComposerMetricsAndButtons()
            return
        }

        switch outcome {
        case .success(let result):
            if let cid = result.conversationID {
                document.conversationID = cid
            }
            let parsed = ChatKanbanActionParser.parse(result.responseText)
            document.messages[index].text = parsed.displayMarkdown
            document.messages[index].error = nil
            persistDocument()

            if !parsed.actions.isEmpty, let createTickets = onCreateKanbanTickets {
                let drafts = parsed.actions.map { action in
                    action.makeDraft(selectedProject: selectedProject, availableProjects: availableProjects)
                }
                createTickets(drafts, target) { [weak self] created in
                    guard let self else { return }
                    if let idx = self.document.messages.firstIndex(where: { $0.id == assistantID }) {
                        self.document.messages[idx].createdTickets = created.map {
                            ChatCreatedTicketRef(ticket: $0, target: target)
                        }
                        self.persistDocument()
                    }
                    if self.isViewLoaded {
                        self.rebuildTranscript()
                        self.scrollToBottom()
                    }
                }
            }

            if isViewLoaded {
                rebuildTranscript()
                updateComposerMetricsAndButtons()
                scrollToBottom()
            }

        case .failure(let errorMessage):
            let partial = Self.streamingPreview(from: streamingBuffer).visibleMarkdown
            document.messages[index].text = partial
            document.messages[index].error = errorMessage
            persistDocument()
            if isViewLoaded {
                rebuildTranscript()
                updateComposerMetricsAndButtons()
                scrollToBottom()
            }

        case .cancelled:
            let partial = Self.streamingPreview(from: streamingBuffer).visibleMarkdown
            if partial.isEmpty {
                document.messages.remove(at: index)
            } else {
                document.messages[index].text = partial
            }
            persistDocument()
            if isViewLoaded {
                rebuildTranscript()
                updateComposerMetricsAndButtons()
            }
        }

        streamingBuffer = ""
        streamingActivity = nil
    }

    // MARK: - UI Building

    private func rebuildMachineMenu() {
        isPopulatingPopups = true
        defer { isPopulatingPopups = false }

        machineSelector.removeAllItems()
        machineSelector.isHidden = connections.isEmpty

        machineSelector.addItem(withTitle: "Ce Mac")
        machineSelector.lastItem?.representedObject = nil
        machineSelector.lastItem?.image = WorkspaceTheme.symbol("desktopcomputer", size: 12, color: WorkspaceTheme.muted)

        for connection in connections {
            machineSelector.addItem(withTitle: "@\(connection.name)")
            machineSelector.lastItem?.representedObject = connection.id
            machineSelector.lastItem?.image = WorkspaceTheme.symbol("network", size: 12, color: WorkspaceTheme.muted)
        }

        if let targetID = machineTarget.connectionID,
           let idx = connections.firstIndex(where: { $0.id == targetID }) {
            machineSelector.selectItem(at: idx + 1)
        } else {
            machineSelector.selectItem(at: 0)
        }
    }

    private func updateScopeBadge() {
        if usesOpenSpaces && spaces.isEmpty {
            scopeBadge.stringValue = "Aucun espace ouvert au chat"
            scopeBadge.toolTip = "Clique sur « … » à côté d’un espace dans la barre latérale puis « Ouvrir au chat »."
            scopeBadge.isHidden = false
            return
        }
        guard !projects.isEmpty || !spaces.isEmpty else {
            scopeBadge.stringValue = ""
            scopeBadge.isHidden = true
            return
        }
        let countLabel = projects.count == 1 ? "1 projet" : "\(projects.count) projets"
        if spaces.count == 1 {
            scopeBadge.stringValue = "\(spaces[0].name) · \(countLabel)"
        } else if spaces.count > 1 {
            scopeBadge.stringValue = "\(spaces.count) espaces · \(countLabel)"
        } else {
            scopeBadge.stringValue = countLabel
        }
        var lines: [String] = []
        if !spaces.isEmpty {
            lines.append("Espaces ouverts : " + spaces.map(\.name).joined(separator: ", "))
        }
        lines.append(contentsOf: projects.map { "\($0.name) (\($0.path))" })
        scopeBadge.toolTip = lines.joined(separator: "\n")
        scopeBadge.isHidden = false
    }

    private func rebuildProjectPicker() {
        isPopulatingPopups = true
        defer { isPopulatingPopups = false }

        projectPicker.removeAllItems()
        let autoTitle: String
        if spaces.count == 1 {
            autoTitle = "Auto · \(spaces[0].name)"
        } else if spaces.count > 1 {
            autoTitle = "Auto · \(spaces.count) espaces"
        } else {
            autoTitle = "Auto"
        }
        projectPicker.addItem(withTitle: autoTitle)
        projectPicker.lastItem?.representedObject = ChatPickerEntry(.auto)
        projectPicker.lastItem?.image = WorkspaceTheme.symbol("sparkles", size: 11, color: WorkspaceTheme.muted)

        if !spaces.isEmpty {
            projectPicker.menu?.addItem(.separator())
            for space in spaces {
                projectPicker.addItem(withTitle: space.name)
                projectPicker.lastItem?.representedObject = ChatPickerEntry(.space(space.id))
                projectPicker.lastItem?.image = WorkspaceTheme.symbol("square.stack", size: 11, color: WorkspaceTheme.muted)
            }
        }

        if !projects.isEmpty {
            projectPicker.menu?.addItem(.separator())
            for project in projects {
                projectPicker.addItem(withTitle: project.name)
                projectPicker.lastItem?.representedObject = ChatPickerEntry(.project(project.id))
                projectPicker.lastItem?.image = colorResolver.color(for: project.kanbanOption).swatchImage(size: 8)
            }
        }

        if let selectedID = document.selectedProjectID,
           let item = projectPicker.itemArray.first(where: {
               if case .project(let id) = ($0.representedObject as? ChatPickerEntry)?.target { return id == selectedID }
               return false
           }) {
            projectPicker.select(item)
        } else if let selectedSpaceID = document.selectedSpaceID,
                  let item = projectPicker.itemArray.first(where: {
                      if case .space(let id) = ($0.representedObject as? ChatPickerEntry)?.target { return id == selectedSpaceID }
                      return false
                  }) {
            projectPicker.select(item)
        } else {
            projectPicker.selectItem(at: 0)
        }
    }

    private func rebuildEmptyChips() {
        for view in emptyChipsStack.arrangedSubviews {
            emptyChipsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for project in projects.prefix(6) {
            let color = colorResolver.color(for: project.kanbanOption)
            let chip = ChatProjectChipButton(project: project, color: color)
            chip.target = self
            chip.action = #selector(projectChipTapped(_:))
            emptyChipsStack.addArrangedSubview(chip)
        }
        emptyChipsStack.isHidden = emptyChipsStack.arrangedSubviews.isEmpty
    }

    private func rebuildTranscript() {
        for subview in transcriptStack.arrangedSubviews {
            transcriptStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        activeStreamRow = nil

        emptyStateView.isHidden = !document.messages.isEmpty
        resetButton.isEnabled = !document.messages.isEmpty || document.conversationID != nil

        for (offset, message) in document.messages.enumerated() {
            let isLast = offset == document.messages.count - 1
            let streaming = isRunning && message.id == activeAssistantMessageID
            let row = appendRow(
                for: message,
                isStreaming: streaming,
                activity: streaming ? streamingActivity : nil,
                canRetry: isLast && message.role == .assistant && message.error != nil && !isRunning
            )
            if streaming {
                activeStreamRow = row
                let preview = Self.streamingPreview(from: streamingBuffer)
                let activity = preview.isCreatingTickets ? "Création des tickets Kanban…" : streamingActivity
                row.updateStreaming(markdown: preview.visibleMarkdown, activity: activity)
            }
        }
    }

    @discardableResult
    private func appendRow(
        for message: ChatMessage,
        isStreaming: Bool,
        activity: String? = nil,
        canRetry: Bool = false
    ) -> ChatMessageRowView {
        let projectColor: KanbanProjectColor?
        if let path = message.selectedProjectPath, !path.isEmpty {
            projectColor = colorResolver.color(forKey: KanbanProjectPaletteResolver.projectKey(forPath: path))
        } else if let name = message.selectedProjectName, !name.isEmpty {
            projectColor = colorResolver.color(forKey: "name:\(name.lowercased())")
        } else {
            projectColor = nil
        }

        let row = ChatMessageRowView(
            message: message,
            projectColor: projectColor,
            colorResolver: colorResolver,
            isStreaming: isStreaming,
            activity: activity,
            canRetry: canRetry
        )
        row.onOpenTicket = { [weak self] ticketID in
            guard let self else { return }
            let ticketTarget: KanbanMachineTarget
            if let ref = message.createdTickets.first(where: { $0.id == ticketID }) {
                if let connID = ref.targetConnectionID,
                   let conn = self.connections.first(where: { $0.id == connID }) {
                    ticketTarget = .remote(conn)
                } else if ref.targetIsLocal == true {
                    ticketTarget = .local
                } else {
                    ticketTarget = self.machineTarget
                }
            } else {
                ticketTarget = self.machineTarget
            }
            self.onOpenKanban?(ticketID, ticketTarget)
        }
        row.onOpenURL = { [weak self] url in
            self?.onOpenURL?(url)
        }
        row.onRetry = { [weak self] in
            self?.retryLastTurn()
        }
        transcriptStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: transcriptStack.widthAnchor).isActive = true
        return row
    }

    private func retryLastTurn() {
        guard !isRunning else { return }
        guard let lastAssistant = document.messages.last, lastAssistant.role == .assistant, lastAssistant.error != nil else {
            return
        }
        let userText: String?
        if document.messages.count >= 2, document.messages[document.messages.count - 2].role == .user {
            userText = document.messages[document.messages.count - 2].text
            document.messages.removeLast(2)
        } else {
            userText = lastSubmittedUserMessage
            document.messages.removeLast()
        }
        persistDocument()
        rebuildTranscript()
        if let userText, !userText.isEmpty {
            sendMessage(userText)
        }
    }

    private func updateComposerMetricsAndButtons() {
        guard isViewLoaded else { return }
        if isRunning {
            sendButton.symbolName = "stop.fill"
            sendButton.toolTip = "Arrêter la réponse"
            sendButton.setAccessibilityLabel("Arrêter")
            sendButton.isEnabled = true
        } else {
            sendButton.symbolName = "arrow.up"
            sendButton.toolTip = "Envoyer (↩)"
            sendButton.setAccessibilityLabel("Envoyer")
            let hasText = !inputView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            sendButton.isEnabled = hasText
        }
        resetButton.isEnabled = !document.messages.isEmpty || document.conversationID != nil || isRunning

        syncInputViewGeometry()
        if let layoutManager = inputView.layoutManager, let textContainer = inputView.textContainer {
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer).height + inputView.textContainerInset.height * 2
            let clamped = min(132, max(36, ceil(used) + 4))
            if abs((inputHeightConstraint?.constant ?? 36) - clamped) > 1 {
                inputHeightConstraint?.constant = clamped
            }
        }
    }

    private func isNearBottom() -> Bool {
        let clip = scrollView.contentView
        let docHeight = documentView.bounds.height
        let visibleBottom = clip.bounds.origin.y + clip.bounds.height
        return (docHeight - visibleBottom) < 80
    }

    private func scrollToBottom() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isViewLoaded else { return }
            self.documentView.layoutSubtreeIfNeeded()
            let maxY = max(0, self.documentView.bounds.height - self.scrollView.contentView.bounds.height)
            self.scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
        }
    }

    private func persistDocument() {
        try? store?.save(document)
    }

    // MARK: - Inline `/` (Spaces & Projects) and `@` (Machines) Picker

    func refreshInlineMenu() {
        guard isViewLoaded, !isRunning else {
            hideInlineMenu()
            return
        }
        let text = inputView.string
        let cursor = inputView.selectedRange().location

        if let atToken = ChatAtMachineMatcher.activeToken(in: text, cursorUTF16: cursor) {
            if suppressedTriggerRange == atToken.range {
                inlineMenu.isHidden = true
                return
            }
            let machineOptions = ChatAtMachineMatcher.options(for: atToken.query, connections: connections)
            guard !machineOptions.isEmpty else {
                hideInlineMenu()
                return
            }
            activeInlineTrigger = .machine(atToken.range)
            inlineMenu.updateMachines(
                options: machineOptions,
                connections: connections,
                currentConnectionID: machineTarget.connectionID
            )
            inlineMenu.isHidden = false
            return
        }

        if let slashToken = ChatSlashProjectMatcher.activeToken(in: text, cursorUTF16: cursor) {
            if suppressedTriggerRange == slashToken.range {
                inlineMenu.isHidden = true
                return
            }
            let slashOptions = ChatSlashProjectMatcher.options(
                for: slashToken.query,
                spaces: spaces,
                projects: projects,
                usesOpenSpaces: usesOpenSpaces
            )
            guard !slashOptions.isEmpty else {
                hideInlineMenu()
                return
            }
            activeInlineTrigger = .slash(slashToken.range)
            inlineMenu.updateSlash(
                options: slashOptions,
                currentSpaceID: document.selectedSpaceID,
                currentProjectID: document.selectedProjectID,
                colorResolver: colorResolver
            )
            inlineMenu.isHidden = false
            return
        }

        activeInlineTrigger = nil
        suppressedTriggerRange = nil
        inlineMenu.isHidden = true
    }

    private func hideInlineMenu() {
        activeInlineTrigger = nil
        if isViewLoaded {
            inlineMenu.isHidden = true
        }
    }

    private func handleInlineMenuKey(_ event: NSEvent) -> Bool {
        guard !inlineMenu.isHidden else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 125: // Down arrow
            inlineMenu.moveSelection(by: 1)
            return true
        case 126: // Up arrow
            inlineMenu.moveSelection(by: -1)
            return true
        case 48, 36, 76: // Tab, Return, Keypad Enter
            guard !flags.contains(.shift) else { return false }
            if let item = inlineMenu.highlightedItem {
                applyInlineItem(item)
                return true
            }
            return false
        case 53: // Escape
            suppressedTriggerRange = activeInlineTrigger?.range
            hideInlineMenu()
            return true
        default:
            return false
        }
    }

    func applyInlineItem(_ item: ChatInlinePickerItem) {
        let tokenRange = activeInlineTrigger?.range
        switch item {
        case .slash(let option):
            switch option.kind {
            case .auto: selectAuto()
            case .space(let space): selectSpace(id: space.id)
            case .project(let project): selectProject(id: project.id)
            }
        case .machine(let option):
            onSelectMachine?(option.connectionID)
        }

        if let tokenRange {
            let ns = inputView.string as NSString
            if NSMaxRange(tokenRange) <= ns.length {
                var removeRange = tokenRange
                let hasLeadingSpace: Bool = {
                    guard removeRange.location > 0,
                          let scalar = UnicodeScalar(ns.character(at: removeRange.location - 1)) else { return false }
                    return CharacterSet.whitespaces.contains(scalar)
                }()
                let hasTrailingSpace: Bool = {
                    let end = NSMaxRange(removeRange)
                    guard end < ns.length,
                          let scalar = UnicodeScalar(ns.character(at: end)) else { return false }
                    return CharacterSet.whitespaces.contains(scalar)
                }()
                if (hasLeadingSpace && hasTrailingSpace) || (removeRange.location == 0 && hasTrailingSpace) {
                    removeRange.length += 1
                }
                let updated = ns.replacingCharacters(in: removeRange, with: "")
                inputView.string = updated
                let nextCursor = min(removeRange.location, (updated as NSString).length)
                inputView.setSelectedRange(NSRange(location: nextCursor, length: 0))
            }
        }
        hideInlineMenu()
        updateComposerMetricsAndButtons()
        focusInput()
    }

    // MARK: - Actions

    private func submitOrStopFromReturn() {
        guard !isRunning else { return }
        sendMessage()
    }

    @objc private func sendOrStopTapped() {
        if isRunning {
            stopCurrentTurn()
        } else {
            sendMessage()
        }
    }

    @objc private func changeMachineSelector() {
        guard !isPopulatingPopups else { return }
        let connectionID = machineSelector.selectedItem?.representedObject as? UUID
        onSelectMachine?(connectionID)
    }

    @objc private func changeProjectPicker() {
        guard !isPopulatingPopups else { return }
        guard let entry = projectPicker.selectedItem?.representedObject as? ChatPickerEntry else {
            selectAuto()
            return
        }
        switch entry.target {
        case .auto: selectAuto()
        case .space(let id): selectSpace(id: id)
        case .project(let id): selectProject(id: id)
        }
    }

    @objc private func projectChipTapped(_ sender: ChatProjectChipButton) {
        selectProject(id: sender.projectID)
        focusInput()
    }

    @objc private func openKanbanTapped() {
        onOpenKanban?(nil, machineTarget)
    }

    @objc private func resetTapped() {
        resetConversation()
    }
}
