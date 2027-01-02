import AgentsCore
import AppKit
import AppUI

// MARK: - CTO Header & Settings

extension ChatableView {
    /// What a worker requested by the orchestrator actually runs with.
    public func ctoWorkerLaunch(agent: SessionAgent?, model: String?, effort: String?) -> CTOWorkerLaunch {
        state.ctoWorkerSettings.resolve(
            requestedAgent: agent,
            requestedModel: model,
            requestedEffort: effort,
            orchestrator: state.agent,
            snapshots: workerSnapshots
        )
    }

    /// What a resumed worker runs with, applying explicit overrides or dynamic grid realignment.
    public func ctoWorkerResumeLaunch(
        for worker: CTOWorkerRecord,
        agent: SessionAgent?,
        model: String?,
        effort: String?
    ) -> CTOWorkerLaunch {
        if worker.isComputerUse && agent == nil && model == nil && effort == nil {
            return CTOWorkerLaunch(
                agent: worker.agent,
                model: worker.model,
                effort: worker.effort,
                notice: nil
            )
        }
        return state.ctoWorkerSettings.resolveResume(
            currentAgent: worker.agent,
            currentModel: worker.usedModel ?? worker.model,
            currentEffort: worker.usedEffort ?? worker.effort,
            isResumable: worker.isResumable,
            requestedAgent: agent,
            requestedModel: model,
            requestedEffort: effort,
            orchestrator: state.agent,
            snapshots: workerSnapshots
        )
    }

    /// What a fast computer-use (Peekaboo) worker runs with, according to the user's screen settings.
    public func ctoComputerUseLaunch() -> CTOWorkerLaunch {
        state.ctoComputerUseSettings.resolve(
            orchestrator: state.agent,
            orchestratorModel: state.modelOverride(for: state.agent),
            orchestratorEffort: state.effortOverride(for: state.agent),
            snapshots: workerSnapshots
        )
    }

    var ctoWorkerDirective: String? {
        CTOPromptBuilder.workerSettingsDirective(
            state.ctoWorkerSettings,
            orchestrator: state.agent,
            snapshots: workerSnapshots
        )
    }

    public func setCTOWorkerSettings(_ settings: CTOWorkerSettings) {
        guard state.mode == .cto, state.ctoWorkerSettings != settings else { return }
        applyCTOWorkerSettings(settings)
        loadCTOWorkerConfigs()
        updateSettingsPill()
    }

    public func setCTOComputerUseSettings(_ settings: CTOComputerUseSettings) {
        guard state.mode == .cto, state.ctoComputerUseSettings != settings else { return }
        applyCTOComputerUseSettings(settings)
        let shouldReloadFastLocal = connection == nil && (settings.agent == .codex || settings.agent == .claude)
        loadCTOWorkerConfigs(reloading: shouldReloadFastLocal)
        updateSettingsPill()
    }

    /// The dynamic grid and computer-use picker only offer models the machine really has, so their lists are loaded ahead of the first prompt.
    func loadCTOWorkerConfigs(reloading: Bool = false) {
        let settings = state.ctoWorkerSettings
        var agentsToRefresh = Set<SessionAgent>()
        if settings.isDynamic {
            agentsToRefresh.formUnion(CTOWorkerSettings.selectableAgents)
        } else if let agent = settings.agent {
            agentsToRefresh.insert(agent)
        }
        let needsComputerUseCatalog = !isRemoteTab && state.screenAccessMode != .off
        if needsComputerUseCatalog {
            agentsToRefresh.formUnion(CTOWorkerSettings.selectableAgents)
        }
        agentsToRefresh.forEach { refreshAgentConfig(for: $0, reloading: reloading) }
        if settings.isDynamic || settings.agent != nil || needsComputerUseCatalog {
            refreshAgentAvailability(reloading: reloading)
        }
    }

