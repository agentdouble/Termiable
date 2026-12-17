import AppKit

/// Distinct accent palette for remote SSH machines in the dock rail and sidebar.
/// Tuned to contrast sharply against the local workspace's solar-orange accent in both Day and Night modes.
enum WorkspaceMachineAccent {
    private static let palette: [NSColor] = [
        WorkspaceTheme.color(0x2DD4BF, day: 0x0D9488), // Teal
        WorkspaceTheme.color(0x60A5FA, day: 0x2563EB), // Cobalt
        WorkspaceTheme.color(0xA78BFA, day: 0x7C3AED), // Violet
        WorkspaceTheme.color(0x4ADE80, day: 0x16A34A), // Emerald
        WorkspaceTheme.color(0xF472B6, day: 0xDB2777), // Rose
        WorkspaceTheme.color(0x38BDF8, day: 0x0284C7), // Sky
    ]

    static func color(for connectionID: UUID, in connections: [SSHConnection]) -> NSColor {
        let index = connections.firstIndex(where: { $0.id == connectionID }) ?? 0
        return palette[index % palette.count]
    }

    static func monogram(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return String([first, second]).uppercased()
        }
        let alnum = trimmed.filter { $0.isLetter || $0.isNumber }
        if alnum.count >= 2 {
            return String(alnum.prefix(2)).uppercased()
        }
        if let first = alnum.first {
            return String(first).uppercased()
        }
        return "SH"
    }
}

/// Fixed-width left navigation dock sitting to the left of the project sidebar.
/// Stays visible even when the sidebar is collapsed so local and remote workspaces remain one click away.
final class WorkspaceRail: NSViewController {
    static let width: CGFloat = 48

    var onProjects: (() -> Void)?
    var onSelectMachine: ((UUID?) -> Void)?
    var onNewSpaceForMachine: ((SSHConnection) -> Void)?
    var onAddProjectForMachine: ((SSHConnection) -> Void)?
    var onAttachProjectForMachine: ((SSHConnection) -> Void)?
    var onAgents: (() -> Void)?
    var onChat: (() -> Void)?
    var onKanban: (() -> Void)?
    var onSoftwareFactory: (() -> Void)?
    var onShowArchivedProjects: (() -> Void)?
    var onSettings: (() -> Void)?
    var onToggleAppearance: (() -> Void)?

    let projectsButton = RailButton(symbol: "terminal", help: "Ce Mac")
    let agentsButton = RailButton(symbol: "square.grid.2x2", help: "Agents")
    let chatButton = RailButton(symbol: "bubble.left.and.bubble.right", help: "Chat")
    let kanbanButton = RailButton(symbol: "rectangle.split.3x1", help: "Kanban")
    let factoryButton = RailButton(symbol: "cpu", help: "SoftwareFactory")
    let appearanceButton = RailButton(symbol: "moon", help: "Switch to Night Mode")
    let archivesButton = RailButton(symbol: "archivebox", help: "Archived Projects")
    let settingsButton = RailButton(symbol: "gearshape", help: "Settings")
    private(set) var machineButtons: [RailMachineButton] = []

    private let machinesStack = NSStackView()
    private let machineDivider = NSView()
    private let viewsStack = NSStackView()
    private let usageMonitor = AgentUsageMonitor()
    private let codexUsage = AgentUsageButton(agent: .codex)
    private let claudeUsage = AgentUsageButton(agent: .claude)
    private let agyUsage = AgentUsageButton(agent: .agy)
    var usageButtons: [AgentUsageButton] { [codexUsage, claudeUsage, agyUsage] }
    private let railScroll = NSScrollView()
    private let railContent = RailFlippedContentView()
    private let activeIndicator = RailIndicatorView()
    private var indicatorCenterY: NSLayoutConstraint?
    private var activeTab: WorkspaceTab?
    private var activeConnectionID: UUID?
    private var connections: [SSHConnection] = []
    private var appearanceObservation: NSKeyValueObservation?

    deinit {
        appearanceObservation?.invalidate()
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.sidebar)

