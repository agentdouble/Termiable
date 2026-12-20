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

    private struct NumericStepperRow {
        let field: NSTextField
        let stepper: NSStepper
        let minValue: Int
        let maxValue: Int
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
    private var allocTasksControl: NumericStepperRow!
    private var allocPerProjectControl: NumericStepperRow!
    private var allocWorkersControl: NumericStepperRow!
    private var allocUnblockersControl: NumericStepperRow!
    private let allocationUsageLabel = SFLayout.singleLineLabel("", size: 11.5, color: WorkspaceTheme.muted)
    public let saveAllocationButton = WorkspaceButton("Enregistrer", emphasized: true)

    public let ideasProjectPopup: NSPopUpButton = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    public let ideasEnabledSwitch = NSSwitch()
    private var ideasMaxControl: NumericStepperRow!
    public let ideasGuidanceView = NSTextView()
    public let runIdeasButton = WorkspaceButton(symbol: "sparkles", help: "Générer des idées maintenant", title: "Générer")
    public let saveIdeasButton = WorkspaceButton("Enregistrer", emphasized: true)
    private let emptyProjectsLabel = SFLayout.singleLineLabel("Aucun projet enregistré dans SoftwareFactory.", size: 12, color: WorkspaceTheme.muted)
    private var ideasDetailRows: [NSView] = []
    private var ideasEmptyRow: NSView?

    public let refreshButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Actualiser depuis SoftwareFactory", title: "Actualiser")
    public let statusLabel = SFLayout.wrappingLabel("", size: 11.5, color: WorkspaceTheme.muted, maxLines: 2)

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
        spacing = 20
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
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

    public func refresh(preferredProject: String? = nil, announceSync: Bool = false, preservingError: String? = nil) {
        switch store.target {
        case .local:
            loadGeneration += 1
            let latest = store.loadSnapshot()
            snapshot = latest
            applySnapshot(latest, preferredProject: preferredProject)
            if let preservingError {
                showStatus(preservingError, isError: true)
            } else if announceSync {
                showStatus("Synchronisé avec SoftwareFactory.", isError: false)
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
                    } else if announceSync && latest.sfAvailable {
                        self.showStatus("Synchronisé avec \(connection.name).", isError: false)
                    } else if latest.sfAvailable && latest.databasePresent {
                        self.showStatus("Connecté · \(connection.name)", isError: false)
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
        // Header machine selector + status + refresh button
        machinePopup.controlSize = .small
        machinePopup.font = WorkspaceTheme.ui(12)
        machinePopup.target = self
        machinePopup.action = #selector(machineChanged)
        machinePopup.setAccessibilityLabel("Machine SoftwareFactory")
        machinePopup.setAccessibilityIdentifier("sf.settings.machine")
        machinePopup.setContentHuggingPriority(.required, for: .horizontal)
        machinePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 104).isActive = true
        machinePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true

        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)
        refreshButton.setAccessibilityIdentifier("sf.settings.refresh")

        let leftStack = NSStackView(views: [machinePopup, statusLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 10
        leftStack.detachesHiddenViews = true

        let headerBar = NSView()
        for child in [leftStack, refreshButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            headerBar.addSubview(child)
        }
        NSLayoutConstraint.activate([
            headerBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
            leftStack.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: SettingsLayout.inset),
            leftStack.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: refreshButton.leadingAnchor, constant: -10),
            refreshButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            refreshButton.topAnchor.constraint(equalTo: headerBar.topAnchor),
            refreshButton.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
        ])
        addArrangedSubview(headerBar)
        headerBar.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

        // 1. Rôles IA
        let roleRows = SFRoleID.allCases.map { makeRoleRow(for: $0) }
        let rolesSection = SettingsLayout.section("Rôles IA", rows: roleRows)
        addArrangedSubview(rolesSection)
        rolesSection.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

        // 2. Allocation d’agents
        allocTasksControl = makeNumericStepper(min: 1, max: 20, label: "Tâches en parallèle", id: "sf.alloc.tasks")
        allocPerProjectControl = makeNumericStepper(min: 0, max: 20, label: "Max par projet", id: "sf.alloc.perProject")
        allocWorkersControl = makeNumericStepper(min: 1, max: 12, label: "Workers par tâche", id: "sf.alloc.workers")
        allocUnblockersControl = makeNumericStepper(min: 1, max: 6, label: "Débloqueurs en parallèle", id: "sf.alloc.unblockers")

        saveAllocationButton.target = self
        saveAllocationButton.action = #selector(saveAllocationTapped)
        saveAllocationButton.setAccessibilityIdentifier("sf.alloc.save")

        let allocFooterBar = makeActionBar(left: allocationUsageLabel, right: [saveAllocationButton])
        let allocSection = SettingsLayout.section(
            "Allocation d’agents",
            rows: [
                SettingsLayout.row("Tâches en parallèle", makeStepperCluster(allocTasksControl)),
                SettingsLayout.row("Max par projet (0 = libre)", makeStepperCluster(allocPerProjectControl)),
                SettingsLayout.row("Workers par tâche", makeStepperCluster(allocWorkersControl)),
                SettingsLayout.row("Débloqueurs en parallèle", makeStepperCluster(allocUnblockersControl)),
                SettingsLayout.wide(allocFooterBar, verticalInset: 8),
            ]
        )
        addArrangedSubview(allocSection)
        allocSection.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

        // 3. Idées agent par projet
        ideasProjectPopup.controlSize = .small
        ideasProjectPopup.font = WorkspaceTheme.ui(12)
        ideasProjectPopup.target = self
        ideasProjectPopup.action = #selector(ideasProjectChanged)
        ideasProjectPopup.setAccessibilityLabel("Projet pour Idées agent")
        ideasProjectPopup.setAccessibilityIdentifier("sf.ideas.project")
        ideasProjectPopup.widthAnchor.constraint(equalToConstant: 210).isActive = true

        ideasEnabledSwitch.target = self
        ideasEnabledSwitch.action = #selector(ideasFieldChanged)
        ideasEnabledSwitch.setAccessibilityLabel("Idées automatiques")
        ideasEnabledSwitch.setAccessibilityIdentifier("sf.ideas.enabled")

        ideasMaxControl = makeNumericStepper(min: 1, max: 20, label: "Plafond d’idées", id: "sf.ideas.max")

        let guidanceFrame = makeGuidanceEditor()

        runIdeasButton.target = self
        runIdeasButton.action = #selector(runIdeasTapped)
        runIdeasButton.setAccessibilityIdentifier("sf.ideas.run")
        saveIdeasButton.target = self
        saveIdeasButton.action = #selector(saveIdeasTapped)
        saveIdeasButton.setAccessibilityIdentifier("sf.ideas.save")

        let projectRow = SettingsLayout.row("Projet", ideasProjectPopup)
        let enabledRow = SettingsLayout.row("Idées automatiques", ideasEnabledSwitch)
        let maxRow = SettingsLayout.row("Plafond d’idées", makeStepperCluster(ideasMaxControl))
        let guidanceRow = SettingsLayout.wide(guidanceFrame, verticalInset: 10)
        let actionsRow = SettingsLayout.wide(makeActionBar(left: runIdeasButton, right: [saveIdeasButton]), verticalInset: 8)
        let emptyRow = SettingsLayout.wide(emptyProjectsLabel, verticalInset: 12)

        ideasDetailRows = [projectRow, enabledRow, maxRow, guidanceRow, actionsRow]
        ideasEmptyRow = emptyRow

        let ideasSection = SettingsLayout.section(
            "Idées agent",
            rows: [projectRow, enabledRow, maxRow, guidanceRow, actionsRow, emptyRow]
        )
        addArrangedSubview(ideasSection)
        ideasSection.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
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

    private func makeNumericStepper(min: Int, max: Int, label: String, id: String) -> NumericStepperRow {
        let field = NSTextField()
        field.alignment = .right
        field.setAccessibilityIdentifier(id)
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = NSNumber(value: min)
        formatter.maximum = NSNumber(value: max)
        field.formatter = formatter

        let stepper = NSStepper()
        stepper.minValue = Double(min)
        stepper.maxValue = Double(max)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.controlSize = .small
        stepper.setAccessibilityLabel(label)
        stepper.target = self
        stepper.action = #selector(stepperChanged(_:))

        field.target = self
        field.action = #selector(numericFieldEdited(_:))

        return NumericStepperRow(field: field, stepper: stepper, minValue: min, maxValue: max)
    }

    private func makeStepperCluster(_ row: NumericStepperRow) -> NSView {
        let framedField = SettingsLayout.field(row.field, label: row.stepper.accessibilityLabel() ?? "")
        framedField.widthAnchor.constraint(equalToConstant: 58).isActive = true
        let stack = NSStackView(views: [framedField, row.stepper])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }

    private func makeGuidanceEditor() -> NSView {
        let heading = WorkspaceTheme.label("Direction / guidance", size: 12, color: WorkspaceTheme.muted)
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
        ideasGuidanceView.setAccessibilityLabel("Direction pour Idées agent")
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

    private func makeActionBar(left: NSView, right: [NSView]) -> NSView {
        let bar = NSView()
        let rightStack = NSStackView(views: right)
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        for child in [left, rightStack] {
            child.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(child)
        }
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),
            rightStack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            rightStack.topAnchor.constraint(equalTo: bar.topAnchor),
            rightStack.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        ])
        return bar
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
            showStatus("Base SoftwareFactory absente (\(snap.sfHomePath)).", isError: false)
        } else if statusLabel.textColor == WorkspaceTheme.attention {
            statusLabel.stringValue = ""
        }

        // Roles
        refreshAllRolePopups()

        // Allocation
        setNumericRow(allocTasksControl, value: snap.allocation.tasks)
        setNumericRow(allocPerProjectControl, value: snap.allocation.tasksPerProject)
        setNumericRow(allocWorkersControl, value: snap.allocation.workers)
        setNumericRow(allocUnblockersControl, value: snap.allocation.unblockers)
        allocationUsageLabel.stringValue =
            "Actifs · \(snap.allocation.tasksRunning)/\(snap.allocation.tasks) tâche(s) · \(snap.allocation.unblockersRunning)/\(snap.allocation.unblockers) débloqueur(s)"

        // Ideas projects
        ideasProjectPopup.removeAllItems()
        let hasProjects = !snap.projects.isEmpty
        for row in ideasDetailRows { row.isHidden = !hasProjects }
        ideasEmptyRow?.isHidden = hasProjects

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
        setNumericRow(ideasMaxControl, value: policy.maxIdeas)
        ideasGuidanceView.string = policy.guidance
    }

    private func setNumericRow(_ row: NumericStepperRow, value: Int) {
        let clamped = max(row.minValue, min(row.maxValue, value))
        row.field.integerValue = clamped
        row.stepper.integerValue = clamped
    }

    private func readNumericRow(_ row: NumericStepperRow) -> Int {
        let raw = row.field.integerValue
        let clamped = max(row.minValue, min(row.maxValue, raw))
        setNumericRow(row, value: clamped)
        return clamped
    }

    private func setControlsEnabled(_ enabled: Bool) {
        for controls in roleControls.values {
            controls.providerPopup.isEnabled = enabled
            controls.modelPopup.isEnabled = enabled
            controls.effortPopup.isEnabled = enabled
        }
        for row in [allocTasksControl, allocPerProjectControl, allocWorkersControl, allocUnblockersControl, ideasMaxControl] {
            row?.field.isEnabled = enabled
            row?.stepper.isEnabled = enabled
        }
        saveAllocationButton.isEnabled = enabled
        ideasProjectPopup.isEnabled = enabled && !snapshot.projects.isEmpty
        ideasEnabledSwitch.isEnabled = enabled && !snapshot.projects.isEmpty
        ideasGuidanceView.isEditable = enabled && !snapshot.projects.isEmpty
        saveIdeasButton.isEnabled = enabled && !snapshot.projects.isEmpty
        runIdeasButton.isEnabled = enabled && !snapshot.projects.isEmpty
    }

    private func showStatus(_ message: String, isError: Bool) {
        statusLabel.textColor = isError ? WorkspaceTheme.attention : WorkspaceTheme.accent
        statusLabel.stringValue = message
    }

    private func rebuildMachinePopup() {
        let shouldShow = !connections.isEmpty || store.target.isRemote
        machinePopup.isHidden = !shouldShow
        let wasPopulating = isPopulating
        isPopulating = true
        defer { isPopulating = wasPopulating }

        machinePopup.removeAllItems()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        machinePopup.addItem(withTitle: "Ce Mac")
        machinePopup.lastItem?.representedObject = nil
        machinePopup.lastItem?.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)

        for conn in connections {
            machinePopup.addItem(withTitle: conn.name)
            machinePopup.lastItem?.representedObject = conn.id
            machinePopup.lastItem?.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)?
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

    private func reloadAfterMutation(preferredProject: String?, successStatus: String) {
        switch store.target {
        case .local:
            self.snapshot = self.store.loadSnapshot()
            self.applySnapshot(self.snapshot, preferredProject: preferredProject)
            self.showStatus(successStatus, isError: false)
        case .remote:
            let generation = loadGeneration
            store.loadSnapshotAsync { [weak self] result in
                guard let self, self.loadGeneration == generation else { return }
                if case .success(let latest) = result {
                    self.snapshot = latest
                    self.applySnapshot(latest, preferredProject: preferredProject)
                }
                self.showStatus(successStatus, isError: false)
            }
        }
    }

    // MARK: - Actions

    @objc private func refreshTapped() {
        modelsLoaded = false
        refresh(preferredProject: selectedProjectName, announceSync: true)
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
        showStatus("Enregistrement · \(role.label)…", isError: false)
        let generation = loadGeneration
        store.saveRole(role, config: config) { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            switch result {
            case .success:
                let modelPart = config.model.map { " · \($0)" } ?? ""
                self.reloadAfterMutation(
                    preferredProject: self.selectedProjectName,
                    successStatus: "Enregistré · \(role.label) · \(provider.shortLabel) · \(effort)\(modelPart)"
                )
            case .failure(let error):
                self.refresh(preferredProject: self.selectedProjectName, preservingError: error.localizedDescription)
            }
        }
    }

    @objc private func stepperChanged(_ sender: NSStepper) {
        for row in [allocTasksControl, allocPerProjectControl, allocWorkersControl, allocUnblockersControl, ideasMaxControl] {
            if let row, row.stepper === sender {
                row.field.integerValue = sender.integerValue
                break
            }
        }
    }

    @objc private func numericFieldEdited(_ sender: NSTextField) {
        for row in [allocTasksControl, allocPerProjectControl, allocWorkersControl, allocUnblockersControl, ideasMaxControl] {
            if let row, row.field === sender {
                _ = readNumericRow(row)
                break
            }
        }
    }

    @objc private func saveAllocationTapped() {
        let next = SFAllocationConfig(
            tasks: readNumericRow(allocTasksControl),
            tasksPerProject: readNumericRow(allocPerProjectControl),
            workers: readNumericRow(allocWorkersControl),
            unblockers: readNumericRow(allocUnblockersControl),
            tasksRunning: snapshot.allocation.tasksRunning,
            unblockersRunning: snapshot.allocation.unblockersRunning
        )
        saveAllocationButton.isEnabled = false
        showStatus("Enregistrement de l’allocation…", isError: false)
        let generation = loadGeneration
        store.saveAllocation(next) { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.saveAllocationButton.isEnabled = self.snapshot.sfAvailable
            switch result {
            case .success:
                self.reloadAfterMutation(preferredProject: self.selectedProjectName, successStatus: "Allocation enregistrée.")
            case .failure(let error):
                self.showStatus(error.localizedDescription, isError: true)
            }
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

    @objc private func ideasFieldChanged() {
        // Explicit Save commits enabled + max + guidance atomically.
    }

    @objc private func saveIdeasTapped() {
        guard let name = selectedProjectName,
              let existing = snapshot.projects.first(where: { $0.project == name }) else { return }
        let updated = SFProjectIdeasPolicy(
            project: name,
            repoPath: existing.repoPath,
            enabled: ideasEnabledSwitch.state == .on,
            maxIdeas: readNumericRow(ideasMaxControl),
            guidance: ideasGuidanceView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        saveIdeasButton.isEnabled = false
        showStatus("Enregistrement Idées · \(name)…", isError: false)
        let generation = loadGeneration
        store.saveIdeasPolicy(updated) { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.saveIdeasButton.isEnabled = self.snapshot.sfAvailable
            switch result {
            case .success:
                self.reloadAfterMutation(preferredProject: name, successStatus: "Idées enregistrées · \(name).")
            case .failure(let error):
                self.showStatus(error.localizedDescription, isError: true)
            }
        }
    }

    @objc private func runIdeasTapped() {
        guard let name = selectedProjectName else { return }
        let generation = loadGeneration
        runIdeasButton.isEnabled = false
        showStatus("Génération d’idées lancée pour \(name)…", isError: false)
        store.runIdeasNow(project: name) { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.runIdeasButton.isEnabled = self.snapshot.sfAvailable && !self.snapshot.projects.isEmpty
            switch result {
            case .success(let summary):
                self.showStatus("\(name) · \(summary)", isError: false)
            case .failure(let error):
                self.showStatus(error.localizedDescription, isError: true)
            }
        }
    }
}

private extension String {
    func casefoldEquals(_ other: String) -> Bool {
        compare(other, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
