import AgentsCore
import AppKit
import AppUI

/// One complexity level of the grid: its model among all agents, and its effort when the model leaves a choice.
final class CTOWorkerProfileRow: NSStackView {
    var onChange: ((_ agent: SessionAgent, _ model: String, _ effort: String?) -> Void)?
    /// Selection to come back to when no custom model is typed.
    private var shownModel = ""

    let modelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let effortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    /// Shown when the expected model or agent cannot be used.
    let notice = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.attention, weight: .regular)

    init(profile: CTOWorkerProfile, snapshots: [SessionAgent: ChatableAgentConfigSnapshot]) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .trailing
        spacing = 4

        ChatableAgentSelectors.populateGridModels(modelPopup, snapshots: snapshots, selected: profile)
        shownModel = ChatableAgentSelectors.gridValue(profile.agent, profile.model ?? "")
        modelPopup.menu?.autoenablesItems = false
        configure(modelPopup, label: "Modèle, niveau \(profile.complexity.title), \(profile.agent.title)", id: "\(profile.complexity.rawValue).model")

        let efforts = CTOWorkerProfile.efforts(of: profile.model, agent: profile.agent, snapshot: snapshots[profile.agent])
        ChatableAgentSelectors.populate(
            effortPopup,
            choices: efforts.map { (ChatableAgentSelectors.displayEffort($0), $0) },
            selected: profile.effort
        )
        configure(effortPopup, label: "Effort, niveau \(profile.complexity.title)", id: "\(profile.complexity.rawValue).effort")
        effortPopup.isHidden = efforts.count < 2
        // An effort is recorded with a model: the agent's default model has none to record.
        effortPopup.isEnabled = profile.model != nil

        let controls = CTOSettingsRow.line([modelPopup, effortPopup])
        controls.detachesHiddenViews = true
        modelPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = CTOSettingsRow.make(profile.complexity.title, controls)
        addArrangedSubview(line)
        line.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

        if let text = profile.notice {
            notice.stringValue = text
            notice.lineBreakMode = .byTruncatingMiddle
            notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addArrangedSubview(notice)
        }
    }

    required init?(coder: NSCoder) { nil }

    private func configure(_ popup: NSPopUpButton, label: String, id: String) {
        popup.setAccessibilityLabel(label)
        popup.setAccessibilityIdentifier("chatable.cto.workers.profile.\(id)")
        popup.target = self
        popup.action = #selector(changed)
    }

    @objc private func changed() {
        guard let value = modelPopup.selectedItem?.representedObject as? String,
              let choice = ChatableAgentSelectors.gridChoice(value) else { return }
        guard let model = ChatableAgentSelectors.chosenModel(choice.model) else {
            modelPopup.selectItem(at: modelPopup.itemArray.firstIndex { $0.representedObject as? String == shownModel } ?? 0)
            return
        }
        onChange?(choice.agent, model, effortPopup.selectedItem?.representedObject as? String)
    }
}
