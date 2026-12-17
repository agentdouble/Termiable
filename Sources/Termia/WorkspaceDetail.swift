import AppKit

struct SessionPresentation {
    let label: String
    let symbol: String
    let color: NSColor
    var animates = false
}

enum WorkspaceTab: String {
    case settings, agents, chat, kanban, factory
    case archivedProjects = "archived_projects"
}

final class WorkspaceDetail: NSViewController {
    let agentOverview = AgentOverviewController()
    let chat = ChatController()
    let kanban = KanbanController()
    let softwareFactory = SoftwareFactoryController()
    let archivedProjects = ArchivedProjectsController()
    let settingsPanel: SettingsController
    private let heading = WorkspaceTheme.label("", size: 13, weight: .semibold)
    private let placeholderTitle = WorkspaceTheme.label("", size: 17, weight: .medium)
    private let sky = SkyView()
    let panel = FloatingPanel()
    let terminalTabs = SessionTabBar()
    let dock = SessionDockView()
    private let terminalContainer = NSView()
    private let terminalBody = NSView()
    private let placeholderAction = WorkspaceButton(emphasized: true)
    private let cancel = WorkspaceButton("Cancel")
    private let browse = WorkspaceButton("Browse…")
    private let nameField = NSTextField()
    private let machine: NSPopUpButton = WorkspacePopUpButton()
    private var machines: [SSHConnection] = []
    private var onMachine: ((SSHConnection?) -> Void)?
    private static let defaultFieldWidth: CGFloat = 270
    private var fieldWidth: NSLayoutConstraint?
    private var sidebarCollapsed = false
    private(set) var headerInset: CGFloat = 0
    private let placeholder = NSStackView()
    private weak var terminals: TerminalSplitView?
    private weak var browser: NSView?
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
        // The workspace panel always fills the full height and width edge-to-edge;
        // when the sidebar is collapsed, top bars reserve `headerInset` on the left
        // so traffic lights and the sidebar toggle sit inline with tabs and controls.
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        panel.setSidebarCollapsed(sidebarCollapsed)
        panel.embed(terminalContainer)
        terminalContainer.isHidden = true
        terminalTabs.translatesAutoresizingMaskIntoConstraints = false
        terminalBody.translatesAutoresizingMaskIntoConstraints = false
        terminalContainer.addSubview(terminalTabs)
        terminalContainer.addSubview(terminalBody)
        NSLayoutConstraint.activate([
            terminalTabs.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            terminalTabs.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            terminalTabs.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
            terminalTabs.heightAnchor.constraint(equalToConstant: 36),
            terminalBody.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            terminalBody.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            terminalBody.topAnchor.constraint(equalTo: terminalTabs.bottomAnchor),
            terminalBody.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor),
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
        placeholderTitle.font = WorkspaceTheme.display(18)
        placeholder.orientation = .vertical
        placeholder.alignment = .centerX
        placeholder.spacing = 14
        placeholder.addArrangedSubview(placeholderTitle)
        placeholder.addArrangedSubview(heading)
        machine.setAccessibilityLabel("Project machine")
        machine.target = self
        machine.action = #selector(changeMachine)
        machine.isHidden = true
        placeholder.addArrangedSubview(machine)
        let fieldFrame = NSView()
        WorkspaceTheme.fill(fieldFrame, color: WorkspaceTheme.sidebar)
        fieldFrame.layer?.borderWidth = 1
        WorkspaceTheme.setBorder(fieldFrame, color: WorkspaceTheme.border)
        fieldFrame.layer?.cornerRadius = 6
        nameField.translatesAutoresizingMaskIntoConstraints = false
        fieldFrame.addSubview(nameField)
        let preferredWidth = fieldFrame.widthAnchor.constraint(equalToConstant: Self.defaultFieldWidth)
        preferredWidth.priority = NSLayoutConstraint.Priority(450)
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



    func setSidebarCollapsed(_ collapsed: Bool) {
        sidebarCollapsed = collapsed
        if isViewLoaded { panel.setSidebarCollapsed(collapsed) }
    }

    func setHeaderInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(headerInset - clamped) > 0.5 || !isViewLoaded else { return }
        headerInset = clamped
        terminalTabs.setLeadingInset(clamped)
        dock.setTopLeftHeaderInset(clamped)
        chat.setHeaderInset(clamped)
        kanban.setHeaderInset(clamped)
        softwareFactory.setHeaderInset(clamped)
        settingsPanel.setHeaderInset(clamped)
        agentOverview.setHeaderInset(clamped)
        archivedProjects.setHeaderInset(clamped)
    }

