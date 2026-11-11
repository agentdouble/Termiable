import AppKit

struct SessionPresentation {
    let label: String
    let symbol: String
    let color: NSColor
}

final class WorkspaceDetail: NSViewController {
    private let heading = WorkspaceTheme.label("", size: 13, weight: .semibold)
    private let status = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let action = WorkspaceButton()
    private let body = NSView()
    private let placeholderTitle = WorkspaceTheme.label("", size: 17, weight: .medium)
    private let placeholderAction = WorkspaceButton(emphasized: true)
    private let cancel = WorkspaceButton("Cancel")
    private let browse = WorkspaceButton("Browse…")
    private let nameField = NSTextField()
    private let placeholder = NSStackView()
    private weak var terminal: TerminalView?
    private var onAction: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onBrowse: (() -> Void)?

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for button in [action, placeholderAction] {
            button.target = self
            button.action = #selector(performAction)
        }
        cancel.target = self
        cancel.action = #selector(cancelAction)
        browse.target = self
        browse.action = #selector(browseAction)

        nameField.font = WorkspaceTheme.mono(13)
        nameField.textColor = WorkspaceTheme.text
        nameField.backgroundColor = WorkspaceTheme.sidebar
        nameField.drawsBackground = true
        nameField.isBordered = false
        nameField.isBezeled = false
        nameField.focusRingType = .none
        nameField.target = self
        nameField.action = #selector(performAction)

        placeholderTitle.lineBreakMode = .byTruncatingTail
        placeholder.orientation = .vertical
        placeholder.alignment = .centerX
        placeholder.spacing = 14
        placeholder.addArrangedSubview(placeholderTitle)
        let fieldFrame = NSView()
        WorkspaceTheme.fill(fieldFrame, color: WorkspaceTheme.sidebar)
        fieldFrame.layer?.borderWidth = 1
        fieldFrame.layer?.borderColor = WorkspaceTheme.border.cgColor
        fieldFrame.layer?.cornerRadius = 3
        nameField.translatesAutoresizingMaskIntoConstraints = false
        fieldFrame.addSubview(nameField)
        NSLayoutConstraint.activate([
            fieldFrame.widthAnchor.constraint(equalToConstant: 270),
            fieldFrame.heightAnchor.constraint(equalToConstant: 34),
            nameField.leadingAnchor.constraint(equalTo: fieldFrame.leadingAnchor, constant: 10),
            nameField.trailingAnchor.constraint(equalTo: fieldFrame.trailingAnchor, constant: -10),
            nameField.centerYAnchor.constraint(equalTo: fieldFrame.centerYAnchor),
        ])
        placeholder.addArrangedSubview(fieldFrame)
        let actions = NSStackView(views: [cancel, browse, placeholderAction])
        actions.spacing = 8
        placeholder.addArrangedSubview(actions)

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        for child in [heading, status, action, divider, body] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(placeholder)
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            heading.centerYAnchor.constraint(equalTo: view.topAnchor, constant: 21),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: status.leadingAnchor, constant: -10),
            status.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            status.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -10),
            action.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            action.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            divider.topAnchor.constraint(equalTo: view.topAnchor, constant: 41),
            divider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: divider.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: body.leadingAnchor, constant: 20),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -20),
        ])
    }

    func show(title: String, status: String = "", terminal: TerminalView? = nil,
              placeholder text: String = "", button: String? = nil, enabled: Bool = true,
              perform: (() -> Void)? = nil, focus: Bool = false) {
        _ = view
        heading.stringValue = title
        self.status.stringValue = status.uppercased()
        self.status.textColor = status == "Running" ? WorkspaceTheme.accent : WorkspaceTheme.muted
        onAction = perform
        onCancel = nil
        onBrowse = nil
        action.title = button ?? ""
        action.isHidden = button == nil || terminal == nil
        action.isEnabled = enabled
        placeholderTitle.stringValue = text
        placeholderAction.title = button ?? ""
        placeholderAction.isHidden = button == nil
        placeholderAction.isEnabled = enabled
        nameField.superview?.isHidden = true
        cancel.isHidden = true
        browse.isHidden = true
        placeholder.isHidden = terminal != nil

        if self.terminal !== terminal {
            self.terminal?.removeFromSuperview()
            self.terminal = terminal
            if let terminal {
                terminal.frame = body.bounds
                terminal.autoresizingMask = [.width, .height]
                body.addSubview(terminal)
                terminal.needsDisplay = true
            }
        }
        if focus, let terminal { view.window?.makeFirstResponder(terminal) }
    }

    func updateHeading(_ title: String) {
        heading.stringValue = title
    }

    func compose(title: String, prompt: String, placeholder: String, fieldLabel: String, button: String,
                 submit: @escaping (String) -> Void, cancel: @escaping () -> Void,
                 browseTitle: String = "Browse…", browse: (() -> Void)? = nil) {
        show(title: title, placeholder: prompt, button: button)
        onAction = { [weak self] in
            if let self { submit(nameField.stringValue) }
        }
        onCancel = cancel
        onBrowse = browse
        nameField.stringValue = ""
        nameField.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: WorkspaceTheme.mono(13), .foregroundColor: WorkspaceTheme.muted,
        ])
        nameField.setAccessibilityLabel(fieldLabel)
        nameField.superview?.isHidden = false
        self.cancel.isHidden = false
        self.browse.title = browseTitle
        self.browse.isHidden = browse == nil
        view.window?.makeFirstResponder(nameField)
    }

    @objc private func performAction() { onAction?() }
    @objc private func cancelAction() { onCancel?() }
    @objc private func browseAction() { onBrowse?() }
}
