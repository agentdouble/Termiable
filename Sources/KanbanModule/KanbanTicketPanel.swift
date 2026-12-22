import AppUI
import RemoteSSH
import AppKit

public struct KanbanTicketDraft: Equatable {
    public var request: String
    public var status: KanbanStatus
    public var projectID: UUID?
    public var projectName: String?
    public var projectPath: String?
    public var progress: String?
    public var prURL: String?
    public var branch: String?
    public var jobID: String?
    public var paused: Bool = false
    public var needsAttention: Bool
    public var error: String?
    public var reviewFeedback: String? = nil
    public var addedReply: KanbanReply? = nil
    /// Fields the user changed on an existing task, so concurrent SoftwareFactory updates to the
    /// others are preserved. `nil` applies all fields.
    public var changedFields: Set<String>? = nil
}

public enum KanbanPanelTab: Int, Equatable {
    case task = 0
    case activity = 1
}

/// The open task, next to the board. It follows the task while SoftwareFactory works on it and
/// applies each action at once; only the text, project and links wait for « Enregistrer ».
public final class KanbanTicketPanel: NSView {
    static let width: CGFloat = 360
    static let activityWidth: CGFloat = 720

    public private(set) var ticket: KanbanTicket
    public private(set) var selectedTab: KanbanPanelTab = .task
    public private(set) var isEditing = false

