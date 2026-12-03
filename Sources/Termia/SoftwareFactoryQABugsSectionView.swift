import AppKit

final class SoftwareFactoryQABugsSectionView: NSStackView {
    var onSaveQAPolicy: ((String, Bool, Bool) -> Void)?
    var onRunQA: ((String, Bool, Bool, Bool) -> Void)?
    var onInspectQARun: ((SFQARunItem) -> Void)?
    var onRequestReportBug: ((String?) -> Void)?
    var onResolveBug: ((SFBugItem) -> Void)?

    private let qaPolicyContainer = NSStackView()
    private let qaRunsContainer = NSStackView()
    private let bugsContainer = NSStackView()

    private let projectPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let bugHuntSwitch = NSSwitch()
    private let webHealthSwitch = NSSwitch()
    private let staticOnlyCheckbox = NSButton(checkboxWithTitle: "Statique uniquement", target: nil, action: nil)
    private let createKanbanCheckbox = NSButton(checkboxWithTitle: "Créer cartes Kanban", target: nil, action: nil)
    private let bugFilter = SegmentedPill([("Ouverts", nil), ("Corrigés", nil), ("Tous", nil)], selected: 0, label: "Filtre bugs")

    private var currentSnapshot: SFOverviewSnapshot?
    private var selectedProjectFilter: String?
    private var activePolicyProject: String?
    private var bugStatusFilterIndex = 0
    private var isPopulating = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 18
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
        setAccessibilityIdentifier("sf.section.qabugs")

        projectPopup.target = self
        projectPopup.action = #selector(policyProjectChanged)
        projectPopup.setAccessibilityIdentifier("sf.qa.projectPopup")

        bugHuntSwitch.target = self
        bugHuntSwitch.action = #selector(qaPolicySwitchChanged)
        bugHuntSwitch.setAccessibilityIdentifier("sf.qa.bugHuntSwitch")

        webHealthSwitch.target = self
        webHealthSwitch.action = #selector(qaPolicySwitchChanged)
        webHealthSwitch.setAccessibilityIdentifier("sf.qa.webHealthSwitch")

        createKanbanCheckbox.state = .on

        bugFilter.onChange = { [weak self] idx in
            self?.bugStatusFilterIndex = idx
            if let snap = self?.currentSnapshot {
                self?.rebuildBugsSection(snap, selectedProject: self?.selectedProjectFilter)
            }
        }

