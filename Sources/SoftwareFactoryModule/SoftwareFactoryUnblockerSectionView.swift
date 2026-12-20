import AppUI
import RemoteSSH
import KanbanModule
import AppKit

public final class SoftwareFactoryUnblockerSectionView: NSStackView {
    public var onSavePolicy: ((SFUnblockPolicy) -> Void)?
    public var onRunNow: ((String?, Bool) -> Void)?
    public var onInspectRun: ((SFUnblockRunItem) -> Void)?

    private let policyContainer = NSStackView()
    private let runsContainer = NSStackView()

    private let enabledSwitch = NSSwitch()
    private let autoFixSwitch = NSSwitch()
    private let maxAttemptsField = NSTextField()
    private let maxAttemptsStepper = NSStepper()
    private let cooldownField = NSTextField()
    private let cooldownStepper = NSStepper()
    private let parallelField = NSTextField()
    private let parallelStepper = NSStepper()
    private let saveButton = WorkspaceButton("Enregistrer", emphasized: true)
    private let runNowButton = WorkspaceButton(symbol: "wrench.and.screwdriver", help: "Diagnostiquer la prochaine tâche bloquée", title: "Débloquer maintenant")

    private var currentSnapshot: SFOverviewSnapshot?
    private var selectedProject: String?
    private var currentPolicy = SFUnblockPolicy()
    private var isPopulating = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 18
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
        setAccessibilityIdentifier("sf.section.unblocker")

        enabledSwitch.setAccessibilityIdentifier("sf.unblock.enabledSwitch")
        autoFixSwitch.setAccessibilityIdentifier("sf.unblock.autoFixSwitch")
        saveButton.setAccessibilityIdentifier("sf.unblock.saveButton")
        saveButton.target = self
        saveButton.action = #selector(saveTapped)

        runNowButton.setAccessibilityIdentifier("sf.unblock.runNowButton")
        runNowButton.target = self
        runNowButton.action = #selector(runNowTapped)

        configureNumeric(field: maxAttemptsField, stepper: maxAttemptsStepper, min: 1, max: 5, step: 1, tag: 1)
        configureNumeric(field: cooldownField, stepper: cooldownStepper, min: 0, max: 3600, step: 30, tag: 2)
        configureNumeric(field: parallelField, stepper: parallelStepper, min: 1, max: 6, step: 1, tag: 3)

        for container in [policyContainer, runsContainer] {
            container.orientation = .vertical
            container.alignment = .leading
            container.spacing = 8
            container.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(container)
            container.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }

