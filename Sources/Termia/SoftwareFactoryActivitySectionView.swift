import AppKit

final class SoftwareFactoryActivitySectionView: NSStackView {
    var onServiceSync: (() -> Void)?
    var onServiceRestart: (() -> Void)?
    var onServiceInstallToggle: ((Bool) -> Void)?
    var onToggleAutoMergeAll: ((Bool) -> Void)?
    var onToggleProjectAutoMerge: ((String, Bool) -> Void)?
    var onToggleProjectPause: ((String, Bool) -> Void)?
    var onInspectJobLogs: ((SFJobSummary) -> Void)?
    var onResumeJob: ((SFJobSummary) -> Void)?
    var onReviseOrAnswerJob: ((SFJobSummary) -> Void)?
    var onUnblockJob: ((SFJobSummary) -> Void)?
    var onToggleJobPause: ((SFJobSummary, Bool) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onCancelMergeEntry: ((SFMergeQueueEntry) -> Void)?

    private let serviceCard = NSStackView()
    private let projectsSectionContainer = NSStackView()
    private let mergeSectionContainer = NSStackView()
    private let jobsSectionContainer = NSStackView()

    private var currentSnapshot: SFOverviewSnapshot?
    private var selectedProject: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 18
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
        setAccessibilityIdentifier("sf.section.activity")

        for container in [serviceCard, projectsSectionContainer, mergeSectionContainer, jobsSectionContainer] {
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
        self.selectedProject = selectedProject
        rebuildServiceSection(snapshot)
        rebuildProjectsSection(snapshot, selectedProject: selectedProject)
        rebuildMergeSection(snapshot, selectedProject: selectedProject)
        rebuildJobsSection(snapshot, selectedProject: selectedProject)
    }

    // MARK: - Service Health

    private func rebuildServiceSection(_ snapshot: SFOverviewSnapshot) {
        clear(serviceCard)
        let svc = snapshot.service
        let statusText: String
        let statusColor: NSColor
        if svc.loaded {
            statusText = "Service actif"
            statusColor = .systemGreen
        } else if svc.plistInstalled {
            statusText = "Installé (arrêté)"
            statusColor = WorkspaceTheme.attention
        } else {
            statusText = "Non installé"
            statusColor = WorkspaceTheme.muted
        }

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        dot.layer?.backgroundColor = statusColor.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 9),
            dot.heightAnchor.constraint(equalToConstant: 9),
        ])

        var metaParts: [String] = [statusText]
        if !snapshot.version.commit.isEmpty {
            metaParts.append(snapshot.version.branch.isEmpty ? snapshot.version.commit : "\(snapshot.version.branch) @ \(snapshot.version.commit)")
        }
        metaParts.append("\(snapshot.allocation.tasksRunning)/\(snapshot.allocation.tasks) tâches")
        metaParts.append("\(snapshot.allocation.unblockersRunning)/\(snapshot.allocation.unblockers) débloqueurs")
        if svc.tickets >= 0 {
            metaParts.append("\(svc.tickets) cartes")
        }
        if svc.pausedAll {
            metaParts.append("En pause")
        }

        let infoLabel = WorkspaceTheme.label(metaParts.joined(separator: "  ·  "), size: 12.5, weight: .medium)
        infoLabel.lineBreakMode = .byTruncatingTail

        let syncBtn = WorkspaceButton(symbol: "arrow.triangle.2.circlepath", help: "Synchroniser le Kanban", title: "Sync")
        syncBtn.setAccessibilityIdentifier("sf.service.sync")
        syncBtn.target = self
        syncBtn.action = #selector(serviceSyncTapped)

        let restartBtn = WorkspaceButton(symbol: "arrow.clockwise", help: "Relancer le LaunchAgent", title: "Relancer")
        restartBtn.setAccessibilityIdentifier("sf.service.restart")
        restartBtn.target = self
        restartBtn.action = #selector(serviceRestartTapped)
        restartBtn.isEnabled = svc.loaded || svc.plistInstalled

        let installBtn = WorkspaceButton(
            symbol: svc.plistInstalled ? "stop.circle" : "play.circle",
            help: svc.plistInstalled ? "Désinstaller le LaunchAgent" : "Installer le LaunchAgent",
            title: svc.plistInstalled ? "Désinstaller" : "Installer"
        )
        installBtn.setAccessibilityIdentifier("sf.service.install")
        installBtn.tag = svc.plistInstalled ? 0 : 1
        installBtn.target = self
        installBtn.action = #selector(serviceInstallTapped(_:))

        let leftGroup = NSStackView(views: [dot, infoLabel])
        leftGroup.orientation = .horizontal
        leftGroup.alignment = .centerY
        leftGroup.spacing = 8

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [leftGroup, spacer, syncBtn, restartBtn, installBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8

        let autoMergeSwitch = NSSwitch()
        autoMergeSwitch.state = svc.autoMergeAll ? .on : .off
        autoMergeSwitch.setAccessibilityIdentifier("sf.service.autoMergeAll")
        autoMergeSwitch.target = self
        autoMergeSwitch.action = #selector(autoMergeAllToggled(_:))

        var rows: [NSView] = [
            SettingsLayout.wide(row, verticalInset: 10),
            SettingsLayout.row("Auto-merge global (In Progress → Merge)", autoMergeSwitch),
        ]

        if !svc.errorLogTail.isEmpty {
            let errLabel = WorkspaceTheme.label(svc.errorLogTail, size: 11, color: WorkspaceTheme.attention)
            errLabel.font = WorkspaceTheme.mono(11)
            errLabel.lineBreakMode = .byWordWrapping
            errLabel.maximumNumberOfLines = 6
            errLabel.isSelectable = true
            rows.append(SettingsLayout.wide(errLabel, verticalInset: 8))
        }

        let section = SettingsLayout.section("Service & Orchestration", rows: rows)
        serviceCard.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: serviceCard.widthAnchor).isActive = true
    }

    // MARK: - Projects Matrix

    private func rebuildProjectsSection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(projectsSectionContainer)
        let filtered = snapshot.projects.filter { proj in
            guard let selectedProject, !selectedProject.isEmpty else { return true }
            return proj.name.casefoldEquals(selectedProject)
        }
        guard !filtered.isEmpty else { return }

        let rows: [NSView] = filtered.map { proj in
            let title = WorkspaceTheme.label(proj.name, size: 13, weight: .semibold)
            var badges: [String] = []
            if proj.jobsActive > 0 { badges.append("\(proj.jobsActive) actif(s)") }
            badges.append("\(proj.jobsTotal) jobs")
            if proj.bugsOpen > 0 { badges.append("\(proj.bugsOpen) bug(s)") }
            if proj.memoryJourneys > 0 { badges.append("\(proj.memoryJourneys) parcours") }
            if proj.ideas.enabled { badges.append("Idées") }
            if proj.bugHunt { badges.append("Bug-hunt") }
            if proj.designConfigured { badges.append("Design") }

            let meta = WorkspaceTheme.label(badges.joined(separator: " · "), size: 11.5, color: WorkspaceTheme.muted)
            meta.lineBreakMode = .byTruncatingTail

            let left = NSStackView(views: [title, meta])
            left.orientation = .vertical
            left.alignment = .leading
            left.spacing = 2

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let amBtn = WorkspaceButton(
                symbol: proj.autoMerge ? "arrow.triangle.merge" : "arrow.triangle.branch",
                help: "Basculer l'auto-merge pour \(proj.name)",
                title: proj.autoMerge ? "Auto-merge" : "Manuel"
            )
            amBtn.emphasized = proj.autoMerge
            amBtn.target = self
            amBtn.action = #selector(projectAutoMergeTapped(_:))
            amBtn.identifier = NSUserInterfaceItemIdentifier(proj.name)
            amBtn.tag = proj.autoMerge ? 0 : 1

            let pauseBtn = WorkspaceButton(
                symbol: proj.paused ? "play.fill" : "pause.fill",
                help: proj.paused ? "Reprendre \(proj.name)" : "Mettre \(proj.name) en pause",
                title: proj.paused ? "Reprendre" : "Pause"
            )
            pauseBtn.emphasized = proj.paused
            pauseBtn.target = self
            pauseBtn.action = #selector(projectPauseTapped(_:))
            pauseBtn.identifier = NSUserInterfaceItemIdentifier(proj.name)
            pauseBtn.tag = proj.paused ? 0 : 1

            let row = NSStackView(views: [left, spacer, amBtn, pauseBtn])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            return SettingsLayout.wide(row, verticalInset: 8)
        }

        let section = SettingsLayout.section("Projets", rows: rows)
        projectsSectionContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: projectsSectionContainer.widthAnchor).isActive = true
    }

    // MARK: - Merge Queue

    private func rebuildMergeSection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(mergeSectionContainer)
        let activeEntries = snapshot.mergeQueue.filter { entry in
            guard entry.state != "merged" else { return false }
            guard let selectedProject, !selectedProject.isEmpty else { return true }
            return entry.project.casefoldEquals(selectedProject)
        }
        guard !activeEntries.isEmpty else { return }

        let rows: [NSView] = activeEntries.map { entry in
            let header = WorkspaceTheme.label(
                "#\(entry.number) · \(entry.project) · \(entry.state.uppercased())",
                size: 12.5,
                weight: .semibold,
                color: entry.state == "blocked" ? WorkspaceTheme.attention : WorkspaceTheme.text
            )
            let subtitleText = entry.detail.isEmpty ? entry.title : "\(entry.title) — \(entry.detail)"
            let sub = WorkspaceTheme.label(subtitleText, size: 11.5, color: WorkspaceTheme.muted)
            sub.lineBreakMode = .byTruncatingTail

            let left = NSStackView(views: [header, sub])
            left.orientation = .vertical
            left.alignment = .leading
            left.spacing = 2

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let row = NSStackView(views: [left, spacer])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8

            if entry.state == "queued" || entry.state == "blocked" {
                let cancelBtn = WorkspaceButton(symbol: "xmark", help: "Retirer de la file de fusion", title: "Retirer")
                cancelBtn.target = self
                cancelBtn.action = #selector(cancelMergeTapped(_:))
                cancelBtn.tag = entry.seq
                row.addArrangedSubview(cancelBtn)
            }
            return SettingsLayout.wide(row, verticalInset: 8)
        }

        let section = SettingsLayout.section("File de fusion", rows: rows)
        mergeSectionContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: mergeSectionContainer.widthAnchor).isActive = true
    }

    // MARK: - Jobs

    private func rebuildJobsSection(_ snapshot: SFOverviewSnapshot, selectedProject: String?) {
        clear(jobsSectionContainer)
        let filtered = snapshot.jobs.filter { job in
            guard let selectedProject, !selectedProject.isEmpty else { return true }
            return job.project.casefoldEquals(selectedProject)
        }

        let rows: [NSView]
        if filtered.isEmpty {
            let empty = WorkspaceTheme.label("Aucune demande enregistrée.", size: 12.5, color: WorkspaceTheme.muted)
            rows = [SettingsLayout.wide(empty, verticalInset: 12)]
        } else {
            rows = filtered.prefix(35).map { buildJobRow($0) }
        }

        let section = SettingsLayout.section("Demandes & Exécutions (\(filtered.count))", rows: rows)
        jobsSectionContainer.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: jobsSectionContainer.widthAnchor).isActive = true
    }

    private func buildJobRow(_ job: SFJobSummary) -> NSView {
        let stateColor = Self.color(forState: job.state, isLive: job.isLive, paused: job.paused)
        let stateTag = job.paused ? "PAUSE" : (job.isLive ? "EN COURS" : job.state.uppercased())
        let badge = WorkspaceTheme.label(stateTag, size: 10.5, weight: .semibold, color: stateColor)

        let title = WorkspaceTheme.label(job.title.isEmpty ? job.id : job.title, size: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail

        var metaParts = [job.project, String(job.id.prefix(8)), "essai \(job.attempt)"]
        if !job.lastEventKind.isEmpty { metaParts.append(job.lastEventKind) }
        if job.costUSD > 0 { metaParts.append(String(format: "$%.3f", job.costUSD)) }
        else if job.totalTokens > 0 { metaParts.append("\(Self.formatCompact(job.totalTokens)) tok") }
        let meta = WorkspaceTheme.label(metaParts.joined(separator: " · "), size: 11.5, color: WorkspaceTheme.muted)

        let header = NSStackView(views: [badge, title])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let textCol = NSStackView(views: [header, meta])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 3

        if !job.feedback.isEmpty {
            let fb = WorkspaceTheme.label(job.feedback, size: 11.5, color: job.state == "failed" || job.state == "clarify" ? WorkspaceTheme.attention : WorkspaceTheme.muted)
            fb.lineBreakMode = .byTruncatingTail
            fb.maximumNumberOfLines = 2
            textCol.addArrangedSubview(fb)
        }

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 6

        for prURL in job.prURLs.prefix(2) {
            if let url = URL(string: prURL) {
                let prNum = prURL.split(separator: "/").last.map { "#\($0)" } ?? "PR"
                let prBtn = WorkspaceButton(symbol: "arrow.up.right.square", help: prURL, title: prNum)
                prBtn.target = self
                prBtn.action = #selector(openURLTapped(_:))
                prBtn.toolTip = prURL
                prBtn.identifier = NSUserInterfaceItemIdentifier(url.absoluteString)
                actions.addArrangedSubview(prBtn)
            }
        }

        let logsBtn = WorkspaceButton(symbol: "terminal", help: "Voir les logs et la timeline", title: "Logs")
        logsBtn.target = self
        logsBtn.action = #selector(jobLogsTapped(_:))
        logsBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
        actions.addArrangedSubview(logsBtn)

        if job.state == "failed" || job.state == "interrupted" || (job.state == "running" && !job.isLive) {
            let resumeBtn = WorkspaceButton(symbol: "play.fill", help: "Reprendre la demande", title: "Reprendre")
            resumeBtn.target = self
            resumeBtn.action = #selector(jobResumeTapped(_:))
            resumeBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actions.addArrangedSubview(resumeBtn)

            let unblockBtn = WorkspaceButton(symbol: "wrench.and.screwdriver", help: "Lancer le Débloqueur", title: "Débloquer")
            unblockBtn.target = self
            unblockBtn.action = #selector(jobUnblockTapped(_:))
            unblockBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actions.addArrangedSubview(unblockBtn)
        } else if job.state == "clarify" {
            let answerBtn = WorkspaceButton(symbol: "bubble.left", help: "Répondre au coordinateur", title: "Répondre", emphasized: true)
            answerBtn.target = self
            answerBtn.action = #selector(jobReviseOrAnswerTapped(_:))
            answerBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actions.addArrangedSubview(answerBtn)
        } else if job.state == "verified" || job.state == "approved" || job.state == "pr_opened" {
            let reviseBtn = WorkspaceButton(symbol: "pencil", help: "Demander une révision sur la PR", title: "Réviser")
            reviseBtn.target = self
            reviseBtn.action = #selector(jobReviseOrAnswerTapped(_:))
            reviseBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actions.addArrangedSubview(reviseBtn)
        }

        if job.state == "queued" || job.state == "running" || job.state == "retry" || job.paused {
            let pauseBtn = WorkspaceButton(
                symbol: job.paused ? "play.fill" : "pause.fill",
                help: job.paused ? "Reprendre cette tâche" : "Mettre cette tâche en pause",
                title: ""
            )
            pauseBtn.target = self
            pauseBtn.action = #selector(jobPauseTapped(_:))
            pauseBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            pauseBtn.tag = job.paused ? 0 : 1
            actions.addArrangedSubview(pauseBtn)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [textCol, spacer, actions])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        return SettingsLayout.wide(row, verticalInset: 8)
    }

    // MARK: - Actions

    @objc private func serviceSyncTapped() { onServiceSync?() }
    @objc private func serviceRestartTapped() { onServiceRestart?() }
    @objc private func serviceInstallTapped(_ sender: NSButton) { onServiceInstallToggle?(sender.tag == 1) }
    @objc private func autoMergeAllToggled(_ sender: NSSwitch) { onToggleAutoMergeAll?(sender.state == .on) }

    @objc private func projectAutoMergeTapped(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        onToggleProjectAutoMerge?(name, sender.tag == 1)
    }

    @objc private func projectPauseTapped(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        onToggleProjectPause?(name, sender.tag == 1)
    }

    @objc private func cancelMergeTapped(_ sender: NSButton) {
        guard let entry = currentSnapshot?.mergeQueue.first(where: { $0.seq == sender.tag }) else { return }
        onCancelMergeEntry?(entry)
    }

    @objc private func jobLogsTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let job = currentSnapshot?.jobs.first(where: { $0.id == id }) else { return }
        onInspectJobLogs?(job)
    }

    @objc private func jobResumeTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let job = currentSnapshot?.jobs.first(where: { $0.id == id }) else { return }
        onResumeJob?(job)
    }

    @objc private func jobReviseOrAnswerTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let job = currentSnapshot?.jobs.first(where: { $0.id == id }) else { return }
        onReviseOrAnswerJob?(job)
    }

    @objc private func jobUnblockTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let job = currentSnapshot?.jobs.first(where: { $0.id == id }) else { return }
        onUnblockJob?(job)
    }

    @objc private func jobPauseTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let job = currentSnapshot?.jobs.first(where: { $0.id == id }) else { return }
        onToggleJobPause?(job, sender.tag == 1)
    }

    @objc private func openURLTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let url = URL(string: raw) else { return }
        onOpenURL?(url)
    }

    // MARK: - Helpers

    private func clear(_ stack: NSStackView) {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }

    static func color(forState state: String, isLive: Bool, paused: Bool) -> NSColor {
        if paused { return WorkspaceTheme.muted }
        if isLive || state == "running" { return WorkspaceTheme.accent }
        switch state {
        case "verified", "approved", "pr_opened", "merged":
            return .systemGreen
        case "failed", "clarify", "interrupted":
            return WorkspaceTheme.attention
        default:
            return WorkspaceTheme.muted
        }
    }

    static func formatCompact(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fk", Double(value) / 1_000) }
        return "\(value)"
    }
}

private extension String {
    func casefoldEquals(_ other: String) -> Bool {
        lowercased() == other.lowercased()
    }
}
