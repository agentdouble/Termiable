import AgentsCore
import AppKit
import AppUI

/// Workers section of the CTO settings: either the grid of the dynamic mode, or a fixed agent, model and effort.
final class CTOWorkerSettingsController: NSViewController {
    var onChange: ((CTOWorkerSettings) -> Void)?
    var onLayoutChange: (() -> Void)?

    private(set) var settings: CTOWorkerSettings
    private var snapshots: [SessionAgent: ChatableAgentConfigSnapshot]
    private var orchestrator: SessionAgent

    let agentPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let dynamicSwitch = NSSwitch()
    let modelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let effortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private lazy var agentRow = CTOSettingsRow.make("Agent", agentPopup)
    private lazy var modelRow = CTOSettingsRow.make("Modèle", modelPopup)
    private lazy var effortRow = CTOSettingsRow.make("Effort", effortPopup)
    let profileGrid = NSStackView()
    private let stack = NSStackView()

    init(settings: CTOWorkerSettings, orchestrator: SessionAgent, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) {
        self.settings = settings
        self.orchestrator = orchestrator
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
        dynamicSwitch.toolTip = "CTO choisit l’agent, le modèle et l’effort selon la complexité de la tâche"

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
        for section in [CTOSettingsRow.make("Mode dynamique", dynamicSwitch), agentRow, modelRow, effortRow, profileGrid] {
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
    func update(snapshots: [SessionAgent: ChatableAgentConfigSnapshot], orchestrator: SessionAgent) {
        guard self.snapshots != snapshots || self.orchestrator != orchestrator else { return }
        self.snapshots = snapshots
        self.orchestrator = orchestrator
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
        agentRow.isHidden = settings.isDynamic
        modelRow.isHidden = fixedAgent == nil
        effortRow.isHidden = fixedAgent == nil
        if let fixedAgent {
            let snapshot = snapshots[fixedAgent]
            let selectedModel = settings.model(for: fixedAgent)
            ChatableAgentSelectors.populateModels(modelPopup, snapshot: snapshot, selected: selectedModel)
            ChatableAgentSelectors.populateEfforts(effortPopup, agent: fixedAgent, model: selectedModel, snapshot: snapshot, selected: settings.effort(for: fixedAgent))
        }

        profileGrid.isHidden = !settings.isDynamic
        profileGrid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if settings.isDynamic { addProfiles() }
        onLayoutChange?()
    }

    private func addProfiles() {
        let snapshots = snapshots
        let orchestrator = orchestrator
        for profile in settings.profiles(orchestrator: orchestrator, snapshots: snapshots) {
            let row = CTOWorkerProfileRow(profile: profile, snapshots: snapshots)
            row.onChange = { [weak self] agent, model, effort in
                self?.commit {
                    $0.setProfile(agent: agent, model: model, effort: effort, for: profile.complexity, orchestrator: orchestrator, snapshots: snapshots)
                }
            }
            addToGrid(row)
        }
        if settings.hasCustomGrid(orchestrator: orchestrator) {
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
        commit { $0.resetGrid(orchestrator: orchestrator) }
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
        guard let agent = settings.agent,
              let raw = modelPopup.selectedItem?.representedObject as? String else { return }
        guard let model = ChatableAgentSelectors.chosenModel(raw) else { return render() }
        commit { $0.setModel(model, for: agent) }
    }

    @objc private func effortChanged() {
        guard let agent = settings.agent else { return }
        commit { $0.setEffort(effortPopup.selectedItem?.representedObject as? String, for: agent) }
    }
}