    var onSubmit: ((KanbanTicketDraft) -> Void)?
    var onMove: ((KanbanStatus) -> Void)?
    var onSetPaused: ((Bool) -> Void)?
    var onResume: (() -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onClose: (() -> Void)?
    var onLayoutChange: (() -> Void)?

    public let editButton = WorkspaceButton(symbol: "pencil", help: "Modifier la tâche (⌘E)")
    public let closeButton = WorkspaceButton(symbol: "xmark", help: "Fermer la tâche (Échap)", symbolSize: 11)
    public let tabPicker = SegmentedPill([("Tâche", nil), ("Activité", nil)], label: "Contenu")
    public let titleLabel = NSTextField(wrappingLabelWithString: "")
    public let descriptionView = ChatMarkdownView(fontSize: 13)
    public let statusPopup: NSPopUpButton = WorkspacePopUpButton()
    public let pauseButton = WorkspaceButton("Mettre en pause")
    public let progressLabel = NSTextField(wrappingLabelWithString: "")
    public private(set) var messages: [KanbanMessage] = []
    public private(set) var activityView: KanbanAgentActivityView?

    private let requestBox = KanbanTextBox(placeholder: "Décrire la tâche", identifier: "kanban.panel.request")
    public let project = KanbanProjectMenu(identifier: "kanban.panel.project")
    public let prURLField = NSTextField()
    public let branchField = NSTextField()
    public let cancelEditButton = WorkspaceButton("Annuler")
    public let saveButton = WorkspaceButton("Enregistrer", emphasized: true)

    private let replyBox = KanbanTextBox(placeholder: "Répondre", identifier: "kanban.panel.reply")
    public let sendButton = WorkspaceButton("Envoyer", emphasized: true)
    public var requestView: KanbanRequestTextView { requestBox.textView }
    public var replyView: KanbanRequestTextView { replyBox.textView }

    private let swatch = NSImageView()
    private let projectLabel = WorkspaceTheme.label("", size: 13, color: WorkspaceTheme.muted)
    private let linkStack = NSStackView()
    private let messageStack = NSStackView()
    private let contentArea = NSView()
    private let taskScroll = NSScrollView()
    private let editor = NSStackView()
    private let replyArea = NSView()
    private var linkURLs: [URL] = []
    private var projects: [KanbanProjectOption] = []
    private var colors = KanbanProjectPaletteResolver()
    private var resolvedProjectID: UUID?
    /// The task as it was when editing began.
    private var editBaseline: KanbanTicket?
    private var editBaselineProjectIndex = 0
    private let sfHomeURL: URL?
    private let machineTarget: KanbanMachineTarget
    private let remoteBridge: RemoteKanbanBridge

    public init(
        ticket: KanbanTicket,
        projects: [KanbanProjectOption] = [],
        colors: KanbanProjectPaletteResolver = KanbanProjectPaletteResolver(),
        resolvedProjectID: UUID? = nil,
        replyDraft: String = "",
        sfHomeURL: URL? = nil,
        machineTarget: KanbanMachineTarget = .local,
        remoteBridge: RemoteKanbanBridge = .shared
    ) {
        self.ticket = ticket
        self.sfHomeURL = sfHomeURL
        self.machineTarget = machineTarget
        self.remoteBridge = remoteBridge
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Tâche")
        setAccessibilityIdentifier("kanban.panel")
        buildLayout()
        replyView.string = replyDraft
        update(ticket: ticket, projects: projects, colors: colors, resolvedProjectID: resolvedProjectID)
        showContent()
    }

    public required init?(coder: NSCoder) { nil }

    deinit { activityView?.stopPolling() }

    var keyViews: [NSView] {
        var views: [NSView] = [editButton, closeButton]
        if !tabPicker.isHidden { views += tabPicker.buttons }
        if isEditing { return views + [requestView, project.popup, prURLField, branchField, cancelEditButton, saveButton] }
        if selectedTab == .task {
            views.append(statusPopup)
            if !pauseButton.isHidden { views.append(pauseButton) }
            views += linkStack.arrangedSubviews
        }
        return views + [replyView, sendButton]
    }

    // MARK: - Content

    /// Shows the latest state of the same task without touching what is being typed.
    public func update(ticket: KanbanTicket, projects: [KanbanProjectOption],
                       colors: KanbanProjectPaletteResolver, resolvedProjectID: UUID?) {
        let jobChanged = ticket.jobID != self.ticket.jobID
        self.ticket = ticket
        self.projects = projects
        self.colors = colors
        self.resolvedProjectID = resolvedProjectID

        let colorKey = colors.canonicalKey(for: ticket)
        swatch.image = colorKey.map { colors.color(forKey: $0).tileImage(size: 8) }
        swatch.isHidden = colorKey == nil
        projectLabel.stringValue = ticket.displayProjectName ?? "Aucun projet"
        titleLabel.stringValue = ticket.title
        descriptionView.setMarkdown(ticket.description)
        descriptionView.isHidden = KanbanTicket.cleanedOptional(ticket.description) == nil
        if let index = KanbanStatus.allCases.firstIndex(of: ticket.status) { statusPopup.selectItem(at: index) }

        pauseButton.isHidden = !(ticket.canResumeBlocked || ticket.supportsCardPause)
        pauseButton.title = ticket.canResumeBlocked || ticket.paused ? "Reprendre" : "Mettre en pause"
        let progress = KanbanTicket.cleanedOptional(ticket.progress)
        progressLabel.stringValue = progress ?? ""
        progressLabel.isHidden = progress == nil || ticket.paused || ticket.awaitsUser

        updateLinks()
        updateMessages()
        replyView.placeholder = replyPlaceholder
        tabPicker.isHidden = ticket.jobID == nil
        if jobChanged {
            activityView?.stopPolling()
            activityView?.removeFromSuperview()
            activityView = nil
            if ticket.jobID == nil { selectedTab = .task }
            showContent()
        }
    }

    private var replyPlaceholder: String {
        if ticket.jobID == nil { return "Ajouter une précision" }
        return ticket.status == .review && !ticket.hasAttentionState ? "Demander des modifications" : "Répondre à l’agent"
    }

    private func updateLinks() {
        let links = ticket.webLinks
        linkStack.isHidden = links.isEmpty
        guard links.map(\.url) != linkURLs else { return }
        linkURLs = links.map(\.url)
        linkStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for link in links {
            let title = link.label.replacingOccurrences(of: "PR", with: "Pull request")
            let button = KanbanLinkButton(title: title, url: link.url, size: 13)
            button.onOpen = { [weak self] in self?.onOpenURL?($0) }
            linkStack.addArrangedSubview(button)
        }
    }

    private func updateMessages() {
        var latest = ticket.replies.map { KanbanMessage(author: $0.author == "user" ? "Vous" : "Agent", text: $0.text) }
        if latest.isEmpty, let pending = KanbanTicket.cleanedOptional(ticket.reviewFeedback) {
            latest.append(KanbanMessage(author: "Vous", text: pending))
        }
        if let error = KanbanTicket.cleanedOptional(ticket.error) {
            latest.append(KanbanMessage(author: ticket.jobID == nil ? "À vérifier" : "Agent", text: error))
        }
        messageStack.isHidden = latest.isEmpty
        guard latest != messages else { return }
        messages = latest
        messageStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for message in latest {
            let author = WorkspaceTheme.label(message.author, size: 12, color: WorkspaceTheme.muted)
            let text = ChatMarkdownView(fontSize: 13)
            text.onOpenURL = { [weak self] in self?.openWebURL($0) }
            text.setMarkdown(message.text)
            let row = NSStackView(views: [author, text])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 3
            messageStack.addArrangedSubview(row)
            text.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
            row.widthAnchor.constraint(equalTo: messageStack.widthAnchor).isActive = true
        }
    }

    private func openWebURL(_ url: URL) {
        guard let valid = KanbanTicket.validWebURL(url.absoluteString) else { return }
        onOpenURL?(valid)
    }

    public func select(_ tab: KanbanPanelTab) {
        selectedTab = ticket.jobID == nil ? .task : tab
        showContent()
    }

    private func showContent() {
        let showsActivity = selectedTab == .activity && !isEditing
        if showsActivity { installActivityView() }
        tabPicker.selectedIndex = selectedTab.rawValue
        taskScroll.isHidden = isEditing || showsActivity
        editor.isHidden = !isEditing
        activityView?.isHidden = !showsActivity
        replyArea.isHidden = isEditing
        editButton.isHidden = isEditing || showsActivity
        if showsActivity { activityView?.startPolling() } else { activityView?.stopPolling() }
        onLayoutChange?()
    }

    private func installActivityView() {
        guard activityView == nil, let jobID = ticket.jobID else { return }
        let activity = KanbanAgentActivityView(
            jobID: jobID, prURLs: ticket.effectivePRURLs, sfHomeURL: sfHomeURL,
            target: machineTarget, remoteBridge: remoteBridge
        )
        activity.onOpenURL = { [weak self] in self?.openWebURL($0) }
        contentArea.addSubview(activity)
        NSLayoutConstraint.activate([
            activity.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor, constant: 18),
            activity.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor, constant: -18),
            activity.topAnchor.constraint(equalTo: contentArea.topAnchor),
            activity.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor, constant: -14),
        ])
        activityView = activity
    }

    // MARK: - Editing

    @objc public func beginEditing() {
        guard !isEditing else { return }
        isEditing = true
        editBaseline = ticket
        requestView.string = ticket.requestText
        project.update(projects: projects, colors: colors, selecting: nil)
        project.select(for: ticket, resolved: resolvedProjectID)
        editBaselineProjectIndex = project.popup.indexOfSelectedItem
        prURLField.stringValue = ticket.prURL ?? ticket.effectivePRURLs.first ?? ""
        branchField.stringValue = ticket.branch ?? ""
        showContent()
        window?.makeFirstResponder(requestView)
    }

    @objc public func cancelEditing() {
        guard isEditing else { return }
        isEditing = false
        editBaseline = nil
        showContent()
    }

    /// Also runs when the panel closes or shows another task: an edit is never lost silently.
    @objc public func saveEditing() {
        guard isEditing, let baseline = editBaseline else { return }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let prURL = KanbanTicket.cleanedOptional(prURLField.stringValue)
        let branch = KanbanTicket.cleanedOptional(branchField.stringValue)
        var changed: Set<String> = []
        if prURL != KanbanTicket.cleanedOptional(baseline.prURL ?? baseline.effectivePRURLs.first) { changed.insert("pr_url") }
        if branch != KanbanTicket.cleanedOptional(baseline.branch) { changed.insert("branch") }
        let projectChanged = project.popup.indexOfSelectedItem != editBaselineProjectIndex
        cancelEditing()
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        guard !changed.isEmpty || projectChanged || request != baseline.requestText else { return }

        var draft = makeDraft(from: baseline)
        draft.request = request
        (draft.projectID, draft.projectName, draft.projectPath) = project.selection
        draft.prURL = prURL
        draft.branch = branch
        draft.changedFields = changed
        onSubmit?(draft)
    }

    // MARK: - Reply

    /// Sends the reply. It restarts the agent when the task was in review or waiting for an answer.
    @objc public func sendReply() {
        guard let text = KanbanTicket.cleanedOptional(replyView.string) else { return }
        let isOpen = ticket.status != .done && ticket.status != .rejected
        let restartsAgent = ticket.jobID != nil && isOpen && (ticket.status == .review || ticket.hasAttentionState)
        var draft = makeDraft(from: ticket)
        draft.changedFields = []
        draft.addedReply = KanbanReply(author: "user", text: text)
        if ticket.jobID != nil, isOpen {
            draft.reviewFeedback = KanbanTicket.mergedFeedback(ticket.reviewFeedback, appending: text)
        }
        if restartsAgent {
            draft.progress = ticket.hasAttentionState ? "Réponse envoyée…" : "Modifications demandées…"
            draft.status = .inProgress
            draft.needsAttention = false
            draft.error = nil
            draft.changedFields = ["status", "progress", "needs_attention", "error"]
        }
        replyView.string = ""
        onSubmit?(draft)
    }

    private func makeDraft(from ticket: KanbanTicket) -> KanbanTicketDraft {
        KanbanTicketDraft(
            request: ticket.requestText, status: ticket.status,
            projectID: ticket.projectID, projectName: ticket.projectName, projectPath: ticket.projectPath,
            progress: ticket.progress, prURL: ticket.prURL, branch: ticket.branch, jobID: ticket.jobID,
            paused: ticket.paused, needsAttention: ticket.needsAttention, error: ticket.error
        )
    }

    // MARK: - Actions

    @objc private func changeStatus() {
        let status = KanbanStatus.allCases[max(0, statusPopup.indexOfSelectedItem)]
        if status != ticket.status { onMove?(status) }
    }

    @objc private func togglePause() {
        if ticket.canResumeBlocked { onResume?() } else { onSetPaused?(!ticket.paused) }
    }

    @objc private func close() { onClose?() }

    public override func cancelOperation(_ sender: Any?) {
        if isEditing { cancelEditing() } else { onClose?() }
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers == .command, let focused = window?.firstResponder as? NSView, focused.isDescendant(of: self) else {
            return super.performKeyEquivalent(with: event)
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if isEditing { saveEditing() } else { sendReply() }
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "e", selectedTab == .task {
            if isEditing { saveEditing() } else { beginEditing() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Layout

    private func buildLayout() {
        for (button, action) in [(editButton, #selector(beginEditing)), (closeButton, #selector(close)),
                                 (pauseButton, #selector(togglePause)), (cancelEditButton, #selector(cancelEditing)),
                                 (saveButton, #selector(saveEditing)), (sendButton, #selector(sendReply))] {
            button.target = self
            button.action = action
        }
        tabPicker.onChange = { [weak self] in self?.select(KanbanPanelTab(rawValue: $0) ?? .task) }
        descriptionView.onOpenURL = { [weak self] in self?.openWebURL($0) }

        projectLabel.lineBreakMode = .byTruncatingTail
        projectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        swatch.setAccessibilityElement(false)
        swatch.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [swatch, projectLabel, spacer, editButton, closeButton])
        header.spacing = 8
        header.setCustomSpacing(2, after: editButton)

        titleLabel.font = WorkspaceTheme.ui(17, weight: .semibold)
        titleLabel.textColor = WorkspaceTheme.text
        progressLabel.font = WorkspaceTheme.ui(13)
        progressLabel.textColor = WorkspaceTheme.muted
        for label in [titleLabel, progressLabel] {
            label.isSelectable = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        statusPopup.addItems(withTitles: KanbanStatus.allCases.map(\.title))
        statusPopup.setAccessibilityLabel("Colonne")
        statusPopup.setAccessibilityIdentifier("kanban.panel.status")
        statusPopup.target = self
        statusPopup.action = #selector(changeStatus)
        let stateRow = NSStackView(views: [statusPopup, pauseButton])
        stateRow.spacing = 8
        for stack in [linkStack, messageStack] {
            stack.orientation = .vertical
            stack.alignment = .leading
        }
        linkStack.spacing = 6
        messageStack.spacing = 14

        let task = NSStackView(views: [titleLabel, stateRow, linkStack, progressLabel, descriptionView, messageStack])
        task.orientation = .vertical
        task.alignment = .leading
        task.spacing = 16
        task.detachesHiddenViews = true
        let document = ChatFlippedDocumentView()
        document.addSubview(task)
        taskScroll.documentView = document
        taskScroll.drawsBackground = false
        taskScroll.hasVerticalScroller = true
        taskScroll.autohidesScrollers = true

        configureField(prURLField, placeholder: "Lien de la pull request", identifier: "kanban.panel.prURL")
        configureField(branchField, placeholder: "Branche", identifier: "kanban.panel.branch")
        let editSpacer = NSView()
        editSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let editButtons = NSStackView(views: [editSpacer, cancelEditButton, saveButton])
        editButtons.spacing = 6
        editor.setViews([requestBox, project.popup, prURLField, branchField, editButtons], in: .top)
        editor.orientation = .vertical
        editor.alignment = .leading
        editor.spacing = 10
        requestView.onCancel = { [weak self] in self?.cancelEditing() }
        requestView.onChange = { [weak self] in
            guard let self else { return }
            saveButton.isEnabled = !KanbanTicket.splitRequest(requestView.string).title.isEmpty
        }

        replyView.onReturnSubmit = { [weak self] in self?.sendReply() }
        replyView.onCancel = { [weak self] in self?.onClose?() }
        replyView.onChange = { [weak self] in
            guard let self else { return }
            sendButton.isEnabled = KanbanTicket.cleanedOptional(replyView.string) != nil
        }
        sendButton.isEnabled = false
        let replyDivider = NSView()
        WorkspaceTheme.fill(replyDivider, color: WorkspaceTheme.border)
        let edge = NSView()
        WorkspaceTheme.fill(edge, color: WorkspaceTheme.border)

        let body = NSStackView(views: [header, tabPicker, contentArea, replyArea])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 10
        body.detachesHiddenViews = true
        for (child, parent) in [(edge, self), (body, self), (taskScroll, contentArea), (editor, contentArea),
                                (replyDivider, replyArea), (replyBox, replyArea), (sendButton, replyArea)] as [(NSView, NSView)] {
            child.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(child)
        }
        document.translatesAutoresizingMaskIntoConstraints = false
        task.translatesAutoresizingMaskIntoConstraints = false
        contentArea.setContentHuggingPriority(.init(1), for: .vertical)
        contentArea.setContentCompressionResistancePriority(.init(1), for: .vertical)
        body.setCustomSpacing(0, after: contentArea)

        // The pill has no intrinsic width: without this it stretches to the panel's edge.
        let pickerWidth = tabPicker.widthAnchor.constraint(equalToConstant: 0)
        pickerWidth.priority = .defaultLow
        let clip = taskScroll.contentView
        var constraints = [
            edge.leadingAnchor.constraint(equalTo: leadingAnchor),
            edge.topAnchor.constraint(equalTo: topAnchor),
            edge.bottomAnchor.constraint(equalTo: bottomAnchor),
            edge.widthAnchor.constraint(equalToConstant: 1),
            body.leadingAnchor.constraint(equalTo: leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -10),
            tabPicker.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 18),
            pickerWidth,
            contentArea.widthAnchor.constraint(equalTo: body.widthAnchor),
            replyArea.widthAnchor.constraint(equalTo: body.widthAnchor),

            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            task.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18),
            task.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -18),
            task.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            task.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -18),

            editor.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor, constant: 18),
            editor.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor, constant: -18),
            editor.topAnchor.constraint(equalTo: contentArea.topAnchor),
            editor.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor, constant: -16),
            editButtons.widthAnchor.constraint(equalTo: editor.widthAnchor),
            project.popup.widthAnchor.constraint(lessThanOrEqualTo: editor.widthAnchor),

            replyDivider.leadingAnchor.constraint(equalTo: replyArea.leadingAnchor),
            replyDivider.trailingAnchor.constraint(equalTo: replyArea.trailingAnchor),
            replyDivider.topAnchor.constraint(equalTo: replyArea.topAnchor),
            replyDivider.heightAnchor.constraint(equalToConstant: 1),
            replyBox.leadingAnchor.constraint(equalTo: replyArea.leadingAnchor, constant: 18),
            replyBox.trailingAnchor.constraint(equalTo: replyArea.trailingAnchor, constant: -18),
            replyBox.topAnchor.constraint(equalTo: replyArea.topAnchor, constant: 13),
            replyBox.heightAnchor.constraint(equalToConstant: 72),
            sendButton.topAnchor.constraint(equalTo: replyBox.bottomAnchor, constant: 8),
            sendButton.trailingAnchor.constraint(equalTo: replyBox.trailingAnchor),
            sendButton.bottomAnchor.constraint(equalTo: replyArea.bottomAnchor, constant: -14),
        ]
        constraints += [titleLabel, progressLabel, descriptionView, messageStack].map {
            $0.widthAnchor.constraint(equalTo: task.widthAnchor)
        }
        constraints += [requestBox, prURLField, branchField].map { $0.widthAnchor.constraint(equalTo: editor.widthAnchor) }
        constraints += [taskScroll.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
                        taskScroll.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
                        taskScroll.topAnchor.constraint(equalTo: contentArea.topAnchor),
                        taskScroll.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor)]
        NSLayoutConstraint.activate(constraints)
    }

    private func configureField(_ field: NSTextField, placeholder: String, identifier: String) {
        field.font = WorkspaceTheme.ui(13)
        field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setAccessibilityLabel(placeholder)
        field.setAccessibilityIdentifier(identifier)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
}

public struct KanbanMessage: Equatable {
    public let author: String
    public let text: String
}
