import AgentsCore
import AppKit
import ApplicationServices
import AppUI

/// Screen section of the CTO settings. Permissions only show up when something is missing.
final class CTOScreenAccessController: NSViewController {
    var onSelectMode: ((CTOScreenAccessMode) -> Void)?
    var onChangeComputerUse: ((CTOComputerUseSettings) -> Void)?
    var onLayoutChange: (() -> Void)?

    private static let modes: [CTOScreenAccessMode] = [.off, .viewOnly, .control]
    private static let autoFastValue = "auto"
    private static let sameAsCTOValue = "same"

    private var mode: CTOScreenAccessMode
    private var status: CTOPeekabooStatus
    private(set) var computerUseSettings: CTOComputerUseSettings
    private var orchestrator: SessionAgent
    private var orchestratorModel: String?
    private var orchestratorEffort: String?
    private var snapshots: [SessionAgent: ChatableAgentConfigSnapshot]

    let modeControl = NSSegmentedControl(labels: ["Désactivé", "Voir", "Contrôler"], trackingMode: .selectOne, target: nil, action: nil)
    let computerUseAgentPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let computerUseModelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let computerUseEffortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let installLabel = WorkspaceTheme.label("brew install openclaw/tap/peekaboo", size: 11, color: WorkspaceTheme.attention)
    private let screenButton = WorkspaceButton("Autoriser…")
    private let accessibilityButton = WorkspaceButton("Autoriser…")
    lazy var computerUseAgentRow = CTOSettingsRow.make("Agent", computerUseAgentPopup)
    lazy var computerUseModelRow = CTOSettingsRow.make("Modèle", computerUseModelPopup)
    lazy var computerUseEffortRow = CTOSettingsRow.make("Effort", computerUseEffortPopup)
    lazy var installRow = CTOSettingsRow.make("Peekaboo absent", installLabel)
    lazy var screenRow = CTOSettingsRow.make("Enregistrement d’écran", screenButton)
    lazy var accessibilityRow = CTOSettingsRow.make("Accessibilité", accessibilityButton)