        buildPolicySection()
    }

    public required init?(coder: NSCoder) { nil }

    private var lastAppliedServerPolicy: SFUnblockPolicy?
    private var hasUnsavedPolicyEdits = false

    public func resetUnsavedPolicyEdits() {
        lastAppliedServerPolicy = nil
        hasUnsavedPolicyEdits = false
    }

    public func update(snapshot: SFOverviewSnapshot, selectedProject: String?) {
        self.currentSnapshot = snapshot
        self.selectedProject = selectedProject
        let policyChanged = lastAppliedServerPolicy != snapshot.unblockPolicy
        if policyChanged && !hasUnsavedPolicyEdits {
            self.currentPolicy = snapshot.unblockPolicy
            self.lastAppliedServerPolicy = snapshot.unblockPolicy
            isPopulating = true
            enabledSwitch.state = currentPolicy.enabled ? .on : .off
            autoFixSwitch.state = currentPolicy.autoFixSF ? .on : .off
            maxAttemptsStepper.integerValue = currentPolicy.maxAttemptsPerJob
            maxAttemptsField.stringValue = "\(currentPolicy.maxAttemptsPerJob)"
            cooldownStepper.integerValue = currentPolicy.cooldownSeconds
            cooldownField.stringValue = "\(currentPolicy.cooldownSeconds)"
            parallelStepper.integerValue = currentPolicy.maxParallel
            parallelField.stringValue = "\(currentPolicy.maxParallel)"
            isPopulating = false
        }

        rebuildRunsSection(snapshot, selectedProject: selectedProject)
    }

    private func buildPolicySection() {
        enabledSwitch.target = self
        enabledSwitch.action = #selector(switchChanged)
        autoFixSwitch.target = self
        autoFixSwitch.action = #selector(switchChanged)
        let attemptsControl = numericRow(field: maxAttemptsField, stepper: maxAttemptsStepper)
        let cooldownControl = numericRow(field: cooldownField, stepper: cooldownStepper)
        let parallelControl = numericRow(field: parallelField, stepper: parallelStepper)

        let footerRow = SFLayout.splitRow(leading: runNowButton, trailing: saveButton, stretchLeading: false)

        let rows: [NSView] = [
            SettingsLayout.row("Débloqueur automatique", enabledSwitch),
            SettingsLayout.row("Auto-correction de SoftwareFactory (worktree isolé)", autoFixSwitch),
            SettingsLayout.row("Tentatives maximales par tâche", attemptsControl),
            SettingsLayout.row("Délai minimal entre tentatives (secondes)", cooldownControl),
            SettingsLayout.row("Débloqueurs simultanés", parallelControl),
            SettingsLayout.wide(footerRow, verticalInset: 10),
        ]

        let section = SettingsLayout.section("Politique du Débloqueur", rows: rows)
        policyContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: policyContainer.widthAnchor).isActive = true
    }

    private func rebuildRunsSection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(runsContainer)
        let runs = snapshot.unblockRuns.filter { run in
            guard let selectedProject, !selectedProject.isEmpty else { return true }
            return run.project.lowercased() == selectedProject.lowercased()
        }

        let rows: [NSView]
        if runs.isEmpty {
            let empty = SFLayout.singleLineLabel("Aucune intervention enregistrée.", size: 12.5, color: WorkspaceTheme.muted)
            rows = [SettingsLayout.wide(empty, verticalInset: 10)]
        } else {
            rows = runs.prefix(25).map { buildRunRow($0) }
        }

        let section = SettingsLayout.section("Interventions récentes (\(runs.count))", rows: rows)
        runsContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: runsContainer.widthAnchor).isActive = true
    }

    private func buildRunRow(_ run: SFUnblockRunItem) -> NSView {
        let stateColor: NSColor
        switch run.state {
        case "applied", "resolved", "done": stateColor = .systemGreen
        case "failed", "escalated", "blocked": stateColor = WorkspaceTheme.attention
        case "running": stateColor = WorkspaceTheme.accent
        default: stateColor = WorkspaceTheme.muted
        }

        let badge = SFLayout.badgeLabel(run.state.uppercased(), color: stateColor)
        var titleParts = [run.project.isEmpty ? "SF" : run.project, String(run.jobID.prefix(8))]
        if !run.action.isEmpty { titleParts.append(run.action) }
        if !run.category.isEmpty { titleParts.append(run.category) }
        let title = SFLayout.singleLineLabel(titleParts.joined(separator: " · "), size: 12.5, weight: .semibold)

        let head = SFLayout.badgeTitleRow(badge: badge, title: title)
        var lines: [NSView] = [head]

        let detailText = !run.summary.isEmpty ? run.summary : run.error
        if !detailText.isEmpty {
            let sub = SFLayout.wrappingLabel(
                detailText,
                size: 11.5,
                color: run.error.isEmpty ? WorkspaceTheme.muted : WorkspaceTheme.attention,
                maxLines: 2
            )
            lines.append(sub)
        }

        if !run.sfCommit.isEmpty {
            let commitLabel = SFLayout.singleLineLabel(
                "Correctif SF : \(run.sfBranch.isEmpty ? "" : "\(run.sfBranch) · ")\(String(run.sfCommit.prefix(10)))",
                size: 11,
                color: WorkspaceTheme.accent
            )
            lines.append(commitLabel)
        }

        let col = SFLayout.textColumn(lines, spacing: 3)

        let inspectBtn = WorkspaceButton(symbol: "doc.text", help: "Afficher le rapport complet", title: "Rapport")
        inspectBtn.target = self
        inspectBtn.action = #selector(inspectRunTapped(_:))
        inspectBtn.identifier = NSUserInterfaceItemIdentifier(run.id)

        let row = SFLayout.splitRow(leading: col, trailing: inspectBtn, spacing: 12)
        return SettingsLayout.wide(row, verticalInset: 8)
    }

    // MARK: - Helpers

    private func configureNumeric(field: NSTextField, stepper: NSStepper, min: Int, max: Int, step: Int, tag: Int) {
        field.font = WorkspaceTheme.mono(12.5)
        field.alignment = .right
        field.textColor = WorkspaceTheme.text
        field.isBordered = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.tag = tag
        field.target = self
        field.action = #selector(numericFieldEdited(_:))
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 64).isActive = true

        stepper.minValue = Double(min)
        stepper.maxValue = Double(max)
        stepper.increment = Double(step)
        stepper.valueWraps = false
        stepper.tag = tag
        stepper.target = self
        stepper.action = #selector(numericStepperChanged(_:))
    }

    private func numericRow(field: NSTextField, stepper: NSStepper) -> NSView {
        let stack = NSStackView(views: [field, stepper])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }

    @objc private func switchChanged() {
        guard !isPopulating else { return }
        hasUnsavedPolicyEdits = true
    }

    @objc private func numericStepperChanged(_ sender: NSStepper) {
        guard !isPopulating else { return }
        hasUnsavedPolicyEdits = true
        switch sender.tag {
        case 1: maxAttemptsField.stringValue = "\(sender.integerValue)"
        case 2: cooldownField.stringValue = "\(sender.integerValue)"
        case 3: parallelField.stringValue = "\(sender.integerValue)"
        default: break
        }
    }

    @objc private func numericFieldEdited(_ sender: NSTextField) {
        guard !isPopulating else { return }
        hasUnsavedPolicyEdits = true
        let val = Int(sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        switch sender.tag {
        case 1:
            let clamped = max(1, min(5, val ?? maxAttemptsStepper.integerValue))
            maxAttemptsStepper.integerValue = clamped
            maxAttemptsField.stringValue = "\(clamped)"
        case 2:
            let clamped = max(0, min(3600, val ?? cooldownStepper.integerValue))
            cooldownStepper.integerValue = clamped
            cooldownField.stringValue = "\(clamped)"
        case 3:
            let clamped = max(1, min(6, val ?? parallelStepper.integerValue))
            parallelStepper.integerValue = clamped
            parallelField.stringValue = "\(clamped)"
        default: break
        }
    }

    @objc private func saveTapped() {
        let updated = SFUnblockPolicy(
            enabled: enabledSwitch.state == .on,
            autoFixSF: autoFixSwitch.state == .on,
            maxAttemptsPerJob: max(1, min(5, Int(maxAttemptsField.stringValue) ?? maxAttemptsStepper.integerValue)),
            cooldownSeconds: max(0, min(3600, Int(cooldownField.stringValue) ?? cooldownStepper.integerValue)),
            maxParallel: max(1, min(6, Int(parallelField.stringValue) ?? parallelStepper.integerValue)),
            sfRepo: currentPolicy.sfRepo
        )
        hasUnsavedPolicyEdits = false
        lastAppliedServerPolicy = updated
        currentPolicy = updated
        onSavePolicy?(updated)
    }

    @objc private func runNowTapped() {
        onRunNow?(nil, false)
    }

    @objc private func inspectRunTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let run = currentSnapshot?.unblockRuns.first(where: { $0.id == id }) else { return }
        onInspectRun?(run)
    }

    private func clear(_ stack: NSStackView) {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }
}
