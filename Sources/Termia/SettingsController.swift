import AppKit

/// Settings share one layout: a pill to switch panes, then titled sections of
/// rounded cards with evenly spaced rows, centered in the panel.
final class SettingsController: NSViewController {
    enum Pane: Int { case shortcuts, personalization, connections, agents, softwareFactory }

    private let settings: TermiaSettings
    let sfSettingsStore: SoftwareFactorySettingsStore
    private let tabs = SegmentedPill([("Shortcuts", "keyboard"), ("Personalization", "paintbrush"), ("Connections", "network"), ("Agents", "sparkles"), ("SoftwareFactory", "cpu")], label: "Settings")
    private var tabsTop: NSLayoutConstraint?
    private var headerInset: CGFloat = 0
    let connectionsView = ConnectionsSettingsView()
    let archivesView = WorktreeArchivesView()
    private let scroll = NSScrollView()
    private let content = SettingsDocumentView()
    private let keyboard = NSStackView()
    private let personalization = NSStackView()
    private lazy var agentBrowserSettings = AgentBrowserSettingsView(settings: settings)
    private lazy var terminalStyleSettings = TerminalStyleSettingsView(settings: settings)
    lazy var softwareFactorySettings: SoftwareFactorySettingsView = {
        let view = SoftwareFactorySettingsView(store: sfSettingsStore)
        view.onSelectMachine = { [weak self] connectionID in
            self?.onSelectSoftwareFactoryMachine?(connectionID)
        }
        view.updateMachines(sfConnections, selected: sfMachineTarget)
        return view
    }()
    var onSelectSoftwareFactoryMachine: ((UUID?) -> Void)?
    private var sfConnections: [SSHConnection] = []
    private var sfMachineTarget: KanbanMachineTarget = .local
    private var sfViewLoaded = false
    private var preferredSFProject: String?
    private let status = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let rootField = NSTextField()
    private let rootStatus = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let appearanceChoice = SegmentedPill(InterfaceAppearance.allCases.map(\.option), label: "Appearance")
    private var shortcutButtons: [ShortcutAction: WorkspaceButton] = [:]
    private var monitor: Any?
    private var recording: ShortcutAction?

    /// Shortcut groups, in display order; actions added later land in the last group.
    private static let shortcutGroups: [(title: String, actions: [ShortcutAction])] = [
        ("Sessions", [.newSession, .addProject, .newShell, .showProjects]),
        ("Panes", [.splitRight, .splitDown, .closePane]),
        ("Window", [.closeWindow, .minimizeWindow]),
        ("Agents", ShortcutAction.agentActions),
    ]

    init(settings: TermiaSettings, sfSettingsStore: SoftwareFactorySettingsStore = SoftwareFactorySettingsStore()) {
        self.settings = settings
        self.sfSettingsStore = sfSettingsStore
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        tabs.onChange = { [weak self] index in self?.select(Pane(rawValue: index) ?? .shortcuts) }
        appearanceChoice.onChange = { [weak self] index in
            self?.settings.setInterfaceAppearance(InterfaceAppearance.allCases[index])
        }

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        content.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView

        for child in [tabs, scroll] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        let top = tabs.topAnchor.constraint(equalTo: view.topAnchor, constant: headerInset > 0 ? 44 : 18)
        tabsTop = top
        NSLayoutConstraint.activate([
            top,
            tabs.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            scroll.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 18),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            content.topAnchor.constraint(equalTo: clip.topAnchor),
            content.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        makeKeyboardPane()
        makePersonalizationPane()
        select(.shortcuts)
    }

    func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        tabsTop?.constant = headerInset > 0 ? 44 : 18
    }

    func prepareToShow() {
        _ = view
        rootField.stringValue = settings.projectsRoot
        rootStatus.stringValue = ""
        updateAppearanceChoice()
        terminalStyleSettings.resetDraft()
        connectionsView.reload()
        agentBrowserSettings.refresh()
        if tabs.selectedIndex == Pane.personalization.rawValue { archivesView.refresh() }
        if tabs.selectedIndex == Pane.softwareFactory.rawValue {
            softwareFactorySettings.refresh(preferredProject: preferredSFProject)
        }
    }

    func updateSoftwareFactoryMachines(_ connections: [SSHConnection], selected: KanbanMachineTarget) {
        sfConnections = connections
        sfMachineTarget = selected
        sfSettingsStore.target = selected
        if sfViewLoaded {
            softwareFactorySettings.updateMachines(connections, selected: selected)
        }
    }

    func showSoftwareFactory(projectName: String? = nil) {
        preferredSFProject = projectName
        select(.softwareFactory)
    }