        for container in [qaPolicyContainer, qaRunsContainer, bugsContainer] {
            container.orientation = .vertical
            container.alignment = .leading
            container.spacing = 8
            container.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(container)
            container.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(snapshot: SFOverviewSnapshot, selectedProject: String?) {
        self.currentSnapshot = snapshot
        self.selectedProjectFilter = selectedProject
        rebuildQAPolicySection(snapshot, selectedProject: selectedProject)
        rebuildQARunsSection(snapshot, selectedProject: selectedProject)
        rebuildBugsSection(snapshot, selectedProject: selectedProject)
    }

    private func rebuildQAPolicySection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(qaPolicyContainer)
        isPopulating = true
        defer { isPopulating = false }

        projectPopup.removeAllItems()
        for proj in snapshot.projects {
            projectPopup.addItem(withTitle: proj.name)
        }

        if let selectedProject,
           let match = snapshot.projects.first(where: { $0.name.lowercased() == selectedProject.lowercased() }) {
            activePolicyProject = match.name
        } else if activePolicyProject == nil || !snapshot.projects.contains(where: { $0.name == activePolicyProject }) {
            activePolicyProject = snapshot.projects.first?.name
        }

        if let activePolicyProject,
           let idx = snapshot.projects.firstIndex(where: { $0.name == activePolicyProject }) {
            projectPopup.selectItem(at: idx)
            let proj = snapshot.projects[idx]
            bugHuntSwitch.state = proj.bugHunt ? .on : .off
            webHealthSwitch.state = proj.webHealth ? .on : .off
        }

        let hasProjects = !snapshot.projects.isEmpty
        projectPopup.isEnabled = hasProjects
        bugHuntSwitch.isEnabled = hasProjects
        webHealthSwitch.isEnabled = hasProjects

        let runQABtn = WorkspaceButton(symbol: "checkmark.shield", help: "Lancer un audit QA proactif sur dev", title: "Lancer l'audit QA", emphasized: true)
        runQABtn.setAccessibilityIdentifier("sf.qa.runButton")
        runQABtn.isEnabled = hasProjects
        runQABtn.target = self
        runQABtn.action = #selector(runQATapped)

        let launchRow = NSStackView(views: [staticOnlyCheckbox, createKanbanCheckbox, NSView(), runQABtn])
        launchRow.orientation = .horizontal
        launchRow.alignment = .centerY
        launchRow.spacing = 12

        let rows: [NSView] = [
            SettingsLayout.row("Projet", projectPopup),
            SettingsLayout.row("Passe Bug-hunter dédiée", bugHuntSwitch),
            SettingsLayout.row("Santé runtime web (Chromium)", webHealthSwitch),
            SettingsLayout.wide(launchRow, verticalInset: 10),
        ]

        let section = SettingsLayout.section("Audit QA & Chasse aux bugs", rows: rows)
        qaPolicyContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: qaPolicyContainer.widthAnchor).isActive = true
    }

    private func rebuildQARunsSection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(qaRunsContainer)
        let runs = snapshot.qaRuns.filter { run in
            guard let selectedProject, !selectedProject.isEmpty else { return true }
            return run.project.lowercased() == selectedProject.lowercased()
        }

        let rows: [NSView]
        if runs.isEmpty {
            let empty = WorkspaceTheme.label("Aucune campagne QA enregistrée.", size: 12.5, color: WorkspaceTheme.muted)
            rows = [SettingsLayout.wide(empty, verticalInset: 10)]
        } else {
            rows = runs.prefix(15).map { run in
                let passed = run.state == "passed"
                let badge = WorkspaceTheme.label(
                    passed ? "OK" : run.state.uppercased(),
                    size: 10.5,
                    color: passed ? .systemGreen : WorkspaceTheme.attention,
                    weight: .semibold
                )
                let headerText = "\(run.project) · \(run.rev) (\(String(run.sha.prefix(8))))"
                let title = WorkspaceTheme.label(headerText, size: 12.5, weight: .semibold)
                let summary = WorkspaceTheme.label(run.summary.isEmpty ? run.id : run.summary, size: 11.5, color: WorkspaceTheme.muted)
                summary.lineBreakMode = .byTruncatingTail

                let headRow = NSStackView(views: [badge, title])
                headRow.orientation = .horizontal
                headRow.alignment = .centerY
                headRow.spacing = 8

                let left = NSStackView(views: [headRow, summary])
                left.orientation = .vertical
                left.alignment = .leading
                left.spacing = 2

                let spacer = NSView()
                spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

                let reportBtn = WorkspaceButton(symbol: "doc.text", help: "Voir le rapport QA", title: "Rapport")
                reportBtn.target = self
                reportBtn.action = #selector(inspectQARunTapped(_:))
                reportBtn.identifier = NSUserInterfaceItemIdentifier(run.id)

                let row = NSStackView(views: [left, spacer, reportBtn])
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 8
                return SettingsLayout.wide(row, verticalInset: 8)
            }
        }

        let section = SettingsLayout.section("Campagnes QA récentes (\(runs.count))", rows: rows)
        qaRunsContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: qaRunsContainer.widthAnchor).isActive = true
    }

    private func rebuildBugsSection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(bugsContainer)
        let projectFiltered = snapshot.bugs.filter { bug in
            guard let selectedProject, !selectedProject.isEmpty else { return true }
            return bug.project.lowercased() == selectedProject.lowercased()
        }
        let filtered = projectFiltered.filter { bug in
            switch bugStatusFilterIndex {
            case 0: return bug.status == "open" || bug.status == "fixing"
            case 1: return bug.status == "fixed" || bug.status == "wontfix"
            default: return true
            }
        }

        let reportBtn = WorkspaceButton(symbol: "ladybug", help: "Signaler un bug et mémoriser un garde-fou", title: "Signaler un bug", emphasized: true)
        reportBtn.setAccessibilityIdentifier("sf.bugs.reportButton")
        reportBtn.isEnabled = !snapshot.projects.isEmpty
        reportBtn.target = self
        reportBtn.action = #selector(reportBugTapped)

        let toolbarSpacer = NSView()
        toolbarSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbar = NSStackView(views: [bugFilter, toolbarSpacer, reportBtn])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 10

        var rows: [NSView] = [SettingsLayout.wide(toolbar, verticalInset: 8)]
        if filtered.isEmpty {
            let empty = WorkspaceTheme.label("Aucun bug dans ce filtre.", size: 12.5, color: WorkspaceTheme.muted)
            rows.append(SettingsLayout.wide(empty, verticalInset: 10))
        } else {
            for bug in filtered.prefix(30) {
                rows.append(buildBugRow(bug))
            }
        }

        let section = SettingsLayout.section("Bugs & Garde-fous (\(filtered.count))", rows: rows)
        bugsContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: bugsContainer.widthAnchor).isActive = true
    }

    private func buildBugRow(_ bug: SFBugItem) -> NSView {
        let sevColor: NSColor
        switch bug.severity {
        case "critical", "high": sevColor = WorkspaceTheme.attention
        default: sevColor = WorkspaceTheme.muted
        }
        let badge = WorkspaceTheme.label(bug.severity.uppercased(), size: 10.5, color: sevColor, weight: .semibold)
        let title = WorkspaceTheme.label(bug.title, size: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail

        let originLabel = bug.escaped ? "Échappé" : "Attrapé par SF"
        var metaParts = [bug.project, bug.category, bug.status, originLabel]
        if !bug.file.isEmpty { metaParts.append(bug.file) }
        let meta = WorkspaceTheme.label(metaParts.joined(separator: " · "), size: 11.5, color: WorkspaceTheme.muted)

        let head = NSStackView(views: [badge, title])
        head.orientation = .horizontal
        head.alignment = .centerY
        head.spacing = 8

        let col = NSStackView(views: [head, meta])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 2

        if !bug.guardrail.isEmpty {
            let guardLabel = WorkspaceTheme.label("Garde-fou : \(bug.guardrail)", size: 11.5, color: WorkspaceTheme.accent)
            guardLabel.lineBreakMode = .byTruncatingTail
            guardLabel.maximumNumberOfLines = 2
            col.addArrangedSubview(guardLabel)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [col, spacer])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8

        if bug.status == "open" || bug.status == "fixing" {
            let resolveBtn = WorkspaceButton(symbol: "checkmark.circle", help: "Clore ce bug et enregistrer un garde-fou", title: "Résoudre")
            resolveBtn.target = self
            resolveBtn.action = #selector(resolveBugTapped(_:))
            resolveBtn.identifier = NSUserInterfaceItemIdentifier(bug.id)
            row.addArrangedSubview(resolveBtn)
        }
        return SettingsLayout.wide(row, verticalInset: 8)
    }

    // MARK: - Actions

    @objc private func policyProjectChanged() {
        guard !isPopulating, let name = projectPopup.selectedItem?.title else { return }
        activePolicyProject = name
        if let proj = currentSnapshot?.projects.first(where: { $0.name == name }) {
            isPopulating = true
            bugHuntSwitch.state = proj.bugHunt ? .on : .off
            webHealthSwitch.state = proj.webHealth ? .on : .off
            isPopulating = false
        }
    }

    @objc private func qaPolicySwitchChanged() {
        guard !isPopulating, let project = activePolicyProject else { return }
        onSaveQAPolicy?(project, bugHuntSwitch.state == .on, webHealthSwitch.state == .on)
    }

    @objc private func runQATapped() {
        guard let project = activePolicyProject else { return }
        onRunQA?(
            project,
            staticOnlyCheckbox.state == .on,
            createKanbanCheckbox.state == .on,
            createKanbanCheckbox.state == .on
        )
    }

    @objc private func inspectQARunTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let run = currentSnapshot?.qaRuns.first(where: { $0.id == id }) else { return }
        onInspectQARun?(run)
    }

    @objc private func reportBugTapped() {
        onRequestReportBug?(activePolicyProject ?? selectedProjectFilter)
    }

    @objc private func resolveBugTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let bug = currentSnapshot?.bugs.first(where: { $0.id == id }) else { return }
        onResolveBug?(bug)
    }

    private func clear(_ stack: NSStackView) {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }
}
