import AppUI
import RemoteSSH
import KanbanModule
import AppKit

public final class SoftwareFactorySettingsView: NSStackView {
    private struct RoleRowControls {
        let providerPopup: NSPopUpButton
        let modelPopup: NSPopUpButton
        let effortPopup: NSPopUpButton
    }

    public let store: SoftwareFactorySettingsStore
    public var onSelectMachine: ((UUID?) -> Void)?

    private var snapshot: SFSettingsSnapshot
    private var connections: [SSHConnection] = []
    private var modelsByProvider: [SFProviderID: [SFModelOption]] = [:]
    private var modelsLoaded = false
    private var loadingModels = false
    private var loadGeneration = 0
    private var isPopulating = false
    private var selectedProjectName: String?

    public let machinePopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private var roleControls: [SFRoleID: RoleRowControls] = [:]
    private let tasksStepper = SettingsStepper("Tâches en parallèle", range: 1...20)
    private let perProjectStepper = SettingsStepper("Max par projet", range: 0...20, zeroLabel: "Sans limite")
    private let workersStepper = SettingsStepper("Workers par tâche", range: 1...12)
    private let unblockersStepper = SettingsStepper("Débloqueurs en parallèle", range: 1...6)
    private var allocationSteppers: [SettingsStepper] { [tasksStepper, perProjectStepper, workersStepper, unblockersStepper] }
    private let rolesButton = WorkspaceButton("Configurer…")
    private let rolesSection = NSStackView()
    /// Only the last of several quick changes may replace what is on screen.
    private var edits = 0

    public let ideasProjectPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let ideasEnabledSwitch = NSSwitch()
    let ideasMaxStepper = SettingsStepper("Nombre maximal d’idées", range: 1...20)
    public let ideasGuidanceView = NSTextView()
    public let runIdeasButton = WorkspaceButton("Générer des idées maintenant")
    private let emptyProjectsLabel = SFLayout.singleLineLabel("Aucun projet enregistré dans SoftwareFactory.", size: 13, color: WorkspaceTheme.muted)
    private let ideasStatusLabel = SFLayout.wrappingLabel("", size: 12, color: WorkspaceTheme.muted, maxLines: 3)
    private var ideasSection = NSStackView()
    private var ideasEmptySection = NSStackView()

    private let statusRow = NSStackView()
    private let retryButton = WorkspaceButton("Réessayer")
    public let statusLabel = SFLayout.wrappingLabel("", size: 12, color: WorkspaceTheme.muted, maxLines: 3)

    public init(store: SoftwareFactorySettingsStore = SoftwareFactorySettingsStore()) {
        self.store = store
        self.snapshot = store.target.isRemote
            ? SFSettingsSnapshot(
                sfAvailable: false,
                sfBinaryPath: nil,
                databasePresent: false,
                roles: SoftwareFactorySettingsStore.parseRoles(from: [:]),
                allocation: .default,
                projects: []
            )
            : store.loadSnapshot()
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 26
        detachesHiddenViews = true
        setAccessibilityIdentifier("settings.softwareFactory")

        buildLayout()
        rebuildMachinePopup()
        applySnapshot(snapshot, preferredProject: nil)
    }

    public required init?(coder: NSCoder) { nil }

    private var currentTarget: KanbanMachineTarget = .local

    public func updateMachines(_ connections: [SSHConnection], selected: KanbanMachineTarget) {
        let targetChanged = currentTarget != selected
        self.connections = connections
        self.currentTarget = selected
        store.target = selected
        rebuildMachinePopup()
        if targetChanged {
            loadGeneration += 1
            modelsByProvider = [:]
            modelsLoaded = false
            loadingModels = false
            if window != nil && !isHiddenOrHasHiddenAncestor {
                refresh(preferredProject: selectedProjectName)
            }
        }
    }

