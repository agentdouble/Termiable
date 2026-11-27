import AppKit

struct KanbanProjectOption: Equatable {
    let id: UUID
    let name: String
    let path: String
}

struct KanbanTicketDraft: Equatable {
    var title: String
    var description: String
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
}

final class KanbanTicketSheet: NSViewController, NSTextFieldDelegate {
    private let existing: KanbanTicket?
    private let projects: [KanbanProjectOption]
    private let initialStatus: KanbanStatus
    private let initialProjectID: UUID?

    var onSubmit: ((KanbanTicketDraft) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    private let titleField = NSTextField()
    private let descriptionView = NSTextView()
    private let projectPopup = NSPopUpButton()
    private let statusPicker: SegmentedPill
    private let progressField = NSTextField()
    private let prURLField = NSTextField()
    private let openPRButton = WorkspaceButton(symbol: "arrow.up.right", help: "Open PR", symbolSize: 11)
    private let branchField = NSTextField()
    private let errorField = NSTextField()
    private let attentionCheckbox = NSButton(checkboxWithTitle: "Attention", target: nil, action: nil)
    private let submitButton: WorkspaceButton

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
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = KanbanSheetContainerView()
        root.onCommandReturn = { [weak self] in self?.submitAction() }
        root.onEscape = { [weak self] in self?.cancelAction() }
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

        // Title input
        configureField(titleField, placeholder: "Title", value: existing?.title ?? "", mono: false)
        titleField.delegate = self
        titleField.target = self
        titleField.action = #selector(submitAction)
        let titleFrame = framedField(titleField, height: 32)
        stack.addArrangedSubview(titleFrame)
        titleFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Details / prompt input
        let descScroll = NSScrollView()
        descScroll.drawsBackground = false
        descScroll.hasVerticalScroller = true
        descScroll.autohidesScrollers = true
        descScroll.borderType = .noBorder

        descriptionView.isRichText = false
        descriptionView.importsGraphics = false
        descriptionView.isAutomaticQuoteSubstitutionEnabled = false
        descriptionView.isAutomaticDashSubstitutionEnabled = false
        descriptionView.font = WorkspaceTheme.ui(12.5)
        descriptionView.textColor = WorkspaceTheme.text
        descriptionView.insertionPointColor = WorkspaceTheme.spark
        descriptionView.drawsBackground = false
        descriptionView.textContainerInset = NSSize(width: 6, height: 7)
        descriptionView.isVerticallyResizable = true
        descriptionView.isHorizontallyResizable = false
        descriptionView.autoresizingMask = [.width]
        descriptionView.textContainer?.widthTracksTextView = true
        descriptionView.string = existing?.description ?? ""
        descriptionView.setAccessibilityLabel("Details")
        descScroll.documentView = descriptionView

        let descFrame = NSView()
        WorkspaceTheme.fill(descFrame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(descFrame, color: WorkspaceTheme.border)
        descFrame.layer?.borderWidth = 1
        descFrame.layer?.cornerRadius = 6
        descScroll.translatesAutoresizingMaskIntoConstraints = false
        descFrame.addSubview(descScroll)
        NSLayoutConstraint.activate([
            descFrame.heightAnchor.constraint(equalToConstant: 92),
            descScroll.leadingAnchor.constraint(equalTo: descFrame.leadingAnchor, constant: 2),
            descScroll.trailingAnchor.constraint(equalTo: descFrame.trailingAnchor, constant: -2),
            descScroll.topAnchor.constraint(equalTo: descFrame.topAnchor, constant: 2),
            descScroll.bottomAnchor.constraint(equalTo: descFrame.bottomAnchor, constant: -2),
        ])
        stack.addArrangedSubview(descFrame)
        descFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Project selector + Status segmented control
        configureProjectPopup()
        stack.addArrangedSubview(projectPopup)
        projectPopup.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(statusPicker)

        // Editable agent/PR metadata in edit mode
        if let existing {
            configureField(progressField, placeholder: "Progress", value: existing.progress ?? "", mono: false)
            let progressFrame = framedField(progressField, height: 28)
            stack.addArrangedSubview(progressFrame)
            progressFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            configureField(prURLField, placeholder: "PR URL", value: existing.prURL ?? existing.effectivePRURLs.first ?? "", mono: true)
            prURLField.delegate = self
            let prFrame = framedField(prURLField, height: 28)
            openPRButton.target = self
            openPRButton.action = #selector(openPR)
            let prRow = NSStackView(views: [prFrame, openPRButton])
            prRow.orientation = .horizontal
            prRow.alignment = .centerY
            prRow.spacing = 6
            NSLayoutConstraint.activate([
                openPRButton.widthAnchor.constraint(equalToConstant: 28),
                openPRButton.heightAnchor.constraint(equalToConstant: 28),
            ])
            stack.addArrangedSubview(prRow)
            prRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            refreshOpenPRButton()

            if existing.branch != nil || existing.jobID != nil {
                configureField(branchField, placeholder: "Branch", value: existing.branch ?? "", mono: true)
                let branchFrame = framedField(branchField, height: 28)
                stack.addArrangedSubview(branchFrame)
                branchFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            if existing.hasAttentionState {
                configureField(errorField, placeholder: "Error / Question", value: existing.error ?? "", mono: false)
                let errorFrame = framedField(errorField, height: 28)
                stack.addArrangedSubview(errorFrame)
                errorFrame.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

                attentionCheckbox.state = existing.needsAttention ? .on : .off
                attentionCheckbox.font = WorkspaceTheme.ui(12)
                stack.addArrangedSubview(attentionCheckbox)
            }
        }

        // Actions row
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8

        if existing != nil {
            let deleteButton = WorkspaceButton("Delete")
            deleteButton.target = self
            deleteButton.action = #selector(deleteAction)
            actions.addArrangedSubview(deleteButton)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actions.addArrangedSubview(spacer)

        let cancelButton = WorkspaceButton("Cancel")
        cancelButton.target = self
        cancelButton.action = #selector(cancelAction)
        submitButton.target = self
        submitButton.action = #selector(submitAction)
        actions.addArrangedSubview(cancelButton)
        actions.addArrangedSubview(submitButton)

        stack.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        updateSubmitState()
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(titleField)
    }

    private func configureProjectPopup() {
        projectPopup.removeAllItems()
        projectPopup.setAccessibilityLabel("Project")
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

    private func configureField(_ field: NSTextField, placeholder: String, value: String, mono: Bool) {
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
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: font,
            .foregroundColor: WorkspaceTheme.muted,
        ])
        field.setAccessibilityLabel(placeholder)
    }

    private func framedField(_ field: NSTextField, height: CGFloat) -> NSView {
        let frame = NSView()
        WorkspaceTheme.fill(frame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(frame, color: WorkspaceTheme.border)
        frame.layer?.borderWidth = 1
        frame.layer?.cornerRadius = 6
        field.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(field)
        NSLayoutConstraint.activate([
            frame.heightAnchor.constraint(equalToConstant: height),
            field.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: 9),
            field.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -9),
            field.centerYAnchor.constraint(equalTo: frame.centerYAnchor),
        ])
        return frame
    }

    func controlTextDidChange(_ obj: Notification) {
        updateSubmitState()
        refreshOpenPRButton()
    }

    private func updateSubmitState() {
        submitButton.isEnabled = !KanbanTicket.cleanedTitle(titleField.stringValue).isEmpty
    }

    private func refreshOpenPRButton() {
        openPRButton.isEnabled = KanbanTicket.validWebURL(prURLField.stringValue) != nil
    }

    @objc private func openPR() {
        guard let url = KanbanTicket.validWebURL(prURLField.stringValue) else { return }
        onOpenURL?(url)
    }

    @objc private func cancelAction() {
        dismiss(nil)
    }

    @objc private func deleteAction() {
        guard let existing else { return }
        let id = existing.id
        dismiss(nil)
        onDelete?(id)
    }

    @objc private func submitAction() {
        let title = KanbanTicket.cleanedTitle(titleField.stringValue)
        guard !title.isEmpty else { return }
        let status = KanbanStatus.allCases[min(statusPicker.selectedIndex, KanbanStatus.allCases.count - 1)]
        let selectedProjectID = projectPopup.selectedItem?.representedObject as? UUID
        let selectedProject = projects.first { $0.id == selectedProjectID }

        let draft = KanbanTicketDraft(
            title: title,
            description: descriptionView.string.trimmingCharacters(in: .whitespacesAndNewlines),
            status: status,
            projectID: selectedProject?.id,
            projectName: selectedProject?.name ?? (selectedProjectID == nil ? nil : existing?.projectName),
            projectPath: selectedProject?.path ?? (selectedProjectID == nil ? nil : existing?.projectPath),
            progress: existing == nil ? nil : KanbanTicket.cleanedOptional(progressField.stringValue),
            prURL: existing == nil ? nil : KanbanTicket.cleanedOptional(prURLField.stringValue),
            branch: existing == nil ? nil : (branchField.superview != nil ? KanbanTicket.cleanedOptional(branchField.stringValue) : existing?.branch),
            jobID: existing?.jobID,
            needsAttention: existing?.hasAttentionState == true ? (attentionCheckbox.state == .on) : (existing?.needsAttention ?? false),
            error: existing?.hasAttentionState == true ? KanbanTicket.cleanedOptional(errorField.stringValue) : existing?.error
        )
        dismiss(nil)
        onSubmit?(draft)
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
