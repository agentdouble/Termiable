import AgentsCore
import AppKit
import AppUI

/// One complexity level of the dynamic grid: its model, and its effort when the model leaves a choice.
final class CTOWorkerProfileRow: NSStackView {
    var onChange: ((_ model: String, _ effort: String?) -> Void)?

    let modelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    let effortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    /// Shown when the expected model is no longer offered.
    let notice = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.attention, weight: .regular)

    init(profile: CTOWorkerProfile, agent: SessionAgent, snapshot: ChatableAgentConfigSnapshot?) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .trailing
        spacing = 4

        var models = (snapshot?.availableModels ?? []).map { (title: $0.label, value: $0.id) }
        if let model = profile.model {
            if snapshot?.option(model) == nil { models.insert((model, model), at: 0) }
        } else {
            models.insert(("Modèle par défaut", ""), at: 0)
        }
        ChatableAgentSelectors.populate(modelPopup, choices: models, selected: profile.model ?? "")
        configure(modelPopup, label: "Modèle, niveau \(profile.complexity.title)", id: "\(profile.complexity.rawValue).model")

        let efforts = CTOWorkerProfile.efforts(of: profile.model, agent: agent, snapshot: snapshot)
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

        if let missing = profile.unavailableModel {
            notice.stringValue = "Le modèle \(missing) n’est pas disponible."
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
        guard let model = modelPopup.selectedItem?.representedObject as? String, !model.isEmpty else { return }
        onChange?(model, effortPopup.selectedItem?.representedObject as? String)
    }
}