    func cancelRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording != nil { status.stringValue = "" }
        recording = nil
        updateShortcutLabels()
    }

    func select(_ pane: Pane) {
        _ = view
        if pane != .shortcuts { cancelRecording() }
        tabs.selectedIndex = pane.rawValue
        switch pane {
        case .shortcuts: display(keyboard)
        case .personalization: archivesView.refresh(); display(personalization)
        case .connections: connectionsView.reload(); display(connectionsView)
        case .agents: agentBrowserSettings.refresh(); display(agentBrowserSettings)
        case .softwareFactory:
            sfViewLoaded = true
            softwareFactorySettings.updateMachines(sfConnections, selected: sfMachineTarget)
            softwareFactorySettings.refresh(preferredProject: preferredSFProject)
            display(softwareFactorySettings)
        }
    }

    private func makeKeyboardPane() {
        Self.configure(keyboard)
        var groups = Self.shortcutGroups
        let listed = Set(groups.flatMap(\.actions))
        groups[groups.count - 1].actions += ShortcutAction.allCases.filter { !listed.contains($0) }
        for group in groups {
            let rows = group.actions.map { action -> NSView in
                let button = WorkspaceButton()
                button.font = WorkspaceTheme.ui(12, weight: .medium)
                button.tag = ShortcutAction.allCases.firstIndex(of: action) ?? 0
                button.target = self
                button.action = #selector(recordShortcut(_:))
                button.widthAnchor.constraint(equalToConstant: 128).isActive = true
                shortcutButtons[action] = button
                return SettingsLayout.row(action.title, button)
            }
            add(SettingsLayout.section(group.title, rows: rows), to: keyboard)
        }
        let reset = WorkspaceButton(symbol: "arrow.counterclockwise", help: "Reset Shortcuts", title: "Reset")
        reset.target = self
        reset.action = #selector(resetShortcuts)
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 2
        let footer = NSStackView(views: [reset, status])
        footer.spacing = 12
        add(footer, to: keyboard, fullWidth: false)
        updateShortcutLabels()
    }

    private func makePersonalizationPane() {
        Self.configure(personalization)
        updateAppearanceChoice()
        add(SettingsLayout.section("Appearance", rows: [SettingsLayout.row("Interface", appearanceChoice)]),
            to: personalization)
        add(terminalStyleSettings, to: personalization)

        rootField.target = self
        rootField.action = #selector(saveRoot)
        let field = SettingsLayout.field(rootField, label: "Projects folder")
        let browse = WorkspaceButton(symbol: "folder", help: "Browse…", title: "Browse…")
        browse.target = self
        browse.action = #selector(chooseRoot)
        let save = WorkspaceButton("Save", emphasized: true)
        save.target = self
        save.action = #selector(saveRoot)
        let controls = NSStackView(views: [field, browse, save])
        controls.spacing = 8
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        add(SettingsLayout.section("Projects folder", rows: [SettingsLayout.wide(controls)], footer: rootStatus),
            to: personalization)
        rootStatus.leadingAnchor.constraint(equalTo: personalization.leadingAnchor, constant: SettingsLayout.inset)
            .isActive = true
        add(archivesView, to: personalization)
    }

    private static func configure(_ pane: NSStackView) {
        pane.orientation = .vertical
        pane.alignment = .leading
        pane.spacing = 22
        pane.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
    }

    private func add(_ section: NSView, to pane: NSStackView, fullWidth: Bool = true) {
        pane.addArrangedSubview(section)
        if fullWidth { section.widthAnchor.constraint(equalTo: pane.widthAnchor).isActive = true }
    }

    private func display(_ pane: NSView) {
        content.subviews.forEach { $0.removeFromSuperview() }
        pane.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(pane)
        // A readable column, centered in wide panels without forcing narrow windows wider.
        let preferred = pane.widthAnchor.constraint(equalToConstant: SettingsLayout.maximumWidth)
        preferred.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            preferred,
            pane.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            pane.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            pane.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            pane.topAnchor.constraint(equalTo: content.topAnchor),
            pane.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func recordShortcut(_ sender: NSButton) {
        let action = ShortcutAction.allCases[sender.tag]
        cancelRecording()
        recording = action
        status.stringValue = "Press a shortcut. Esc cancels."
        updateShortcutLabels()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, view.window?.isKeyWindow == true, let recording else { return event }
            if event.keyCode == 53 {
                cancelRecording()
                return nil
            }
            guard let shortcut = Shortcut(event: event) else {
                status.stringValue = "Use Command and a letter or number."
                return nil
            }
            if let conflict = settings.conflict(for: shortcut, excluding: recording) {
                status.stringValue = "\(shortcut.label) is already used by \(conflict)."
                return nil
            }
            settings.setShortcut(shortcut, for: recording)
            cancelRecording()
            return nil
        }
    }

    private func updateShortcutLabels() {
        for (action, button) in shortcutButtons {
            let label = recording == action ? "Press shortcut…" : (settings.shortcut(for: action)?.label ?? "—")
            button.title = label
            button.setAccessibilityLabel("\(action.title): \(label)")
            button.emphasized = recording == action
        }
    }

    @objc private func resetShortcuts() {
        cancelRecording()
        settings.resetShortcuts()
        updateShortcutLabels()
        status.stringValue = "Default shortcuts restored."
    }

    @objc private func chooseRoot() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Projects Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.rootField.stringValue = url.path
                self?.saveRoot()
            }
        }
    }

    @objc private func saveRoot() {
        do {
            try settings.setProjectsRoot(rootField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            rootField.stringValue = settings.projectsRoot
            rootStatus.textColor = WorkspaceTheme.accent
            rootStatus.stringValue = "Saved."
        } catch {
            rootStatus.textColor = WorkspaceTheme.attention
            rootStatus.stringValue = error.localizedDescription
        }
    }

    private func updateAppearanceChoice() {
        appearanceChoice.selectedIndex = InterfaceAppearance.allCases.firstIndex(of: settings.interfaceAppearance) ?? 0
    }
}


private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}
