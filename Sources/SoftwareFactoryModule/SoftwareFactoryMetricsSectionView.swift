import AppUI
import RemoteSSH
import KanbanModule
import AppKit

public final class SoftwareFactoryMetricsSectionView: NSStackView {
    public var onLoadProjectArtifacts: ((String) -> Void)?

    private let kpiContainer = NSStackView()
    public let roleChartsView = SoftwareFactoryRoleChartsView()
    private let usageContainer = NSStackView()
    private let memoryContainer = NSStackView()

    private let artifactProjectPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let loadArtifactsButton = WorkspaceButton(symbol: "arrow.down.circle", help: "Charger les parcours vérifiés et le profil design", title: "Charger")

    private var currentSnapshot: SFOverviewSnapshot?
    private var selectedProject: String?
    private var activeArtifactProject: String?
    private var loadedMemory: SFMemoryResponse?
    private var loadedDesign: SFDesignResponse?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 18
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
        setAccessibilityIdentifier("sf.section.metrics")

        artifactProjectPopup.target = self
        artifactProjectPopup.action = #selector(artifactProjectChanged)
        loadArtifactsButton.target = self
        loadArtifactsButton.action = #selector(loadArtifactsTapped)

        for container in [kpiContainer, usageContainer, memoryContainer] {
            container.orientation = .vertical
            container.alignment = .leading
            container.spacing = 8
            container.translatesAutoresizingMaskIntoConstraints = false
        }
        roleChartsView.translatesAutoresizingMaskIntoConstraints = false
        for section in [kpiContainer, roleChartsView, usageContainer, memoryContainer] as [NSView] {
            addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
    }

    public required init?(coder: NSCoder) { nil }

    public func update(snapshot: SFOverviewSnapshot, selectedProject: String?) {
        self.currentSnapshot = snapshot
        self.selectedProject = selectedProject
        rebuildKPISection(snapshot.metrics)
        roleChartsView.updateSelectedProject(selectedProject)
        rebuildUsageSection(snapshot.metrics.usage)
        rebuildMemorySection(snapshot, selectedProject: selectedProject)
    }

    public func setUsageHistoryLoading(_ loading: Bool) {
        roleChartsView.setLoading(loading)
    }

    public func updateUsageHistory(_ points: [SFUsagePoint]) {
        roleChartsView.update(points: points, selectedProject: selectedProject)
    }

    public func clearProjectArtifacts() {
        loadedMemory = nil
        loadedDesign = nil
        activeArtifactProject = nil
        if let snapshot = currentSnapshot {
            rebuildMemorySection(snapshot, selectedProject: selectedProject)
        }
    }

    public func updateProjectArtifacts(memory: SFMemoryResponse?, design: SFDesignResponse?) {
        self.loadedMemory = memory
        self.loadedDesign = design
        if let snapshot = currentSnapshot {
            rebuildMemorySection(snapshot, selectedProject: selectedProject)
        }
    }

    // MARK: - KPIs

