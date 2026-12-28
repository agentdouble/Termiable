import AppKit

/// The sidebar toggle and active machine label, placed right after the traffic lights.
/// Floats above the split view so the New button in the sidebar never shifts vertically when switching machines.
final class WorkspaceHeader: NSView {
    /// Height of the top bar shared by the sidebar header and the workspace tab strip.
    static let bandHeight = WorkspaceTheme.topBarHeight
    static let buttonHeight: CGFloat = 26
    /// From the last traffic light to the sidebar toggle.
    private static let lightsGap: CGFloat = 12
    private static let labelGap: CGFloat = 6

    let sidebarToggle = WorkspaceButton(symbol: "sidebar.left", help: "Masquer la barre latérale")
    let machineLabel = NSTextField(labelWithString: "")
    private var labelMaxWidth: NSLayoutConstraint?

    private(set) var machineName = "Local"

    override init(frame: NSRect) {
        super.init(frame: frame)
        sidebarToggle.translatesAutoresizingMaskIntoConstraints = false
        machineLabel.translatesAutoresizingMaskIntoConstraints = false
        machineLabel.usesSingleLineMode = true
        machineLabel.maximumNumberOfLines = 1
        machineLabel.lineBreakMode = .byTruncatingTail
        machineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        machineLabel.setContentHuggingPriority(.required, for: .horizontal)
        machineLabel.setAccessibilityIdentifier("header.machine")

        addSubview(sidebarToggle)
        addSubview(machineLabel)

        let maxWidth = machineLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 140)
        labelMaxWidth = maxWidth
        NSLayoutConstraint.activate([
            sidebarToggle.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarToggle.topAnchor.constraint(equalTo: topAnchor),
            sidebarToggle.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarToggle.widthAnchor.constraint(equalToConstant: Self.buttonHeight),
            sidebarToggle.heightAnchor.constraint(equalToConstant: Self.buttonHeight),

            machineLabel.leadingAnchor.constraint(equalTo: sidebarToggle.trailingAnchor, constant: Self.labelGap),
            machineLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            machineLabel.centerYAnchor.constraint(equalTo: sidebarToggle.centerYAnchor),
            maxWidth,
        ])
        update(machine: nil, accentColor: WorkspaceTheme.spark)
    }

    required init?(coder: NSCoder) { nil }

    func update(sidebarCollapsed collapsed: Bool) {
        let label = collapsed ? "Afficher la barre latérale" : "Masquer la barre latérale"
        sidebarToggle.toolTip = label
        sidebarToggle.setAccessibilityLabel(label)
    }

    func update(machine connection: SSHConnection?, accentColor: NSColor) {
        let name = connection?.name ?? "Local"
        machineName = name
        machineLabel.attributedStringValue = NSAttributedString(string: name.uppercased(), attributes: [
            .font: WorkspaceTheme.mono(10.5, weight: .semibold),
            .foregroundColor: accentColor,
            .kern: 0.9,
        ])
        machineLabel.toolTip = connection.map { [$0.destination, $0.projectsRoot].joined(separator: " · ") } ?? "Local — Ce Mac"
        machineLabel.setAccessibilityLabel(name)
        machineLabel.invalidateIntrinsicContentSize()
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
