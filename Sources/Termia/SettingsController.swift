import AppKit

/// One page at a time: its name, then titled cards, in a readable column. The pages are chosen from
/// `navigation`, which the sidebar hosts, or from a menu beside the title while the sidebar is folded.
final class SettingsController: NSViewController {
    let navigation = SettingsNavigationView()
    /// Brings the settings back on screen when a page is chosen from the archived projects.
    var onShow: (() -> Void)?
    var onShowArchivedProjects: (() -> Void)?

    private let settings: TermiaSettings
    private let notifications: CTONotificationManager
    private(set) var pane: SettingsPane = .general
    private(set) var searchResults: [SettingsSearchEntry] = []
    private let titleLabel = SettingsLayout.title("")
    private let panePicker = WorkspacePopUpButton()
    private let scroll = NSScrollView()
    private let content = SettingsDocumentView()
    private let general = NSStackView()
    private let appearance = NSStackView()
    private let keyboard = NSStackView()
    let connectionsView = ConnectionsSettingsView()
    let archivesView = WorktreeArchivesView()
    let mcpSettings = MCPSettingsView()
    private lazy var sidebarSettings = SidebarSettingsView(settings: settings)
    lazy var notificationSettings = NotificationSettingsView(settings: settings, notifications: notifications)
    private lazy var agentBrowserSettings = AgentBrowserSettingsView(settings: settings)
    private lazy var terminalStyleSettings = TerminalStyleSettingsView(settings: settings)
    private let rootPath = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let rootStatus = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.attention)
    private let appearanceChoice = SegmentedPill(InterfaceAppearance.allCases.map { ($0.title, nil) }, label: "Interface")
    private let recordingStatus = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let resetStatus = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private var shortcutButtons: [ShortcutAction: WorkspaceButton] = [:]
    private var voiceShortcutButtons: [CTOVoiceShortcutKind: WorkspaceButton] = [:]
    private let voicePushToTalkModePopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let clearGoalVoiceShortcutButton = WorkspaceButton(symbol: "xmark", help: "Effacer le raccourci Mode Goal", symbolSize: 10)
    private var monitor: Any?
    private var recording: ShortcutAction?
    private var recordingVoiceShortcut: CTOVoiceShortcutKind?
    private var voiceCaptureSession = CTOVoiceKeyCaptureSession()

    /// Shortcut groups, in display order; actions added later land in the last group.
    private static let shortcutGroups: [(title: String, actions: [ShortcutAction])] = [
        ("Sessions", [.openCTO, .newSession, .newTerminal, .addProject, .newShell, .showProjects]),
        ("Panneaux", [.splitRight, .splitDown, .closePane]),
        ("Fenêtre", [.closeTab, .closeWindow, .minimizeWindow]),
        ("Agents", ShortcutAction.agentActions),
    ]

    init(settings: TermiaSettings, notifications: CTONotificationManager? = nil) {
        self.settings = settings
        self.notifications = notifications ?? CTONotificationManager(preferencesProvider: { settings.ctoNotificationPreferences })
        super.init(nibName: nil, bundle: nil)
        navigation.onSelect = { [weak self] pane in
            self?.onShow?()
            self?.select(pane)
        }
        navigation.onSearch = { [weak self] query in
            self?.onShow?()
            self?.search(query)
        }
        navigation.onSubmitSearch = { [weak self] in
            if let first = self?.searchResults.first { self?.select(first.pane) }
        }
        navigation.selectedPane = pane
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if recordingVoiceShortcut != nil {
            CTOVoiceEngine.setGlobalHotkeysSuspended(false)
        }
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        appearanceChoice.onChange = { [weak self] index in
            self?.settings.setInterfaceAppearance(InterfaceAppearance.allCases[index])
        }
        panePicker.addItems(withTitles: SettingsPane.allCases.map(\.title))
        panePicker.target = self
        panePicker.action = #selector(pickPane)
        panePicker.setAccessibilityLabel("Page de réglages")

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            // Below the title bar band, where macOS would blur the content.
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 36),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            content.topAnchor.constraint(equalTo: clip.topAnchor),
            content.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        makeGeneralPane()
        makeAppearancePane()
        makeKeyboardPane()
        select(pane)
    }

    func setSidebarCollapsed(_ collapsed: Bool) { panePicker.isHidden = !collapsed }

    func prepareToShow() {
        _ = view
        navigation.clearSearch()
        select(pane)
    }

    func cancelRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recordingVoiceShortcut != nil {
            CTOVoiceEngine.setGlobalHotkeysSuspended(false)
        }
        recording = nil
        recordingVoiceShortcut = nil
        voiceCaptureSession.reset()
        recordingStatus.stringValue = ""
        recordingStatus.textColor = WorkspaceTheme.muted
        recordingStatus.removeFromSuperview()
        updateShortcutLabels()
    }

    /// Shows a page with its current values.
    func select(_ pane: SettingsPane) {
        _ = view
        cancelRecording()
        resetStatus.stringValue = ""
        self.pane = pane
        searchResults = []
        navigation.clearSearch()
        navigation.selectedPane = pane
        panePicker.selectItem(at: SettingsPane.allCases.firstIndex(of: pane) ?? 0)
        switch pane {
        case .general:
            updateRoot()
            archivesView.refresh()
            display(general, title: pane.title)
        case .appearance:
            appearanceChoice.selectedIndex = InterfaceAppearance.allCases.firstIndex(of: settings.interfaceAppearance) ?? 0
            terminalStyleSettings.refresh()
            display(appearance, title: pane.title)
        case .sidebar:
            sidebarSettings.refresh()
            display(sidebarSettings, title: pane.title)
        case .shortcuts:
            updateShortcutLabels()
            display(keyboard, title: pane.title)
        case .notifications:
            notificationSettings.refresh()
            display(notificationSettings, title: pane.title)
        case .connections:
            connectionsView.reload()
            display(connectionsView, title: pane.title)
        case .agents:
            agentBrowserSettings.refresh()
            display(agentBrowserSettings, title: pane.title)
        case .mcp:
            mcpSettings.refresh()
            display(mcpSettings, title: pane.title)
        }
    }

    /// Lists the settings named like `query`; an empty search returns to the page left behind.
    func search(_ query: String) {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { select(pane); return }
        _ = view
        cancelRecording()
        searchResults = SettingsSearchEntry.matching(query)
        navigation.selectedPane = nil
        let rows: [NSView]
        if searchResults.isEmpty {
            let empty = WorkspaceTheme.label("Aucun réglage ne correspond à cette recherche.", size: 13)
            empty.lineBreakMode = .byTruncatingTail
            empty.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows = [SettingsLayout.wide(empty, verticalInset: 16)]
        } else {
            rows = searchResults.enumerated().map { index, entry in
                let row = SettingsResultRow(entry)
                row.tag = index
                row.target = self
                row.action = #selector(openResult(_:))
                return row
            }
        }
        let results = NSStackView()
        Self.configure(results)
        add(SettingsLayout.section(rows: rows), to: results)
        display(results, title: "Résultats")
    }

    @objc private func openResult(_ sender: NSButton) { select(searchResults[sender.tag].pane) }
    @objc private func pickPane() { select(SettingsPane.allCases[max(0, panePicker.indexOfSelectedItem)]) }
    @objc private func showArchivedProjects() { onShowArchivedProjects?() }

    private func makeGeneralPane() {
        Self.configure(general)
        rootPath.font = WorkspaceTheme.mono(12)
        rootPath.lineBreakMode = .byTruncatingMiddle
        rootPath.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        rootStatus.lineBreakMode = .byWordWrapping
        rootStatus.maximumNumberOfLines = 3
        rootStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let browse = WorkspaceButton("Choisir…")
        browse.setAccessibilityLabel("Choisir le dossier des projets")
        browse.target = self
        browse.action = #selector(chooseRoot)
        let controls = NSStackView(views: [rootPath, browse])
        controls.spacing = 12
        add(SettingsLayout.section(rows: [SettingsLayout.row("Dossier des projets", controls)], footer: rootStatus), to: general)

        let show = WorkspaceButton("Afficher")
        show.setAccessibilityLabel("Afficher les projets archivés")
        show.target = self
        show.action = #selector(showArchivedProjects)
        add(SettingsLayout.section("Archives", rows: [SettingsLayout.row("Projets archivés", show), archivesView]), to: general)
    }

    private func makeAppearancePane() {
        Self.configure(appearance)
        add(SettingsLayout.section(rows: [SettingsLayout.row("Interface", appearanceChoice)]), to: appearance)
        add(terminalStyleSettings, to: appearance)
    }

    private func makeKeyboardPane() {
        Self.configure(keyboard)
        for label in [recordingStatus, resetStatus] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        clearGoalVoiceShortcutButton.target = self
        clearGoalVoiceShortcutButton.action = #selector(clearGoalVoiceShortcut)
        clearGoalVoiceShortcutButton.setAccessibilityIdentifier("settings.voiceShortcut.goal.clear")

        for mode in CTOVoicePushToTalkMode.allCases {
            voicePushToTalkModePopup.addItem(withTitle: mode.title)
            voicePushToTalkModePopup.lastItem?.representedObject = mode.rawValue
        }
        voicePushToTalkModePopup.target = self
        voicePushToTalkModePopup.action = #selector(voicePushToTalkModeChanged)
        voicePushToTalkModePopup.setAccessibilityIdentifier("settings.voiceShortcut.mode")

        let voiceRows: [NSView] = [
            SettingsLayout.row("Mode", voicePushToTalkModePopup),
        ] + CTOVoiceShortcutKind.allCases.map { kind -> NSView in
            let button = WorkspaceButton()
            button.font = WorkspaceTheme.ui(12, weight: .medium)
            button.tag = CTOVoiceShortcutKind.allCases.firstIndex(of: kind) ?? 0
            button.target = self
            button.action = #selector(recordVoiceShortcut(_:))
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
            button.setAccessibilityIdentifier("settings.voiceShortcut.\(kind.rawValue)")
            voiceShortcutButtons[kind] = button
            let views: [NSView] = kind == .goal ? [button, clearGoalVoiceShortcutButton] : [button]
            let controls = NSStackView(views: views)
            controls.spacing = 8
            controls.detachesHiddenViews = true
            return SettingsLayout.row(kind.title, controls)
        }
        add(SettingsLayout.section("Dictée CTO", rows: voiceRows), to: keyboard)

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
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
                shortcutButtons[action] = button
                let controls = NSStackView(views: [button])
                controls.spacing = 12
                return SettingsLayout.row(action.title, controls)
            }
            add(SettingsLayout.section(group.title, rows: rows), to: keyboard)
        }
        let reset = WorkspaceButton("Rétablir les raccourcis par défaut")
        reset.target = self
        reset.action = #selector(resetShortcuts)
        let footer = NSStackView(views: [reset, resetStatus])
        footer.spacing = 14
        add(footer, to: keyboard)
        updateShortcutLabels()
    }

    private static func configure(_ pane: NSStackView) {
        pane.orientation = .vertical
        pane.alignment = .leading
        pane.spacing = 26
    }

    private func add(_ section: NSView, to pane: NSStackView) {
        pane.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: pane.widthAnchor).isActive = true
    }

    private func display(_ page: NSView, title: String) {
        titleLabel.stringValue = title
        content.subviews.forEach { $0.removeFromSuperview() }
        // A readable column, centered in wide panels without forcing narrow windows wider.
        let column = NSView()
        column.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(column)
        for child in [titleLabel, panePicker, page] {
            child.translatesAutoresizingMaskIntoConstraints = false
            column.addSubview(child)
        }
        let preferred = column.widthAnchor.constraint(equalToConstant: SettingsLayout.maximumWidth)
        preferred.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            preferred,
            column.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            column.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            column.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            column.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -32),
            titleLabel.topAnchor.constraint(equalTo: column.topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: panePicker.leadingAnchor, constant: -12),
            panePicker.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            panePicker.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            page.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 24),
            page.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: column.bottomAnchor),
        ])
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func recordShortcut(_ sender: NSButton) {
        let action = ShortcutAction.allCases[sender.tag]
        cancelRecording()
        resetStatus.stringValue = ""
        recording = action
        recordingStatus.stringValue = "Appuyez sur un raccourci, ou sur Échap pour annuler."
        // The message sits on the row being edited, wherever the page is scrolled.
        (sender.superview as? NSStackView)?.insertArrangedSubview(recordingStatus, at: 0)
        updateShortcutLabels()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, view.window?.isKeyWindow == true, let recording else { return event }
            guard event.type == .keyDown else {
                cancelRecording()
                return event
            }
            if event.keyCode == 53 {
                cancelRecording()
                return nil
            }
            guard let shortcut = Shortcut(event: event) else {
                recordingStatus.stringValue = "Utilisez Commande avec une lettre ou un chiffre."
                return nil
            }
            if let conflict = settings.conflict(for: shortcut, excluding: recording) {
                recordingStatus.textColor = WorkspaceTheme.attention
                recordingStatus.stringValue = "\(shortcut.label) est déjà utilisé par \(conflict)."
                return nil
            }
            settings.setShortcut(shortcut, for: recording)
            cancelRecording()
            return nil
        }
    }

    @objc private func recordVoiceShortcut(_ sender: NSButton) {
        let kind = CTOVoiceShortcutKind.allCases[sender.tag]
        cancelRecording()
        resetStatus.stringValue = ""
        recordingVoiceShortcut = kind
        voiceCaptureSession.reset()
        CTOVoiceEngine.setGlobalHotkeysSuspended(true)
        recordingStatus.textColor = WorkspaceTheme.muted
        recordingStatus.stringValue = "Appuyez sur une touche ou combinaison, ou sur Échap pour annuler."
        (sender.superview as? NSStackView)?.insertArrangedSubview(recordingStatus, at: 0)
        updateShortcutLabels()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, let activeKind = recordingVoiceShortcut else { return event }
            if event.type == .leftMouseDown {
                cancelRecording()
                return event
            }
            guard view.window?.isKeyWindow == true else { return event }
            switch voiceCaptureSession.process(event) {
            case .none:
                return event.type == .keyDown ? nil : event
            case .cancelled:
                cancelRecording()
                return nil
            case .captured(let captured):
                if let conflict = settings.voiceShortcutConflict(for: captured, kind: activeKind) {
                    recordingStatus.textColor = WorkspaceTheme.attention
                    recordingStatus.stringValue = "\(captured.displayLabel) est déjà utilisé par \(conflict)."
                    return event.type == .keyDown ? nil : event
                }
                settings.setVoiceShortcut(captured, for: activeKind)
                cancelRecording()
                return event.type == .keyDown ? nil : event
            }
        }
    }

    @objc private func clearGoalVoiceShortcut() {
        cancelRecording()
        resetStatus.stringValue = ""
        settings.setVoiceShortcut(nil, for: .goal)
        updateShortcutLabels()
    }

    @objc private func voicePushToTalkModeChanged() {
        guard let raw = voicePushToTalkModePopup.selectedItem?.representedObject as? String,
              let mode = CTOVoicePushToTalkMode(rawValue: raw) else { return }
        var updated = settings.ctoVoicePreferences
        updated.pushToTalkMode = mode
        settings.ctoVoicePreferences = updated
    }

    private func updateShortcutLabels() {
        for (action, button) in shortcutButtons {
            let label = recording == action ? "Appuyez…" : (settings.shortcut(for: action)?.label ?? "—")
            button.title = label
            button.setAccessibilityLabel("\(action.title) : \(label)")
            button.emphasized = recording == action
        }
        let voicePrefs = settings.ctoVoicePreferences
        if let idx = voicePushToTalkModePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == voicePrefs.pushToTalkMode.rawValue }) {
            voicePushToTalkModePopup.selectItem(at: idx)
        }
        for (kind, button) in voiceShortcutButtons {
            let value = voicePrefs.shortcut(for: kind)?.displayLabel ?? "Non défini"
            let label = recordingVoiceShortcut == kind ? "Appuyez…" : value
            button.title = label
            button.setAccessibilityLabel("\(kind.title) : \(label)")
            button.emphasized = recordingVoiceShortcut == kind
        }
        clearGoalVoiceShortcutButton.isHidden = voicePrefs.goalPushToTalkKey == nil
    }

    @objc private func resetShortcuts() {
        cancelRecording()
        settings.resetShortcuts()
        updateShortcutLabels()
        resetStatus.stringValue = "Les raccourcis par défaut sont rétablis."
    }

    @objc private func chooseRoot() {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.prompt = "Choisir"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: (settings.projectsRoot as NSString).expandingTildeInPath)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                try settings.setProjectsRoot(url.path)
                updateRoot()
            } catch { updateRoot(error: error.localizedDescription) }
        }
    }

    private func updateRoot(error: String = "") {
        rootPath.stringValue = (settings.projectsRoot as NSString).abbreviatingWithTildeInPath
        rootPath.toolTip = settings.projectsRoot
        rootStatus.stringValue = error
        rootStatus.isHidden = error.isEmpty
    }
}

/// A search result: the setting on the left, its page on the right.
private final class SettingsResultRow: NSButton {
    private let pane: String
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(_ entry: SettingsSearchEntry) {
        pane = entry.pane.title
        super.init(frame: .zero)
        title = entry.label
        isBordered = false
        setButtonType(.momentaryPushIn)
        setAccessibilityLabel("\(entry.label), \(entry.pane.title)")
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: SettingsLayout.rowHeight) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    override func draw(_ dirtyRect: NSRect) {
        if hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let muted: [NSAttributedString.Key: Any] = [.font: WorkspaceTheme.ui(13), .foregroundColor: WorkspaceTheme.muted]
        let size = (pane as NSString).size(withAttributes: muted)
        let y = ((bounds.height - size.height) / 2).rounded()
        let paneX = bounds.width - SettingsLayout.inset - size.width
        (pane as NSString).draw(at: NSPoint(x: paneX, y: y), withAttributes: muted)
        (title as NSString).draw(in: NSRect(x: SettingsLayout.inset, y: y, width: max(0, paneX - SettingsLayout.inset - 12),
                                            height: size.height), withAttributes: [
            .font: WorkspaceTheme.ui(13), .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph,
        ])
    }
}

private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}
