import AppKit

final class SettingsController: NSViewController {
    private let settings: TermiaSettings
    private let keyboardTab = WorkspaceButton(symbol: "keyboard", help: "Shortcuts", title: "Shortcuts",
                                                emphasized: true)
    private let personalizationTab = WorkspaceButton(symbol: "paintbrush", help: "Personalization",
                                                       title: "Personalization")
    private let scroll = NSScrollView()
    private let content = SettingsDocumentView()
    private let keyboard = NSStackView()
    private let personalization = NSStackView()
    private lazy var terminalStyleSettings = TerminalStyleSettingsView(settings: settings)
    private let status = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let rootField = NSTextField()
    private let appearanceChoice = NSSegmentedControl()
    private var shortcutButtons: [WorkspaceButton] = []
    private var monitor: Any?
    private var recording: ShortcutAction?

    init(settings: TermiaSettings) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        keyboardTab.target = self
        keyboardTab.action = #selector(showShortcuts)
        personalizationTab.target = self
        personalizationTab.action = #selector(showPersonalization)
        let tabs = NSStackView(views: [keyboardTab, personalizationTab])
        tabs.spacing = 8
        let separator = NSView()
        WorkspaceTheme.fill(separator, color: WorkspaceTheme.border)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        content.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView

        for child in [tabs, separator, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: view.topAnchor, constant: 15),
            tabs.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            separator.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 14),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 15),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -15),
            content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            content.topAnchor.constraint(equalTo: clip.topAnchor),
            content.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        makeKeyboardPane()
        makePersonalizationPane()
        showShortcuts()
    }

    func prepareToShow() {
        _ = view
        rootField.stringValue = settings.projectsRoot
        rootStatus.stringValue = ""
        appearanceChoice.selectedSegment = settings.interfaceAppearance == .day ? 0 : 1
        terminalStyleSettings.resetDraft()
    }

    func cancelRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording != nil { status.stringValue = "" }
        recording = nil
        updateShortcutLabels()
    }

    private func makeKeyboardPane() {
        keyboard.orientation = .vertical
        keyboard.alignment = .leading
        keyboard.spacing = 8
        for (index, shortcut) in ShortcutAction.allCases.enumerated() {
            let button = WorkspaceButton()
            button.tag = index
            button.target = self
            button.action = #selector(recordShortcut(_:))
            shortcutButtons.append(button)
            let label = WorkspaceTheme.label(shortcut.title)
            let row = NSView()
            for child in [label, button] as [NSView] {
                child.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(child)
            }
            keyboard.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: keyboard.widthAnchor),
                row.heightAnchor.constraint(equalToConstant: 29),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8),
                button.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 150),
            ])
        }
        let reset = WorkspaceButton(symbol: "arrow.counterclockwise", help: "Reset Shortcuts",
                                    title: "Reset")
        reset.target = self
        reset.action = #selector(resetShortcuts)
        keyboard.addArrangedSubview(reset)
        keyboard.addArrangedSubview(status)
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 2
        status.widthAnchor.constraint(lessThanOrEqualTo: keyboard.widthAnchor).isActive = true
        updateShortcutLabels()
    }

    private func makePersonalizationPane() {
        personalization.orientation = .vertical
        personalization.alignment = .leading
        personalization.spacing = 12
        appearanceChoice.segmentCount = 2
        appearanceChoice.setLabel("Day", forSegment: 0)
        appearanceChoice.setLabel("Night", forSegment: 1)
        appearanceChoice.trackingMode = .selectOne
        appearanceChoice.selectedSegment = settings.interfaceAppearance == .day ? 0 : 1
        appearanceChoice.setAccessibilityLabel("Appearance")
        appearanceChoice.target = self
        appearanceChoice.action = #selector(changeAppearance)
        let appearanceRow = NSStackView(views: [WorkspaceTheme.label("Appearance", weight: .semibold), appearanceChoice])
        appearanceRow.spacing = 12
        personalization.addArrangedSubview(appearanceRow)
        personalization.addArrangedSubview(WorkspaceTheme.label("Projects folder", weight: .semibold))
        rootField.font = WorkspaceTheme.mono(13)
        rootField.textColor = WorkspaceTheme.text
        rootField.drawsBackground = true
        rootField.backgroundColor = WorkspaceTheme.sidebar
        rootField.isBordered = false
        rootField.isBezeled = false
        rootField.focusRingType = .none
        rootField.setAccessibilityLabel("Projects folder")
        rootField.target = self
        rootField.action = #selector(saveRoot)
        let fieldFrame = NSView()
        WorkspaceTheme.fill(fieldFrame, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(fieldFrame, color: WorkspaceTheme.border)
        fieldFrame.layer?.borderWidth = 1
        fieldFrame.layer?.cornerRadius = 6
        fieldFrame.addSubview(rootField)
        rootField.translatesAutoresizingMaskIntoConstraints = false
        personalization.addArrangedSubview(fieldFrame)
        NSLayoutConstraint.activate([
            fieldFrame.widthAnchor.constraint(equalTo: personalization.widthAnchor),
            fieldFrame.heightAnchor.constraint(equalToConstant: 34),
            rootField.leadingAnchor.constraint(equalTo: fieldFrame.leadingAnchor, constant: 10),
            rootField.trailingAnchor.constraint(equalTo: fieldFrame.trailingAnchor, constant: -10),
            rootField.centerYAnchor.constraint(equalTo: fieldFrame.centerYAnchor),
        ])
        let hint = WorkspaceTheme.label("Termish creates a folder here for each new project.", size: 11,
                                        color: WorkspaceTheme.muted)
        personalization.addArrangedSubview(hint)
        let browse = WorkspaceButton(symbol: "folder", help: "Browse…", title: "Browse…")
        browse.target = self
        browse.action = #selector(chooseRoot)
        let save = WorkspaceButton("Save", emphasized: true)
        save.target = self
        save.action = #selector(saveRoot)
        let buttons = NSStackView(views: [browse, save])
        buttons.spacing = 8
        personalization.addArrangedSubview(buttons)
        personalization.addArrangedSubview(rootStatus)
        personalization.addArrangedSubview(terminalStyleSettings)
        terminalStyleSettings.widthAnchor.constraint(equalTo: personalization.widthAnchor).isActive = true
    }

    private let rootStatus = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)

    private func display(_ pane: NSView) {
        content.subviews.forEach { $0.removeFromSuperview() }
        pane.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            pane.topAnchor.constraint(equalTo: content.topAnchor),
            pane.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func showShortcuts() {
        keyboardTab.emphasized = true
        personalizationTab.emphasized = false
        display(keyboard)
    }

    @objc private func showPersonalization() {
        cancelRecording()
        keyboardTab.emphasized = false
        personalizationTab.emphasized = true
        display(personalization)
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
        for (action, button) in zip(ShortcutAction.allCases, shortcutButtons) {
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

    @objc private func changeAppearance() {
        settings.setInterfaceAppearance(appearanceChoice.selectedSegment == 0 ? .day : .night)
        terminalStyleSettings.refreshAppearance()
    }
}


private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}
