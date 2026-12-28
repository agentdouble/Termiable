import AppKit

/// The sidebar toggle and the machine whose projects are listed, placed right after the traffic lights.
/// Floats above the split view so the New button in the sidebar never shifts vertically when switching machines.
final class WorkspaceHeader: NSView {
    /// Height of the top bar shared by the sidebar header and the workspace tab strip.
    static let bandHeight = WorkspaceTheme.topBarHeight
    static let buttonHeight: CGFloat = 26
    /// From the last traffic light to the sidebar toggle.
    private static let lightsGap: CGFloat = 12
    private static let labelGap: CGFloat = 6

    let sidebarToggle = WorkspaceButton(symbol: "sidebar.left", help: "Masquer la barre latérale")
    let machineLabel = WorkspaceTheme.label("", size: 12, weight: .semibold)
    let machineIcon = NSImageView()
    private let machineBadge = NSStackView()
    private var labelMaxWidth: NSLayoutConstraint?
    private var badgeTrailing: NSLayoutConstraint?
    private var toggleTrailing: NSLayoutConstraint?
    private var isSidebarCollapsed = false

    /// The machine whose projects fill the sidebar; `nil` when the open page brings its own navigation.
    private(set) var machine: MachinePresentation?
    var showsMachine: Bool { !machineBadge.isHidden }

    override init(frame: NSRect) {
        super.init(frame: frame)
        machineLabel.usesSingleLineMode = true
        machineLabel.maximumNumberOfLines = 1
        machineLabel.lineBreakMode = .byTruncatingTail
        machineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        machineLabel.setContentHuggingPriority(.required, for: .horizontal)
        machineLabel.setAccessibilityIdentifier("header.machine")
        machineIcon.setContentHuggingPriority(.required, for: .horizontal)
        machineIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        machineIcon.setAccessibilityElement(false)
        machineBadge.orientation = .horizontal
        machineBadge.alignment = .centerY
        machineBadge.spacing = 5
        machineBadge.addArrangedSubview(machineIcon)
        machineBadge.addArrangedSubview(machineLabel)

        for child in [sidebarToggle, machineBadge] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }

        labelMaxWidth = machineBadge.widthAnchor.constraint(lessThanOrEqualToConstant: 140)
        labelMaxWidth?.isActive = true
        badgeTrailing = machineBadge.trailingAnchor.constraint(equalTo: trailingAnchor)
        toggleTrailing = sidebarToggle.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            sidebarToggle.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarToggle.topAnchor.constraint(equalTo: topAnchor),
            sidebarToggle.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarToggle.widthAnchor.constraint(equalToConstant: Self.buttonHeight),
            sidebarToggle.heightAnchor.constraint(equalToConstant: Self.buttonHeight),

            machineBadge.leadingAnchor.constraint(equalTo: sidebarToggle.trailingAnchor, constant: Self.labelGap),
            machineBadge.centerYAnchor.constraint(equalTo: sidebarToggle.centerYAnchor),
        ])
        refreshBadge()
    }

    required init?(coder: NSCoder) { nil }

    func update(sidebarCollapsed collapsed: Bool) {
        let label = collapsed ? "Afficher la barre latérale" : "Masquer la barre latérale"
        sidebarToggle.toolTip = label
        sidebarToggle.setAccessibilityLabel(label)
        isSidebarCollapsed = collapsed
        refreshBadge()
    }

    func update(machine: MachinePresentation?, detail: String? = nil) {
        self.machine = machine
        if let machine {
            machineLabel.stringValue = machine.name
            machineLabel.textColor = machine.color
            machineLabel.toolTip = detail
            machineLabel.setAccessibilityLabel(machine.accessibilityLabel)
            machineIcon.image = NSImage(systemSymbolName: machine.symbol, accessibilityDescription: nil)
            machineIcon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
            machineIcon.contentTintColor = machine.color
        }
        refreshBadge()
    }

    /// The badge titles the sidebar: without it, it would float over the page.
    private func refreshBadge() {
        let isShown = machine != nil && !isSidebarCollapsed
        machineBadge.isHidden = !isShown
        // Hidden views keep their constraints: the header must shrink to its button.
        badgeTrailing?.isActive = false
        toggleTrailing?.isActive = false
        (isShown ? badgeTrailing : toggleTrailing)?.isActive = true
    }

    func updateBadgeMaxWidth(_ width: CGFloat) {
        let clamped = max(60, min(160, width))
        if abs((labelMaxWidth?.constant ?? 0) - clamped) > 0.5 {
            labelMaxWidth?.constant = clamped
        }
    }

    /// Right after the visible traffic lights, on their axis. In full screen they live in an
    /// auto-hidden title bar whose coordinates fall outside the content: the toggle then sits
    /// vertically centered in the 36pt top bar on the sidebar gutter.
    static func placement(in container: NSView) -> (leading: CGFloat, centerFromTop: CGFloat) {
        let fallback = (leading: ((WorkspaceRail.width - buttonHeight) / 2).rounded(), centerFromTop: bandHeight / 2)
        guard let window = container.window, !window.styleMask.contains(.fullScreen) else { return fallback }
        let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
            .filter { !$0.isHiddenOrHasHiddenAncestor }
            .map { container.convert($0.bounds, from: $0) }
        guard let close = lights.first, let trailing = lights.map(\.maxX).max() else { return fallback }
        let fromTop = container.isFlipped ? close.midY : container.bounds.height - close.midY
        return (trailing + lightsGap, fromTop)
    }
}