    /// What each agent offers on this machine, and whether it can run there.
    var workerSnapshots: [SessionAgent: ChatableAgentConfigSnapshot] {
        var snapshots = configSnapshots
        for agent in unavailableAgents ?? [] {
            var snapshot = snapshots[agent] ?? ChatableAgentConfigSnapshot(
                agent: agent, configuredModel: nil, configuredEffort: nil, availableModels: [],
                availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: agent), hasModelCatalog: false
            )
            snapshot.isAvailable = false
            snapshots[agent] = snapshot
        }
        return snapshots
    }

    private func refreshAgentAvailability(reloading: Bool) {
        guard reloading || unavailableAgents == nil, !isLoadingAgentAvailability else { return }
        isLoadingAgentAvailability = true
        let (machine, inspect) = (connection, inspectAgentAvailability)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let unavailable = inspect(machine)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                isLoadingAgentAvailability = false
                unavailableAgents = unavailable
                refreshSettingsPopover()
            }
        }
    }

    // MARK: Header

    func configureCTOHeaderControls() {
        guard state.mode == .cto else { return }
        detailedRepliesButton.setAccessibilityIdentifier("chatable.cto.detailedReplies")
        detailedRepliesButton.target = self
        detailedRepliesButton.action = #selector(toggleDetailedRepliesTapped)

        settingsPill.accessibilityName = "Réglages du CTO"
        settingsPill.setAccessibilityIdentifier("chatable.cto.settings")
        settingsPill.onPress = { [weak self] in self?.presentCTOSettings() }

        closedWorkersButton.outlined = false
        closedWorkersButton.isHidden = true
        closedWorkersButton.setAccessibilityIdentifier("chatable.cto.closedWorkers")
        closedWorkersButton.target = self
        closedWorkersButton.action = #selector(closedWorkersTapped)

        historyButton.toolTip = "Historique des conversations CTO"
        historyButton.setAccessibilityLabel("Historique des conversations CTO")

        moreButton.setAccessibilityIdentifier("chatable.cto.more")
        moreButton.target = self
        moreButton.action = #selector(moreTapped)

        autoCompactSelector.toolTip = "Compaction automatique du contexte CTO"
        autoCompactSelector.setAccessibilityLabel("Compaction auto")
        autoCompactSelector.setAccessibilityIdentifier("chatable.cto.autoCompactSelector")
        autoCompactSelector.target = self
        autoCompactSelector.action = #selector(changeAutoCompactFromPopup)
        autoCompactSelector.setContentHuggingPriority(.required, for: .horizontal)
        autoCompactSelector.setContentCompressionResistancePriority(.required, for: .horizontal)
        syncAutoCompactSelector()
        configureContextGauge()
    }

    public func setCTOAutoCompactThresholdTokens(_ tokens: Int) {
        let normalized = CTOContextCompaction.normalizedThreshold(tokens)
        guard state.mode == .cto, state.autoCompactThresholdTokens != normalized else { return }
        state.autoCompactThresholdTokens = normalized
        syncAutoCompactSelector()
        refreshContextGauge()
        onStateChanged?(state)
        refreshSettingsPopover()
    }

    func syncAutoCompactSelector() {
        guard state.mode == .cto else { return }
        isPopulatingPopup = true
        defer { isPopulatingPopup = false }
        let current = CTOContextCompaction.normalizedThreshold(state.autoCompactThresholdTokens)
        var values = CTOContextCompaction.presetThresholds
        if !values.contains(current) {
            values.append(current)
            values.sort()
        }
        autoCompactSelector.removeAllItems()
        for value in values {
            autoCompactSelector.addItem(withTitle: CTOContextCompaction.thresholdLabel(value))
            autoCompactSelector.lastItem?.representedObject = value
        }
        if let idx = autoCompactSelector.itemArray.firstIndex(where: { ($0.representedObject as? Int) == current }) {
            autoCompactSelector.selectItem(at: idx)
        }
    }

    @objc private func changeAutoCompactFromPopup() {
        guard !isPopulatingPopup,
              let value = autoCompactSelector.selectedItem?.representedObject as? Int else { return }
        setCTOAutoCompactThresholdTokens(value)
    }

    public var isDetailedRepliesEnabled: Bool { state.ctoDetailedReplies }

    public func setCTODetailedReplies(_ enabled: Bool) {
        guard state.mode == .cto, state.ctoDetailedReplies != enabled else { return }
        applyCTODetailedReplies(enabled)
        updateDetailedRepliesButtonAppearance()
    }

    @objc private func toggleDetailedRepliesTapped() {
        setCTODetailedReplies(!state.ctoDetailedReplies)
    }

    func updateDetailedRepliesButtonAppearance() {
        guard state.mode == .cto else { return }
        let active = state.ctoDetailedReplies
        let label = active
            ? "Réponses détaillées activées (cliquer pour revenir au mode court)"
            : "Réponses courtes par défaut (cliquer pour laisser CTO développer)"
        detailedRepliesButton.emphasized = active
        detailedRepliesButton.toolTip = label
        detailedRepliesButton.setAccessibilityLabel(label)
        detailedRepliesButton.setAccessibilityValue(active ? 1 : 0)
    }

    /// The pill names the orchestrator and only marks the modes worth noticing: dynamic workers, Kanban, screen access.
    func updateSettingsPill() {
        guard state.mode == .cto else { return }
        let workers = state.ctoWorkerSettings
        var marks: [ChatHeaderPill.Mark] = []
        var tips = [
            "Orchestrateur : \(state.agent.title)",
            "Workers : \(workers.isDynamic ? "mode dynamique" : workers.agent?.title ?? "au choix de CTO")",
        ]
        if workers.isDynamic { marks.append(.init(symbol: "sparkles", color: WorkspaceTheme.accent)) }
        if !isRemoteTab, state.ctoKanban.isEnabled {
            marks.append(.init(symbol: "rectangle.split.3x1", color: WorkspaceTheme.accent))
            tips.append("Mode Kanban : tickets dans Factory Studio")
        }
        if !isRemoteTab, state.screenAccessMode != .off {
            let controls = state.screenAccessMode == .control
            marks.append(.init(symbol: "display", color: controls ? WorkspaceTheme.attention : WorkspaceTheme.accent))
            tips.append("Écran : \(controls ? "voir et contrôler" : "voir")")
        }
        settingsPill.title = state.agent.title
        settingsPill.marks = marks
        settingsPill.toolTip = tips.joined(separator: "\n")
    }

    func makeCTOSettingsController() -> CTOSettingsPopoverController {
        let workers = CTOWorkerSettingsController(settings: state.ctoWorkerSettings, orchestrator: state.agent, snapshots: workerSnapshots)
        workers.onChange = { [weak self] in self?.setCTOWorkerSettings($0) }
        var screen: CTOScreenAccessController?
        if !isRemoteTab {
            screen = CTOScreenAccessController(
                mode: state.screenAccessMode,
                status: CTOPeekabooStatus.inspect(),
                computerUseSettings: state.ctoComputerUseSettings,
                orchestrator: state.agent,
                orchestratorModel: state.modelOverride(for: state.agent),
                orchestratorEffort: state.effortOverride(for: state.agent),
                snapshots: workerSnapshots
            )
            screen?.onSelectMode = { [weak self] in self?.setCTOScreenAccessMode($0) }
            screen?.onChangeComputerUse = { [weak self] in self?.setCTOComputerUseSettings($0) }
        }
        var kanban: CTOKanbanSettingsController?
        if !isRemoteTab {
            kanban = CTOKanbanSettingsController(isEnabled: state.ctoKanban.isEnabled, client: ctoFactoryStudioProvider?())
            kanban?.onChange = { [weak self] in self?.setCTOKanbanMode($0) }
        }
        return CTOSettingsPopoverController(
            agentSelector: agentSelector, modelSelector: modelSelector, effortSelector: effortSelector,
            autoCompactSelector: autoCompactSelector, usageLabel: usageLabel, workers: workers, kanban: kanban, screen: screen,
            voiceSection: makeCTOVoiceSettingsSection()
        )
    }

    private func makeCTOVoiceSettingsSection() -> NSView {
        let toggleButton = WorkspaceButton(isVoiceModeActive ? "Désactiver" : "Activer", emphasized: false)
        toggleButton.setAccessibilityIdentifier("chatable.cto.settings.voiceToggle")
        toggleButton.target = self
        toggleButton.action = #selector(toggleVoiceFromSettingsPopover)

        let configureButton = WorkspaceButton("Configurer…", emphasized: false)
        configureButton.setAccessibilityIdentifier("chatable.cto.settings.voiceConfigure")
        configureButton.target = self
        configureButton.action = #selector(openVoiceSettingsFromPopover)

        let stack = NSStackView(views: [
            CTOSettingsRow.line([CTOSettingsRow.title("Vocal"), NSView(), toggleButton]),
            CTOSettingsRow.make("Voix et dictée", configureButton),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = CTOSettingsRow.spacing
        for row in stack.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    @objc private func toggleVoiceFromSettingsPopover() {
        activeSettingsPopover?.close()
        setVoiceModeEnabled(!isVoiceModeActive)
    }

    @objc private func openVoiceSettingsFromPopover() {
        activeSettingsPopover?.close()
        let anchor = voiceSettingsButton.isHidden ? voiceModeButton : voiceSettingsButton
        presentVoiceSettings(relativeTo: anchor)
    }

    func presentCTOSettings() {
        guard state.mode == .cto else { return }
        activeSettingsPopover?.close()
        // Models come and go with the account: the grid is edited against the current lists.
        loadCTOWorkerConfigs(reloading: true)
        let popover = NSPopover()
        popover.contentViewController = makeCTOSettingsController()
        popover.behavior = .transient
        popover.show(relativeTo: settingsPill.bounds, of: settingsPill, preferredEdge: .minY)
        activeSettingsPopover = popover
    }

    func refreshSettingsPopover() {
        guard let controller = activeSettingsPopover?.contentViewController as? CTOSettingsPopoverController else { return }
        controller.workers.update(snapshots: workerSnapshots, orchestrator: state.agent)
        controller.screen?.update(
            snapshots: workerSnapshots,
            orchestrator: state.agent,
            orchestratorModel: state.modelOverride(for: state.agent),
            orchestratorEffort: state.effortOverride(for: state.agent)
        )
        controller.refresh()
    }

    public func setCTOScreenAccessMode(_ mode: CTOScreenAccessMode) {
        guard state.mode == .cto, state.screenAccessMode != mode else { return }
        applyCTOScreenAccessMode(mode)
        if mode != .off { loadCTOWorkerConfigs(reloading: true) }
        updateSettingsPill()
    }

    /// `/model` and `/effort`: the CTO keeps these menus in its settings.
    func openModelPicker() {
        if state.mode == .cto { presentCTOSettings() } else { modelSelector.performClick(nil) }
    }

    func openEffortPicker() {
        if state.mode == .cto { presentCTOSettings() } else { effortSelector.performClick(nil) }
    }

    // MARK: History

    func makeCTOHistoryController() -> CTOHistoryPopoverController {
        archiveCurrentConversation()
        let controller = CTOHistoryPopoverController(
            conversations: archivedConversations(),
            currentThreadID: transcript.threadID
        )
        controller.onSelect = { [weak self] archived in
            self?.restoreConversation(archived)
        }
        controller.onRemove = { [weak self, weak controller] id in
            guard let self else { return }
            removeArchivedConversation(id: id)
            controller?.update(conversations: archivedConversations(), currentThreadID: transcript.threadID)
        }
        controller.onClearAll = { [weak self, weak controller] in
            guard let self else { return }
            clearHistoryTapped()
            controller?.update(conversations: archivedConversations(), currentThreadID: transcript.threadID)
        }
        return controller
    }

    func presentCTOHistory() {
        guard state.mode == .cto else { return }
        activeHistoryPopover?.close()
        let popover = NSPopover()
        popover.contentViewController = makeCTOHistoryController()
        popover.behavior = .transient
        popover.show(relativeTo: historyButton.bounds, of: historyButton, preferredEdge: .minY)
        activeHistoryPopover = popover
    }

    // MARK: Occasional actions

    func makeMoreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, symbol, action, enabled) in [
            ("Nouvelle discussion", "arrow.counterclockwise", #selector(resetTapped), resetButton.isEnabled),
            ("Reprendre dans un terminal", "terminal", #selector(openInTerminalTapped), true),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        return menu
    }

    @objc private func moreTapped() {
        makeMoreMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }
}
