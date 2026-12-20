import AppUI
import RemoteSSH
import AppKit

public struct KanbanProjectOption: Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String

    public init(id: UUID, name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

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
    /// When editing an existing ticket, tracks which metadata fields were explicitly changed in the sheet
    /// so concurrent SoftwareFactory updates to untouched fields are preserved. `nil` applies all fields.
    public var changedFields: Set<String>? = nil
}

public enum KanbanSheetTab: Int, Equatable {
    case task = 0
    case activity = 1
}

public final class KanbanTicketSheet: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let existing: KanbanTicket?
    private let projects: [KanbanProjectOption]
    public let initialStatus: KanbanStatus
    private let initialProjectID: UUID?
    public let focusReply: Bool
    public let initialTab: KanbanSheetTab
    private let sfHomeURL: URL?
    private let machineTarget: KanbanMachineTarget
    private let remoteBridge: RemoteKanbanBridge
    private let hostWindowSize: NSSize?
    private let colorResolver: KanbanProjectPaletteResolver?

    public var onSubmit: ((KanbanTicketDraft) -> Void)?
    public var onDelete: ((UUID) -> Void)?
    public var onTogglePause: ((UUID, Bool) -> Void)?
    public var onResume: ((UUID) -> Void)?
    public var onOpenURL: ((URL) -> Void)?

    public let requestView = KanbanRequestTextView()
    public let requestMarkdownView = KanbanMarkdownTextView()
    private let heroContainer = NSView()
    private let requestFrame = NSView()
    private var requestScroll: NSScrollView?
    private var requestMarkdownScroll: NSScrollView?
    public private(set) var isEditingRequest: Bool
    public private(set) var isPaused: Bool
    public private(set) var selectedTab: KanbanSheetTab
    public private(set) var viewModePicker: SegmentedPill?
    public private(set) var activityView: KanbanAgentActivityView?
    public let pauseToggleButton = WorkspaceButton(symbol: "pause.fill", help: "Mettre cette tâche en pause (stoppe le pipeline)", title: "Pause", symbolSize: 11)
    public let resumeBlockedButton = WorkspaceButton(symbol: "play.fill", help: "Reprendre cette tâche bloquée", title: "Reprendre", emphasized: true, symbolSize: 11)
    public let editToggleButton = WorkspaceButton(symbol: "pencil", help: "Edit task (⌘E)", title: "Edit", symbolSize: 11.5)

    public let agentMessageView = KanbanMarkdownTextView()
    public let repliesView = KanbanMarkdownTextView()
    public let feedbackView = KanbanRequestTextView()
    private let feedbackFrame = NSView()
    public let sendFeedbackButton = WorkspaceButton("Send", emphasized: true)
    public let projectPopup: NSPopUpButton = WorkspacePopUpButton()
    public let statusPicker: SegmentedPill
    private let progressField = NSTextField()
    private let prURLField = NSTextField()
    private let openPRButton = WorkspaceButton(symbol: "arrow.up.right", help: "Open PR", symbolSize: 11)
    private let branchField = NSTextField()
    private let errorField = NSTextField()
    private let attentionCheckbox = NSButton(checkboxWithTitle: "Attention", target: nil, action: nil)
    private var deleteButton: WorkspaceButton?
    public let cancelButton = WorkspaceButton("Cancel")
    public let submitButton: WorkspaceButton
    private var fieldFrames: [ObjectIdentifier: NSView] = [:]
    public private(set) var targetSheetSize = NSSize(width: 880, height: 640)
    public private(set) var minSheetSize = NSSize(width: 680, height: 420)
    private var didConfigureWindow = false

    public init(
        existing: KanbanTicket? = nil,
        projects: [KanbanProjectOption],
        defaultStatus: KanbanStatus = .todo,
        defaultProjectID: UUID? = nil,
        focusReply: Bool = false,
        initialTab: KanbanSheetTab = .task,
        sfHomeURL: URL? = nil,
        machineTarget: KanbanMachineTarget = .local,
        remoteBridge: RemoteKanbanBridge = .shared,
        hostWindowSize: NSSize? = nil,
        colorResolver: KanbanProjectPaletteResolver? = nil
    ) {
        self.existing = existing
        self.projects = projects
        self.initialStatus = existing?.status ?? defaultStatus
        self.initialProjectID = existing == nil ? defaultProjectID : existing?.projectID
        self.focusReply = focusReply
        let hasJob = existing?.jobID != nil
        self.initialTab = hasJob ? initialTab : .task
        self.selectedTab = self.initialTab
        self.sfHomeURL = sfHomeURL
        self.machineTarget = machineTarget
        self.remoteBridge = remoteBridge
        self.hostWindowSize = hostWindowSize
        self.colorResolver = colorResolver
        self.isEditingRequest = (existing == nil)
        self.isPaused = existing?.paused ?? false
        let statusItems = KanbanStatus.allCases.map { ($0.shortTitle, nil as String?) }
        let selectedIndex = KanbanStatus.allCases.firstIndex(of: existing?.status ?? defaultStatus) ?? 0
        statusPicker = SegmentedPill(statusItems, selected: selectedIndex, label: "Status")
        submitButton = WorkspaceButton(existing == nil ? "Create" : "Save", emphasized: true)
        super.init(nibName: nil, bundle: nil)
        requestView.string = existing?.requestText ?? ""
    }

    deinit {
        activityView?.stopPolling()
    }

    public required init?(coder: NSCoder) { nil }

    public static func preferredSheetSize(
        isExisting: Bool,
        hostWindowSize: NSSize?,
        estimatedBodyHeight: CGFloat,
        extraChromeHeight: CGFloat
    ) -> NSSize {
        if isExisting {
            let width: CGFloat
            if let host = hostWindowSize, host.width > 0 {
                width = min(960, max(680, floor(host.width - 96)))
            } else {
                width = 880
            }
            let maxHeight: CGFloat
            if let host = hostWindowSize, host.height > 0 {
                maxHeight = min(880, max(480, floor(host.height - 64)))
            } else {
                maxHeight = 760
            }
            let desiredBody = max(250, ceil(estimatedBodyHeight) + 16)
            let height = min(maxHeight, max(480, ceil(extraChromeHeight + desiredBody)))
            return NSSize(width: width, height: height)
        } else {
            let width: CGFloat
            if let host = hostWindowSize, host.width > 0 {
                width = min(740, max(620, floor(host.width - 140)))
            } else {
                width = 680
            }
            let maxHeight: CGFloat
            if let host = hostWindowSize, host.height > 0 {
                maxHeight = min(480, max(340, floor(host.height - 140)))
            } else {
                maxHeight = 380
            }
            return NSSize(width: width, height: min(maxHeight, 380))
        }
    }

    public override func loadView() {
        let root = KanbanSheetContainerView()
        root.onCommandReturn = { [weak self] in self?.submitAction() }
        root.onEscape = { [weak self] in self?.cancelAction() }
        root.onToggleEdit = { [weak self] in
            guard let self, self.existing != nil, self.selectedTab == .task else { return }
            self.toggleRequestEditMode()
        }
        root.setAccessibilityRole(.sheet)
        root.setAccessibilityLabel(existing == nil ? "New Task" : "Edit Task")
        root.setAccessibilityIdentifier("kanban.sheet")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        let outerHorizontal: CGFloat = 18
        let outerTop: CGFloat = 16
        let outerBottom: CGFloat = 16
        let stackSpacing: CGFloat = 10

        // Compute provisional width first so Markdown & message boxes measure against the real text width.
        let initialWidth = Self.preferredSheetSize(
            isExisting: existing != nil,
            hostWindowSize: hostWindowSize,
            estimatedBodyHeight: 0,
            extraChromeHeight: 0
        ).width
        let innerContentWidth = initialWidth - outerHorizontal * 2

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = stackSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        var extraChromeHeight: CGFloat = outerTop + outerBottom
        var arrangedCount = 0
        func addRow(_ subview: NSView, fullWidth: Bool = true, fixedHeight: CGFloat? = nil) {
            stack.addArrangedSubview(subview)
            arrangedCount += 1
            if fullWidth {
                subview.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if let fixedHeight {
                extraChromeHeight += fixedHeight
            }
        }

        // Row 1: Top bar — Project selector + Status segmented pill (+ Edit/Preview toggle on existing cards)
        configureProjectPopup()
        projectPopup.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        projectPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        projectPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 210).isActive = true

        statusPicker.setAccessibilityIdentifier("kanban.sheet.status")
        statusPicker.setContentHuggingPriority(.required, for: .horizontal)
        statusPicker.setContentCompressionResistancePriority(.required, for: .horizontal)

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.addArrangedSubview(projectPopup)
        topRow.addArrangedSubview(statusPicker)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topRow.addArrangedSubview(topSpacer)

        let hasLinkedJob = existing?.jobID != nil

        if existing != nil && !hasLinkedJob {
            editToggleButton.setAccessibilityIdentifier("kanban.sheet.toggleEdit")
            editToggleButton.target = self
            editToggleButton.action = #selector(toggleRequestEditModeAction)
            editToggleButton.setContentHuggingPriority(.required, for: .horizontal)
            editToggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            topRow.addArrangedSubview(editToggleButton)
        }
        topRow.setContentHuggingPriority(.required, for: .vertical)
        topRow.setContentCompressionResistancePriority(.required, for: .vertical)
        addRow(topRow, fullWidth: true, fixedHeight: 34)

        if hasLinkedJob {
            let picker = SegmentedPill(
                [("Tâche", "doc.text"), ("Activité", "waveform.path.ecg")],
                selected: selectedTab.rawValue,
                label: "View"
            )
            picker.setAccessibilityIdentifier("kanban.sheet.viewMode")
            picker.setContentHuggingPriority(.required, for: .horizontal)
            picker.setContentCompressionResistancePriority(.required, for: .horizontal)
            picker.onChange = { [weak self] index in
                guard let self, let tab = KanbanSheetTab(rawValue: index) else { return }
                self.selectTab(tab)
            }
            viewModePicker = picker

            editToggleButton.setAccessibilityIdentifier("kanban.sheet.toggleEdit")
            editToggleButton.target = self
            editToggleButton.action = #selector(toggleRequestEditModeAction)
            editToggleButton.setContentHuggingPriority(.required, for: .horizontal)
            editToggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)

            let barSpacer = NSView()
            barSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            barSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            var modeViews: [NSView] = [picker, barSpacer]
            if existing?.canResumeBlocked == true {
                configureResumeBlockedButton()
                modeViews.append(resumeBlockedButton)
            } else if existing?.supportsCardPause == true {
                configurePauseToggleButton()
                modeViews.append(pauseToggleButton)
            }
            modeViews.append(editToggleButton)

            let modeRow = NSStackView(views: modeViews)
            modeRow.orientation = .horizontal
            modeRow.alignment = .centerY
            modeRow.spacing = 8
            modeRow.setContentHuggingPriority(.required, for: .vertical)
            modeRow.setContentCompressionResistancePriority(.required, for: .vertical)
            addRow(modeRow, fullWidth: true, fixedHeight: 32)
        }

        // Optional urgent agent message right below the top bar so it is never missed
        if let existing, existing.hasAttentionState, let message = existing.error, !message.isEmpty {
            let (messageBox, messageHeight) = makeAgentMessageBox(message, contentWidth: innerContentWidth)
            messageBox.setContentHuggingPriority(.required, for: .vertical)
            messageBox.setContentCompressionResistancePriority(.required, for: .vertical)
            addRow(messageBox, fullWidth: true, fixedHeight: messageHeight)
        }

        // Main task content area (hero flexible region: Markdown preview / Edit, or live Agent Activity when linked to a job)
        let requestMinHeight: CGFloat = hasLinkedJob ? 220 : (existing != nil ? 180 : 160)
        let editScroll = makeMultilineScrollView(
            for: requestView,
            placeholder: "Describe the task…",
            value: existing?.requestText ?? "",
            identifier: "kanban.sheet.request",
            label: "Task",
            help: "Enter the task request. Press Command-Return to save, Tab to move to the next control.",
            minHeight: requestMinHeight - 4,
            fontSize: 13.5,
            inset: NSSize(width: 10, height: 10)
        )
        requestScroll = editScroll
        requestView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            self.setFrameFocused(self.requestFrame, focused: focused)
        }

        WorkspaceTheme.fill(requestFrame, color: WorkspaceTheme.sidebar)
        setFrameFocused(requestFrame, focused: false)
        requestFrame.layer?.cornerRadius = 8
        requestFrame.translatesAutoresizingMaskIntoConstraints = false

        editScroll.translatesAutoresizingMaskIntoConstraints = false
        requestFrame.addSubview(editScroll)
        NSLayoutConstraint.activate([
            editScroll.leadingAnchor.constraint(equalTo: requestFrame.leadingAnchor, constant: 2),
            editScroll.trailingAnchor.constraint(equalTo: requestFrame.trailingAnchor, constant: -2),
            editScroll.topAnchor.constraint(equalTo: requestFrame.topAnchor, constant: 2),
            editScroll.bottomAnchor.constraint(equalTo: requestFrame.bottomAnchor, constant: -2),
        ])

        var estimatedBodyHeight: CGFloat = 0
        if existing != nil {
            let markdownScroll = makeMarkdownScrollView(
                for: requestMarkdownView,
                identifier: "kanban.sheet.preview",
                label: "Task",
                inset: NSSize(width: 14, height: 12)
            )
            requestMarkdownScroll = markdownScroll
            markdownScroll.translatesAutoresizingMaskIntoConstraints = false
            requestFrame.addSubview(markdownScroll)
            NSLayoutConstraint.activate([
                markdownScroll.leadingAnchor.constraint(equalTo: requestFrame.leadingAnchor, constant: 2),
                markdownScroll.trailingAnchor.constraint(equalTo: requestFrame.trailingAnchor, constant: -2),
                markdownScroll.topAnchor.constraint(equalTo: requestFrame.topAnchor, constant: 2),
                markdownScroll.bottomAnchor.constraint(equalTo: requestFrame.bottomAnchor, constant: -2),
            ])
            let rendered = refreshMarkdownPreview()
            estimatedBodyHeight = KanbanMarkdownRenderer.measuredHeight(
                for: rendered,
                width: innerContentWidth - 4,
                inset: NSSize(width: 14, height: 12)
            )
        }

        heroContainer.translatesAutoresizingMaskIntoConstraints = false
        heroContainer.setContentHuggingPriority(.init(200), for: .vertical)
        heroContainer.setContentCompressionResistancePriority(.init(250), for: .vertical)
        heroContainer.addSubview(requestFrame)
        NSLayoutConstraint.activate([
            heroContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: requestMinHeight),
            requestFrame.leadingAnchor.constraint(equalTo: heroContainer.leadingAnchor),
            requestFrame.trailingAnchor.constraint(equalTo: heroContainer.trailingAnchor),
            requestFrame.topAnchor.constraint(equalTo: heroContainer.topAnchor),
            requestFrame.bottomAnchor.constraint(equalTo: heroContainer.bottomAnchor),
        ])

        if let jobID = existing?.jobID {
            let activity = KanbanAgentActivityView(
                jobID: jobID,
                prURLs: existing?.effectivePRURLs ?? [],
                sfHomeURL: sfHomeURL,
                target: machineTarget,
                remoteBridge: remoteBridge
            )
            activity.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }
            heroContainer.addSubview(activity)
            NSLayoutConstraint.activate([
                activity.leadingAnchor.constraint(equalTo: heroContainer.leadingAnchor),
                activity.trailingAnchor.constraint(equalTo: heroContainer.trailingAnchor),
                activity.topAnchor.constraint(equalTo: heroContainer.topAnchor),
                activity.bottomAnchor.constraint(equalTo: heroContainer.bottomAnchor),
            ])
            activityView = activity
            if selectedTab == .activity {
                estimatedBodyHeight = max(estimatedBodyHeight, 360)
            }
        }
        addRow(heroContainer, fullWidth: true)

        // Existing-task conversation & compact metadata rows
        if let existing {
            var displayedReplies = existing.replies.map(\.text)
            if displayedReplies.isEmpty, let pending = existing.reviewFeedback, !pending.isEmpty {
                displayedReplies.append(pending)
            }
            if !displayedReplies.isEmpty {
                let (repliesBox, repliesHeight) = makeRepliesBox(displayedReplies, contentWidth: innerContentWidth)
                repliesBox.setContentHuggingPriority(.required, for: .vertical)
                repliesBox.setContentCompressionResistancePriority(.required, for: .vertical)
                addRow(repliesBox, fullWidth: true, fixedHeight: repliesHeight)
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
                minHeight: 56,
                fontSize: 13,
                inset: NSSize(width: 8, height: 7)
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
                feedbackFrame.heightAnchor.constraint(equalToConstant: 60),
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
            feedbackRow.setContentHuggingPriority(.required, for: .vertical)
            feedbackRow.setContentCompressionResistancePriority(.required, for: .vertical)
            addRow(feedbackRow, fullWidth: true, fixedHeight: 60)
            updateFeedbackButton()

            if existing.hasAttentionState && (existing.error ?? "").isEmpty {
                configureField(errorField, placeholder: "Error / Question", identifier: "kanban.sheet.error", value: existing.error ?? "", mono: false)
                let errorFrame = framedField(errorField, height: 30)
                errorFrame.setContentHuggingPriority(.required, for: .vertical)
                addRow(errorFrame, fullWidth: true, fixedHeight: 30)
            }

            // Compact horizontal metadata row: PR URL + Progress (+ Branch when linked + Attention checkbox when active)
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
            refreshOpenPRButton()

            configureField(progressField, placeholder: "Progress", identifier: "kanban.sheet.progress", value: existing.progress ?? "", mono: false)
            let progressFrame = framedField(progressField, height: 30)

            let metaRow = NSStackView()
            metaRow.orientation = .horizontal
            metaRow.alignment = .centerY
            metaRow.spacing = 8
            metaRow.addArrangedSubview(prRow)
            metaRow.addArrangedSubview(progressFrame)

            var branchFrame: NSView?
            if existing.branch != nil || existing.jobID != nil {
                configureField(branchField, placeholder: "Branch", identifier: "kanban.sheet.branch", value: existing.branch ?? "", mono: true)
                let frame = framedField(branchField, height: 30)
                metaRow.addArrangedSubview(frame)
                branchFrame = frame
            }

            if existing.hasAttentionState {
                attentionCheckbox.state = existing.needsAttention ? .on : .off
                attentionCheckbox.font = WorkspaceTheme.ui(12.5)
                attentionCheckbox.setAccessibilityLabel("Needs attention")
                attentionCheckbox.setAccessibilityIdentifier("kanban.sheet.attention")
                attentionCheckbox.setContentHuggingPriority(.required, for: .horizontal)
                attentionCheckbox.setContentCompressionResistancePriority(.required, for: .horizontal)
                metaRow.addArrangedSubview(attentionCheckbox)
            }

            let prWidthRatio = prRow.widthAnchor.constraint(
                equalTo: progressFrame.widthAnchor,
                multiplier: branchFrame != nil ? 1.25 : 1.15
            )
            prWidthRatio.priority = .init(600)
            prWidthRatio.isActive = true
            if let branchFrame {
                let branchRatio = branchFrame.widthAnchor.constraint(equalTo: progressFrame.widthAnchor)
                branchRatio.priority = .init(600)
                branchRatio.isActive = true
            }

            metaRow.setContentHuggingPriority(.required, for: .vertical)
            metaRow.setContentCompressionResistancePriority(.required, for: .vertical)
            addRow(metaRow, fullWidth: true, fixedHeight: 30)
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
            if !hasLinkedJob && existing?.canResumeBlocked == true {
                configureResumeBlockedButton()
                actions.addArrangedSubview(resumeBlockedButton)
            } else if !hasLinkedJob && existing?.supportsCardPause == true {
                configurePauseToggleButton()
                actions.addArrangedSubview(pauseToggleButton)
            }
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
        actions.setContentHuggingPriority(.required, for: .vertical)
        actions.setContentCompressionResistancePriority(.required, for: .vertical)
        addRow(actions, fullWidth: true, fixedHeight: 30)

        extraChromeHeight += CGFloat(max(0, arrangedCount - 1)) * stackSpacing

        targetSheetSize = Self.preferredSheetSize(
            isExisting: existing != nil,
            hostWindowSize: hostWindowSize,
            estimatedBodyHeight: estimatedBodyHeight,
            extraChromeHeight: extraChromeHeight
        )
        minSheetSize = existing != nil
            ? NSSize(width: 680, height: min(440, targetSheetSize.height))
            : NSSize(width: 620, height: 320)

        let preferredWidth = root.widthAnchor.constraint(equalToConstant: targetSheetSize.width)
        preferredWidth.priority = NSLayoutConstraint.Priority(240)
        let preferredHeight = root.heightAnchor.constraint(equalToConstant: targetSheetSize.height)
        preferredHeight.priority = NSLayoutConstraint.Priority(240)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: minSheetSize.width),
            root.heightAnchor.constraint(greaterThanOrEqualToConstant: minSheetSize.height),
            preferredWidth,
            preferredHeight,
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: outerHorizontal),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -outerHorizontal),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: outerTop),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -outerBottom),
        ])

        applyRequestDisplayMode(focus: false)
        applyTabMode(startPollingIfVisible: false)
        updateSubmitState()
        view = root
    }

    public override func viewWillAppear() {
        super.viewWillAppear()
        if let window = view.window, !didConfigureWindow {
            didConfigureWindow = true
            window.styleMask.insert(.resizable)
            window.contentMinSize = minSheetSize
            if abs(window.contentLayoutRect.width - targetSheetSize.width) > 2 ||
               abs(window.contentLayoutRect.height - targetSheetSize.height) > 2 {
                window.setContentSize(targetSheetSize)
            }
        }
        if selectedTab == .activity {
            activityView?.startPolling()
        }
    }

    public override func viewWillDisappear() {
        super.viewWillDisappear()
        activityView?.stopPolling()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        let initial: NSView
        if existing == nil {
            initial = requestView
        } else if selectedTab == .activity, let activity = activityView {
            initial = activity.markdownView
        } else if focusReply || existing?.canSendFeedback == true {
            initial = feedbackView
        } else {
            initial = isEditingRequest ? requestView : requestMarkdownView
        }
        view.window?.initialFirstResponder = initial
        view.window?.makeFirstResponder(initial)
    }

    public func selectTab(_ tab: KanbanSheetTab, synchronous: Bool = false) {
        let effective: KanbanSheetTab = (activityView != nil) ? tab : .task
        selectedTab = effective
        if let viewModePicker, viewModePicker.selectedIndex != effective.rawValue {
            viewModePicker.selectedIndex = effective.rawValue
        }
        applyTabMode(startPollingIfVisible: !synchronous)
        if synchronous && effective == .activity {
            activityView?.reloadSynchronously()
        }
    }

    private func applyTabMode(startPollingIfVisible: Bool) {
        let showingActivity = (selectedTab == .activity && activityView != nil)
        requestFrame.isHidden = showingActivity
        activityView?.isHidden = !showingActivity
        if existing != nil {
            editToggleButton.isHidden = showingActivity
        }
        if showingActivity {
            if startPollingIfVisible {
                activityView?.startPolling()
            }
        } else {
            activityView?.stopPolling()
        }
        rebuildKeyViewLoop()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        if let editScroll = requestScroll {
            let minH = max(120, editScroll.contentSize.height)
            if abs(requestView.minSize.height - minH) > 1 {
                requestView.minSize = NSSize(width: 0, height: minH)
            }
        }
        if let markdownScroll = requestMarkdownScroll {
            let minH = max(120, markdownScroll.contentSize.height)
            if abs(requestMarkdownView.minSize.height - minH) > 1 {
                requestMarkdownView.minSize = NSSize(width: 0, height: minH)
            }
        }
    }

    public func setEditingRequest(_ editing: Bool, focus: Bool = true) {
        guard existing != nil else { return }
        isEditingRequest = editing
        applyRequestDisplayMode(focus: focus)
    }

    public func toggleRequestEditMode() {
        setEditingRequest(!isEditingRequest, focus: true)
    }

    @objc private func toggleRequestEditModeAction() {
        toggleRequestEditMode()
    }

    private func applyRequestDisplayMode(focus: Bool) {
        if existing == nil {
            requestScroll?.isHidden = false
            requestMarkdownScroll?.isHidden = true
            rebuildKeyViewLoop()
            return
        }

        if isEditingRequest {
            requestMarkdownScroll?.isHidden = true
            requestScroll?.isHidden = false
            editToggleButton.symbolName = "eye"
            editToggleButton.title = "Preview"
            editToggleButton.toolTip = "Preview Markdown (⌘E)"
            editToggleButton.setAccessibilityLabel("Preview Markdown")
            editToggleButton.emphasized = true
            if focus {
                view.window?.makeFirstResponder(requestView)
            }
        } else {
            _ = refreshMarkdownPreview()
            requestScroll?.isHidden = true
            requestMarkdownScroll?.isHidden = false
            setFrameFocused(requestFrame, focused: false)
            editToggleButton.symbolName = "pencil"
            editToggleButton.title = "Edit"
            editToggleButton.toolTip = "Edit task (⌘E)"
            editToggleButton.setAccessibilityLabel("Edit task")
            editToggleButton.emphasized = false
            if focus {
                view.window?.makeFirstResponder(requestMarkdownView)
            }
        }
        rebuildKeyViewLoop()
    }

    @discardableResult
    private func refreshMarkdownPreview() -> NSAttributedString {
        let rendered = KanbanMarkdownRenderer.render(requestView.string)
        requestMarkdownView.textStorage?.setAttributedString(rendered)
        requestMarkdownView.needsDisplay = true
        return rendered
    }

    private func rebuildKeyViewLoop() {
        var keyLoop: [NSView] = [projectPopup] + statusPicker.buttons
        if let viewModePicker {
            keyLoop.append(contentsOf: viewModePicker.buttons)
        }
        if existing != nil && selectedTab == .task {
            keyLoop.append(editToggleButton)
        }
        if selectedTab == .activity, let activityView {
            keyLoop.append(activityView.isRawMode ? activityView.rawTextView : activityView.markdownView)
        } else {
            keyLoop.append(isEditingRequest ? requestView : requestMarkdownView)
        }
        if existing != nil {
            keyLoop.append(contentsOf: [feedbackView, sendFeedbackButton])
            if errorField.superview != nil {
                keyLoop.append(errorField)
            }
            keyLoop.append(contentsOf: [prURLField, openPRButton, progressField])
            if branchField.superview != nil {
                keyLoop.append(branchField)
            }
            if attentionCheckbox.superview != nil {
                keyLoop.append(attentionCheckbox)
            }
            if let deleteButton {
                keyLoop.append(deleteButton)
            }
        }
        keyLoop.append(contentsOf: [cancelButton, submitButton])
        for index in keyLoop.indices {
            keyLoop[index].nextKeyView = keyLoop[(index + 1) % keyLoop.count]
        }
    }

    private func makeMarkdownScrollView(
        for textView: KanbanMarkdownTextView,
        identifier: String,
        label: String,
        inset: NSSize
    ) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.textContainerInset = inset
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 120)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.linkTextAttributes = [
            .foregroundColor: WorkspaceTheme.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        textView.delegate = self
        textView.setAccessibilityLabel(label)
        textView.setAccessibilityIdentifier(identifier)
        scroll.documentView = textView
        return scroll
    }

    private func makeMultilineScrollView(
        for textView: KanbanRequestTextView,
        placeholder: String,
        value: String,
        identifier: String,
        label: String,
        help: String,
        minHeight: CGFloat,
        fontSize: CGFloat = 13,
        inset: NSSize = NSSize(width: 6, height: 7)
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
        textView.font = WorkspaceTheme.ui(fontSize)
        textView.textColor = WorkspaceTheme.text
        textView.insertionPointColor = WorkspaceTheme.spark
        textView.drawsBackground = false
        textView.textContainerInset = inset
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

    private func makeAgentMessageBox(_ message: String, contentWidth: CGFloat) -> (NSView, CGFloat) {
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

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let rendered = KanbanMarkdownRenderer.render(
            message,
            style: .init(baseFontSize: 12.5, treatFirstLineAsTitle: false, textColor: WorkspaceTheme.text)
        )
        agentMessageView.isEditable = false
        agentMessageView.isSelectable = true
        agentMessageView.isRichText = true
        agentMessageView.drawsBackground = false
        agentMessageView.textContainerInset = NSSize(width: 0, height: 1)
        agentMessageView.textContainer?.lineFragmentPadding = 0
        agentMessageView.isVerticallyResizable = true
        agentMessageView.isHorizontallyResizable = false
        agentMessageView.autoresizingMask = [.width]
        agentMessageView.minSize = NSSize(width: 0, height: 20)
        agentMessageView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        agentMessageView.textContainer?.widthTracksTextView = true
        agentMessageView.linkTextAttributes = [
            .foregroundColor: WorkspaceTheme.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        agentMessageView.delegate = self
        agentMessageView.textStorage?.setAttributedString(rendered)
        agentMessageView.setAccessibilityLabel("Agent message")
        agentMessageView.setAccessibilityIdentifier("kanban.sheet.agentMessage")
        scroll.documentView = agentMessageView
        box.addSubview(scroll)

        let textWidth = max(240, contentWidth - 44)
        let measured = KanbanMarkdownRenderer.measuredHeight(for: rendered, width: textWidth, inset: NSSize(width: 0, height: 1))
        let scrollHeight = min(max(ceil(measured) + 4, 22), 160)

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
        return (box, scrollHeight + 18)
    }

    private func makeRepliesBox(_ replies: [String], contentWidth: CGFloat) -> (NSView, CGFloat) {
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

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let combined = replies.map { "↳ \($0)" }.joined(separator: "\n")
        let rendered = KanbanMarkdownRenderer.render(
            combined,
            style: .init(baseFontSize: 12.5, treatFirstLineAsTitle: false, textColor: WorkspaceTheme.text)
        )
        repliesView.isEditable = false
        repliesView.isSelectable = true
        repliesView.isRichText = true
        repliesView.drawsBackground = false
        repliesView.textContainerInset = NSSize(width: 0, height: 1)
        repliesView.textContainer?.lineFragmentPadding = 0
        repliesView.isVerticallyResizable = true
        repliesView.isHorizontallyResizable = false
        repliesView.autoresizingMask = [.width]
        repliesView.minSize = NSSize(width: 0, height: 18)
        repliesView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        repliesView.textContainer?.widthTracksTextView = true
        repliesView.linkTextAttributes = [
            .foregroundColor: WorkspaceTheme.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        repliesView.delegate = self
        repliesView.textStorage?.setAttributedString(rendered)
        repliesView.setAccessibilityLabel("Replies")
        repliesView.setAccessibilityIdentifier("kanban.sheet.replies")
        scroll.documentView = repliesView
        box.addSubview(scroll)

        let textWidth = max(240, contentWidth - 42)
        let measured = KanbanMarkdownRenderer.measuredHeight(for: rendered, width: textWidth, inset: NSSize(width: 0, height: 1))
        let scrollHeight = min(max(ceil(measured) + 4, 20), 130)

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
        return (box, scrollHeight + 16)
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
            if let colorResolver {
                projectPopup.lastItem?.image = colorResolver.color(for: project).swatchImage(size: 8)
            }
        }
        if let existing {
            if let targetID = existing.projectID,
               let index = projects.firstIndex(where: { $0.id == targetID }) {
                projectPopup.selectItem(at: index + 1)
            } else if let path = existing.projectPath,
                      let index = projects.firstIndex(where: {
                          KanbanTicket.standardizedPath($0.path) == KanbanTicket.standardizedPath(path)
                      }) {
                projectPopup.selectItem(at: index + 1)
            } else if let name = existing.displayProjectName,
                      let index = projects.firstIndex(where: {
                          $0.name.caseInsensitiveCompare(name) == .orderedSame
                      }) {
                projectPopup.selectItem(at: index + 1)
            } else if existing.projectPath != nil || existing.projectName != nil {
                let fallbackTitle = existing.displayProjectName ?? existing.projectPath ?? "External Project"
                projectPopup.addItem(withTitle: fallbackTitle)
                projectPopup.lastItem?.representedObject = UnlistedKanbanProject(
                    name: existing.projectName,
                    path: existing.projectPath
                )
                projectPopup.select(projectPopup.lastItem)
            } else {
                projectPopup.selectItem(at: 0)
            }
        } else if let targetID = initialProjectID,
                  let index = projects.firstIndex(where: { $0.id == targetID }) {
            projectPopup.selectItem(at: index + 1)
        } else {
            projectPopup.selectItem(at: 0)
        }
    }

    private func selectedProjectFields() -> (id: UUID?, name: String?, path: String?) {
        if let selectedID = projectPopup.selectedItem?.representedObject as? UUID,
           let project = projects.first(where: { $0.id == selectedID }) {
            return (project.id, project.name, project.path)
        }
        if let unlisted = projectPopup.selectedItem?.representedObject as? UnlistedKanbanProject {
            return (nil, unlisted.name, unlisted.path)
        }
        return (nil, nil, nil)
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

    public func textDidChange(_ notification: Notification) {
        requestView.needsDisplay = true
        feedbackView.needsDisplay = true
        updateSubmitState()
        updateFeedbackButton()
    }

    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url: URL?
        if let direct = link as? URL {
            url = KanbanTicket.validWebURL(direct.absoluteString)
        } else if let raw = link as? String {
            url = KanbanTicket.validWebURL(raw)
        } else {
            url = nil
        }
        guard let url else { return true }
        onOpenURL?(url)
        return true
    }

    public func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let frame = fieldFrames[ObjectIdentifier(field)] else { return }
        setFrameFocused(frame, focused: true)
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let frame = fieldFrames[ObjectIdentifier(field)] else { return }
        setFrameFocused(frame, focused: false)
    }

    public func controlTextDidChange(_ obj: Notification) {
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

    @objc public func sendFeedbackAction() {
        guard let existing else { return }
        guard let feedback = KanbanTicket.cleanedOptional(feedbackView.string) else { return }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let selectedStatus = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        let selectedProject = selectedProjectFields()
        let userExplicitlyChangedStatus = selectedStatus != existing.status
        let isTerminalOrMergeChoice = userExplicitlyChangedStatus && (selectedStatus == .done || selectedStatus == .rejected || selectedStatus == .merge)
        let isRevisionRequest = existing.jobID != nil && existing.status == .review && !existing.hasAttentionState
        let triggersImmediateAgentRun = existing.jobID != nil
            && !isTerminalOrMergeChoice
            && (existing.status == .review || existing.hasAttentionState)
        let dispatchesToAgent = existing.jobID != nil && selectedStatus != .done && selectedStatus != .rejected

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
            let userClearedAttention = existing.needsAttention && !nextNeedsAttention
            if userClearedAttention {
                nextError = nil
            } else if errorField.superview != nil {
                nextError = KanbanTicket.cleanedOptional(errorField.stringValue)
            } else {
                nextError = existing.error
            }
        } else {
            nextNeedsAttention = existing.needsAttention
            nextError = existing.error
        }

        let resolvedPRURL = KanbanTicket.cleanedOptional(prURLField.stringValue)
        let resolvedBranch = branchField.superview != nil ? KanbanTicket.cleanedOptional(branchField.stringValue) : existing.branch
        let changed = Self.diffChangedFields(
            existing: existing,
            status: nextStatus,
            progress: nextProgress,
            prURL: resolvedPRURL,
            branch: resolvedBranch,
            paused: isPaused,
            needsAttention: nextNeedsAttention,
            error: nextError,
            forceStatusAndAttention: triggersImmediateAgentRun
        )

        let newReply = KanbanReply(author: "user", text: feedback)
        let draft = KanbanTicketDraft(
            request: request,
            status: nextStatus,
            projectID: selectedProject.id,
            projectName: selectedProject.name,
            projectPath: selectedProject.path,
            progress: nextProgress,
            prURL: resolvedPRURL,
            branch: resolvedBranch,
            jobID: existing.jobID,
            paused: isPaused,
            needsAttention: nextNeedsAttention,
            error: nextError,
            reviewFeedback: dispatchesToAgent ? KanbanTicket.mergedFeedback(existing.reviewFeedback, appending: feedback) : nil,
            addedReply: newReply,
            changedFields: changed
        )
        dismissIfPresented()
        onSubmit?(draft)
    }

    private static func diffChangedFields(
        existing: KanbanTicket,
        status: KanbanStatus,
        progress: String?,
        prURL: String?,
        branch: String?,
        paused: Bool,
        needsAttention: Bool,
        error: String?,
        forceStatusAndAttention: Bool = false
    ) -> Set<String> {
        var changed: Set<String> = []
        if forceStatusAndAttention || status != existing.status { changed.insert("status") }
        if forceStatusAndAttention || progress != KanbanTicket.cleanedOptional(existing.progress) { changed.insert("progress") }
        if prURL != KanbanTicket.cleanedOptional(existing.prURL) { changed.insert("pr_url") }
        if branch != KanbanTicket.cleanedOptional(existing.branch) { changed.insert("branch") }
        if paused != existing.paused { changed.insert("paused") }
        if forceStatusAndAttention || needsAttention != existing.needsAttention { changed.insert("needs_attention") }
        if forceStatusAndAttention || error != KanbanTicket.cleanedOptional(existing.error) { changed.insert("error") }
        return changed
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

    private func configureResumeBlockedButton() {
        resumeBlockedButton.setAccessibilityIdentifier("kanban.sheet.resume")
        resumeBlockedButton.setAccessibilityLabel("Reprendre")
        resumeBlockedButton.target = self
        resumeBlockedButton.action = #selector(resumeBlockedAction)
        resumeBlockedButton.setContentHuggingPriority(.required, for: .horizontal)
        resumeBlockedButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @objc public func resumeBlockedAction() {
        guard let existing else { return }
        let id = existing.id
        dismissIfPresented()
        onResume?(id)
    }

    private func configurePauseToggleButton() {
        pauseToggleButton.setAccessibilityIdentifier("kanban.sheet.pause")
        pauseToggleButton.target = self
        pauseToggleButton.action = #selector(togglePauseAction)
        pauseToggleButton.setContentHuggingPriority(.required, for: .horizontal)
        pauseToggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        updatePauseToggleButton()
    }

    private func updatePauseToggleButton() {
        if isPaused {
            pauseToggleButton.symbolName = "play.fill"
            pauseToggleButton.title = "Reprendre"
            pauseToggleButton.emphasized = true
            pauseToggleButton.toolTip = "Reprendre cette tâche"
            pauseToggleButton.setAccessibilityLabel("Resume task")
        } else {
            pauseToggleButton.symbolName = "pause.fill"
            pauseToggleButton.title = "Pause"
            pauseToggleButton.emphasized = false
            pauseToggleButton.toolTip = "Mettre cette tâche en pause (stoppe le pipeline)"
            pauseToggleButton.setAccessibilityLabel("Pause task")
        }
    }

    @objc public func togglePauseAction() {
        guard let existing else { return }
        isPaused.toggle()
        updatePauseToggleButton()
        let selectedStatus = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        if isPaused {
            progressField.stringValue = selectedStatus == .merge ? "En pause · Fusion" : "En pause"
        } else {
            let current = progressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if current == "En pause" || current == "En pause · Fusion" || current == "En pause · Échec" {
                progressField.stringValue = ""
            }
        }
        onTogglePause?(existing.id, isPaused)
    }

    @objc public func submitAction() {
        if existing != nil, KanbanTicket.cleanedOptional(feedbackView.string) != nil {
            sendFeedbackAction()
            return
        }
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let status = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        let selectedProject = selectedProjectFields()

        let resolvedNeedsAttention = existing?.hasAttentionState == true
            ? (attentionCheckbox.state == .on)
            : (existing?.needsAttention ?? false)
        let resolvedError: String?
        if let existing, existing.hasAttentionState {
            let userClearedAttention = existing.needsAttention && !resolvedNeedsAttention
            if userClearedAttention {
                resolvedError = nil
            } else if errorField.superview != nil {
                resolvedError = KanbanTicket.cleanedOptional(errorField.stringValue)
            } else {
                resolvedError = existing.error
            }
        } else {
            resolvedError = existing?.error
        }

        let resolvedProgress = existing == nil ? nil : KanbanTicket.cleanedOptional(progressField.stringValue)
        let resolvedPRURL = existing == nil ? nil : KanbanTicket.cleanedOptional(prURLField.stringValue)
        let resolvedBranch = existing == nil ? nil : (branchField.superview != nil ? KanbanTicket.cleanedOptional(branchField.stringValue) : existing?.branch)
        let changed = existing.map {
            Self.diffChangedFields(
                existing: $0,
                status: status,
                progress: resolvedProgress,
                prURL: resolvedPRURL,
                branch: resolvedBranch,
                paused: isPaused,
                needsAttention: resolvedNeedsAttention,
                error: resolvedError
            )
        }

        let draft = KanbanTicketDraft(
            request: request,
            status: status,
            projectID: selectedProject.id,
            projectName: selectedProject.name,
            projectPath: selectedProject.path,
            progress: resolvedProgress,
            prURL: resolvedPRURL,
            branch: resolvedBranch,
            jobID: existing?.jobID,
            paused: isPaused,
            needsAttention: resolvedNeedsAttention,
            error: resolvedError,
            reviewFeedback: nil,
            changedFields: changed
        )
        dismissIfPresented()
        onSubmit?(draft)
    }
}

public final class KanbanRequestTextView: NSTextView {
    public var placeholder: String = "" { didSet { needsDisplay = true } }
    public var onFocusChanged: ((Bool) -> Void)?
    public var onReturnSubmit: (() -> Void)?

    public override var string: String {
        didSet { needsDisplay = true }
    }

    public override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChanged?(true) }
        return accepted
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    public override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    public override func insertNewline(_ sender: Any?) {
        let modifiers = NSApp?.currentEvent?.modifierFlags.intersection([.shift, .option, .control, .command]) ?? []
        if let onReturnSubmit, modifiers.isEmpty {
            onReturnSubmit()
            return
        }
        super.insertNewline(sender)
    }

    public override func insertTab(_ sender: Any?) {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            super.insertTab(sender)
            return
        }
        window?.selectNextKeyView(self)
    }

    public override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }

    public override func draw(_ dirtyRect: NSRect) {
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
    var onToggleEdit: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            onCommandReturn?()
            return true
        }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "e" {
            onToggleEdit?()
            return true
        }
        if modifiers.isEmpty, event.keyCode == 53 {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class UnlistedKanbanProject: NSObject {
    let name: String?
    let path: String?

    init(name: String?, path: String?) {
        self.name = name
        self.path = path
    }
}
