import AgentsCore
import AppKit
import AppUI

/// Workers section of the CTO settings: agent, dynamic mode, then the fixed model/effort or the grid the dynamic mode follows.
final class CTOWorkerSettingsController: NSViewController {
    var onChange: ((CTOWorkerSettings) -> Void)?
    var onLayoutChange: (() -> Void)?

    private(set) var settings: CTOWorkerSettings
    private var snapshots: [SessionAgent: ChatableAgentConfigSnapshot]

    let agentPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let dynamicSwitch = NSSwitch()
    let modelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let effortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private lazy var modelRow = CTOSettingsRow.make("Modèle", modelPopup)
    private lazy var effortRow = CTOSettingsRow.make("Effort", effortPopup)
    let profileGrid = NSStackView()
    /// Agent whose grid is shown when CTO chooses the agent.
    private var gridAgent = CTOWorkerSettings.selectableAgents[0]
    private let stack = NSStackView()

    init(settings: CTOWorkerSettings, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) {
        self.settings = settings
        self.snapshots = snapshots
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        view = root

        configure(agentPopup, label: "Agent des workers", id: "agent", action: #selector(agentChanged))
        configure(modelPopup, label: "Modèle des workers", id: "model", action: #selector(modelChanged))
        configure(effortPopup, label: "Effort des workers", id: "effort", action: #selector(effortChanged))
        configure(dynamicSwitch, label: "Mode dynamique", id: "dynamic", action: #selector(dynamicChanged))
        dynamicSwitch.controlSize = .small
        dynamicSwitch.toolTip = "CTO choisit le modèle et l’effort selon la complexité de la tâche"

        profileGrid.orientation = .vertical
        profileGrid.spacing = 8
        profileGrid.alignment = .leading

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = CTOSettingsRow.spacing
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        stack.addArrangedSubview(CTOSettingsRow.title("Agents workers"))
        for section in [CTOSettingsRow.make("Agent", agentPopup), CTOSettingsRow.make("Mode dynamique", dynamicSwitch), modelRow, effortRow, profileGrid] {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        render()
    }

    /// Model lists can arrive while the popover is open (CLI or SSH discovery).
    func update(snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) {
        guard self.snapshots != snapshots else { return }
        self.snapshots = snapshots
        if isViewLoaded { render() }
    }

    private func render() {
        ChatableAgentSelectors.populateAgents(
            agentPopup,
            leading: ("Au choix de CTO", ""),
            selected: settings.agent?.rawValue ?? ""
        )
        dynamicSwitch.state = settings.isDynamic ? .on : .off

        let fixedAgent = settings.isDynamic ? nil : settings.agent
        modelRow.isHidden = fixedAgent == nil
        effortRow.isHidden = fixedAgent == nil
        if let fixedAgent {
            let snapshot = snapshots[fixedAgent]
            ChatableAgentSelectors.populateModels(modelPopup, snapshot: snapshot, selected: settings.model(for: fixedAgent))
            ChatableAgentSelectors.populateEfforts(effortPopup, agent: fixedAgent, snapshot: snapshot, selected: settings.effort(for: fixedAgent))
        }

        profileGrid.isHidden = !settings.isDynamic
        profileGrid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if settings.isDynamic {
            if settings.agent == nil { addAgentTabs() }
            addProfiles(for: settings.agent ?? gridAgent)
        }
        onLayoutChange?()
    }

    private func addAgentTabs() {
        let agents = CTOWorkerSettings.selectableAgents
        let tabs = SegmentedPill(
            agents.map { agent in
                let incomplete = settings.profiles(for: agent, snapshot: snapshots[agent]).contains { $0.unavailableModel != nil }
                return (agent.title, incomplete ? "exclamationmark.triangle" : nil)
            },
            selected: agents.firstIndex(of: gridAgent) ?? 0,
            label: "Agent de la grille"
        )
        tabs.onChange = { [weak self] index in
            self?.gridAgent = agents[index]
            self?.render()
        }
        addToGrid(CTOSettingsRow.line([tabs, NSView()]))
    }

    private func addProfiles(for agent: SessionAgent) {
        let snapshot = snapshots[agent]
        for profile in settings.profiles(for: agent, snapshot: snapshot) {
            let row = CTOWorkerProfileRow(profile: profile, agent: agent, snapshot: snapshot)
            row.onChange = { [weak self] model, effort in
                self?.commit { $0.setProfile(model: model, effort: effort, for: profile.complexity, agent: agent, snapshot: snapshot) }
            }
            addToGrid(row)
        }
        if settings.hasCustomProfiles(for: agent) {
            let reset = WorkspaceButton("Rétablir les valeurs par défaut")
            reset.setAccessibilityIdentifier("chatable.cto.workers.resetProfiles")
            reset.target = self
            reset.action = #selector(resetProfiles)
            addToGrid(CTOSettingsRow.line([NSView(), reset]))
        }
    }

    private func addToGrid(_ row: NSView) {
        profileGrid.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: profileGrid.widthAnchor).isActive = true
    }

    @objc private func resetProfiles() {
        let agent = settings.agent ?? gridAgent
        commit { $0.resetProfiles(for: agent) }
    }

    private func configure(_ control: NSControl, label: String, id: String, action: Selector) {
        control.setAccessibilityLabel(label)
        control.setAccessibilityIdentifier("chatable.cto.workers.\(id)")
        control.target = self
        control.action = action
    }

    private func commit(_ change: (inout CTOWorkerSettings) -> Void) {
        change(&settings)
        render()
        onChange?(settings)
    }

    @objc private func agentChanged() {
        let raw = agentPopup.selectedItem?.representedObject as? String ?? ""
        commit { $0.agent = SessionAgent(rawValue: raw) }
    }

    @objc private func dynamicChanged() {
        commit { $0.isDynamic = dynamicSwitch.state == .on }
    }

    @objc private func modelChanged() {
        guard let agent = settings.agent else { return }
        commit { $0.setModel(modelPopup.selectedItem?.representedObject as? String, for: agent) }
    }

    @objc private func effortChanged() {
        guard let agent = settings.agent else { return }
        commit { $0.setEffort(effortPopup.selectedItem?.representedObject as? String, for: agent) }
    }
}
