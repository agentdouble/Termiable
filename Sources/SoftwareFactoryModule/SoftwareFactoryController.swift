import AppUI
import RemoteSSH
import KanbanModule
import AppKit

public final class SoftwareFactoryController: NSViewController {
    public enum Section: Int, CaseIterable {
        case activity = 0
        case qaBugs = 1
        case unblocker = 2
        case metrics = 3
        case settings = 4
    }

    public let client: SoftwareFactoryClient
    public let settingsStore: SoftwareFactorySettingsStore
    public var remoteBridge: RemoteKanbanBridge = .shared

    public var onSelectMachine: ((UUID?) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    public var onVisibilityChanged: ((Bool) -> Void)?

    public private(set) var connections: [SSHConnection] = []
    public private(set) var machineTarget: KanbanMachineTarget = .local
    public private(set) var selectedProject: String?
    public private(set) var selectedSection: Section = .activity
    public private(set) var snapshot: SFOverviewSnapshot?

    public let topBar = NSView()
    private var leftClusterLeading: NSLayoutConstraint?
    private var headerInset: CGFloat = 0
    public let machineSelector: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let projectFilter: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let sectionTabs = SegmentedPill(
        [
            ("Activité", "bolt.horizontal"),
            ("QA & Bugs", "checkmark.shield"),
            ("Débloqueur", "wrench.and.screwdriver"),
            ("Métriques", "chart.bar"),
            ("Réglages", "slider.horizontal.3"),
        ],
        selected: 0,
        label: "Sections SoftwareFactory"
    )
    public let serviceToggleButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter le service SoftwareFactory et tous les workers actifs", title: "Arrêter")
    public let pauseAllButton = WorkspaceButton(symbol: "pause.fill", help: "Mettre SoftwareFactory en pause", title: "Pause")
    public let newJobButton = WorkspaceButton(symbol: "plus", help: "Soumettre une demande à SoftwareFactory", title: "Demande", emphasized: true)
    public let refreshButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Actualiser SoftwareFactory", title: "")

    public let statusBanner = NSView()
    private let statusLabel = SFLayout.wrappingLabel("", size: 11.5, color: WorkspaceTheme.muted, maxLines: 2)
    private let scroll = NSScrollView()
    private let documentContainer = SFFlippedDocumentView()
    private var scrollTopToPillBar: NSLayoutConstraint?
    private var scrollTopToStatusBanner: NSLayoutConstraint?

    public let activityView = SoftwareFactoryActivitySectionView()
    public let qaBugsView = SoftwareFactoryQABugsSectionView()
    public let unblockerView = SoftwareFactoryUnblockerSectionView()
    public let metricsView = SoftwareFactoryMetricsSectionView()
    public lazy var settingsView: SoftwareFactorySettingsView = {
        let view = SoftwareFactorySettingsView(store: settingsStore)
        view.onSelectMachine = { [weak self] id in
            self?.onSelectMachine?(id)
        }
        view.updateMachines(connections, selected: machineTarget)
        return view
    }()

    private var settingsViewLoaded = false
    private var loadGeneration = 0
    private var isInFlight = false
    private var pendingReload = false
    private var usageHistoryInFlight = false
    private var usageHistoryLoaded = false
    private var isPopulatingPopups = false
    private var statusPreserveUntil: Date?
    private let visibilityObserver = WindowVisibilityObserver()

    public init(
        client: SoftwareFactoryClient = SoftwareFactoryClient(),
        settingsStore: SoftwareFactorySettingsStore = SoftwareFactorySettingsStore()
    ) {
        self.client = client
        self.settingsStore = settingsStore
        super.init(nibName: nil, bundle: nil)
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        visibilityObserver.detach()
    }

    public override func loadView() {
        let root = SFHubRootView()
        root.onWindowChanged = { [weak self] window in
            self?.visibilityObserver.attach(to: window)
            self?.notifyVisibilityChanged()
        }
        root.onVisibilityFlagChanged = { [weak self] in
            self?.notifyVisibilityChanged()
        }
        visibilityObserver.onVisibilityChanged = { [weak self] _ in
            self?.notifyVisibilityChanged()
        }
        root.setAccessibilityRole(.group)
        root.setAccessibilityLabel("SoftwareFactory")
        root.setAccessibilityIdentifier("sf.hub")
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        // Top bar
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.canvas)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        let topDivider = NSView()
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topDivider)

        machineSelector.toolTip = "Machine SoftwareFactory (Ce Mac ou SSH)"
        machineSelector.setAccessibilityIdentifier("sf.machineSelector")
        machineSelector.target = self
        machineSelector.action = #selector(machineSelectorChanged)
        machineSelector.setContentHuggingPriority(.required, for: .horizontal)
        machineSelector.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        projectFilter.toolTip = "Filtrer par projet SoftwareFactory"
        projectFilter.setAccessibilityIdentifier("sf.projectFilter")
        projectFilter.target = self
        projectFilter.action = #selector(projectFilterChanged)
        projectFilter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        serviceToggleButton.setAccessibilityIdentifier("sf.serviceToggleButton")
        serviceToggleButton.target = self
        serviceToggleButton.action = #selector(serviceToggleTapped)