        let topDivider = NSView()
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)
        WorkspaceTheme.fill(machineDivider, color: WorkspaceTheme.border)
        machineDivider.isHidden = true
        let utilityDivider = NSView()
        WorkspaceTheme.fill(utilityDivider, color: WorkspaceTheme.border)

        projectsButton.target = self
        projectsButton.action = #selector(openProjects)
        projectsButton.setAccessibilityIdentifier("rail.local")
        agentsButton.target = self
        agentsButton.action = #selector(openAgents)
        chatButton.target = self
        chatButton.action = #selector(openChat)
        chatButton.setAccessibilityIdentifier("rail.chat")
        kanbanButton.target = self
        kanbanButton.action = #selector(openKanban)
        factoryButton.target = self
        factoryButton.action = #selector(openSoftwareFactory)
        factoryButton.setAccessibilityIdentifier("sidebar.softwareFactory")
        appearanceButton.target = self
        appearanceButton.action = #selector(toggleAppearance)
        appearanceButton.setAccessibilityIdentifier("rail.appearance")
        archivesButton.target = self
        archivesButton.action = #selector(openArchivedProjects)
        settingsButton.target = self
        settingsButton.action = #selector(openSettings)

        usageMonitor.onUpdate = { [weak self] agent, state in
            switch agent {
            case .codex: self?.codexUsage.update(state)
            case .claude: self?.claudeUsage.update(state)
            case .agy: self?.agyUsage.update(state)
            }
        }
        codexUsage.onRefresh = { [weak self] in self?.usageMonitor.refresh(.codex) }
        claudeUsage.onRefresh = { [weak self] in self?.usageMonitor.refresh(.claude) }
        agyUsage.onRefresh = { [weak self] in self?.usageMonitor.refresh(.agy) }

        machinesStack.orientation = .vertical
        machinesStack.alignment = .centerX
        machinesStack.spacing = 6
        machinesStack.addArrangedSubview(projectsButton)

        viewsStack.orientation = .vertical
        viewsStack.alignment = .centerX
        viewsStack.spacing = 6
        for button in [agentsButton, chatButton, kanbanButton, factoryButton] {
            viewsStack.addArrangedSubview(button)
        }

        let topStack = NSStackView(views: [machinesStack, machineDivider, viewsStack])
        topStack.orientation = .vertical
        topStack.alignment = .centerX
        topStack.spacing = 8

        let usageStack = NSStackView(views: [codexUsage, claudeUsage, agyUsage])
        usageStack.orientation = .vertical
        usageStack.alignment = .centerX
        usageStack.spacing = 4

        let bottomStack = NSStackView(views: [appearanceButton, archivesButton, settingsButton])
        bottomStack.orientation = .vertical
        bottomStack.alignment = .centerX
        bottomStack.spacing = 6

        railScroll.drawsBackground = false
        railScroll.borderType = .noBorder
        railScroll.hasVerticalScroller = false
        railScroll.hasHorizontalScroller = false
        railScroll.autohidesScrollers = true
        railScroll.documentView = railContent
        railScroll.translatesAutoresizingMaskIntoConstraints = false
        railContent.translatesAutoresizingMaskIntoConstraints = false
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topDivider)
        view.addSubview(railScroll)

        for child in [topStack, usageStack, utilityDivider, bottomStack, activeIndicator] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            railContent.addSubview(child)
        }

        for button in [projectsButton, agentsButton, chatButton, kanbanButton, factoryButton, appearanceButton, archivesButton, settingsButton] {
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 34),
                button.heightAnchor.constraint(equalToConstant: 34),
            ])
        }

        let matchViewportHeight = railContent.heightAnchor.constraint(equalTo: railScroll.contentView.heightAnchor)
        matchViewportHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: view.topAnchor, constant: 35),
            topDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            railScroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            railScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            railScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            railScroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            railContent.leadingAnchor.constraint(equalTo: railScroll.contentView.leadingAnchor),
            railContent.trailingAnchor.constraint(equalTo: railScroll.contentView.trailingAnchor),
            railContent.topAnchor.constraint(equalTo: railScroll.contentView.topAnchor),
            railContent.widthAnchor.constraint(equalTo: railScroll.contentView.widthAnchor),
            railContent.heightAnchor.constraint(greaterThanOrEqualTo: railScroll.contentView.heightAnchor),
            matchViewportHeight,

            machineDivider.widthAnchor.constraint(equalToConstant: 24),
            machineDivider.heightAnchor.constraint(equalToConstant: 1),

            topStack.topAnchor.constraint(equalTo: railContent.topAnchor, constant: 10),
            topStack.centerXAnchor.constraint(equalTo: railContent.centerXAnchor),

            bottomStack.bottomAnchor.constraint(equalTo: railContent.bottomAnchor, constant: -10),
            bottomStack.centerXAnchor.constraint(equalTo: railContent.centerXAnchor),

            utilityDivider.bottomAnchor.constraint(equalTo: bottomStack.topAnchor, constant: -8),
            utilityDivider.centerXAnchor.constraint(equalTo: railContent.centerXAnchor),
            utilityDivider.widthAnchor.constraint(equalToConstant: 24),
            utilityDivider.heightAnchor.constraint(equalToConstant: 1),

            usageStack.bottomAnchor.constraint(equalTo: utilityDivider.topAnchor, constant: -8),
            usageStack.centerXAnchor.constraint(equalTo: railContent.centerXAnchor),
            usageStack.topAnchor.constraint(greaterThanOrEqualTo: topStack.bottomAnchor, constant: 12),

            activeIndicator.leadingAnchor.constraint(equalTo: railContent.leadingAnchor),
            activeIndicator.widthAnchor.constraint(equalToConstant: 2.5),
            activeIndicator.heightAnchor.constraint(equalToConstant: 16),
        ])

        rebuildMachineButtons()
        refreshActiveHighlight()
        appearanceObservation = NSApp?.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] app, _ in
            let isNight = InterfaceColorScheme(appearance: app.effectiveAppearance) == .night
            self?.updateAppearanceButton(isNight: isNight)
        }
        updateAppearanceButton(isNight: InterfaceColorScheme(appearance: NSApp?.effectiveAppearance) == .night)
    }

    func updateAppearanceButton(isNight: Bool) {
        appearanceButton.symbolName = isNight ? "sun.max" : "moon"
        let label = isNight ? "Switch to Day Mode" : "Switch to Night Mode"
        appearanceButton.toolTip = label
        appearanceButton.setAccessibilityLabel(label)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        usageMonitor.start()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        usageMonitor.stop()
    }

    func updateMachines(_ connections: [SSHConnection], activeConnectionID: UUID?) {
        let changed = self.connections != connections
        self.connections = connections
        self.activeConnectionID = activeConnectionID
        guard isViewLoaded else { return }
        if changed {
            rebuildMachineButtons()
        }
        refreshActiveHighlight()
    }

    func setActiveTab(_ tab: WorkspaceTab?) {
        activeTab = tab
        guard isViewLoaded else { return }
        refreshActiveHighlight()
    }

    func machineButton(for connectionID: UUID) -> RailMachineButton? {
        machineButtons.first { $0.connection.id == connectionID }
    }

    private func rebuildMachineButtons() {
        for button in machineButtons {
            machinesStack.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        machineButtons.removeAll(keepingCapacity: true)
        for connection in connections {
            let color = WorkspaceMachineAccent.color(for: connection.id, in: connections)
            let button = RailMachineButton(connection: connection, accentColor: color)
            button.target = self
            button.action = #selector(selectMachineButton(_:))
            button.onNewSpace = { [weak self] conn in self?.onNewSpaceForMachine?(conn) }
            button.onAddProject = { [weak self] conn in self?.onAddProjectForMachine?(conn) }
            button.onAttachProject = { [weak self] conn in self?.onAttachProjectForMachine?(conn) }
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 34),
                button.heightAnchor.constraint(equalToConstant: 34),
            ])
            machinesStack.addArrangedSubview(button)
            machineButtons.append(button)
        }
        machineDivider.isHidden = connections.isEmpty
        projectsButton.toolTip = connections.isEmpty ? "Projects" : "Ce Mac"
    }

    private func refreshActiveHighlight() {
        let selectedView: NSView
        let indicatorColor: NSColor

        if let activeTab {
            switch activeTab {
            case .agents: selectedView = agentsButton
            case .chat: selectedView = chatButton
            case .kanban: selectedView = kanbanButton
            case .factory: selectedView = factoryButton
            case .archivedProjects: selectedView = archivesButton
            case .settings: selectedView = settingsButton
            }
            indicatorColor = WorkspaceTheme.spark
        } else if let activeConnectionID, let machineButton = machineButton(for: activeConnectionID) {
            selectedView = machineButton
            indicatorColor = machineButton.accentColor
        } else {
            selectedView = projectsButton
            indicatorColor = WorkspaceTheme.spark
        }

        for button in [projectsButton, agentsButton, chatButton, kanbanButton, factoryButton, archivesButton, settingsButton] {
            button.isActive = (button === selectedView)
        }
        for button in machineButtons {
            button.isActive = (button === selectedView)
        }

        activeIndicator.indicatorColor = indicatorColor
        indicatorCenterY?.isActive = false
        let constraint = activeIndicator.centerYAnchor.constraint(equalTo: selectedView.centerYAnchor)
        constraint.isActive = true
        indicatorCenterY = constraint
    }

    @objc private func openProjects() {
        if let onSelectMachine {
            onSelectMachine(nil)
        } else {
            onProjects?()
        }
    }

    @objc private func selectMachineButton(_ sender: RailMachineButton) {
        onSelectMachine?(sender.connection.id)
    }

    @objc private func openAgents() { onAgents?() }
    @objc private func openChat() { onChat?() }
    @objc private func openKanban() { onKanban?() }
    @objc private func openSoftwareFactory() { onSoftwareFactory?() }
    @objc private func openArchivedProjects() { onShowArchivedProjects?() }
    @objc private func openSettings() { onSettings?() }
    @objc private func toggleAppearance() { onToggleAppearance?() }
}

