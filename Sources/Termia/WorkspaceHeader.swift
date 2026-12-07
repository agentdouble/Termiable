import AppKit

/// The sidebar toggle and active machine indicator, placed right after the traffic lights.
/// Floats above the split view so the New button in the sidebar never shifts vertically when switching machines.
final class WorkspaceHeader: NSView {
    /// Height of the top bar shared by the sidebar header and the workspace tab strip.
    static let bandHeight: CGFloat = 36
    static let buttonHeight: CGFloat = 26
    /// From the last traffic light to the sidebar toggle.
    private static let lightsGap: CGFloat = 12
    private static let badgeGap: CGFloat = 8

    let sidebarToggle = WorkspaceButton(symbol: "sidebar.left", help: "Hide Sidebar")
    let machineBadge = WorkspaceHeaderMachineBadge()
    private var badgeMaxWidth: NSLayoutConstraint?

    var machineName: String { machineBadge.machineName }

    override init(frame: NSRect) {
        super.init(frame: frame)
        sidebarToggle.translatesAutoresizingMaskIntoConstraints = false
        machineBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sidebarToggle)
        addSubview(machineBadge)
        let maxWidth = machineBadge.widthAnchor.constraint(lessThanOrEqualToConstant: 112)
        badgeMaxWidth = maxWidth
        NSLayoutConstraint.activate([
            sidebarToggle.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarToggle.topAnchor.constraint(equalTo: topAnchor),
            sidebarToggle.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarToggle.widthAnchor.constraint(equalToConstant: Self.buttonHeight),
            sidebarToggle.heightAnchor.constraint(equalToConstant: Self.buttonHeight),

            machineBadge.leadingAnchor.constraint(equalTo: sidebarToggle.trailingAnchor, constant: Self.badgeGap),
            machineBadge.trailingAnchor.constraint(equalTo: trailingAnchor),
            machineBadge.centerYAnchor.constraint(equalTo: sidebarToggle.centerYAnchor),
            machineBadge.heightAnchor.constraint(equalToConstant: 20),
            maxWidth,
        ])
        update(machine: nil, accentColor: WorkspaceTheme.spark)
    }

    required init?(coder: NSCoder) { nil }

    func update(sidebarCollapsed collapsed: Bool) {
        let label = collapsed ? "Show Sidebar" : "Hide Sidebar"
        sidebarToggle.toolTip = label
        sidebarToggle.setAccessibilityLabel(label)
    }

    func update(machine connection: SSHConnection?, accentColor: NSColor) {
        if let connection {
            machineBadge.configure(
                name: connection.name,
                accentColor: accentColor,
                tooltip: [connection.destination, connection.projectsRoot].joined(separator: " · ")
            )
        } else {
            machineBadge.configure(name: "Local", accentColor: accentColor, tooltip: "Local — Ce Mac")
        }
    }

    func updateBadgeMaxWidth(_ width: CGFloat) {
        let clamped = max(44, min(140, width))
        if abs((badgeMaxWidth?.constant ?? 0) - clamped) > 0.5 {
            badgeMaxWidth?.constant = clamped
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

/// Compact colored pill next to the sidebar collapse icon displaying the active machine ("Local", "radis", "codein"…).
final class WorkspaceHeaderMachineBadge: NSView {
    private(set) var machineName = "Local"
    private var accentColor: NSColor = WorkspaceTheme.spark
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(name: String, accentColor: NSColor, tooltip: String) {
        machineName = name
        self.accentColor = accentColor
        label.attributedStringValue = NSAttributedString(string: name.uppercased(), attributes: [
            .font: WorkspaceTheme.mono(9.5, weight: .bold),
            .foregroundColor: accentColor,
            .kern: 0.8,
        ])
        toolTip = tooltip
        setAccessibilityLabel(name)
        setAccessibilityIdentifier("header.machine")
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let isNight = InterfaceColorScheme(appearance: effectiveAppearance) == .night
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        accentColor.withAlphaComponent(isNight ? 0.14 : 0.10).setFill()
        path.fill()
        accentColor.withAlphaComponent(isNight ? 0.36 : 0.28).setStroke()
        path.stroke()

        let dotRect = NSRect(x: 6, y: ((bounds.height - 5) / 2).rounded(), width: 5, height: 5)
        accentColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
    }
}