    init(
        mode: CTOScreenAccessMode,
        status: CTOPeekabooStatus,
        computerUseSettings: CTOComputerUseSettings = CTOComputerUseSettings(),
        orchestrator: SessionAgent = .agy,
        orchestratorModel: String? = nil,
        orchestratorEffort: String? = nil,
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [:]
    ) {
        self.mode = mode
        self.status = status
        self.computerUseSettings = computerUseSettings
        self.orchestrator = orchestrator
        self.orchestratorModel = orchestratorModel
        self.orchestratorEffort = orchestratorEffort
        self.snapshots = snapshots
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.segmentStyle = .rounded
        modeControl.setAccessibilityLabel("Accès à l’écran")
        modeControl.setAccessibilityIdentifier("chatable.cto.screenAccess")

        configurePopup(
            computerUseAgentPopup,
            label: "Agent pour le contrôle d’écran",
            id: "chatable.cto.screen.computerUse.agent",
            action: #selector(computerUseAgentChanged)
        )
        configurePopup(
            computerUseModelPopup,
            label: "Modèle pour le contrôle d’écran",
            id: "chatable.cto.screen.computerUse.model",
            action: #selector(computerUseModelChanged)
        )
        configurePopup(
            computerUseEffortPopup,
            label: "Effort pour le contrôle d’écran",
            id: "chatable.cto.screen.computerUse.effort",
            action: #selector(computerUseEffortChanged)
        )

        installLabel.isSelectable = true
        installLabel.lineBreakMode = .byTruncatingMiddle
        screenButton.target = self
        screenButton.action = #selector(openScreenRecordingSettings)
        screenButton.toolTip = "Autoriser Termiable dans Réglages Système → Enregistrement de l’écran, puis relancer Termiable"
        accessibilityButton.target = self
        accessibilityButton.action = #selector(openAccessibilitySettings)
        accessibilityButton.toolTip = "Autoriser Termiable dans Réglages Système → Accessibilité"

        let stack = NSStackView(views: [
            CTOSettingsRow.title("Écran"),
            modeControl,
            computerUseAgentRow,
            computerUseModelRow,
            computerUseEffortRow,
            installRow,
            screenRow,
            accessibilityRow,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = CTOSettingsRow.spacing
        stack.detachesHiddenViews = true
        for row in stack.arrangedSubviews.dropFirst() {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        view = stack
        render()
    }

    /// Model lists can arrive while the popover is open (CLI discovery).
    func update(
        snapshots: [SessionAgent: ChatableAgentConfigSnapshot],
        orchestrator: SessionAgent,
        orchestratorModel: String? = nil,
        orchestratorEffort: String? = nil
    ) {
        guard self.snapshots != snapshots
            || self.orchestrator != orchestrator
            || self.orchestratorModel != orchestratorModel
            || self.orchestratorEffort != orchestratorEffort else { return }
        self.snapshots = snapshots
        self.orchestrator = orchestrator
        self.orchestratorModel = orchestratorModel
        self.orchestratorEffort = orchestratorEffort
        if isViewLoaded { render() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Permissions change in System Settings, outside the app.
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshStatus), name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func configurePopup(_ popup: NSPopUpButton, label: String, id: String, action: Selector) {
        popup.setAccessibilityLabel(label)
        popup.setAccessibilityIdentifier(id)
        popup.target = self
        popup.action = action
    }

    private func render() {
        modeControl.selectedSegment = Self.modes.firstIndex(of: mode) ?? 0

        let screenActive = mode != .off
        computerUseAgentRow.isHidden = !screenActive
        populateComputerUseAgentPopup()

        let customAgent = (screenActive && computerUseSettings.strategy == .custom) ? computerUseSettings.agent : nil
        computerUseModelRow.isHidden = customAgent == nil
        if let customAgent {
            let snapshot = snapshots[customAgent]
            populateComputerUseModelPopup(for: customAgent, snapshot: snapshot)
            let effectiveModel = computerUseSettings.model(for: customAgent)
                ?? CTOComputerUseSettings.fastModel(for: customAgent, snapshot: snapshot)
            let efforts = CTOWorkerProfile.efforts(of: effectiveModel, agent: customAgent, snapshot: snapshot)
            computerUseEffortRow.isHidden = efforts.count < 2
            if efforts.count >= 2 {
                populateComputerUseEffortPopup(for: customAgent, model: effectiveModel, efforts: efforts, snapshot: snapshot)
            }
        } else {
            computerUseEffortRow.isHidden = true
        }

        installRow.isHidden = !screenActive || status.isInstalled
        screenRow.isHidden = !screenActive || status.screenRecordingGranted
        accessibilityRow.isHidden = !screenActive || status.accessibilityGranted
        onLayoutChange?()
    }

    private func populateComputerUseAgentPopup() {
        computerUseAgentPopup.removeAllItems()
        let autoItem = NSMenuItem(title: "Auto (rapide)", action: nil, keyEquivalent: "")
        autoItem.representedObject = Self.autoFastValue
        computerUseAgentPopup.menu?.addItem(autoItem)

        let sameItem = NSMenuItem(title: "Même que CTO", action: nil, keyEquivalent: "")
        sameItem.representedObject = Self.sameAsCTOValue
        computerUseAgentPopup.menu?.addItem(sameItem)

        computerUseAgentPopup.menu?.addItem(.separator())

        for agent in CTOWorkerSettings.selectableAgents {
            let item = NSMenuItem(title: agent.title, action: nil, keyEquivalent: "")
            item.representedObject = agent.rawValue
            item.image = ChatableAgentSelectors.icon(for: agent)
            computerUseAgentPopup.menu?.addItem(item)
        }

        let selectedValue: String
        switch computerUseSettings.strategy {
        case .fastDefault: selectedValue = Self.autoFastValue
        case .sameAsCTO: selectedValue = Self.sameAsCTOValue
        case .custom: selectedValue = computerUseSettings.agent?.rawValue ?? Self.autoFastValue
        }
        if let idx = computerUseAgentPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedValue }) {
            computerUseAgentPopup.selectItem(at: idx)
        } else {
            computerUseAgentPopup.selectItem(at: 0)
        }
        let summary = computerUseSettings.resolvedDisplaySummary(
            orchestrator: orchestrator,
            orchestratorModel: orchestratorModel,
            orchestratorEffort: orchestratorEffort,
            snapshots: snapshots
        )
        computerUseAgentPopup.toolTip = "Pilotage d’écran : \(summary)"
    }

    private func populateComputerUseModelPopup(for agent: SessionAgent, snapshot: ChatableAgentConfigSnapshot?) {
        let selected = computerUseSettings.model(for: agent)
        let fastLabel = CTOComputerUseSettings.fastModelLabel(for: agent, snapshot: snapshot)
        computerUseModelPopup.removeAllItems()
        let leading = NSMenuItem(
            title: fastLabel.map { "Rapide (\($0))" } ?? "Rapide par défaut",
            action: nil,
            keyEquivalent: ""
        )
        leading.representedObject = ""
        computerUseModelPopup.menu?.addItem(leading)

        var addedIDs = Set<String>()
        for option in snapshot?.availableModels ?? [] {
            guard addedIDs.insert(option.id.lowercased()).inserted else { continue }
            let item = NSMenuItem(title: option.label, action: nil, keyEquivalent: "")
            item.representedObject = option.id
            computerUseModelPopup.menu?.addItem(item)
        }
        if let selected, !addedIDs.contains(selected.lowercased()) {
            let item = NSMenuItem(title: selected, action: nil, keyEquivalent: "")
            item.representedObject = selected
            computerUseModelPopup.menu?.addItem(item)
        }
        if ChatableAgentSelectors.acceptsCustomModel(agent) {
            let item = NSMenuItem(title: ChatableAgentSelectors.customModelTitle, action: nil, keyEquivalent: "")
            item.representedObject = ChatableAgentSelectors.customModelValue
            computerUseModelPopup.menu?.addItem(item)
        }
        if let selected,
           let idx = computerUseModelPopup.itemArray.firstIndex(where: {
               ($0.representedObject as? String)?.caseInsensitiveCompare(selected) == .orderedSame
           }) {
            computerUseModelPopup.selectItem(at: idx)
        } else {
            computerUseModelPopup.selectItem(at: 0)
        }
    }

    private func populateComputerUseEffortPopup(
        for agent: SessionAgent,
        model: String?,
        efforts: [String],
        snapshot: ChatableAgentConfigSnapshot?
    ) {
        let selected = computerUseSettings.effort(for: agent)
        let defaultFast = CTOComputerUseSettings.fastEffort(for: model, agent: agent, snapshot: snapshot)
        computerUseEffortPopup.removeAllItems()
        let leading = NSMenuItem(
            title: defaultFast.map { "Rapide (\(ChatableAgentSelectors.displayEffort($0)))" } ?? "Effort par défaut",
            action: nil,
            keyEquivalent: ""
        )
        leading.representedObject = ""
        computerUseEffortPopup.menu?.addItem(leading)

        for level in efforts {
            let item = NSMenuItem(title: ChatableAgentSelectors.displayEffort(level), action: nil, keyEquivalent: "")
            item.representedObject = level
            computerUseEffortPopup.menu?.addItem(item)
        }
        if let selected,
           let idx = computerUseEffortPopup.itemArray.firstIndex(where: {
               ($0.representedObject as? String)?.caseInsensitiveCompare(selected) == .orderedSame
           }) {
            computerUseEffortPopup.selectItem(at: idx)
        } else {
            computerUseEffortPopup.selectItem(at: 0)
        }
    }

    private func commitComputerUse(_ change: (inout CTOComputerUseSettings) -> Void) {
        change(&computerUseSettings)
        render()
        onChangeComputerUse?(computerUseSettings)
    }

    @objc private func computerUseAgentChanged() {
        let raw = computerUseAgentPopup.selectedItem?.representedObject as? String ?? Self.autoFastValue
        commitComputerUse { settings in
            switch raw {
            case Self.autoFastValue:
                settings.strategy = .fastDefault
                settings.agent = nil
            case Self.sameAsCTOValue:
                settings.strategy = .sameAsCTO
                settings.agent = nil
            default:
                if let agent = SessionAgent(rawValue: raw) {
                    settings.strategy = .custom
                    settings.agent = agent
                }
            }
        }
    }

    @objc private func computerUseModelChanged() {
        guard let agent = computerUseSettings.agent,
              let value = computerUseModelPopup.selectedItem?.representedObject as? String else { return }
        guard let raw = ChatableAgentSelectors.chosenModel(value) else { return render() }
        commitComputerUse { settings in
            settings.setModel(raw, for: agent)
            // Keep stored effort only when compatible with the newly chosen model.
            let effectiveModel = settings.model(for: agent)
                ?? CTOComputerUseSettings.fastModel(for: agent, snapshot: snapshots[agent])
            let allowed = CTOWorkerProfile.efforts(of: effectiveModel, agent: agent, snapshot: snapshots[agent])
            if let existingEffort = settings.effort(for: agent),
               !allowed.contains(where: { $0.caseInsensitiveCompare(existingEffort) == .orderedSame }) {
                settings.setEffort(nil, for: agent)
            }
        }
    }

    @objc private func computerUseEffortChanged() {
        guard let agent = computerUseSettings.agent else { return }
        let raw = computerUseEffortPopup.selectedItem?.representedObject as? String
        commitComputerUse { $0.setEffort(raw, for: agent) }
    }

    @objc private func modeChanged() {
        mode = Self.modes[max(0, modeControl.selectedSegment)]
        status = CTOPeekabooStatus.inspect()
        if mode != .off && !status.screenRecordingGranted {
            CGRequestScreenCaptureAccess()
        }
        onSelectMode?(mode)
        render()
    }

    @objc private func refreshStatus() {
        status = CTOPeekabooStatus.inspect()
        render()
    }

    @objc private func openScreenRecordingSettings() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibilitySettings() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
