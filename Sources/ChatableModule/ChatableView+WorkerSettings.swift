import AgentsCore
import AppKit
import AppUI

// MARK: - CTO Worker Settings

extension ChatableView {
    /// What a worker requested by the orchestrator actually runs with.
    public func ctoWorkerLaunch(agent: SessionAgent?, model: String?, effort: String?) -> CTOWorkerLaunch {
        state.ctoWorkerSettings.resolve(
            requestedAgent: agent,
            requestedModel: model,
            requestedEffort: effort,
            orchestrator: state.agent
        )
    }

    var ctoWorkerDirective: String? {
        CTOPromptBuilder.workerSettingsDirective(
            state.ctoWorkerSettings,
            orchestrator: state.agent,
            models: configSnapshots.mapValues(\.availableModels)
        )
    }

    public func setCTOWorkerSettings(_ settings: CTOWorkerSettings) {
        guard state.mode == .cto, state.ctoWorkerSettings != settings else { return }
        applyCTOWorkerSettings(settings)
        loadCTOWorkerConfigs()
        updateWorkerSettingsButtonAppearance()
        refreshWorkerSettingsPopover()
    }

    /// The dynamic grid only offers models the machine really has, so their lists are loaded ahead of the first prompt.
    func loadCTOWorkerConfigs() {
        let settings = state.ctoWorkerSettings
        if let agent = settings.agent {
            refreshAgentConfig(for: agent)
        } else if settings.isDynamic {
            CTOWorkerSettings.selectableAgents.forEach(refreshAgentConfig(for:))
        }
    }

    @objc func workerSettingsTapped() {
        guard state.mode == .cto else { return }
        activeWorkerSettingsPopover?.close()
        let controller = CTOWorkerSettingsPopoverController(settings: state.ctoWorkerSettings, snapshots: configSnapshots)
        controller.onChange = { [weak self] in self?.setCTOWorkerSettings($0) }
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        popover.show(relativeTo: workerSettingsButton.bounds, of: workerSettingsButton, preferredEdge: .minY)
        activeWorkerSettingsPopover = popover
    }

    func refreshWorkerSettingsPopover() {
        (activeWorkerSettingsPopover?.contentViewController as? CTOWorkerSettingsPopoverController)?
            .update(snapshots: configSnapshots)
    }

    func updateWorkerSettingsButtonAppearance() {
        let settings = state.ctoWorkerSettings
        let agent = settings.agent?.title ?? "au choix de CTO"
        workerSettingsButton.toolTip = "Agents workers : \(agent)\(settings.isDynamic ? " · mode dynamique" : "")"
        workerSettingsButton.contentTintColor = settings.isDynamic ? WorkspaceTheme.accent : WorkspaceTheme.muted
        if settings.isDynamic {
            WorkspaceTheme.fill(workerSettingsButton, color: WorkspaceTheme.accent.withAlphaComponent(0.16))
        } else {
            WorkspaceTheme.fill(workerSettingsButton, color: .clear)
        }
    }
}
