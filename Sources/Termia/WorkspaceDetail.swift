import AppKit

struct SessionPresentation {
    let label: String
    let symbol: String
    let color: NSColor
    var animates = false
}

enum WorkspaceTab {
    case settings, agents
}

final class WorkspaceDetail: NSViewController {
    let agentOverview = AgentOverviewController()
    private let settingsPanel: SettingsController
    private let heading = WorkspaceTheme.label("", size: 13, weight: .semibold)
    private let placeholderTitle = WorkspaceTheme.label("", size: 17, weight: .medium)
    private let sky = SkyView()
    let panel = FloatingPanel()
    private let vignette = CumulusVignette()
    private let placeholderAction = WorkspaceButton(emphasized: true)
    private let cancel = WorkspaceButton("Cancel")
    private let browse = WorkspaceButton("Browse…")
    private let nameField = NSTextField()
    private static let defaultFieldWidth: CGFloat = 270
    private var fieldWidth: NSLayoutConstraint?
    private let placeholder = NSStackView()
    private weak var terminals: TerminalSplitView?
    private var onAction: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onBrowse: (() -> Void)?

    init(settings: TermiaSettings) {
        settingsPanel = SettingsController(settings: settings)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = NSView()
        sky.frame = view.bounds
        sky.autoresizingMask = [.width, .height]
        view.addSubview(sky)
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        NSLayoutConstraint.activate([
            // The panel's bar shares the window's title bar; its foot hovers over the meadow.
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            panel.topAnchor.constraint(equalTo: view.topAnchor, constant: 7),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
        ])
        heading.lineBreakMode = .byTruncatingTail
        heading.textColor = WorkspaceTheme.muted
        placeholderAction.target = self
        placeholderAction.action = #selector(performAction)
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
        nameField.cell?.usesSingleLineMode = true
        nameField.cell?.isScrollable = true
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameField.target = self
        nameField.action = #selector(performAction)

        placeholderTitle.lineBreakMode = .byTruncatingTail
        placeholderTitle.font = WorkspaceTheme.display(20)
        placeholder.orientation = .vertical
        placeholder.alignment = .centerX
        placeholder.spacing = 14
        placeholder.addArrangedSubview(vignette)
        placeholder.setCustomSpacing(20, after: vignette)
        placeholder.addArrangedSubview(placeholderTitle)
        placeholder.addArrangedSubview(heading)
        let fieldFrame = NSView()
        WorkspaceTheme.fill(fieldFrame, color: WorkspaceTheme.sidebar)
        fieldFrame.layer?.borderWidth = 1
        WorkspaceTheme.setBorder(fieldFrame, color: WorkspaceTheme.border)
        fieldFrame.layer?.cornerRadius = 6
        nameField.translatesAutoresizingMaskIntoConstraints = false
        fieldFrame.addSubview(nameField)
        let preferredWidth = fieldFrame.widthAnchor.constraint(equalToConstant: Self.defaultFieldWidth)
        preferredWidth.priority = .defaultHigh
        fieldWidth = preferredWidth
        NSLayoutConstraint.activate([
            preferredWidth,
            fieldFrame.heightAnchor.constraint(equalToConstant: 34),
            nameField.leadingAnchor.constraint(equalTo: fieldFrame.leadingAnchor, constant: 10),
            nameField.trailingAnchor.constraint(equalTo: fieldFrame.trailingAnchor, constant: -10),
            nameField.centerYAnchor.constraint(equalTo: fieldFrame.centerYAnchor),
        ])
        placeholder.addArrangedSubview(fieldFrame)
        let actions = NSStackView(views: [cancel, browse, placeholderAction])
        actions.spacing = 8
        placeholder.addArrangedSubview(actions)

        let body = panel.body
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: body.leadingAnchor, constant: 20),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -20),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let frame = panel.frame
        sky.shadowSpan = frame.width > 80 ? (frame.minX + 28)...(frame.maxX - 28) : nil
    }

    func setPanelTitle(_ title: String) {
        _ = view
        panel.title = title
    }

    func show(title: String = "", terminals: TerminalSplitView? = nil,
              placeholder text: String = "", button: String? = nil,
              perform: (() -> Void)? = nil, secondaryButton: String? = nil,
              secondaryPerform: (() -> Void)? = nil, focus: Bool = false) {
        _ = view
        updateHeading(title)
        onAction = perform
        onCancel = nil
        onBrowse = secondaryPerform
        placeholderTitle.stringValue = text
        placeholderTitle.isHidden = text.isEmpty
        placeholderAction.title = button ?? ""
        placeholderAction.isHidden = button == nil
        nameField.superview?.isHidden = true
        cancel.isHidden = true
        browse.title = secondaryButton ?? ""
        browse.isHidden = secondaryButton == nil
        placeholder.isHidden = terminals != nil

        if self.terminals !== terminals {
            self.terminals?.removeFromSuperview()
            self.terminals = terminals
            if let terminals {
                panel.embed(terminals)
                terminals.mountTerminals()
            }
        }
        if focus { terminals?.focus() }
    }

    func showTab(_ tab: WorkspaceTab) {
        _ = view
        terminals?.removeFromSuperview()
        terminals = nil
        placeholder.isHidden = true

        let controller: NSViewController
        switch tab {
        case .settings:
            settingsPanel.prepareToShow()
            controller = settingsPanel
            panel.title = "Settings"
        case .agents:
            controller = agentOverview
            panel.title = "Agents"
        }
        if controller.parent == nil { addChild(controller) }
        panel.embed(controller.view)
    }

    func hideTab(_ tab: WorkspaceTab) {
        switch tab {
        case .settings:
            settingsPanel.cancelRecording()
            settingsPanel.view.removeFromSuperview()
        case .agents:
            agentOverview.view.removeFromSuperview()
            agentOverview.update([])
        }
    }

    func cancelShortcutRecording() { settingsPanel.cancelRecording() }

    func updateHeading(_ title: String) {
        heading.stringValue = title
        heading.isHidden = title.isEmpty
    }

    func compose(title: String, prompt: String, placeholder: String, fieldLabel: String, button: String,
                 preferredFieldWidth: CGFloat? = nil,
                 submit: @escaping (String) -> Void, cancel: @escaping () -> Void,
                 browseTitle: String = "Browse…", browse: (() -> Void)? = nil) {
        show(title: title, button: button)
        panel.title = prompt
        onAction = { [weak self] in
            if let self { submit(nameField.stringValue) }
        }
        onCancel = cancel
        onBrowse = browse
        fieldWidth?.constant = preferredFieldWidth ?? Self.defaultFieldWidth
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
