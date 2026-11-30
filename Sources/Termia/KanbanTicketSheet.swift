import AppKit

struct KanbanProjectOption: Equatable {
    let id: UUID
    let name: String
    let path: String
}

struct KanbanTicketDraft: Equatable {
    var request: String
    var status: KanbanStatus
    var projectID: UUID?
    var projectName: String?
    var projectPath: String?
    var progress: String?
    var prURL: String?
    var branch: String?
    var jobID: String?
    var needsAttention: Bool
    var error: String?
    var reviewFeedback: String? = nil
    var addedReply: KanbanReply? = nil
}

final class KanbanTicketSheet: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let existing: KanbanTicket?
    private let projects: [KanbanProjectOption]
    let initialStatus: KanbanStatus
    private let initialProjectID: UUID?
    let focusReply: Bool

    var onSubmit: ((KanbanTicketDraft) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    let requestView = KanbanRequestTextView()
    private let requestFrame = NSView()
    let agentMessageView = NSTextView()
    let repliesView = NSTextView()
    let feedbackView = KanbanRequestTextView()
    private let feedbackFrame = NSView()
    let sendFeedbackButton = WorkspaceButton("Send", emphasized: true)
    let projectPopup = NSPopUpButton()
    let statusPicker: SegmentedPill
    private let progressField = NSTextField()
    private let prURLField = NSTextField()
    private let openPRButton = WorkspaceButton(symbol: "arrow.up.right", help: "Open PR", symbolSize: 11)
    private let branchField = NSTextField()
    private let errorField = NSTextField()
    private let attentionCheckbox = NSButton(checkboxWithTitle: "Attention", target: nil, action: nil)
    private var deleteButton: WorkspaceButton?
    let cancelButton = WorkspaceButton("Cancel")
    let submitButton: WorkspaceButton
    private var fieldFrames: [ObjectIdentifier: NSView] = [:]

    init(
        existing: KanbanTicket? = nil,
        projects: [KanbanProjectOption],
        defaultStatus: KanbanStatus = .todo,
        defaultProjectID: UUID? = nil,
        focusReply: Bool = false
    ) {
        self.existing = existing
        self.projects = projects
        self.initialStatus = existing?.status ?? defaultStatus
        self.initialProjectID = existing?.projectID ?? defaultProjectID
        self.focusReply = focusReply
        let statusItems = KanbanStatus.allCases.map { ($0.shortTitle, nil as String?) }
        let selectedIndex = KanbanStatus.allCases.firstIndex(of: existing?.status ?? defaultStatus) ?? 0
        statusPicker = SegmentedPill(statusItems, selected: selectedIndex, label: "Status")
        submitButton = WorkspaceButton(existing == nil ? "Create" : "Save", emphasized: true)
        super.init(nibName: nil, bundle: nil)
        requestView.string = existing?.requestText ?? ""
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = KanbanSheetContainerView()
        root.onCommandReturn = { [weak self] in self?.submitAction() }
        root.onEscape = { [weak self] in self?.cancelAction() }
        root.setAccessibilityRole(.sheet)
        root.setAccessibilityLabel(existing == nil ? "New Task" : "Edit Task")
        root.setAccessibilityIdentifier("kanban.sheet")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 560),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        var keyLoop: [NSView] = []

        // Top reply section available on every existing task
        if let existing {
            if existing.hasAttentionState, let message = existing.error, !message.isEmpty {
                let messageBox = makeAgentMessageBox(message)
                stack.addArrangedSubview(messageBox)
                messageBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            var displayedReplies = existing.replies.map(\.text)
            if displayedReplies.isEmpty, let pending = existing.reviewFeedback, !pending.isEmpty {
                displayedReplies.append(pending)
            }
            if !displayedReplies.isEmpty {
                let repliesBox = makeRepliesBox(displayedReplies)
                stack.addArrangedSubview(repliesBox)
                repliesBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            let isRevisionRequest = existing.jobID != nil && existing.status == .review && !existing.hasAttentionState
            let placeholder: String
            if existing.canSendFeedback && existing.hasAttentionState {
                placeholder = "Reply to agent…"
            } else if isRevisionRequest {
                placeholder = "Request changes…"
            } else if existing.jobID == nil && existing.status == .ideas {
                placeholder = "Reply before launching…"
            } else {
                placeholder = "Reply…"
            }
            let feedbackScroll = makeMultilineScrollView(
                for: feedbackView,
                placeholder: placeholder,
                value: "",
                identifier: "kanban.sheet.feedback",
                label: placeholder,
                help: "Type a reply. Press Return to send, Shift-Return for a new line.",
                minHeight: 64
            )
            feedbackView.onReturnSubmit = { [weak self] in self?.sendFeedbackAction() }
            feedbackView.onFocusChanged = { [weak self] focused in
                guard let self else { return }
                self.setFrameFocused(self.feedbackFrame, focused: focused)
            }

            WorkspaceTheme.fill(feedbackFrame, color: WorkspaceTheme.sidebar)
            setFrameFocused(feedbackFrame, focused: false)
            feedbackFrame.layer?.cornerRadius = 6
            feedbackScroll.translatesAutoresizingMaskIntoConstraints = false
            feedbackFrame.addSubview(feedbackScroll)
            NSLayoutConstraint.activate([
                feedbackFrame.heightAnchor.constraint(equalToConstant: 68),
                feedbackScroll.leadingAnchor.constraint(equalTo: feedbackFrame.leadingAnchor, constant: 2),
                feedbackScroll.trailingAnchor.constraint(equalTo: feedbackFrame.trailingAnchor, constant: -2),
                feedbackScroll.topAnchor.constraint(equalTo: feedbackFrame.topAnchor, constant: 2),
                feedbackScroll.bottomAnchor.constraint(equalTo: feedbackFrame.bottomAnchor, constant: -2),
            ])

            sendFeedbackButton.target = self
            sendFeedbackButton.action = #selector(sendFeedbackAction)
            if isRevisionRequest {
                sendFeedbackButton.toolTip = "Send revision request (↩)"
            } else if existing.jobID == nil {
                sendFeedbackButton.toolTip = "Add reply (↩)"
            } else {
                sendFeedbackButton.toolTip = "Send reply (↩)"
            }
            sendFeedbackButton.setAccessibilityIdentifier("kanban.sheet.sendFeedback")
            sendFeedbackButton.setContentHuggingPriority(.required, for: .horizontal)
            sendFeedbackButton.setContentCompressionResistancePriority(.required, for: .horizontal)

            let feedbackRow = NSStackView(views: [feedbackFrame, sendFeedbackButton])
            feedbackRow.orientation = .horizontal
            feedbackRow.alignment = .bottom
            feedbackRow.spacing = 8
            sendFeedbackButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
            stack.addArrangedSubview(feedbackRow)
            feedbackRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            updateFeedbackButton()
            keyLoop.append(contentsOf: [feedbackView, sendFeedbackButton])

            let divider = NSView()
            WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
            divider.translatesAutoresizingMaskIntoConstraints = false
            divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
            stack.addArrangedSubview(divider)
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Single multiline text field for the task request
        let requestHeight: CGFloat = existing != nil ? 84 : 116
        let requestScroll = makeMultilineScrollView(
            for: requestView,
            placeholder: "Describe the task…",
            value: existing?.requestText ?? "",
            identifier: "kanban.sheet.request",
            label: "Task",
            help: "Enter the task request. Press Command-Return to save, Tab to move to the next control.",
            minHeight: requestHeight - 4
        )
        requestView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            self.setFrameFocused(self.requestFrame, focused: focused)
        }

        WorkspaceTheme.fill(requestFrame, color: WorkspaceTheme.sidebar)
        setFrameFocused(requestFrame, focused: false)
        requestFrame.layer?.cornerRadius = 6
        requestScroll.translatesAutoresizingMaskIntoConstraints = false
        requestFrame.addSubview(requestScroll)
        NSLayoutConstraint.activate([
            requestFrame.heightAnchor.constraint(equalToConstant: requestHeight),
            requestScroll.leadingAnchor.constraint(equalTo: requestFrame.leadingAnchor, constant: 2),
            requestScroll.trailingAnchor.constraint(equalTo: requestFrame.trailingAnchor, constant: -2),
            requestScroll.topAnchor.constraint(equalTo: requestFrame.topAnchor, constant: 2),
            requestScroll.bottomAnchor.constraint(equalTo: requestFrame.bottomAnchor, constant: -2),
        ])
        stack.addArrangedSubview(requestFrame)
        requestFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Project selector + Status segmented control
        configureProjectPopup()
        stack.addArrangedSubview(projectPopup)
        projectPopup.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        statusPicker.setAccessibilityIdentifier("kanban.sheet.status")
        stack.addArrangedSubview(statusPicker)

        keyLoop.append(contentsOf: [requestView, projectPopup] + statusPicker.buttons)

        // Editable agent/PR metadata in edit mode
        if let existing {
            configureField(prURLField, placeholder: "PR URL", identifier: "kanban.sheet.prURL", value: existing.prURL ?? existing.effectivePRURLs.first ?? "", mono: true)
            let prFrame = framedField(prURLField, height: 30)
            openPRButton.target = self
            openPRButton.action = #selector(openPR)
            openPRButton.setAccessibilityIdentifier("kanban.sheet.openPR")
            let prRow = NSStackView(views: [prFrame, openPRButton])
            prRow.orientation = .horizontal
            prRow.alignment = .centerY
            prRow.spacing = 6
            NSLayoutConstraint.activate([
                openPRButton.widthAnchor.constraint(equalToConstant: 30),
                openPRButton.heightAnchor.constraint(equalToConstant: 30),
            ])
            stack.addArrangedSubview(prRow)
            prRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            refreshOpenPRButton()
            keyLoop.append(contentsOf: [prURLField, openPRButton])

            if existing.hasAttentionState {
                if (existing.error ?? "").isEmpty {
                    configureField(errorField, placeholder: "Error / Question", identifier: "kanban.sheet.error", value: existing.error ?? "", mono: false)
                    let errorFrame = framedField(errorField, height: 30)
                    stack.addArrangedSubview(errorFrame)
                    errorFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                    keyLoop.append(errorField)
                }

                attentionCheckbox.state = existing.needsAttention ? .on : .off
                attentionCheckbox.font = WorkspaceTheme.ui(12.5)
                attentionCheckbox.setAccessibilityLabel("Needs attention")
                attentionCheckbox.setAccessibilityIdentifier("kanban.sheet.attention")
                stack.addArrangedSubview(attentionCheckbox)
                keyLoop.append(attentionCheckbox)
            }

            configureField(progressField, placeholder: "Progress", identifier: "kanban.sheet.progress", value: existing.progress ?? "", mono: false)
            let progressFrame = framedField(progressField, height: 30)
            stack.addArrangedSubview(progressFrame)
            progressFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            keyLoop.append(progressField)

            if existing.branch != nil || existing.jobID != nil {
                configureField(branchField, placeholder: "Branch", identifier: "kanban.sheet.branch", value: existing.branch ?? "", mono: true)
                let branchFrame = framedField(branchField, height: 30)
                stack.addArrangedSubview(branchFrame)
                branchFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                keyLoop.append(branchField)
            }
        }

        // Actions row
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8

        if existing != nil {
            let delete = WorkspaceButton("Delete")
            delete.toolTip = "Delete Task"
            delete.setAccessibilityLabel("Delete Task")
            delete.setAccessibilityIdentifier("kanban.sheet.delete")
            delete.target = self
            delete.action = #selector(deleteAction)
            actions.addArrangedSubview(delete)
            deleteButton = delete
            keyLoop.append(delete)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actions.addArrangedSubview(spacer)

        cancelButton.toolTip = "Cancel (Esc)"
        cancelButton.setAccessibilityIdentifier("kanban.sheet.cancel")
        cancelButton.target = self
        cancelButton.action = #selector(cancelAction)
        submitButton.toolTip = existing == nil ? "Create Task (⌘↩)" : "Save Task (⌘↩)"
        submitButton.setAccessibilityIdentifier("kanban.sheet.submit")
        submitButton.target = self
        submitButton.action = #selector(submitAction)
        actions.addArrangedSubview(cancelButton)
        actions.addArrangedSubview(submitButton)
        keyLoop.append(contentsOf: [cancelButton, submitButton])

        for index in keyLoop.indices {
            keyLoop[index].nextKeyView = keyLoop[(index + 1) % keyLoop.count]
        }

        stack.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        updateSubmitState()
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        let shouldFocusReply = existing != nil && (focusReply || existing?.canSendFeedback == true)
        let initial: NSView = shouldFocusReply ? feedbackView : requestView
        view.window?.initialFirstResponder = initial
        view.window?.makeFirstResponder(initial)
    }

    private func makeMultilineScrollView(
        for textView: KanbanRequestTextView,
        placeholder: String,
        value: String,
        identifier: String,
        label: String,
        help: String,
        minHeight: CGFloat
    ) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        textView.placeholder = placeholder
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = WorkspaceTheme.ui(13)
        textView.textColor = WorkspaceTheme.text
        textView.insertionPointColor = WorkspaceTheme.spark
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 7)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: minHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.string = value
        textView.setAccessibilityLabel(label)
        textView.setAccessibilityPlaceholderValue(placeholder)
        textView.setAccessibilityIdentifier(identifier)
        textView.setAccessibilityHelp(help)
        scroll.documentView = textView
        return scroll
    }

    private func makeAgentMessageBox(_ message: String) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(box, color: WorkspaceTheme.sidebar)
        box.layer?.cornerRadius = 8
        box.layer?.borderWidth = 1.5
        WorkspaceTheme.setBorder(box, color: WorkspaceTheme.attention)

        let icon = NSImageView()
        let symbol = WorkspaceTheme.symbol("exclamationmark.circle.fill", size: 14, weight: .semibold, color: WorkspaceTheme.attention)
        symbol?.accessibilityDescription = "Needs attention"
        icon.image = symbol
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        box.addSubview(icon)

        let font = WorkspaceTheme.ui(12.5)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        agentMessageView.isEditable = false
        agentMessageView.isSelectable = true
        agentMessageView.isRichText = false
        agentMessageView.drawsBackground = false
        agentMessageView.font = font
        agentMessageView.textColor = WorkspaceTheme.text
        agentMessageView.textContainerInset = NSSize(width: 0, height: 1)
        agentMessageView.textContainer?.lineFragmentPadding = 0
        agentMessageView.isVerticallyResizable = true
        agentMessageView.isHorizontallyResizable = false
        agentMessageView.autoresizingMask = [.width]
        agentMessageView.minSize = NSSize(width: 0, height: 20)
        agentMessageView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        agentMessageView.textContainer?.widthTracksTextView = true
        agentMessageView.string = message
        agentMessageView.setAccessibilityLabel("Agent message")
        agentMessageView.setAccessibilityIdentifier("kanban.sheet.agentMessage")
        scroll.documentView = agentMessageView
        box.addSubview(scroll)

        let measuredHeight = (message as NSString).boundingRect(
            with: NSSize(width: 376, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).height
        let scrollHeight = min(max(ceil(measuredHeight) + 6, 22), 140)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            icon.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            scroll.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
            scroll.heightAnchor.constraint(equalToConstant: scrollHeight),
        ])
        return box
    }

    private func makeRepliesBox(_ replies: [String]) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(box, color: WorkspaceTheme.sidebar)
        box.layer?.cornerRadius = 8
        box.layer?.borderWidth = 1
        WorkspaceTheme.setBorder(box, color: WorkspaceTheme.border)

        let icon = NSImageView()
        let symbol = WorkspaceTheme.symbol("arrowshape.turn.up.left.fill", size: 12, weight: .semibold, color: WorkspaceTheme.accent)
        symbol?.accessibilityDescription = "Replies"
        icon.image = symbol
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        box.addSubview(icon)

        let font = WorkspaceTheme.ui(12.5)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let combined = replies.map { "↳ \($0)" }.joined(separator: "\n")
        repliesView.isEditable = false
        repliesView.isSelectable = true
        repliesView.isRichText = false
        repliesView.drawsBackground = false
        repliesView.font = font
        repliesView.textColor = WorkspaceTheme.text
        repliesView.textContainerInset = NSSize(width: 0, height: 1)
        repliesView.textContainer?.lineFragmentPadding = 0
        repliesView.isVerticallyResizable = true
        repliesView.isHorizontallyResizable = false
        repliesView.autoresizingMask = [.width]
        repliesView.minSize = NSSize(width: 0, height: 18)
        repliesView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        repliesView.textContainer?.widthTracksTextView = true
        repliesView.string = combined
        repliesView.setAccessibilityLabel("Replies")
        repliesView.setAccessibilityIdentifier("kanban.sheet.replies")
        scroll.documentView = repliesView
        box.addSubview(scroll)

        let measuredHeight = (combined as NSString).boundingRect(
            with: NSSize(width: 472, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).height
        let scrollHeight = min(max(ceil(measuredHeight) + 6, 20), 110)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            icon.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),

            scroll.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            scroll.heightAnchor.constraint(equalToConstant: scrollHeight),
        ])
        return box
    }

    private func configureProjectPopup() {
        projectPopup.removeAllItems()
        projectPopup.toolTip = "Project"
        projectPopup.setAccessibilityLabel("Project")
        projectPopup.setAccessibilityIdentifier("kanban.sheet.project")
        projectPopup.addItem(withTitle: "No Project")
        projectPopup.lastItem?.representedObject = nil
        for project in projects {
            projectPopup.addItem(withTitle: project.name)
            projectPopup.lastItem?.representedObject = project.id
        }
        if let targetID = initialProjectID,
           let index = projects.firstIndex(where: { $0.id == targetID }) {
            projectPopup.selectItem(at: index + 1)
        } else if let path = existing?.projectPath,
                  let index = projects.firstIndex(where: { KanbanTicket.standardizedPath($0.path) == KanbanTicket.standardizedPath(path) }) {
            projectPopup.selectItem(at: index + 1)
        } else {
            projectPopup.selectItem(at: 0)
        }
    }

    private func configureField(_ field: NSTextField, placeholder: String, identifier: String, value: String, mono: Bool) {
        let font = mono ? WorkspaceTheme.mono(12) : WorkspaceTheme.ui(13)
        field.font = font
        field.textColor = WorkspaceTheme.text
        field.drawsBackground = false
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.stringValue = value
        field.delegate = self
        field.target = self
        field.action = #selector(submitAction)
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: font,
            .foregroundColor: WorkspaceTheme.muted,
        ])
        field.setAccessibilityLabel(placeholder)
        field.setAccessibilityIdentifier(identifier)
    }

    private func framedField(_ field: NSTextField, height: CGFloat) -> NSView {
        let frame = NSView()
        WorkspaceTheme.fill(frame, color: WorkspaceTheme.sidebar)
        setFrameFocused(frame, focused: false)
        frame.layer?.cornerRadius = 6
        field.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(field)
        NSLayoutConstraint.activate([
            frame.heightAnchor.constraint(equalToConstant: height),
            field.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: 9),
            field.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -9),
            field.centerYAnchor.constraint(equalTo: frame.centerYAnchor),
        ])
        fieldFrames[ObjectIdentifier(field)] = frame
        return frame
    }

    private func setFrameFocused(_ frame: NSView, focused: Bool) {
        frame.wantsLayer = true
        frame.layer?.borderWidth = focused ? 1.5 : 1
        WorkspaceTheme.setBorder(frame, color: focused ? WorkspaceTheme.spark : WorkspaceTheme.border)
    }

    func textDidChange(_ notification: Notification) {
        requestView.needsDisplay = true
        feedbackView.needsDisplay = true
        updateSubmitState()
        updateFeedbackButton()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let frame = fieldFrames[ObjectIdentifier(field)] else { return }
        setFrameFocused(frame, focused: true)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let frame = fieldFrames[ObjectIdentifier(field)] else { return }
        setFrameFocused(frame, focused: false)
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshOpenPRButton()
    }

    private func updateSubmitState() {
        submitButton.isEnabled = !KanbanTicket.splitRequest(requestView.string).title.isEmpty
    }

    private func refreshOpenPRButton() {
        openPRButton.isEnabled = KanbanTicket.validWebURL(prURLField.stringValue) != nil
    }

    private func updateFeedbackButton() {
        sendFeedbackButton.isEnabled = KanbanTicket.cleanedOptional(feedbackView.string) != nil
    }

    @objc private func openPR() {
        guard let url = KanbanTicket.validWebURL(prURLField.stringValue) else { return }
        onOpenURL?(url)
    }

    @objc func sendFeedbackAction() {
        guard let existing else { return }
        guard let feedback = KanbanTicket.cleanedOptional(feedbackView.string) else { return }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let selectedStatus = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        let selectedProjectID = projectPopup.selectedItem?.representedObject as? UUID
        let selectedProject = projects.first { $0.id == selectedProjectID }
        let isRevisionRequest = existing.jobID != nil && existing.status == .review && !existing.hasAttentionState
        let triggersImmediateAgentRun = existing.jobID != nil && (existing.status == .review || existing.hasAttentionState)
        let dispatchesToAgent = existing.jobID != nil && selectedStatus != .done

        let nextStatus: KanbanStatus = triggersImmediateAgentRun ? .inProgress : selectedStatus
        let nextProgress: String?
        if triggersImmediateAgentRun {
            nextProgress = isRevisionRequest ? "Revision requested…" : "Reply sent…"
        } else {
            nextProgress = KanbanTicket.cleanedOptional(progressField.stringValue)
        }
        let nextNeedsAttention: Bool
        let nextError: String?
        if triggersImmediateAgentRun {
            nextNeedsAttention = false
            nextError = nil
        } else if existing.hasAttentionState {
            nextNeedsAttention = attentionCheckbox.state == .on
            if nextNeedsAttention {
                nextError = errorField.superview != nil ? KanbanTicket.cleanedOptional(errorField.stringValue) : existing.error
            } else {
                nextError = nil
            }
        } else {
            nextNeedsAttention = existing.needsAttention
            nextError = existing.error
        }

        let newReply = KanbanReply(author: "user", text: feedback)
        let draft = KanbanTicketDraft(
            request: request,
            status: nextStatus,
            projectID: selectedProject?.id,
            projectName: selectedProject?.name ?? (selectedProjectID == nil ? nil : existing.projectName),
            projectPath: selectedProject?.path ?? (selectedProjectID == nil ? nil : existing.projectPath),
            progress: nextProgress,
            prURL: KanbanTicket.cleanedOptional(prURLField.stringValue),
            branch: branchField.superview != nil ? KanbanTicket.cleanedOptional(branchField.stringValue) : existing.branch,
            jobID: existing.jobID,
            needsAttention: nextNeedsAttention,
            error: nextError,
            reviewFeedback: dispatchesToAgent ? KanbanTicket.mergedFeedback(existing.reviewFeedback, appending: feedback) : nil,
            addedReply: newReply
        )
        dismissIfPresented()
        onSubmit?(draft)
    }

    private func dismissIfPresented() {
        if presentingViewController != nil {
            dismiss(nil)
        }
    }

    @objc private func cancelAction() {
        dismissIfPresented()
    }

    @objc private func deleteAction() {
        guard let existing else { return }
        let id = existing.id
        dismissIfPresented()
        onDelete?(id)
    }

    @objc func submitAction() {
        if existing != nil, KanbanTicket.cleanedOptional(feedbackView.string) != nil {
            sendFeedbackAction()
            return
        }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let status = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        let selectedProjectID = projectPopup.selectedItem?.representedObject as? UUID
        let selectedProject = projects.first { $0.id == selectedProjectID }

        let resolvedError: String?
        if existing?.hasAttentionState == true {
            if errorField.superview != nil {
                resolvedError = attentionCheckbox.state == .on ? KanbanTicket.cleanedOptional(errorField.stringValue) : nil
            } else {
                resolvedError = attentionCheckbox.state == .on ? existing?.error : nil
            }
        } else {
            resolvedError = existing?.error
        }

        let draft = KanbanTicketDraft(
            request: request,
            status: status,
            projectID: selectedProject?.id,
            projectName: selectedProject?.name ?? (selectedProjectID == nil ? nil : existing?.projectName),
            projectPath: selectedProject?.path ?? (selectedProjectID == nil ? nil : existing?.projectPath),
            progress: existing == nil ? nil : KanbanTicket.cleanedOptional(progressField.stringValue),
            prURL: existing == nil ? nil : KanbanTicket.cleanedOptional(prURLField.stringValue),
            branch: existing == nil ? nil : (branchField.superview != nil ? KanbanTicket.cleanedOptional(branchField.stringValue) : existing?.branch),
            jobID: existing?.jobID,
            needsAttention: existing?.hasAttentionState == true ? (attentionCheckbox.state == .on) : (existing?.needsAttention ?? false),
            error: resolvedError,
            reviewFeedback: existing?.reviewFeedback
        )
        dismissIfPresented()
        onSubmit?(draft)
    }
}

final class KanbanRequestTextView: NSTextView {
    var placeholder: String = "" { didSet { needsDisplay = true } }
    var onFocusChanged: ((Bool) -> Void)?
    var onReturnSubmit: (() -> Void)?

    override var string: String {
        didSet { needsDisplay = true }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChanged?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func insertNewline(_ sender: Any?) {
        let modifiers = NSApp?.currentEvent?.modifierFlags.intersection([.shift, .option, .control, .command]) ?? []
        if let onReturnSubmit, modifiers.isEmpty {
            onReturnSubmit()
            return
        }
        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            super.insertTab(sender)
            return
        }
        window?.selectNextKeyView(self)
    }

    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(13),
            .foregroundColor: WorkspaceTheme.muted,
        ]
        let origin = NSPoint(
            x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 5),
            y: textContainerOrigin.y
        )
        (placeholder as NSString).draw(at: origin, withAttributes: attributes)
    }
}

private final class KanbanSheetContainerView: NSView {
    var onCommandReturn: (() -> Void)?
    var onEscape: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            onCommandReturn?()
            return true
        }
        if modifiers.isEmpty, event.keyCode == 53 {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
