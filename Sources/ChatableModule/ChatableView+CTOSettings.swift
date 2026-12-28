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

    /// The dynamic grid only offers models the machine really has, so their lists are loaded ahead of the first prompt.
    func loadCTOWorkerConfigs(reloading: Bool = false) {
        let settings = state.ctoWorkerSettings
        if settings.isDynamic {
            CTOWorkerSettings.selectableAgents.forEach { refreshAgentConfig(for: $0, reloading: reloading) }
        } else if let agent = settings.agent {
            refreshAgentConfig(for: agent, reloading: reloading)
        }
        if settings.isDynamic || settings.agent != nil { refreshAgentAvailability(reloading: reloading) }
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

        moreButton.setAccessibilityIdentifier("chatable.cto.more")
        moreButton.target = self
        moreButton.action = #selector(moreTapped)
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

    /// The pill names the orchestrator and only marks the modes worth noticing: dynamic workers, screen access.
    func updateSettingsPill() {
        guard state.mode == .cto else { return }
        let workers = state.ctoWorkerSettings
        var marks: [ChatHeaderPill.Mark] = []
        var tips = [
            "Orchestrateur : \(state.agent.title)",
            "Workers : \(workers.isDynamic ? "mode dynamique" : workers.agent?.title ?? "au choix de CTO")",
        ]
        if workers.isDynamic { marks.append(.init(symbol: "sparkles", color: WorkspaceTheme.accent)) }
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
            screen = CTOScreenAccessController(mode: state.screenAccessMode, status: CTOPeekabooStatus.inspect())
            screen?.onSelectMode = { [weak self] in self?.setCTOScreenAccessMode($0) }
        }
        return CTOSettingsPopoverController(
            agentSelector: agentSelector, modelSelector: modelSelector, effortSelector: effortSelector,
            usageLabel: usageLabel, workers: workers, screen: screen
        )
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
        controller.refresh()
    }

    public func setCTOScreenAccessMode(_ mode: CTOScreenAccessMode) {
        guard state.mode == .cto, state.screenAccessMode != mode else { return }
        applyCTOScreenAccessMode(mode)
        updateSettingsPill()
    }

    /// `/model` and `/effort`: the CTO keeps these menus in its settings.
    func openModelPicker() {
        if state.mode == .cto { presentCTOSettings() } else { modelSelector.performClick(nil) }
    }

    func openEffortPicker() {
        if state.mode == .cto { presentCTOSettings() } else { effortSelector.performClick(nil) }
    }

    // MARK: Occasional actions

    func makeMoreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, symbol, action, enabled) in [
            ("Nouvelle discussion", "arrow.counterclockwise", #selector(resetTapped), resetButton.isEnabled),
            ("Historique", "clock.arrow.circlepath", #selector(historyTapped), true),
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
