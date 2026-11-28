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
}

final class KanbanTicketSheet: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let existing: KanbanTicket?
    private let projects: [KanbanProjectOption]
    let initialStatus: KanbanStatus
    private let initialProjectID: UUID?

    var onSubmit: ((KanbanTicketDraft) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    let requestView = KanbanRequestTextView()
    private let requestFrame = NSView()
    let projectPopup = NSPopUpButton()
    let statusPicker: SegmentedPill
    let feedbackField = NSTextField()
    let sendFeedbackButton = WorkspaceButton("Send", emphasized: true)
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

    init(existing: KanbanTicket? = nil, projects: [KanbanProjectOption], defaultStatus: KanbanStatus = .todo, defaultProjectID: UUID? = nil) {
        self.existing = existing
        self.projects = projects
        self.initialStatus = existing?.status ?? defaultStatus
        self.initialProjectID = existing?.projectID ?? defaultProjectID
        let statusItems = KanbanStatus.allCases.map { ($0.title, nil as String?) }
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
            root.widthAnchor.constraint(equalToConstant: 460),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        // Single multiline text field for the task request
        let requestScroll = NSScrollView()
        requestScroll.drawsBackground = false
        requestScroll.hasVerticalScroller = true
        requestScroll.autohidesScrollers = true
        requestScroll.borderType = .noBorder

        requestView.placeholder = "Describe the task…"
        requestView.isRichText = false
        requestView.importsGraphics = false
        requestView.isAutomaticQuoteSubstitutionEnabled = false
        requestView.isAutomaticDashSubstitutionEnabled = false
        requestView.font = WorkspaceTheme.ui(13)
        requestView.textColor = WorkspaceTheme.text
        requestView.insertionPointColor = WorkspaceTheme.spark
        requestView.drawsBackground = false
        requestView.textContainerInset = NSSize(width: 6, height: 8)
        requestView.isVerticallyResizable = true
        requestView.isHorizontallyResizable = false
        requestView.autoresizingMask = [.width]
        requestView.minSize = NSSize(width: 0, height: 112)
        requestView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        requestView.textContainer?.widthTracksTextView = true
        requestView.delegate = self
        requestView.string = existing?.requestText ?? ""
        requestView.setAccessibilityLabel("Task")
        requestView.setAccessibilityPlaceholderValue(requestView.placeholder)
        requestView.setAccessibilityIdentifier("kanban.sheet.request")
        requestView.setAccessibilityHelp("Enter the task request. Press Command-Return to save, Tab to move to the next control.")
        requestView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            self.setFrameFocused(self.requestFrame, focused: focused)
        }
        requestScroll.documentView = requestView

        WorkspaceTheme.fill(requestFrame, color: WorkspaceTheme.sidebar)
        setFrameFocused(requestFrame, focused: false)
        requestFrame.layer?.cornerRadius = 6
        requestScroll.translatesAutoresizingMaskIntoConstraints = false
        requestFrame.addSubview(requestScroll)
        NSLayoutConstraint.activate([
            requestFrame.heightAnchor.constraint(equalToConstant: 116),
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

        var keyLoop: [NSView] = [requestView, projectPopup] + statusPicker.buttons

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
                configureField(errorField, placeholder: "Error / Question", identifier: "kanban.sheet.error", value: existing.error ?? "", mono: false)
                let errorFrame = framedField(errorField, height: 30)
                stack.addArrangedSubview(errorFrame)
                errorFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                keyLoop.append(errorField)

                attentionCheckbox.state = existing.needsAttention ? .on : .off
                attentionCheckbox.font = WorkspaceTheme.ui(12.5)
                attentionCheckbox.setAccessibilityLabel("Needs attention")
                attentionCheckbox.setAccessibilityIdentifier("kanban.sheet.attention")
                stack.addArrangedSubview(attentionCheckbox)
                keyLoop.append(attentionCheckbox)
            }

            if existing.canSendFeedback {
                let placeholder = existing.status == .review ? "Request changes…" : "Reply to agent…"
                configureField(feedbackField, placeholder: placeholder, identifier: "kanban.sheet.feedback", value: existing.reviewFeedback ?? "", mono: false)
                feedbackField.action = #selector(sendFeedbackAction)
                let feedbackFrame = framedField(feedbackField, height: 32)
                sendFeedbackButton.target = self
                sendFeedbackButton.action = #selector(sendFeedbackAction)
                sendFeedbackButton.toolTip = existing.status == .review ? "Send revision request (↩)" : "Send reply (↩)"
                sendFeedbackButton.setAccessibilityIdentifier("kanban.sheet.sendFeedback")
                let feedbackRow = NSStackView(views: [feedbackFrame, sendFeedbackButton])
                feedbackRow.orientation = .horizontal
                feedbackRow.alignment = .centerY
                feedbackRow.spacing = 6
                sendFeedbackButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
                stack.addArrangedSubview(feedbackRow)
                feedbackRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                updateFeedbackButton()
                keyLoop.append(contentsOf: [feedbackField, sendFeedbackButton])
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
        let initial: NSView = existing?.canSendFeedback == true ? feedbackField : requestView
        view.window?.initialFirstResponder = initial
        view.window?.makeFirstResponder(initial)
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
        updateSubmitState()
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
        updateFeedbackButton()
    }

    private func updateSubmitState() {
        submitButton.isEnabled = !KanbanTicket.splitRequest(requestView.string).title.isEmpty
    }

    private func refreshOpenPRButton() {
        openPRButton.isEnabled = KanbanTicket.validWebURL(prURLField.stringValue) != nil
    }

    private func updateFeedbackButton() {
        sendFeedbackButton.isEnabled = KanbanTicket.cleanedOptional(feedbackField.stringValue) != nil
    }

    @objc private func openPR() {
        guard let url = KanbanTicket.validWebURL(prURLField.stringValue) else { return }
        onOpenURL?(url)
    }

    @objc func sendFeedbackAction() {
        guard let existing, existing.canSendFeedback else { return }
        guard let feedback = KanbanTicket.cleanedOptional(feedbackField.stringValue) else { return }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let selectedProjectID = projectPopup.selectedItem?.representedObject as? UUID
        let selectedProject = projects.first { $0.id == selectedProjectID }

        let draft = KanbanTicketDraft(
            request: request,
            status: .inProgress,
            projectID: selectedProject?.id,
            projectName: selectedProject?.name ?? (selectedProjectID == nil ? nil : existing.projectName),
            projectPath: selectedProject?.path ?? (selectedProjectID == nil ? nil : existing.projectPath),
            progress: existing.status == .review ? "Revision requested…" : "Reply sent…",
            prURL: KanbanTicket.cleanedOptional(prURLField.stringValue),
            branch: branchField.superview != nil ? KanbanTicket.cleanedOptional(branchField.stringValue) : existing.branch,
            jobID: existing.jobID,
            needsAttention: false,
            error: nil,
            reviewFeedback: feedback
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
        if existing?.canSendFeedback == true, KanbanTicket.cleanedOptional(feedbackField.stringValue) != nil {
            sendFeedbackAction()
            return
        }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let status = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        let selectedProjectID = projectPopup.selectedItem?.representedObject as? UUID
        let selectedProject = projects.first { $0.id == selectedProjectID }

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
            error: existing?.hasAttentionState == true ? KanbanTicket.cleanedOptional(errorField.stringValue) : existing?.error,
            reviewFeedback: existing?.canSendFeedback == true ? nil : existing?.reviewFeedback
        )
        dismissIfPresented()
        onSubmit?(draft)
    }
}

final class KanbanRequestTextView: NSTextView {
    var placeholder: String = "" { didSet { needsDisplay = true } }
    var onFocusChanged: ((Bool) -> Void)?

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