        pauseAllButton.setAccessibilityIdentifier("sf.pauseAllButton")
        pauseAllButton.target = self
        pauseAllButton.action = #selector(pauseAllTapped)

        newJobButton.setAccessibilityIdentifier("sf.newJobButton")
        newJobButton.target = self
        newJobButton.action = #selector(newJobTapped)

        refreshButton.setAccessibilityIdentifier("sf.refreshButton")
        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)

        let leftCluster = NSStackView(views: [machineSelector, projectFilter])
        leftCluster.orientation = .horizontal
        leftCluster.alignment = .centerY
        leftCluster.spacing = 8
        leftCluster.detachesHiddenViews = true
        leftCluster.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(leftCluster)

        let rightCluster = NSStackView(views: [serviceToggleButton, pauseAllButton, refreshButton, newJobButton])
        rightCluster.orientation = .horizontal
        rightCluster.alignment = .centerY
        rightCluster.spacing = 8
        rightCluster.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(rightCluster)

        // Section segmented pill bar
        let pillBar = NSView()
        WorkspaceTheme.fill(pillBar, color: WorkspaceTheme.canvas)
        pillBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(pillBar)

        sectionTabs.translatesAutoresizingMaskIntoConstraints = false
        sectionTabs.setAccessibilityIdentifier("sf.sectionTabs")
        sectionTabs.onChange = { [weak self] idx in
            self?.selectSection(Section(rawValue: idx) ?? .activity)
        }
        pillBar.addSubview(sectionTabs)

        // Status banner (hidden when empty)
        WorkspaceTheme.fill(statusBanner, color: WorkspaceTheme.sidebar)
        statusBanner.translatesAutoresizingMaskIntoConstraints = false
        statusBanner.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusBanner.addSubview(statusLabel)
        root.addSubview(statusBanner)

        // Scrollable content area
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = documentContainer
        scroll.translatesAutoresizingMaskIntoConstraints = false
        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)

        let clip = scroll.contentView

        let preferredMachineWidth = machineSelector.widthAnchor.constraint(greaterThanOrEqualToConstant: 96)
        preferredMachineWidth.priority = NSLayoutConstraint.Priority(450)
        let preferredProjectWidth = projectFilter.widthAnchor.constraint(greaterThanOrEqualToConstant: 140)
        preferredProjectWidth.priority = NSLayoutConstraint.Priority(450)
        let topToPillBar = scroll.topAnchor.constraint(equalTo: pillBar.bottomAnchor, constant: 8)
        let topToBanner = scroll.topAnchor.constraint(equalTo: statusBanner.bottomAnchor, constant: 6)
        scrollTopToPillBar = topToPillBar
        scrollTopToStatusBanner = topToBanner

        let leftLeading = leftCluster.leadingAnchor.constraint(
            equalTo: topBar.leadingAnchor,
            constant: max(14, headerInset > 0 ? headerInset + 10 : 14)
        )
        leftClusterLeading = leftLeading

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: WorkspaceTheme.topBarHeight),

            topDivider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            topDivider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            leftLeading,
            leftCluster.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            leftCluster.trailingAnchor.constraint(lessThanOrEqualTo: rightCluster.leadingAnchor, constant: -10),

            rightCluster.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            rightCluster.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            preferredMachineWidth,
            machineSelector.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            preferredProjectWidth,
            projectFilter.widthAnchor.constraint(lessThanOrEqualToConstant: 240),

            pillBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pillBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pillBar.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            pillBar.heightAnchor.constraint(equalToConstant: 46),

            sectionTabs.centerXAnchor.constraint(equalTo: pillBar.centerXAnchor),
            sectionTabs.centerYAnchor.constraint(equalTo: pillBar.centerYAnchor),

            statusBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            statusBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            statusBanner.topAnchor.constraint(equalTo: pillBar.bottomAnchor, constant: 2),

            statusLabel.leadingAnchor.constraint(equalTo: statusBanner.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: statusBanner.trailingAnchor, constant: -12),
            statusLabel.topAnchor.constraint(equalTo: statusBanner.topAnchor, constant: 6),
            statusLabel.bottomAnchor.constraint(equalTo: statusBanner.bottomAnchor, constant: -6),

            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topToPillBar,
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            documentContainer.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentContainer.topAnchor.constraint(equalTo: clip.topAnchor),
            documentContainer.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])

        statusBanner.layer?.cornerRadius = 6
        statusBanner.layer?.borderWidth = 1
        WorkspaceTheme.setBorder(statusBanner, color: WorkspaceTheme.border)

        view = root
        wireSectionCallbacks()
        rebuildMachinePopup()
        rebuildProjectPopup()
        displayActiveSection()
    }

    public override func viewWillLayout() {
        super.viewWillLayout()
        sectionTabs.fit(in: view.bounds.width - 24)
    }

    // MARK: - Public API

    public func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        leftClusterLeading?.constant = max(14, headerInset > 0 ? headerInset + 10 : 14)
    }

    public func updateMachines(_ connections: [SSHConnection], selected: KanbanMachineTarget) {
        let changed = self.machineTarget != selected
        self.connections = connections
        self.machineTarget = selected
        settingsStore.target = selected
        settingsStore.remoteBridge = remoteBridge
        if settingsViewLoaded {
            settingsView.updateMachines(connections, selected: selected)
        }
        rebuildMachinePopup()
        if changed {
            loadGeneration += 1
            isInFlight = false
            pendingReload = false
            usageHistoryInFlight = false
            usageHistoryLoaded = false
            snapshot = nil
            selectedProject = nil
            statusPreserveUntil = nil
            unblockerView.resetUnsavedPolicyEdits()
            metricsView.clearProjectArtifacts()
            metricsView.updateUsageHistory([])
            rebuildProjectPopup()
            if view.window != nil && !view.isHiddenOrHasHiddenAncestor {
                refresh(force: true)
            }
        }
    }

    public func prepareToShow(section: Section? = nil, project: String? = nil, skipIfAlreadyFetching: Bool = false) {
        _ = view
        let projectChanged = project != nil && project != selectedProject
        if let project { selectedProject = project }
        if let section { selectSection(section) }
        if skipIfAlreadyFetching && isInFlight && !projectChanged {
            return
        }
        refresh(force: snapshot == nil || projectChanged)
    }

    public func selectSection(_ section: Section) {
        _ = view
        selectedSection = section
        sectionTabs.selectedIndex = section.rawValue
        displayActiveSection()
        if section == .settings {
            settingsViewLoaded = true
            settingsView.updateMachines(connections, selected: machineTarget)
            settingsView.refresh(preferredProject: selectedProject)
        } else if section == .metrics, !usageHistoryLoaded {
            loadUsageHistory(sfHome: snapshot?.sfHome ?? "")
        }
    }

    public func applySnapshotForTesting(_ overview: SFOverviewSnapshot) {
        _ = view
        self.snapshot = overview
        applySnapshot(overview)
    }

    public func refresh(force: Bool = false) {
        _ = view
        if isInFlight {
            pendingReload = true
            return
        }
        isInFlight = true
        let generation = loadGeneration
        let target = machineTarget
        let requestedProject = selectedProject
        if force || snapshot == nil {
            statusPreserveUntil = nil
            setStatus("Chargement de SoftwareFactory (\(target.displayName))…", isError: false)
        }
        client.fetchOverview(target: target, project: requestedProject) { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.isInFlight = false
            switch result {
            case .success(let overview):
                let changed = (self.snapshot != overview)
                self.snapshot = overview
                if force || changed {
                    self.applySnapshot(overview)
                }
                if force || self.statusPreserveUntil == nil || Date() >= (self.statusPreserveUntil ?? .distantPast) {
                    self.clearStatus()
                }
                if self.selectedSection == .metrics || !self.usageHistoryLoaded {
                    self.loadUsageHistory(sfHome: overview.sfHome)
                }
            case .failure(let error):
                self.setStatus(error.localizedDescription, isError: true)
            }
            if self.pendingReload {
                self.pendingReload = false
                self.refresh(force: false)
            }
        }
    }

    // MARK: - Section Wiring

    private func wireSectionCallbacks() {
        activityView.onServiceStop = { [weak self] in
            self?.stopService()
        }
        activityView.onServiceLaunch = { [weak self] in
            self?.launchService()
        }
        activityView.onServiceSync = { [weak self] in
            guard let self else { return }
            self.setStatus("Synchronisation en cours…", isError: false)
            self.client.syncKanban(target: self.machineTarget, completion: self.mutationCompletion(successMessage: "Synchronisation effectuée."))
        }
        activityView.onServiceRestart = { [weak self] in
            guard let self else { return }
            self.setStatus("Relance du service…", isError: false)
            self.client.serviceAction(target: self.machineTarget, action: "restart", completion: self.mutationCompletion(successMessage: "Service SoftwareFactory relancé."))
        }
        activityView.onServiceInstallToggle = { [weak self] shouldInstall in
            guard let self else { return }
            let action = shouldInstall ? "install" : "uninstall"
            self.setStatus(shouldInstall ? "Installation du LaunchAgent…" : "Désinstallation du LaunchAgent…", isError: false)
            self.client.serviceAction(target: self.machineTarget, action: action, completion: self.mutationCompletion(successMessage: shouldInstall ? "LaunchAgent installé." : "LaunchAgent désinstallé."))
        }
        activityView.onToggleAutoMergeAll = { [weak self] enabled in
            guard let self else { return }
            self.client.setAutoMerge(target: self.machineTarget, all: true, enabled: enabled, completion: self.mutationCompletion(successMessage: enabled ? "Auto-merge global activé." : "Auto-merge global désactivé."))
        }
        activityView.onToggleProjectAutoMerge = { [weak self] project, enabled in
            guard let self else { return }
            self.client.setAutoMerge(target: self.machineTarget, project: project, enabled: enabled, completion: self.mutationCompletion(successMessage: enabled ? "Auto-merge activé pour \(project)." : "Auto-merge désactivé pour \(project)."))
        }
        activityView.onToggleProjectFullAuto = { [weak self] project, enabled in
            guard let self else { return }
            self.client.setFullAuto(target: self.machineTarget, project: project, enabled: enabled, completion: self.mutationCompletion(successMessage: enabled ? "Full-auto activé pour \(project)." : "Full-auto désactivé pour \(project)."))
        }
        activityView.onSelectProjectBranch = { [weak self] project, branch in
            guard let self else { return }
            self.setStatus("Changement de branche cible pour \(project) → \(branch)…", isError: false)
            self.client.setProjectBranch(target: self.machineTarget, project: project, branch: branch, completion: self.mutationCompletion(successMessage: "Branche cible de \(project) : \(branch)."))
        }
        activityView.onPromptCustomProjectBranch = { [weak self] proj in
            self?.presentCustomBranchAlert(for: proj)
        }
        activityView.onToggleProjectPause = { [weak self] project, paused in
            guard let self else { return }
            self.client.setPause(target: self.machineTarget, project: project, paused: paused, completion: self.mutationCompletion(successMessage: paused ? "\(project) mis en pause." : "\(project) repris."))
        }
        activityView.onInspectJobLogs = { [weak self] job in
            self?.presentJobLogsSheet(job)
        }
        activityView.onResumeJob = { [weak self] job in
            guard let self else { return }
            self.client.resumeJob(target: self.machineTarget, jobID: job.id, completion: self.mutationCompletion(successMessage: "Reprise lancée pour \(String(job.id.prefix(8)))."))
        }
        activityView.onReviseOrAnswerJob = { [weak self] job in
            self?.presentJobReplyAlert(job)
        }
        activityView.onUnblockJob = { [weak self] job in
            guard let self else { return }
            self.client.runUnblock(target: self.machineTarget, jobID: job.id, force: true, completion: self.mutationCompletion(successMessage: "Débloqueur lancé pour \(String(job.id.prefix(8)))."))
        }
        activityView.onToggleJobPause = { [weak self] job, paused in
            guard let self else { return }
            self.client.setPause(target: self.machineTarget, jobID: job.id, paused: paused, completion: self.mutationCompletion(successMessage: paused ? "Tâche mise en pause." : "Tâche reprise."))
        }
        activityView.onOpenURL = { [weak self] url in
            self?.onOpenURL?(url)
        }
        activityView.onCancelMergeEntry = { [weak self] entry in
            guard let self else { return }
            self.client.cancelMergeQueue(target: self.machineTarget, slug: entry.slug, number: entry.number, completion: self.mutationCompletion(successMessage: "PR #\(entry.number) retirée de la file."))
        }

        qaBugsView.onSaveQAPolicy = { [weak self] project, bugHunt, webHealth in
            guard let self else { return }
            self.client.saveQAPolicy(target: self.machineTarget, project: project, bugHunt: bugHunt, webHealth: webHealth, completion: self.mutationCompletion(successMessage: "Politique QA enregistrée pour \(project)."))
        }
        qaBugsView.onRunQA = { [weak self] project, staticOnly, createKanban, createJobs in
            guard let self else { return }
            self.client.runQA(target: self.machineTarget, project: project, staticOnly: staticOnly, createKanban: createKanban, createJobs: createJobs, completion: self.mutationCompletion(successMessage: "Audit QA lancé en arrière-plan pour \(project)."))
        }
        qaBugsView.onInspectQARun = { [weak self] run in
            self?.presentJSONReport(title: "Rapport QA · \(run.project)", method: "qa.show", params: ["run_id": run.id])
        }
        qaBugsView.onRequestReportBug = { [weak self] project in
            self?.presentReportBugAlert(defaultProject: project)
        }
        qaBugsView.onResolveBug = { [weak self] bug in
            self?.presentResolveBugAlert(bug)
        }

        unblockerView.onSavePolicy = { [weak self] policy in
            guard let self else { return }
            self.client.saveUnblockPolicy(target: self.machineTarget, policy: policy, completion: self.mutationCompletion(successMessage: "Politique du Débloqueur enregistrée."))
        }
        unblockerView.onRunNow = { [weak self] jobID, force in
            guard let self else { return }
            self.client.runUnblock(target: self.machineTarget, jobID: jobID, force: force, completion: self.mutationCompletion(successMessage: "Débloqueur lancé en arrière-plan."))
        }
        unblockerView.onInspectRun = { [weak self] run in
            self?.presentJSONReport(title: "Intervention Débloqueur · \(String(run.jobID.prefix(8)))", method: "unblock.show", params: ["run_id": run.id])
        }

        metricsView.onLoadProjectArtifacts = { [weak self] project in
            self?.loadProjectArtifacts(project)
        }
    }

    private func mutationCompletion<T>(successMessage: String) -> @MainActor (Result<T, Error>) -> Void {
        let generation = loadGeneration
        return { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.handleMutationResult(result, successMessage: successMessage)
        }
    }

    private func handleMutationResult<T>(_ result: Result<T, Error>, successMessage: String) {
        switch result {
        case .success:
            statusPreserveUntil = Date().addingTimeInterval(4.5)
            setStatus(successMessage, isError: false)
            refresh(force: false)
        case .failure(let error):
            statusPreserveUntil = Date().addingTimeInterval(8.0)
            setStatus(error.localizedDescription, isError: true)
        }
    }

    // MARK: - Rendering & Layout

    private func applySnapshot(_ overview: SFOverviewSnapshot) {
        rebuildProjectPopup()
        let serviceLoaded = overview.service.loaded
        serviceToggleButton.title = serviceLoaded ? "Arrêter" : "Lancer"
        serviceToggleButton.symbolName = serviceLoaded ? "stop.fill" : "play.fill"
        let serviceHelp = serviceLoaded
            ? "Arrêter le service SoftwareFactory et tous les workers actifs"
            : "Lancer le service SoftwareFactory"
        serviceToggleButton.toolTip = serviceHelp
        serviceToggleButton.setAccessibilityLabel(serviceHelp)
        serviceToggleButton.emphasized = !serviceLoaded

        let pausedAll = overview.service.pausedAll
        pauseAllButton.title = pausedAll ? "Reprendre" : "Pause"
        pauseAllButton.symbolName = pausedAll ? "play.fill" : "pause.fill"
        pauseAllButton.emphasized = pausedAll
        newJobButton.isEnabled = !overview.projects.isEmpty

        activityView.update(snapshot: overview, selectedProject: selectedProject)
        qaBugsView.update(snapshot: overview, selectedProject: selectedProject)
        unblockerView.update(snapshot: overview, selectedProject: selectedProject)
        metricsView.update(snapshot: overview, selectedProject: selectedProject)
    }

    private func displayActiveSection() {
        documentContainer.subviews.forEach { $0.removeFromSuperview() }
        let sectionView: NSView
        switch selectedSection {
        case .activity: sectionView = activityView
        case .qaBugs: sectionView = qaBugsView
        case .unblocker: sectionView = unblockerView
        case .metrics: sectionView = metricsView
        case .settings:
            settingsViewLoaded = true
            sectionView = settingsView
        }
        sectionView.translatesAutoresizingMaskIntoConstraints = false
        documentContainer.addSubview(sectionView)

        let maxWidth: CGFloat = selectedSection == .settings ? SettingsLayout.maximumWidth : 820
        let preferred = sectionView.widthAnchor.constraint(equalToConstant: maxWidth)
        preferred.priority = NSLayoutConstraint.Priority(450)
        let maxCap = sectionView.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)
        maxCap.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            preferred,
            maxCap,
            sectionView.centerXAnchor.constraint(equalTo: documentContainer.centerXAnchor),
            sectionView.leadingAnchor.constraint(greaterThanOrEqualTo: documentContainer.leadingAnchor, constant: 24),
            sectionView.trailingAnchor.constraint(lessThanOrEqualTo: documentContainer.trailingAnchor, constant: -24),
            sectionView.topAnchor.constraint(equalTo: documentContainer.topAnchor, constant: 8),
            sectionView.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor),
        ])
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func rebuildMachinePopup() {
        isPopulatingPopups = true
        defer { isPopulatingPopups = false }
        machineSelector.removeAllItems()
        machineSelector.addItem(withTitle: "Ce Mac")
        machineSelector.lastItem?.representedObject = nil
        for conn in connections {
            machineSelector.addItem(withTitle: conn.name)
            machineSelector.lastItem?.representedObject = conn.id
        }
        machineSelector.isHidden = connections.isEmpty
        if let targetID = machineTarget.connectionID,
           let idx = connections.firstIndex(where: { $0.id == targetID }) {
            machineSelector.selectItem(at: idx + 1)
        } else {
            machineSelector.selectItem(at: 0)
        }
    }

    private func rebuildProjectPopup() {
        isPopulatingPopups = true
        defer { isPopulatingPopups = false }
        let names = snapshot?.projects.map(\.name) ?? []
        projectFilter.removeAllItems()
        projectFilter.addItem(withTitle: "Tous les projets")
        projectFilter.lastItem?.representedObject = nil
        for name in names {
            projectFilter.addItem(withTitle: name)
            projectFilter.lastItem?.representedObject = name
        }
        if let selectedProject,
           let idx = names.firstIndex(where: { $0.lowercased() == selectedProject.lowercased() }) {
            projectFilter.selectItem(at: idx + 1)
        } else {
            self.selectedProject = nil
            projectFilter.selectItem(at: 0)
        }
    }

    private func setStatus(_ text: String, isError: Bool) {
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? WorkspaceTheme.attention : WorkspaceTheme.muted
        let hidden = text.isEmpty
        statusBanner.isHidden = hidden
        scrollTopToPillBar?.isActive = hidden
        scrollTopToStatusBanner?.isActive = !hidden
    }

    private func clearStatus() {
        statusLabel.stringValue = ""
        statusBanner.isHidden = true
        scrollTopToStatusBanner?.isActive = false
        scrollTopToPillBar?.isActive = true
    }

    private func loadUsageHistory(sfHome: String) {
        guard !usageHistoryInFlight else { return }
        usageHistoryInFlight = true
        let generation = loadGeneration
        let target = machineTarget
        if !usageHistoryLoaded {
            metricsView.setUsageHistoryLoading(true)
        }
        client.fetchUsageHistory(target: target, sfHome: sfHome) { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.usageHistoryInFlight = false
            self.usageHistoryLoaded = true
            switch result {
            case .success(let points):
                self.metricsView.updateUsageHistory(points)
            case .failure:
                self.metricsView.setUsageHistoryLoading(false)
            }
        }
    }

    private func loadProjectArtifacts(_ project: String) {
        let target = machineTarget
        let generation = loadGeneration
        setStatus("Chargement de la mémoire et du profil design pour \(project)…", isError: false)
        var memResult: SFMemoryResponse?
        var designResult: SFDesignResponse?
        var remaining = 2
        let finish: @MainActor () -> Void = { [weak self] in
            remaining -= 1
            guard remaining == 0, let self, self.loadGeneration == generation else { return }
            self.metricsView.updateProjectArtifacts(memory: memResult, design: designResult)
            self.clearStatus()
        }
        client.fetchMemory(target: target, project: project) { res in
            if case .success(let mem) = res { memResult = mem }
            finish()
        }
        client.fetchDesign(target: target, project: project) { res in
            if case .success(let des) = res { designResult = des }
            finish()
        }
    }

    // MARK: - Top Bar Actions

    @objc private func machineSelectorChanged() {
        guard !isPopulatingPopups else { return }
        let connID = machineSelector.selectedItem?.representedObject as? UUID
        onSelectMachine?(connID)
    }

    @objc private func projectFilterChanged() {
        guard !isPopulatingPopups else { return }
        selectedProject = projectFilter.selectedItem?.representedObject as? String
        if let snapshot { applySnapshot(snapshot) }
        refresh(force: false)
    }

    @objc private func serviceToggleTapped() {
        if snapshot?.service.loaded == true {
            stopService()
        } else {
            launchService()
        }
    }

    private func stopService() {
        setStatus("Arrêt du service SoftwareFactory et des workers…", isError: false)
        client.serviceAction(target: machineTarget, action: "stop", completion: mutationCompletion(successMessage: "Service SoftwareFactory arrêté."))
    }

    private func launchService() {
        setStatus("Lancement du service SoftwareFactory…", isError: false)
        client.serviceAction(target: machineTarget, action: "start", completion: mutationCompletion(successMessage: "Service SoftwareFactory démarré."))
    }

    @objc private func pauseAllTapped() {
        let currentlyPaused = snapshot?.service.pausedAll ?? false
        client.setPause(target: machineTarget, all: true, paused: !currentlyPaused, completion: mutationCompletion(successMessage: !currentlyPaused ? "SoftwareFactory mis en pause." : "SoftwareFactory repris."))
    }

    @objc private func refreshTapped() {
        refresh(force: true)
        if selectedSection == .settings {
            settingsView.refresh(preferredProject: selectedProject)
        }
    }

    @objc private func newJobTapped() {
        guard let projects = snapshot?.projects, !projects.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Nouvelle demande SoftwareFactory"
        alert.informativeText = "La demande est soumise au coordinateur et lancée automatiquement."
        alert.addButton(withTitle: "Soumettre")
        alert.addCancelButton()

        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        container.frame = NSRect(x: 0, y: 0, width: 420, height: 150)

        let projPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        for p in projects { projPopup.addItem(withTitle: p.name) }
        if let selectedProject, let idx = projects.firstIndex(where: { $0.name.lowercased() == selectedProject.lowercased() }) {
            projPopup.selectItem(at: idx)
        }

        let scrollField = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
        scrollField.hasVerticalScroller = true
        scrollField.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
        textView.font = WorkspaceTheme.ui(13)
        textView.isRichText = false
        scrollField.documentView = textView

        container.addArrangedSubview(projPopup)
        container.addArrangedSubview(scrollField)
        scrollField.widthAnchor.constraint(equalToConstant: 420).isActive = true
        scrollField.heightAnchor.constraint(equalToConstant: 110).isActive = true
        alert.accessoryView = container

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn,
              let project = projPopup.selectedItem?.title else { return }
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        client.submitJob(target: machineTarget, project: project, request: text, runNow: true, completion: mutationCompletion(successMessage: "Demande soumise pour \(project)."))
    }

    // MARK: - Sheets & Alerts

    private func presentCustomBranchAlert(for proj: SFProjectSummary) {
        let alert = NSAlert()
        alert.messageText = "Branche cible pour \(proj.name)"
        alert.informativeText = "Créée depuis dev si absente. Les branches prod et main restent interdites."
        alert.addButton(withTitle: "Appliquer")
        alert.addCancelButton()

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "ex. sf"
        field.stringValue = proj.branch == "dev" ? "sf" : proj.branch
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let branch = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else { return }
        setStatus("Changement de branche cible pour \(proj.name) → \(branch)…", isError: false)
        client.setProjectBranch(target: machineTarget, project: proj.name, branch: branch, completion: mutationCompletion(successMessage: "Branche cible de \(proj.name) : \(branch)."))
    }

    private func presentJobReplyAlert(_ job: SFJobSummary) {
        let isClarify = job.state == "clarify"
        let alert = NSAlert()
        alert.messageText = isClarify ? "Répondre au coordinateur" : "Demander une révision sur la PR"
        alert.informativeText = job.feedback.isEmpty ? job.title : job.feedback
        alert.addButton(withTitle: isClarify ? "Envoyer" : "Réviser")
        alert.addCancelButton()

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 64))
        field.placeholderString = isClarify ? "Précision pour le coordinateur…" : "Modification souhaitée…"
        field.usesSingleLineMode = false
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if isClarify {
            client.answerJob(target: machineTarget, jobID: job.id, text: text, completion: mutationCompletion(successMessage: "Réponse envoyée."))
        } else {
            client.reviseJob(target: machineTarget, jobID: job.id, feedback: text, completion: mutationCompletion(successMessage: "Révision lancée."))
        }
    }

    private func presentReportBugAlert(defaultProject: String?) {
        guard let snapshot, !snapshot.projects.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Signaler un bug"
        alert.addButton(withTitle: "Enregistrer")
        alert.addCancelButton()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 440, height: 270)

        let projPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        for p in snapshot.projects { projPopup.addItem(withTitle: p.name) }
        if let defaultProject, let idx = snapshot.projects.firstIndex(where: { $0.name.lowercased() == defaultProject.lowercased() }) {
            projPopup.selectItem(at: idx)
        }

        let sevPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        for s in snapshot.bugSeverities { sevPopup.addItem(withTitle: s) }
        sevPopup.selectItem(withTitle: "high")

        let catPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        for c in snapshot.bugCategories { catPopup.addItem(withTitle: c) }
        catPopup.selectItem(withTitle: "logic")

        let pickers = NSStackView(views: [projPopup, sevPopup, catPopup])
        pickers.orientation = .horizontal
        pickers.spacing = 8

        let titleField = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 24))
        titleField.placeholderString = "Titre du bug"
        let observedField = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 48))
        observedField.placeholderString = "Comportement observé"
        observedField.usesSingleLineMode = false
        let expectedField = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 48))
        expectedField.placeholderString = "Comportement attendu"
        expectedField.usesSingleLineMode = false
        let guardrailField = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 24))
        guardrailField.placeholderString = "Garde-fou durable pour les prochaines tâches (optionnel)"
        let submitCheck = NSButton(checkboxWithTitle: "Créer et lancer la demande de correction", target: nil, action: nil)
        submitCheck.state = .on

        for item in [pickers, titleField, observedField, expectedField, guardrailField, submitCheck] as [NSView] {
            stack.addArrangedSubview(item)
            if item !== pickers && item !== submitCheck {
                item.widthAnchor.constraint(equalToConstant: 440).isActive = true
            }
        }
        alert.accessoryView = stack

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let project = projPopup.selectedItem?.title else { return }
        let draft = SFBugReportDraft(
            project: project,
            title: title,
            observed: observedField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            expected: expectedField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            severity: sevPopup.selectedItem?.title ?? "high",
            category: catPopup.selectedItem?.title ?? "logic",
            file: "",
            guardrail: guardrailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            submitJob: submitCheck.state == .on
        )
        client.reportBug(target: machineTarget, draft: draft, completion: mutationCompletion(successMessage: "Bug enregistré pour \(project)."))
    }

    private func presentResolveBugAlert(_ bug: SFBugItem) {
        let alert = NSAlert()
        alert.messageText = "Clore le bug"
        alert.informativeText = bug.title
        alert.addButton(withTitle: "Marquer corrigé")
        alert.addButton(withTitle: "Ne pas corriger")
        alert.addCancelButton()

        let guardrailField = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        guardrailField.placeholderString = "Garde-fou durable mémorisé pour ce projet"
        guardrailField.stringValue = bug.guardrail
        alert.accessoryView = guardrailField

        let resp = alert.runModal()
        guard resp == .alertFirstButtonReturn || resp == .alertSecondButtonReturn else { return }
        let status = resp == .alertFirstButtonReturn ? "fixed" : "wontfix"
        let guardrail = guardrailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        client.resolveBug(target: machineTarget, bugID: bug.id, status: status, guardrail: guardrail.isEmpty ? nil : guardrail, completion: mutationCompletion(successMessage: "Bug mis à jour (\(status))."))
    }

    private func presentJobLogsSheet(_ job: SFJobSummary) {
        guard view.window != nil else { return }
        let activityPanel = KanbanAgentActivityView(
            jobID: job.id,
            prURLs: job.prURLs,
            target: machineTarget,
            remoteBridge: remoteBridge
        )
        activityPanel.onOpenURL = { [weak self] url in self?.onOpenURL?(url) }

        let sheet = SFSheetController()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 540))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        let title = SFLayout.singleLineLabel("\(job.project) · \(job.title)", size: 13.5, weight: .semibold)
        let closeBtn = WorkspaceButton("Fermer", emphasized: true)
        closeBtn.target = sheet
        closeBtn.action = #selector(SFSheetController.closeSheet)

        let bar = SFLayout.splitRow(leading: title, trailing: closeBtn)
        bar.translatesAutoresizingMaskIntoConstraints = false
        activityPanel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bar)
        root.addSubview(activityPanel)

        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            activityPanel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            activityPanel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            activityPanel.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            activityPanel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
        sheet.view = root
        sheet.onDismiss = { [weak activityPanel] in
            activityPanel?.stopPolling()
        }
        presentAsSheet(sheet)
        activityPanel.startPolling()
    }

    private func presentJSONReport(title: String, method: String, params: [String: Any]) {
        guard view.window != nil else { return }
        let sheet = SFSheetController()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 500))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)

        let header = SFLayout.singleLineLabel(title, size: 13.5, weight: .semibold)
        let closeBtn = WorkspaceButton("Fermer", emphasized: true)
        closeBtn.target = sheet
        closeBtn.action = #selector(SFSheetController.closeSheet)

        let bar = SFLayout.splitRow(leading: header, trailing: closeBtn)
        bar.translatesAutoresizingMaskIntoConstraints = false

        let textScroll = NSScrollView()
        textScroll.hasVerticalScroller = true
        textScroll.borderType = .bezelBorder
        textScroll.translatesAutoresizingMaskIntoConstraints = false
        let textView = NSTextView()
        textView.isEditable = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.font = WorkspaceTheme.mono(11.5)
        textView.textColor = WorkspaceTheme.text
        textView.backgroundColor = WorkspaceTheme.sidebar
        textView.string = "Chargement du rapport…"
        textScroll.documentView = textView

        root.addSubview(bar)
        root.addSubview(textScroll)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            textScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            textScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            textScroll.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            textScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        sheet.view = root
        presentAsSheet(sheet)

        client.callRawJSON(target: machineTarget, method: method, params: params) { result in
            switch result {
            case .success(let text): textView.string = text
            case .failure(let error): textView.string = "Erreur : \(error.localizedDescription)"
            }
        }
    }

    private func notifyVisibilityChanged() {
        let visible = view.window != nil && !view.isHiddenOrHasHiddenAncestor && visibilityObserver.isVisible
        onVisibilityChanged?(visible)
    }
}

private final class SFSheetController: NSViewController {
    var onDismiss: (() -> Void)?

    deinit {
        onDismiss?()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }

    @objc func closeSheet() {
        dismiss(nil)
    }
}

private final class SFFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class SFHubRootView: NSView {
    var onWindowChanged: ((NSWindow?) -> Void)?
    var onVisibilityFlagChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
    }

    override func viewDidHide() {
        super.viewDidHide()
        onVisibilityFlagChanged?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onVisibilityFlagChanged?()
    }
}
