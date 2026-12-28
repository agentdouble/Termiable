import AgentsCore
import AppKit
import AppUI

/// Agent, dynamic mode, and either the fixed model/effort or the grid the dynamic mode follows.
final class CTOWorkerSettingsPopoverController: NSViewController {
    static let width: CGFloat = 340

    var onChange: ((CTOWorkerSettings) -> Void)?

    private(set) var settings: CTOWorkerSettings
    private var snapshots: [SessionAgent: ChatableAgentConfigSnapshot]

    let agentPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let dynamicSwitch = NSSwitch()
    let modelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let effortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private lazy var modelRow = row("Modèle", modelPopup)
    private lazy var effortRow = row("Effort", effortPopup)
    let profileGrid = NSStackView()
    private let stack = NSStackView()

    init(settings: CTOWorkerSettings, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) {
        self.settings = settings
        self.snapshots = snapshots
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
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
        stack.spacing = 12
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        let title = WorkspaceTheme.label("Agents workers", size: 13.5, color: WorkspaceTheme.text, weight: .semibold)
        stack.addArrangedSubview(title)
        for section in [row("Agent", agentPopup), row("Mode dynamique", dynamicSwitch), modelRow, effortRow, profileGrid] {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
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
            for agent in settings.agent.map({ [$0] }) ?? CTOWorkerSettings.selectableAgents {
                addProfiles(for: agent, showsAgent: settings.agent == nil)
            }
        }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    private func addProfiles(for agent: SessionAgent, showsAgent: Bool) {
        let models = snapshots[agent]?.availableModels ?? []
        if showsAgent {
            profileGrid.addArrangedSubview(WorkspaceTheme.label(agent.title, size: 11.5, color: WorkspaceTheme.text, weight: .semibold))
        }
        for profile in CTOWorkerProfile.available(for: agent, models: models) {
            let model = profile.model.map { id in models.first { $0.id == id }?.label ?? id } ?? "Modèle par défaut"
            let value = WorkspaceTheme.label(
                "\(model) · \(ChatableAgentSelectors.displayEffort(profile.effort))",
                size: 11.5, color: WorkspaceTheme.text, weight: .regular
            )
            value.lineBreakMode = .byTruncatingMiddle
            let line = row(profile.complexity.title, value)
            profileGrid.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: profileGrid.widthAnchor).isActive = true
        }
    }

    private func configure(_ control: NSControl, label: String, id: String, action: Selector) {
        control.setAccessibilityLabel(label)
        control.setAccessibilityIdentifier("chatable.cto.workers.\(id)")
        control.target = self
        control.action = action
    }

    private func row(_ title: String, _ control: NSView) -> NSView {
        let label = WorkspaceTheme.label(title, size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, NSView(), control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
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
