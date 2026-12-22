import AppUI
import RemoteSSH
import KanbanModule
import AppKit

public final class SoftwareFactoryActivitySectionView: NSStackView {
    public var onServiceStop: (() -> Void)?
    public var onServiceLaunch: (() -> Void)?
    public var onServiceSync: (() -> Void)?
    public var onServiceRestart: (() -> Void)?
    public var onServiceInstallToggle: ((Bool) -> Void)?
    public var onToggleAutoMergeAll: ((Bool) -> Void)?
    public var onToggleProjectAutoMerge: ((String, Bool) -> Void)?
    public var onToggleProjectFullAuto: ((String, Bool) -> Void)?
    public var onSelectProjectBranch: ((String, String) -> Void)?
    public var onPromptCustomProjectBranch: ((SFProjectSummary) -> Void)?
    public var onToggleProjectPause: ((String, Bool) -> Void)?
    public var onInspectJobLogs: ((SFJobSummary) -> Void)?
    public var onResumeJob: ((SFJobSummary) -> Void)?
    public var onReviseOrAnswerJob: ((SFJobSummary) -> Void)?
    public var onUnblockJob: ((SFJobSummary) -> Void)?
    public var onToggleJobPause: ((SFJobSummary, Bool) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    public var onCancelMergeEntry: ((SFMergeQueueEntry) -> Void)?

    private let serviceCard = NSStackView()
    private let projectsSectionContainer = NSStackView()
    private let mergeSectionContainer = NSStackView()
    private let jobsSectionContainer = NSStackView()

    private var currentSnapshot: SFOverviewSnapshot?
    private var selectedProject: String?

    public override init(frame frameRect: NSRect) {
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

    public required init?(coder: NSCoder) { nil }

    public func update(snapshot: SFOverviewSnapshot, selectedProject: String?) {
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

        let infoLabel = SFLayout.singleLineLabel(metaParts.joined(separator: "  ·  "), size: 12.5, weight: .medium)

        let stopLaunchBtn = WorkspaceButton(
            symbol: svc.loaded ? "stop.fill" : "play.fill",
            help: svc.loaded ? "Arrêter le service SoftwareFactory et tous les workers actifs" : "Lancer le service SoftwareFactory",
            title: svc.loaded ? "Arrêter" : "Lancer",
            emphasized: !svc.loaded
        )
        stopLaunchBtn.setAccessibilityIdentifier("sf.service.stopLaunch")
        stopLaunchBtn.tag = svc.loaded ? 0 : 1
        stopLaunchBtn.target = self
        stopLaunchBtn.action = #selector(serviceStopLaunchTapped(_:))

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
            symbol: svc.plistInstalled ? "trash" : "plus.circle",
            help: svc.plistInstalled ? "Désinstaller le LaunchAgent" : "Installer le LaunchAgent",
            title: svc.plistInstalled ? "Désinstaller" : "Installer"
        )
        installBtn.setAccessibilityIdentifier("sf.service.install")
        installBtn.tag = svc.plistInstalled ? 0 : 1
        installBtn.target = self
        installBtn.action = #selector(serviceInstallTapped(_:))

        let leftGroup = SFLayout.badgeTitleRow(badge: dot, title: infoLabel, spacing: 8)
        let actions = SFLayout.actionCluster([stopLaunchBtn, syncBtn, restartBtn, installBtn], spacing: 8)
        let row = SFLayout.splitRow(leading: leftGroup, trailing: actions, spacing: 12)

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
            let errLabel = SFLayout.wrappingLabel(svc.errorLogTail, size: 11, color: WorkspaceTheme.attention, maxLines: 6)
            errLabel.font = WorkspaceTheme.mono(11)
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
            let title = SFLayout.singleLineLabel(proj.name, size: 13, weight: .semibold)
            var badges: [String] = []
            if proj.jobsActive > 0 { badges.append("\(proj.jobsActive) actif(s)") }
            badges.append("\(proj.jobsTotal) jobs")
            if proj.bugsOpen > 0 { badges.append("\(proj.bugsOpen) bug(s)") }
            if proj.memoryJourneys > 0 { badges.append("\(proj.memoryJourneys) parcours") }
            if proj.ideas.enabled { badges.append("Idées") }
            if proj.bugHunt { badges.append("Bug-hunt") }
            if proj.designConfigured { badges.append("Design") }

            let meta = SFLayout.singleLineLabel(badges.joined(separator: " · "), size: 11.5, color: WorkspaceTheme.muted)
            let left = SFLayout.textColumn([title, meta], spacing: 2)

            let branchPopup = Self.makeBranchPopup(for: proj)
            branchPopup.target = self
            branchPopup.action = #selector(projectBranchChanged(_:))

            let fullAutoBtn = WorkspaceButton(
                symbol: proj.fullAuto ? "bolt.fill" : "bolt",
                help: "Mode full-auto (idées → tâche → PR → merge sur \(proj.branch))",
                title: "Full-auto"
            )
            fullAutoBtn.emphasized = proj.fullAuto
            fullAutoBtn.target = self
            fullAutoBtn.action = #selector(projectFullAutoTapped(_:))
            fullAutoBtn.identifier = NSUserInterfaceItemIdentifier(proj.name)
            fullAutoBtn.setAccessibilityIdentifier("sf.project.fullAuto.\(proj.name)")
            fullAutoBtn.tag = proj.fullAuto ? 0 : 1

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

            let actions = SFLayout.actionCluster([branchPopup, fullAutoBtn, amBtn, pauseBtn], spacing: 8)
            let row = SFLayout.splitRow(leading: left, trailing: actions, spacing: 12)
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
            let header = SFLayout.singleLineLabel(
                "#\(entry.number) · \(entry.project) · \(entry.state.uppercased())",
                size: 12.5,
                color: entry.state == "blocked" ? WorkspaceTheme.attention : WorkspaceTheme.text,
                weight: .semibold
            )
            let subtitleText = entry.detail.isEmpty ? entry.title : "\(entry.title) — \(entry.detail)"
            let sub = SFLayout.wrappingLabel(subtitleText, size: 11.5, color: WorkspaceTheme.muted, maxLines: 2)
            let left = SFLayout.textColumn([header, sub], spacing: 2)

            var trailing: NSView?
            if entry.state == "queued" || entry.state == "blocked" {
                let cancelBtn = WorkspaceButton(symbol: "xmark", help: "Retirer de la file de fusion", title: "Retirer")
                cancelBtn.target = self
                cancelBtn.action = #selector(cancelMergeTapped(_:))
                cancelBtn.tag = entry.seq
                trailing = cancelBtn
            }
            let row = SFLayout.splitRow(leading: left, trailing: trailing, spacing: 12)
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
            let empty = SFLayout.singleLineLabel("Aucune demande enregistrée.", size: 12.5, color: WorkspaceTheme.muted)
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
        let badge = SFLayout.badgeLabel(stateTag, color: stateColor)

        let title = SFLayout.singleLineLabel(job.title.isEmpty ? job.id : job.title, size: 13, weight: .medium)

        var metaParts = [job.project, String(job.id.prefix(8)), "essai \(job.attempt)"]
        if !job.lastEventKind.isEmpty { metaParts.append(job.lastEventKind) }
        if job.costUSD > 0 { metaParts.append(String(format: "$%.3f", job.costUSD)) }
        else if job.totalTokens > 0 { metaParts.append("\(Self.formatCompact(job.totalTokens)) tok") }
        let meta = SFLayout.singleLineLabel(metaParts.joined(separator: " · "), size: 11.5, color: WorkspaceTheme.muted)

        let header = SFLayout.badgeTitleRow(badge: badge, title: title)
        var lines: [NSView] = [header, meta]

        if !job.feedback.isEmpty {
            let fb = SFLayout.wrappingLabel(
                job.feedback,
                size: 11.5,
                color: job.state == "failed" || job.state == "clarify" ? WorkspaceTheme.attention : WorkspaceTheme.muted,
                maxLines: 2
            )
            lines.append(fb)
        }

        let textCol = SFLayout.textColumn(lines, spacing: 3)

        var actionButtons: [NSView] = []
        for prURL in job.prURLs.prefix(2) {
            if let url = URL(string: prURL) {
                let prNum = prURL.split(separator: "/").last.map { "#\($0)" } ?? "PR"
                let prBtn = WorkspaceButton(symbol: "arrow.up.right.square", help: prURL, title: prNum)
                prBtn.target = self
                prBtn.action = #selector(openURLTapped(_:))
                prBtn.toolTip = prURL
                prBtn.identifier = NSUserInterfaceItemIdentifier(url.absoluteString)
                actionButtons.append(prBtn)
            }
        }

        let logsBtn = WorkspaceButton(symbol: "terminal", help: "Voir les logs et la timeline", title: "Logs")
        logsBtn.target = self
        logsBtn.action = #selector(jobLogsTapped(_:))
        logsBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
        actionButtons.append(logsBtn)

        if job.state == "failed" || job.state == "interrupted" || (job.state == "running" && !job.isLive) {
            let resumeBtn = WorkspaceButton(symbol: "play.fill", help: "Reprendre la demande", title: "Reprendre")
            resumeBtn.target = self
            resumeBtn.action = #selector(jobResumeTapped(_:))
            resumeBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actionButtons.append(resumeBtn)

            let unblockBtn = WorkspaceButton(symbol: "wrench.and.screwdriver", help: "Lancer le Débloqueur", title: "Débloquer")
            unblockBtn.target = self
            unblockBtn.action = #selector(jobUnblockTapped(_:))
            unblockBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actionButtons.append(unblockBtn)
        } else if job.state == "clarify" {
            let answerBtn = WorkspaceButton(symbol: "bubble.left", help: "Répondre au coordinateur", title: "Répondre", emphasized: true)
            answerBtn.target = self
            answerBtn.action = #selector(jobReviseOrAnswerTapped(_:))
            answerBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actionButtons.append(answerBtn)
        } else if job.state == "verified" || job.state == "approved" || job.state == "pr_opened" {
            let reviseBtn = WorkspaceButton(symbol: "pencil", help: "Demander une révision sur la PR", title: "Réviser")
            reviseBtn.target = self
            reviseBtn.action = #selector(jobReviseOrAnswerTapped(_:))
            reviseBtn.identifier = NSUserInterfaceItemIdentifier(job.id)
            actionButtons.append(reviseBtn)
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
            actionButtons.append(pauseBtn)
        }

        let actions = SFLayout.actionCluster(actionButtons, spacing: 6)
        let row = SFLayout.splitRow(leading: textCol, trailing: actions, spacing: 10)
        return SettingsLayout.wide(row, verticalInset: 8)
    }

    // MARK: - Actions

    @objc private func serviceStopLaunchTapped(_ sender: NSButton) {
        if sender.tag == 0 { onServiceStop?() }
        else { onServiceLaunch?() }
    }
    @objc private func serviceSyncTapped() { onServiceSync?() }
    @objc private func serviceRestartTapped() { onServiceRestart?() }
    @objc private func serviceInstallTapped(_ sender: NSButton) { onServiceInstallToggle?(sender.tag == 1) }
    @objc private func autoMergeAllToggled(_ sender: NSSwitch) { onToggleAutoMergeAll?(sender.state == .on) }

    @objc private func projectAutoMergeTapped(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        onToggleProjectAutoMerge?(name, sender.tag == 1)
    }

    @objc private func projectFullAutoTapped(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        onToggleProjectFullAuto?(name, sender.tag == 1)
    }

    @objc private func projectBranchChanged(_ sender: NSPopUpButton) {
        guard let projectName = sender.identifier?.rawValue,
              let proj = currentSnapshot?.projects.first(where: { $0.name == projectName }),
              let raw = sender.selectedItem?.representedObject as? String else { return }
        if raw == Self.customBranchToken {
            Self.selectBranchItem(proj.branch, in: sender)
            onPromptCustomProjectBranch?(proj)
            return
        }
        guard raw != proj.branch else { return }
        onSelectProjectBranch?(projectName, raw)
    }

    private static let customBranchToken = "__custom_branch__"

    private static func makeBranchPopup(for proj: SFProjectSummary) -> NSPopUpButton {
        let popup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.font = WorkspaceTheme.mono(11.5)
        popup.toolTip = "Branche cible de fusion pour \(proj.name)"
        popup.identifier = NSUserInterfaceItemIdentifier(proj.name)
        popup.setAccessibilityIdentifier("sf.project.branch.\(proj.name)")
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 74).isActive = true
        popup.widthAnchor.constraint(lessThanOrEqualToConstant: 148).isActive = true

        var seen = Set<String>()
        var options: [(title: String, branch: String)] = []
        let candidates = proj.availableBranches.isEmpty ? [proj.branch] : proj.availableBranches
        for b in candidates where seen.insert(b.lowercased()).inserted {
            options.append((b, b))
        }
        if seen.insert(proj.branch.lowercased()).inserted {
            options.append((proj.branch, proj.branch))
        }
        if seen.insert("sf").inserted {
            options.append(("sf (créer)", "sf"))
        }
        for opt in options {
            let item = NSMenuItem(title: opt.title, action: nil, keyEquivalent: "")
            item.representedObject = opt.branch
            popup.menu?.addItem(item)
        }
        popup.menu?.addItem(.separator())
        let customItem = NSMenuItem(title: "Nouvelle branche…", action: nil, keyEquivalent: "")
        customItem.representedObject = customBranchToken
        popup.menu?.addItem(customItem)

        selectBranchItem(proj.branch, in: popup)
        return popup
    }

    private static func selectBranchItem(_ branch: String, in popup: NSPopUpButton) {
        if let idx = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == branch }) {
            popup.selectItem(at: idx)
        }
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

    public static func color(forState state: String, isLive: Bool, paused: Bool) -> NSColor {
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

    public static func formatCompact(_ value: Int) -> String {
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