private final class RailFlippedContentView: NSView {
    override var isFlipped: Bool { true }
}

private final class RailIndicatorView: NSView {
    var indicatorColor: NSColor = WorkspaceTheme.spark {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        indicatorColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 1.25, yRadius: 1.25).fill()
    }
}

final class RailMachineButton: NSButton {
    let connection: SSHConnection
    let accentColor: NSColor
    let monogram: String
    var onNewSpace: ((SSHConnection) -> Void)?
    var onAddProject: ((SSHConnection) -> Void)?
    var onAttachProject: ((SSHConnection) -> Void)?
    var isActive = false { didSet { needsDisplay = true } }
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(connection: SSHConnection, accentColor: NSColor) {
        self.connection = connection
        self.accentColor = accentColor
        self.monogram = WorkspaceMachineAccent.monogram(for: connection.name)
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = "\(connection.name) — \(connection.destination)"
        setAccessibilityLabel(connection.name)
        setAccessibilityIdentifier("rail.machine.\(connection.id.uuidString)")
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let space = menu.addItem(withTitle: "New Space", action: #selector(createSpace), keyEquivalent: "")
        space.target = self
        menu.addItem(.separator())
        let project = menu.addItem(withTitle: "New Project", action: #selector(createProject), keyEquivalent: "")
        project.target = self
        let folder = menu.addItem(withTitle: "Existing Folder…", action: #selector(attachFolder), keyEquivalent: "")
        folder.target = self
        menu.appearance = NSApp.effectiveAppearance
        return menu
    }

    @objc private func createSpace() { onNewSpace?(connection) }
    @objc private func createProject() { onAddProject?(connection) }
    @objc private func attachFolder() { onAttachProject?(connection) }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        let isNight = InterfaceColorScheme(appearance: effectiveAppearance) == .night
        if isActive {
            accentColor.setFill()
            path.fill()
            accentColor.setStroke()
            path.stroke()
        } else if hover || isHighlighted {
            accentColor.withAlphaComponent(isNight ? 0.24 : 0.18).setFill()
            path.fill()
            accentColor.withAlphaComponent(isNight ? 0.72 : 0.62).setStroke()
            path.stroke()
        } else {
            accentColor.withAlphaComponent(isNight ? 0.14 : 0.11).setFill()
            path.fill()
            accentColor.withAlphaComponent(isNight ? 0.36 : 0.32).setStroke()
            path.stroke()
        }

        let labelColor: NSColor
        if isActive {
            // In night mode our accents are bright pastels (e.g. #2DD4BF), so dark ink reads sharpest;
            // in day mode our accents are rich saturated tones (e.g. #0D9488), so white ink reads sharpest.
            labelColor = isNight ? NSColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 1) : .white
        } else {
            labelColor = accentColor
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.mono(11.5, weight: .bold),
            .foregroundColor: labelColor,
            .kern: 0.4,
        ]
        let text = monogram as NSString
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: ((bounds.width - size.width) / 2).rounded(),
                              y: ((bounds.height - size.height) / 2).rounded()),
                  withAttributes: attrs)
    }
}

final class RailButton: NSButton {
    var symbolName: String { didSet { needsDisplay = true } }
    var isActive = false { didSet { needsDisplay = true } }
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(symbol: String, help: String) {
        symbolName = symbol
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = help
        setAccessibilityLabel(help)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if isActive {
            WorkspaceTheme.canvas.setFill()
            path.fill()
            WorkspaceTheme.border.setStroke()
            path.stroke()
        } else if hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            path.fill()
        }

        let color: NSColor
        if isActive {
            color = WorkspaceTheme.accent
        } else if hover || isHighlighted {
            color = WorkspaceTheme.text
        } else {
            color = WorkspaceTheme.muted
        }

        if let image = WorkspaceTheme.symbol(symbolName, size: 15, weight: isActive ? .semibold : .medium, color: color) {
            image.draw(in: NSRect(x: ((bounds.width - image.size.width) / 2).rounded(),
                                  y: ((bounds.height - image.size.height) / 2).rounded(),
                                  width: image.size.width, height: image.size.height))
        }
    }
}
