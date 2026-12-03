import AppKit

/// Fixed-width left navigation dock sitting to the left of the project sidebar.
/// Stays visible even when the sidebar is collapsed so core views remain one click away.
final class WorkspaceRail: NSViewController {
    static let width: CGFloat = 48

    var onProjects: (() -> Void)?
    var onAgents: (() -> Void)?
    var onKanban: (() -> Void)?
    var onSoftwareFactory: (() -> Void)?
    var onShowArchivedProjects: (() -> Void)?
    var onSettings: (() -> Void)?
    var onToggleAppearance: (() -> Void)?

    let projectsButton = RailButton(symbol: "terminal", help: "Projects")
    let agentsButton = RailButton(symbol: "square.grid.2x2", help: "Agents")
    let kanbanButton = RailButton(symbol: "rectangle.split.3x1", help: "Kanban")
    let factoryButton = RailButton(symbol: "cpu", help: "SoftwareFactory")
    let appearanceButton = RailButton(symbol: "moon", help: "Switch to Night Mode")
    let archivesButton = RailButton(symbol: "archivebox", help: "Archived Projects")
    let settingsButton = RailButton(symbol: "gearshape", help: "Settings")

    private let usageMonitor = AgentUsageMonitor()
    private let codexUsage = AgentUsageButton(agent: .codex)
    private let claudeUsage = AgentUsageButton(agent: .claude)
    private let agyUsage = AgentUsageButton(agent: .agy)
    private let activeIndicator = NSView()
    private var indicatorCenterY: NSLayoutConstraint?
    private var activeTab: WorkspaceTab?
    private var appearanceObservation: NSKeyValueObservation?

    deinit {
        appearanceObservation?.invalidate()
    }

    override func loadView() {
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.sidebar)

        let topDivider = NSView()
        WorkspaceTheme.fill(topDivider, color: WorkspaceTheme.border)
        let utilityDivider = NSView()
        WorkspaceTheme.fill(utilityDivider, color: WorkspaceTheme.border)

        WorkspaceTheme.fill(activeIndicator, color: WorkspaceTheme.spark)
        activeIndicator.layer?.cornerRadius = 1.25

        projectsButton.target = self
        projectsButton.action = #selector(openProjects)
        agentsButton.target = self
        agentsButton.action = #selector(openAgents)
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

        let topStack = NSStackView(views: [projectsButton, agentsButton, kanbanButton, factoryButton])
        topStack.orientation = .vertical
        topStack.alignment = .centerX
        topStack.spacing = 6

        let usageStack = NSStackView(views: [codexUsage, claudeUsage, agyUsage])
        usageStack.orientation = .vertical
        usageStack.alignment = .centerX
        usageStack.spacing = 4

        let bottomStack = NSStackView(views: [appearanceButton, archivesButton, settingsButton])
        bottomStack.orientation = .vertical
        bottomStack.alignment = .centerX
        bottomStack.spacing = 6

        for child in [topDivider, topStack, usageStack, utilityDivider, bottomStack, activeIndicator] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }

        for button in [projectsButton, agentsButton, kanbanButton, factoryButton, appearanceButton, archivesButton, settingsButton] {
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 34),
                button.heightAnchor.constraint(equalToConstant: 34),
            ])
        }

        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: view.topAnchor, constant: 35),
            topDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            topStack.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 10),
            topStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            bottomStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            bottomStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            utilityDivider.bottomAnchor.constraint(equalTo: bottomStack.topAnchor, constant: -8),
            utilityDivider.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            utilityDivider.widthAnchor.constraint(equalToConstant: 24),
            utilityDivider.heightAnchor.constraint(equalToConstant: 1),

            usageStack.bottomAnchor.constraint(equalTo: utilityDivider.topAnchor, constant: -8),
            usageStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            usageStack.topAnchor.constraint(greaterThanOrEqualTo: topStack.bottomAnchor, constant: 12),

            activeIndicator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            activeIndicator.widthAnchor.constraint(equalToConstant: 2.5),
            activeIndicator.heightAnchor.constraint(equalToConstant: 16),
        ])

        setActiveTab(activeTab)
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

    func setActiveTab(_ tab: WorkspaceTab?) {
        activeTab = tab
        guard isViewLoaded else { return }
        let selected: RailButton
        switch tab {
        case nil: selected = projectsButton
        case .agents: selected = agentsButton
        case .kanban: selected = kanbanButton
        case .factory: selected = factoryButton
        case .archivedProjects: selected = archivesButton
        case .settings: selected = settingsButton
        }
        for button in [projectsButton, agentsButton, kanbanButton, factoryButton, archivesButton, settingsButton] {
            button.isActive = (button === selected)
        }
        indicatorCenterY?.isActive = false
        let constraint = activeIndicator.centerYAnchor.constraint(equalTo: selected.centerYAnchor)
        constraint.isActive = true
        indicatorCenterY = constraint
    }

    @objc private func openProjects() { onProjects?() }
    @objc private func openAgents() { onAgents?() }
    @objc private func openKanban() { onKanban?() }
    @objc private func openSoftwareFactory() { onSoftwareFactory?() }
    @objc private func openArchivedProjects() { onShowArchivedProjects?() }
    @objc private func openSettings() { onSettings?() }
    @objc private func toggleAppearance() { onToggleAppearance?() }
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