    public func refresh(preferredProject: String? = nil, preservingError: String? = nil) {
        switch store.target {
        case .local:
            loadGeneration += 1
            let latest = store.loadSnapshot()
            snapshot = latest
            applySnapshot(latest, preferredProject: preferredProject)
            if let preservingError {
                showStatus(preservingError, isError: true)
            }
            if latest.sfAvailable && !modelsLoaded && !loadingModels {
                loadModels()
            }
        case .remote(let connection):
            loadGeneration += 1
            let generation = loadGeneration
            let targetSnapshot = store.target
            setControlsEnabled(false)
            if let preservingError {
                showStatus(preservingError, isError: true)
            } else {
                showStatus("Connexion à \(connection.name)…", isError: false)
            }
            store.loadSnapshotAsync(for: targetSnapshot) { [weak self] result in
                guard let self, self.loadGeneration == generation else { return }
                switch result {
                case .success(let latest):
                    self.snapshot = latest
                    self.applySnapshot(latest, preferredProject: preferredProject)
                    if let preservingError {
                        self.showStatus(preservingError, isError: true)
                    } else if latest.sfAvailable && latest.databasePresent {
                        self.showStatus("", isError: false)
                    }
                    if latest.sfAvailable && !self.modelsLoaded && !self.loadingModels {
                        self.loadModels()
                    }
                case .failure(let error):
                    self.setControlsEnabled(false)
                    self.showStatus(preservingError ?? "\(connection.name) · \(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    public func loadModels() {
        guard snapshot.sfAvailable, !loadingModels else { return }
        loadingModels = true
        let generation = loadGeneration
        store.fetchAvailableModels { [weak self] result in
            guard let self else { return }
            self.loadingModels = false
            guard self.loadGeneration == generation else { return }
            switch result {
            case .success(let models):
                self.modelsByProvider = models
                self.modelsLoaded = true
                self.refreshAllRolePopups()
            case .failure:
                break
            }
        }
    }

    // MARK: - Layout

    private func buildLayout() {
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        statusRow.addArrangedSubview(statusLabel)
        statusRow.addArrangedSubview(retryButton)
        statusRow.spacing = 12
        statusRow.detachesHiddenViews = true
        statusRow.isHidden = true
        addSection(statusRow)

        machinePopup.target = self
        machinePopup.action = #selector(machineChanged)
        machinePopup.setAccessibilityLabel("Machine SoftwareFactory")
        machinePopup.setAccessibilityIdentifier("sf.settings.machine")
        machinePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        rolesButton.target = self
        rolesButton.action = #selector(configureRoles)
        rolesButton.setAccessibilityLabel("Configurer les rôles IA")
        addSection(SettingsLayout.section(rows: [
            SettingsLayout.row("Machine", machinePopup),
            SettingsLayout.row("Rôles IA", rolesButton),
        ]))
        rolesSection.addArrangedSubview(SettingsLayout.section(rows: SFRoleID.allCases.map { makeRoleRow(for: $0) }))

        for stepper in allocationSteppers { stepper.onChange = { [weak self] _ in self?.saveAllocation() } }
        addSection(SettingsLayout.section("Allocation d’agents", rows: [
            SettingsLayout.row("Tâches en parallèle", tasksStepper),
            SettingsLayout.row("Max par projet", perProjectStepper),
            SettingsLayout.row("Workers par tâche", workersStepper),
            SettingsLayout.row("Débloqueurs en parallèle", unblockersStepper),
        ]))

        ideasProjectPopup.target = self
        ideasProjectPopup.action = #selector(ideasProjectChanged)
        ideasProjectPopup.setAccessibilityLabel("Projet des idées agent")
        ideasProjectPopup.setAccessibilityIdentifier("sf.ideas.project")
        ideasProjectPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        ideasEnabledSwitch.target = self
        ideasEnabledSwitch.action = #selector(ideasSwitched)
        ideasEnabledSwitch.setAccessibilityLabel("Idées automatiques")
        ideasEnabledSwitch.setAccessibilityIdentifier("sf.ideas.enabled")
        ideasMaxStepper.onChange = { [weak self] _ in self?.saveIdeas() }
        runIdeasButton.target = self
        runIdeasButton.action = #selector(runIdeasTapped)
        runIdeasButton.setAccessibilityIdentifier("sf.ideas.run")
        ideasSection = SettingsLayout.section("Idées agent", rows: [
            SettingsLayout.row("Projet", ideasProjectPopup),
            SettingsLayout.row("Idées automatiques", ideasEnabledSwitch),
            SettingsLayout.row("Nombre maximal d’idées", ideasMaxStepper),
            SettingsLayout.wide(makeGuidanceEditor(), verticalInset: 12),
        ])
        ideasSection.addArrangedSubview(runIdeasButton)
        ideasSection.addArrangedSubview(ideasStatusLabel)
        ideasSection.setCustomSpacing(12, after: ideasSection.arrangedSubviews[1])
        ideasStatusLabel.isHidden = true
        ideasEmptySection = SettingsLayout.section("Idées agent", rows: [SettingsLayout.wide(emptyProjectsLabel, verticalInset: 16)])
        addSection(ideasSection)
        addSection(ideasEmptySection)
    }

    private func addSection(_ section: NSView) {
        addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    private func makeRoleRow(for role: SFRoleID) -> NSView {
        let providerPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        providerPopup.controlSize = .small
        providerPopup.font = WorkspaceTheme.ui(11.5)
        providerPopup.setAccessibilityLabel("\(role.label) · moteur")
        providerPopup.setAccessibilityIdentifier("sf.role.\(role.rawValue).provider")
        for provider in SFProviderID.allCases {
            providerPopup.addItem(withTitle: provider.shortLabel)
            providerPopup.lastItem?.representedObject = provider.rawValue
        }
        providerPopup.target = self
        providerPopup.action = #selector(roleProviderChanged(_:))
        providerPopup.widthAnchor.constraint(equalToConstant: 96).isActive = true

        let modelPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        modelPopup.controlSize = .small
        modelPopup.font = WorkspaceTheme.ui(11.5)
        modelPopup.setAccessibilityLabel("\(role.label) · modèle")
        modelPopup.setAccessibilityIdentifier("sf.role.\(role.rawValue).model")
        modelPopup.target = self
        modelPopup.action = #selector(roleModelOrEffortChanged(_:))
        modelPopup.widthAnchor.constraint(equalToConstant: 190).isActive = true

        let effortPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
        effortPopup.controlSize = .small
        effortPopup.font = WorkspaceTheme.ui(11.5)
        effortPopup.setAccessibilityLabel("\(role.label) · effort")
        effortPopup.setAccessibilityIdentifier("sf.role.\(role.rawValue).effort")
        effortPopup.target = self
        effortPopup.action = #selector(roleModelOrEffortChanged(_:))
        effortPopup.widthAnchor.constraint(equalToConstant: 84).isActive = true

        let roleIndex = SFRoleID.allCases.firstIndex(of: role) ?? 0
        providerPopup.tag = roleIndex
        modelPopup.tag = roleIndex
        effortPopup.tag = roleIndex

        roleControls[role] = RoleRowControls(
            providerPopup: providerPopup,
            modelPopup: modelPopup,
            effortPopup: effortPopup
        )

        let stack = NSStackView(views: [providerPopup, modelPopup, effortPopup])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return SettingsLayout.row(role.label, stack)
    }

    private func makeGuidanceEditor() -> NSView {
        let heading = WorkspaceTheme.label("Consignes pour les idées", size: 13)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        ideasGuidanceView.isEditable = true
        ideasGuidanceView.isSelectable = true
        ideasGuidanceView.isRichText = false
        ideasGuidanceView.allowsUndo = true
        ideasGuidanceView.drawsBackground = false
        ideasGuidanceView.font = WorkspaceTheme.ui(12.5)
        ideasGuidanceView.textColor = WorkspaceTheme.text
        ideasGuidanceView.insertionPointColor = WorkspaceTheme.text
        ideasGuidanceView.textContainerInset = NSSize(width: 6, height: 6)
        ideasGuidanceView.isHorizontallyResizable = false
        ideasGuidanceView.isVerticallyResizable = true
        ideasGuidanceView.autoresizingMask = [.width]
        ideasGuidanceView.textContainer?.widthTracksTextView = true
        ideasGuidanceView.delegate = self
        ideasGuidanceView.setAccessibilityLabel("Consignes pour les idées")
        ideasGuidanceView.setAccessibilityIdentifier("sf.ideas.guidance")
        scroll.documentView = ideasGuidanceView

        let frame = NSView()
        WorkspaceTheme.fill(frame, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(frame, color: WorkspaceTheme.border)
        frame.layer?.borderWidth = 1
        frame.layer?.cornerRadius = 6
        scroll.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(scroll)
        NSLayoutConstraint.activate([
            frame.heightAnchor.constraint(equalToConstant: 68),
            scroll.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: frame.topAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: frame.bottomAnchor, constant: -2),
        ])

        let container = NSStackView(views: [heading, frame])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 6
        frame.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        return container
    }

    // MARK: - Snapshot population

    private func applySnapshot(_ snap: SFSettingsSnapshot, preferredProject: String?) {
        isPopulating = true
        defer { isPopulating = false }

        if !snap.sfAvailable {
            showStatus(
                store.target.isRemote
                    ? "Commande `sf` introuvable sur \(store.target.displayName)."
                    : SFSettingsError.binaryNotFound.localizedDescription,
                isError: true
            )
        } else if !snap.databasePresent {
            showStatus("SoftwareFactory n’a pas encore de base de données dans \(snap.sfHomePath).", isError: false)
        } else {
            showStatus("", isError: false)
        }

        // Roles
        refreshAllRolePopups()

        // Allocation
        tasksStepper.setValue(snap.allocation.tasks)
        perProjectStepper.setValue(snap.allocation.tasksPerProject)
        workersStepper.setValue(snap.allocation.workers)
        unblockersStepper.setValue(snap.allocation.unblockers)

        // Ideas projects
        ideasProjectPopup.removeAllItems()
        let hasProjects = !snap.projects.isEmpty
        ideasSection.isHidden = !hasProjects
        ideasEmptySection.isHidden = hasProjects

        if hasProjects {
            for policy in snap.projects {
                ideasProjectPopup.addItem(withTitle: policy.project)
                ideasProjectPopup.lastItem?.representedObject = policy.project
            }
            let target = preferredProject
                .flatMap { needle in snap.projects.first { $0.project.casefoldEquals(needle) }?.project }
                ?? selectedProjectName.flatMap { cur in snap.projects.first { $0.project.casefoldEquals(cur) }?.project }
                ?? snap.projects[0].project
            selectedProjectName = target
            if let idx = snap.projects.firstIndex(where: { $0.project == target }) {
                ideasProjectPopup.selectItem(at: idx)
                populateIdeasFields(snap.projects[idx])
            }
        } else {
            selectedProjectName = nil
        }

        setControlsEnabled(snap.sfAvailable)
    }

    private func refreshAllRolePopups() {
        let wasPopulating = isPopulating
        isPopulating = true
        defer { isPopulating = wasPopulating }

        for role in SFRoleID.allCases {
            guard let controls = roleControls[role],
                  let cfg = snapshot.roles[role] else { continue }
            if let idx = SFProviderID.allCases.firstIndex(of: cfg.provider) {
                controls.providerPopup.selectItem(at: idx)
            }
            populateModelPopup(controls.modelPopup, provider: cfg.provider, selectedModel: cfg.model)
            populateEffortPopup(controls.effortPopup, provider: cfg.provider, selectedEffort: cfg.effort)
        }
    }

    private func populateModelPopup(_ popup: NSPopUpButton, provider: SFProviderID, selectedModel: String?) {
        popup.removeAllItems()
        popup.addItem(withTitle: "Par défaut")
        popup.lastItem?.representedObject = ""

        var seen = Set<String>()
        let options = modelsByProvider[provider] ?? []
        for option in options where seen.insert(option.id).inserted {
            popup.addItem(withTitle: option.label)
            popup.lastItem?.representedObject = option.id
        }

        let current = selectedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !current.isEmpty && !seen.contains(current) {
            popup.addItem(withTitle: current)
            popup.lastItem?.representedObject = current
        }

        if let idx = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
            popup.selectItem(at: idx)
        } else {
            popup.selectItem(at: 0)
        }
    }

    private func populateEffortPopup(_ popup: NSPopUpButton, provider: SFProviderID, selectedEffort: String) {
        popup.removeAllItems()
        for effort in provider.efforts {
            popup.addItem(withTitle: effort)
            popup.lastItem?.representedObject = effort
        }
        if let idx = provider.efforts.firstIndex(of: selectedEffort) {
            popup.selectItem(at: idx)
        } else if let highIdx = provider.efforts.firstIndex(of: "high") {
            popup.selectItem(at: highIdx)
        }
    }

    private func populateIdeasFields(_ policy: SFProjectIdeasPolicy) {
        ideasEnabledSwitch.state = policy.enabled ? .on : .off
        ideasMaxStepper.setValue(policy.maxIdeas)
        ideasGuidanceView.string = policy.guidance
    }

    private func setControlsEnabled(_ enabled: Bool) {
        for controls in roleControls.values {
            controls.providerPopup.isEnabled = enabled
            controls.modelPopup.isEnabled = enabled
            controls.effortPopup.isEnabled = enabled
        }
        rolesButton.isEnabled = enabled
        for stepper in allocationSteppers + [ideasMaxStepper] { stepper.isEnabled = enabled }
        ideasProjectPopup.isEnabled = enabled && !snapshot.projects.isEmpty
        ideasEnabledSwitch.isEnabled = enabled && !snapshot.projects.isEmpty
        ideasGuidanceView.isEditable = enabled && !snapshot.projects.isEmpty
        runIdeasButton.isEnabled = enabled && !snapshot.projects.isEmpty
    }

    /// Settings save themselves silently: only waits and problems are worth a line.
    private func showStatus(_ message: String, isError: Bool) {
        statusLabel.textColor = isError ? WorkspaceTheme.attention : WorkspaceTheme.muted
        statusLabel.stringValue = message
        retryButton.isHidden = !isError
        statusRow.isHidden = message.isEmpty
    }

    private func rebuildMachinePopup() {
        machinePopup.isEnabled = !connections.isEmpty || store.target.isRemote
        let wasPopulating = isPopulating
        isPopulating = true
        defer { isPopulating = wasPopulating }

        machinePopup.removeAllItems()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        machinePopup.addItem(withTitle: "Ce Mac")
        machinePopup.lastItem?.representedObject = nil
        machinePopup.lastItem?.image = NSImage(systemSymbolName: MachinePresentation.localSymbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)

        for conn in connections {
            machinePopup.addItem(withTitle: conn.name)
            machinePopup.lastItem?.representedObject = conn.id
            machinePopup.lastItem?.image = NSImage(systemSymbolName: MachinePresentation.remoteSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }
        if let targetID = store.target.connectionID,
           let idx = machinePopup.itemArray.firstIndex(where: { ($0.representedObject as? UUID) == targetID }) {
            machinePopup.selectItem(at: idx)
        } else {
            machinePopup.selectItem(at: 0)
        }
    }

    @objc private func machineChanged() {
        guard !isPopulating else { return }
        let connectionID = machinePopup.selectedItem?.representedObject as? UUID
        let next: KanbanMachineTarget
        if let connectionID, let conn = connections.first(where: { $0.id == connectionID }) {
            next = .remote(conn)
        } else {
            next = .local
        }
        if let onSelectMachine {
            onSelectMachine(next.connectionID)
        } else {
            updateMachines(connections, selected: next)
            refresh(preferredProject: selectedProjectName)
        }
    }

    // MARK: - Actions

    @objc private func retryTapped() {
        modelsLoaded = false
        refresh(preferredProject: selectedProjectName)
    }

    /// The roles take one row of three menus each: they get their own sheet.
    @objc private func configureRoles() {
        guard let window, window.attachedSheet == nil else { return }
        let done = WorkspaceButton("Terminé", emphasized: true)
        done.keyEquivalent = "\r"
        done.target = self
        done.action = #selector(closeRoles)
        let content = NSStackView(views: [SettingsLayout.title("Rôles IA"), rolesSection, done])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 20
        content.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 20, right: 24)
        content.setCustomSpacing(16, after: rolesSection)
        WorkspaceTheme.fill(content, color: WorkspaceTheme.canvas)
        rolesSection.arrangedSubviews[0].widthAnchor.constraint(equalToConstant: 560).isActive = true
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = content
        sheet.setContentSize(content.fittingSize)
        window.beginSheet(sheet)
    }

    @objc private func closeRoles() {
        guard let sheet = rolesSection.window, let parent = sheet.sheetParent else { return }
        parent.endSheet(sheet)
        sheet.orderOut(nil)
    }

    @objc private func roleProviderChanged(_ sender: NSPopUpButton) {
        guard !isPopulating, SFRoleID.allCases.indices.contains(sender.tag) else { return }
        let role = SFRoleID.allCases[sender.tag]
        guard let controls = roleControls[role],
              let rawProvider = sender.selectedItem?.representedObject as? String,
              let newProvider = SFProviderID(rawValue: rawProvider) else { return }

        let oldEffort = (controls.effortPopup.selectedItem?.representedObject as? String) ?? "high"
        let nextEffort = newProvider.efforts.contains(oldEffort) ? oldEffort : "high"
        isPopulating = true
        populateModelPopup(controls.modelPopup, provider: newProvider, selectedModel: nil)
        populateEffortPopup(controls.effortPopup, provider: newProvider, selectedEffort: nextEffort)
        isPopulating = false

        persistRole(role)
    }

    @objc private func roleModelOrEffortChanged(_ sender: NSPopUpButton) {
        guard !isPopulating, SFRoleID.allCases.indices.contains(sender.tag) else { return }
        persistRole(SFRoleID.allCases[sender.tag])
    }

    private func persistRole(_ role: SFRoleID) {
        guard let controls = roleControls[role],
              let rawProvider = controls.providerPopup.selectedItem?.representedObject as? String,
              let provider = SFProviderID(rawValue: rawProvider) else { return }
        let rawModel = (controls.modelPopup.selectedItem?.representedObject as? String) ?? ""
        let effort = (controls.effortPopup.selectedItem?.representedObject as? String) ?? "high"
        let config = SFRoleConfig(
            provider: provider,
            effort: effort,
            model: rawModel.isEmpty ? nil : rawModel
        )
        save { store.saveRole(role, config: config, completion: $0) }
    }

    private func saveAllocation() {
        guard !isPopulating else { return }
        let next = SFAllocationConfig(
            tasks: tasksStepper.value,
            tasksPerProject: perProjectStepper.value,
            workers: workersStepper.value,
            unblockers: unblockersStepper.value,
            tasksRunning: snapshot.allocation.tasksRunning,
            unblockersRunning: snapshot.allocation.unblockersRunning
        )
        save { store.saveAllocation(next, completion: $0) }
    }

    /// Writes go out one after the other. The screen already shows the new value, so a success only
    /// rereads the settings, once the last write is done; a failure puts the real value back.
    private func save(_ write: (@escaping @MainActor (Result<Void, Error>) -> Void) -> Void) {
        edits += 1
        let edit = edits
        let machine = store.target
        write { [weak self] result in
            guard let self, self.store.target == machine else { return }
            if case .failure(let error) = result {
                self.refresh(preferredProject: self.selectedProjectName, preservingError: error.localizedDescription)
            } else if edit == self.edits {
                self.rereadSnapshot(after: edit)
            }
        }
    }

    private func rereadSnapshot(after edit: Int) {
        let machine = store.target
        let apply: (SFSettingsSnapshot) -> Void = { [weak self] latest in
            guard let self, edit == self.edits, self.store.target == machine else { return }
            self.snapshot = latest
            self.applySnapshot(latest, preferredProject: self.selectedProjectName)
        }
        guard machine.isRemote else { apply(store.loadSnapshot()); return }
        store.loadSnapshotAsync(for: machine) { result in
            if case .success(let latest) = result { apply(latest) }
        }
    }

    @objc private func ideasProjectChanged() {
        guard !isPopulating,
              let name = ideasProjectPopup.selectedItem?.representedObject as? String,
              let policy = snapshot.projects.first(where: { $0.project == name }) else { return }
        selectedProjectName = name
        isPopulating = true
        populateIdeasFields(policy)
        isPopulating = false
    }

    @objc private func ideasSwitched() { saveIdeas() }

    private func saveIdeas() {
        guard !isPopulating, let name = selectedProjectName,
              let existing = snapshot.projects.first(where: { $0.project == name }) else { return }
        let updated = SFProjectIdeasPolicy(
            project: name,
            repoPath: existing.repoPath,
            enabled: ideasEnabledSwitch.state == .on,
            maxIdeas: ideasMaxStepper.value,
            guidance: ideasGuidanceView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard updated != existing else { return }
        // Choosing another project before the reread must not bring the old values back.
        snapshot = SFSettingsSnapshot(
            sfAvailable: snapshot.sfAvailable, sfBinaryPath: snapshot.sfBinaryPath, sfHomePath: snapshot.sfHomePath,
            databasePresent: snapshot.databasePresent, roles: snapshot.roles, allocation: snapshot.allocation,
            projects: snapshot.projects.map { $0.project == name ? updated : $0 }
        )
        save { store.saveIdeasPolicy(updated, completion: $0) }
    }

    @objc private func runIdeasTapped() {
        guard let name = selectedProjectName else { return }
        let generation = loadGeneration
        runIdeasButton.isEnabled = false
        showIdeasStatus("Génération des idées pour \(name)…", isError: false)
        store.runIdeasNow(project: name) { [weak self] result in
            guard let self else { return }
            self.runIdeasButton.isEnabled = self.snapshot.sfAvailable && !self.snapshot.projects.isEmpty
            guard self.loadGeneration == generation else { self.showIdeasStatus("", isError: false); return }
            switch result {
            case .success(let summary): self.showIdeasStatus("\(name) : \(summary)", isError: false)
            case .failure(let error): self.showIdeasStatus(error.localizedDescription, isError: true)
            }
        }
    }

    private func showIdeasStatus(_ message: String, isError: Bool) {
        ideasStatusLabel.textColor = isError ? WorkspaceTheme.attention : WorkspaceTheme.muted
        ideasStatusLabel.stringValue = message
        ideasStatusLabel.isHidden = message.isEmpty
    }
}

extension SoftwareFactorySettingsView: NSTextViewDelegate {
    public func textDidEndEditing(_ notification: Notification) { saveIdeas() }
}

private extension String {
    func casefoldEquals(_ other: String) -> Bool {
        compare(other, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