    func show(title: String = "", terminals: TerminalSplitView? = nil, browser: NSView? = nil,
              docked: Bool = false,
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
        machine.isHidden = true
        cancel.isHidden = true
        browse.title = secondaryButton ?? ""
        browse.isHidden = secondaryButton == nil
        placeholder.isHidden = terminals != nil || browser != nil || docked
        terminalContainer.isHidden = terminals == nil && browser == nil && !docked
        terminalTabs.isHidden = docked
        terminalBody.isHidden = docked
        if docked {
            if dock.superview == nil {
                dock.translatesAutoresizingMaskIntoConstraints = false
                terminalContainer.addSubview(dock)
                NSLayoutConstraint.activate([
                    dock.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
                    dock.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
                    dock.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
                    dock.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor),
                ])
            }
            dock.isHidden = false
        } else { dock.isHidden = true }
        if self.browser !== browser || (browser != nil && browser?.superview !== terminalBody) {
            if self.browser?.superview === terminalBody { self.browser?.removeFromSuperview() }
            self.browser = browser
            if let browser {
                if browser.superview != nil, browser.superview !== terminalBody { browser.removeFromSuperview() }
                browser.translatesAutoresizingMaskIntoConstraints = false
                terminalBody.addSubview(browser)
                NSLayoutConstraint.activate([
                    browser.leadingAnchor.constraint(equalTo: terminalBody.leadingAnchor),
                    browser.trailingAnchor.constraint(equalTo: terminalBody.trailingAnchor),
                    browser.topAnchor.constraint(equalTo: terminalBody.topAnchor),
                    browser.bottomAnchor.constraint(equalTo: terminalBody.bottomAnchor),
                ])
            }
        }

        if self.terminals !== terminals || (terminals != nil && terminals?.superview !== terminalBody) {
            if self.terminals?.superview === terminalBody { self.terminals?.removeFromSuperview() }
            self.terminals = terminals
            if let terminals {
                if terminals.superview != nil, terminals.superview !== terminalBody { terminals.removeFromSuperview() }
                terminals.translatesAutoresizingMaskIntoConstraints = false
                terminalBody.addSubview(terminals)
                NSLayoutConstraint.activate([
                    terminals.leadingAnchor.constraint(equalTo: terminalBody.leadingAnchor),
                    terminals.trailingAnchor.constraint(equalTo: terminalBody.trailingAnchor),
                    terminals.topAnchor.constraint(equalTo: terminalBody.topAnchor),
                    terminals.bottomAnchor.constraint(equalTo: terminalBody.bottomAnchor),
                ])
                terminals.mountTerminals()
            }
        }
        if focus { terminals?.focus() }
    }

    func showTab(_ tab: WorkspaceTab) {
        _ = view
        browser?.removeFromSuperview()
        browser = nil
        terminals?.removeFromSuperview()
        terminals = nil
        dock.isHidden = true
        placeholder.isHidden = true
        terminalContainer.isHidden = true

        let controller: NSViewController
        switch tab {
        case .settings:
            settingsPanel.prepareToShow()
            controller = settingsPanel
        case .agents:
            controller = agentOverview
        case .chat:
            controller = chat
        case .kanban:
            controller = kanban
        case .factory:
            controller = softwareFactory
        case .archivedProjects:
            controller = archivedProjects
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
        case .chat:
            chat.view.removeFromSuperview()
        case .kanban:
            kanban.view.removeFromSuperview()
        case .factory:
            softwareFactory.view.removeFromSuperview()
        case .archivedProjects:
            archivedProjects.view.removeFromSuperview()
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
                 browseTitle: String = "Browse…", browse: (() -> Void)? = nil,
                 connections: [SSHConnection]? = nil, selectedConnection: SSHConnection? = nil,
                 onMachine: ((SSHConnection?) -> Void)? = nil) {
        show(title: title, placeholder: prompt, button: button)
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
        self.onMachine = onMachine
        machines = connections ?? []
        machine.removeAllItems()
        machine.addItem(withTitle: "This Mac")
        for connection in machines { machine.addItem(withTitle: connection.name) }
        if let selectedConnection, let index = machines.firstIndex(where: { $0.id == selectedConnection.id }) {
            machine.selectItem(at: index + 1)
        } else {
            machine.selectItem(at: 0)
        }
        machine.isHidden = connections == nil
        view.window?.makeFirstResponder(nameField)
    }

    @objc private func performAction() { onAction?() }
    @objc private func cancelAction() { onCancel?() }
    @objc private func browseAction() { onBrowse?() }
    @objc private func changeMachine() {
        let index = machine.indexOfSelectedItem - 1
        onMachine?(machines.indices.contains(index) ? machines[index] : nil)
    }
}