    private func rebuildKPISection(_ metrics: SFMetricsSnapshot) {
        clear(kpiContainer)
        let detectionText: String
        if let rate = metrics.bugs.detectionRate {
            detectionText = String(format: "%.1f %% (%d SF / %d échappés)", rate, metrics.bugs.caughtBySF, metrics.bugs.escapedToHuman)
        } else {
            detectionText = "—"
        }

        let jobsValue = "\(metrics.jobs.verified)/\(metrics.jobs.total) vérifiés (\(metrics.jobs.verifiedFirstTry) 1er essai · \(metrics.jobs.repairedThenVerified) réparés · \(metrics.jobs.failed) échecs)"
        let proofsValue = "\(metrics.proofs.passed)/\(metrics.proofs.total) réussies · \(metrics.proofs.regressionsCaught) régression(s) bloquée(s) · \(String(format: "%.1f %%", metrics.proofs.inconclusiveRate)) sans conclusion"
        let bugsValue = "\(metrics.bugs.open) ouverts · \(metrics.bugs.fixed) corrigés · \(metrics.bugs.guardrailsCount) garde-fous"
        let costValue = String(
            format: "$%.2f · %@ tokens (%d appels)",
            metrics.usage.totals.costUSD,
            SoftwareFactoryActivitySectionView.formatCompact(metrics.usage.totals.totalTokens),
            metrics.usage.totals.calls
        )

        let rows: [NSView] = [
            SettingsLayout.row("Détection de bugs", metricValueLabel(detectionText)),
            SettingsLayout.row("Demandes", metricValueLabel(jobsValue)),
            SettingsLayout.row("Preuves & régressions", metricValueLabel(proofsValue)),
            SettingsLayout.row("Bugs & garde-fous", metricValueLabel(bugsValue)),
            SettingsLayout.row("Parcours mémoire", metricValueLabel("\(metrics.projectMemoryJourneys)")),
            SettingsLayout.row("Consommation totale", metricValueLabel(costValue)),
        ]

        let section = SettingsLayout.section("Qualité & Coûts", rows: rows)
        kpiContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: kpiContainer.widthAnchor).isActive = true
    }

    private func rebuildUsageSection(_ usage: SFMetricsSnapshot.UsageSummary) {
        clear(usageContainer)
        var rows: [NSView] = []

        for (provider, bucket) in usage.byProvider.sorted(by: {
            if $0.value.costUSD != $1.value.costUSD { return $0.value.costUSD > $1.value.costUSD }
            return $0.key < $1.key
        }) {
            let val = formatBucket(bucket)
            rows.append(SettingsLayout.row("Moteur · \(provider)", metricValueLabel(val)))
        }
        for (role, bucket) in usage.byRole.sorted(by: {
            if $0.value.costUSD != $1.value.costUSD { return $0.value.costUSD > $1.value.costUSD }
            return $0.key < $1.key
        }) {
            let val = formatBucket(bucket)
            rows.append(SettingsLayout.row("Rôle · \(role)", metricValueLabel(val)))
        }

        if rows.isEmpty {
            let empty = SFLayout.singleLineLabel("Aucune consommation enregistrée.", size: 12.5, color: WorkspaceTheme.muted)
            rows = [SettingsLayout.wide(empty, verticalInset: 10)]
        }

        let section = SettingsLayout.section("Détail par moteur et par rôle", rows: rows)
        usageContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: usageContainer.widthAnchor).isActive = true
    }

    private func rebuildMemorySection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(memoryContainer)
        artifactProjectPopup.removeAllItems()
        for proj in snapshot.projects {
            artifactProjectPopup.addItem(withTitle: proj.name)
        }
        if let selectedProject,
           let match = snapshot.projects.first(where: { $0.name.lowercased() == selectedProject.lowercased() }) {
            activeArtifactProject = match.name
        } else if activeArtifactProject == nil || !snapshot.projects.contains(where: { $0.name == activeArtifactProject }) {
            activeArtifactProject = snapshot.projects.first?.name
        }
        if let activeArtifactProject,
           let idx = snapshot.projects.firstIndex(where: { $0.name == activeArtifactProject }) {
            artifactProjectPopup.selectItem(at: idx)
        }

        let hasProjects = !snapshot.projects.isEmpty
        artifactProjectPopup.isEnabled = hasProjects
        loadArtifactsButton.isEnabled = hasProjects

        let pickerRow = SFLayout.splitRow(leading: artifactProjectPopup, trailing: loadArtifactsButton, spacing: 8, stretchLeading: false)

        var rows: [NSView] = [SettingsLayout.wide(pickerRow, verticalInset: 8)]

        if let design = loadedDesign, design.project == activeArtifactProject {
            if design.configured {
                let viewList = (design.policy?.views ?? []).map { "\($0.id) (\($0.path))" }.joined(separator: ", ")
                let fontText = design.policy?.font.map { "Police \($0)" } ?? "Profil actif"
                let text = viewList.isEmpty ? fontText : "\(fontText) · \(viewList)"
                rows.append(SettingsLayout.row("Design", metricValueLabel(text)))
            } else {
                rows.append(SettingsLayout.row("Design", metricValueLabel("Détection automatique (aucun profil dédié)")))
            }
        }

        if let memory = loadedMemory, memory.project == activeArtifactProject {
            if memory.journeys.isEmpty {
                let empty = SFLayout.singleLineLabel("Aucun parcours mémoire vérifié pour ce projet.", size: 12, color: WorkspaceTheme.muted)
                rows.append(SettingsLayout.wide(empty, verticalInset: 8))
            } else {
                for journey in memory.journeys.prefix(20) {
                    let title = SFLayout.wrappingLabel(journey.criterion.isEmpty ? journey.id : journey.criterion, size: 12.5, color: WorkspaceTheme.text, weight: .medium, maxLines: 2)
                    let cmd = journey.command.joined(separator: " ")
                    let meta = SFLayout.wrappingLabel(
                        "Attendu : \(journey.expected)\(cmd.isEmpty ? "" : " · \(cmd)")",
                        size: 11.5,
                        color: WorkspaceTheme.muted,
                        maxLines: 2
                    )
                    let col = SFLayout.textColumn([title, meta], spacing: 2)
                    rows.append(SettingsLayout.wide(col, verticalInset: 7))
                }
            }
        }

        let section = SettingsLayout.section("Mémoire de parcours & Design", rows: rows)
        memoryContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: memoryContainer.widthAnchor).isActive = true
    }

    private func metricValueLabel(_ text: String) -> NSTextField {
        let label = SFLayout.singleLineLabel(
            text,
            size: 12.5,
            color: WorkspaceTheme.muted,
            compressionPriority: NSLayoutConstraint.Priority(240)
        )
        label.alignment = .right
        return label
    }

    private func formatBucket(_ bucket: SFUsageBucket) -> String {
        let tok = SoftwareFactoryActivitySectionView.formatCompact(bucket.totalTokens)
        return String(format: "%d appels · %@ tok · $%.3f", bucket.calls, tok, bucket.costUSD)
    }

    @objc private func artifactProjectChanged() {
        activeArtifactProject = artifactProjectPopup.selectedItem?.title
        if let snapshot = currentSnapshot {
            rebuildMemorySection(snapshot, selectedProject: selectedProject)
        }
    }

    @objc private func loadArtifactsTapped() {
        guard let project = activeArtifactProject else { return }
        onLoadProjectArtifacts?(project)
    }

    private func clear(_ stack: NSStackView) {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }
}
