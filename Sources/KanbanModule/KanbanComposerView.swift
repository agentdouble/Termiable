import AppUI
import AppKit

/// Card-sized form placed at the top of a column: Return creates the task, Escape gives up.
public final class KanbanComposerView: NSView {
    public let status: KanbanStatus
    var onCreate: ((KanbanTicketDraft) -> Void)?
    var onCancel: (() -> Void)?

    private let box = KanbanTextBox(placeholder: "Décrire la tâche", identifier: "kanban.composer.request")
    public let project = KanbanProjectMenu(identifier: "kanban.composer.project")
    public let cancelButton = WorkspaceButton("Annuler")
    public let createButton = WorkspaceButton("Créer", emphasized: true)
    public var requestView: KanbanRequestTextView { box.textView }
    var keyViews: [NSView] { [requestView, project.popup, cancelButton, createButton] }

    init(status: KanbanStatus) {
        self.status = status
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        setAccessibilityRole(.group)
        setAccessibilityLabel("Nouvelle tâche dans \(status.title)")
        setAccessibilityIdentifier("kanban.composer")

        requestView.onReturnSubmit = { [weak self] in self?.create() }
        requestView.onCancel = { [weak self] in self?.onCancel?() }
        requestView.onChange = { [weak self] in self?.updateCreateButton() }
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        createButton.target = self
        createButton.action = #selector(create)
        updateCreateButton()

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancelButton, createButton])
        buttons.spacing = 6
        let stack = NSStackView(views: [box, project.popup, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            box.widthAnchor.constraint(equalTo: stack.widthAnchor),
            box.heightAnchor.constraint(equalToConstant: 70),
            project.popup.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    public required init?(coder: NSCoder) { nil }

    public override func cancelOperation(_ sender: Any?) { onCancel?() }

    private func updateCreateButton() {
        createButton.isEnabled = !KanbanTicket.splitRequest(requestView.string).title.isEmpty
    }

    @objc private func cancel() { onCancel?() }

    @objc public func create() {
        let request = requestView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !KanbanTicket.splitRequest(request).title.isEmpty else { return }
        let selected = project.selection
        onCreate?(KanbanTicketDraft(
            request: request, status: status,
            projectID: selected.id, projectName: selected.name, projectPath: selected.path,
            needsAttention: false
        ))
    }
}
