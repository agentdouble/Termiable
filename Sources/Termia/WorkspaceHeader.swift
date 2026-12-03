import AppKit

/// The sidebar toggle, placed right after the traffic lights. It floats above the split view,
/// keeping one steady position whether the sidebar is shown or collapsed, windowed or full screen.
final class WorkspaceHeader: NSView {
    /// Height of the top bar shared by the sidebar header and the workspace tab strip.
    static let bandHeight: CGFloat = 36
    static let buttonHeight: CGFloat = 26
    /// From the last traffic light to the sidebar toggle.
    private static let lightsGap: CGFloat = 12

    let sidebarToggle = WorkspaceButton(symbol: "sidebar.left", help: "Hide Sidebar")

    override init(frame: NSRect) {
        super.init(frame: frame)
        sidebarToggle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sidebarToggle)
        NSLayoutConstraint.activate([
            sidebarToggle.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarToggle.trailingAnchor.constraint(equalTo: trailingAnchor),
            sidebarToggle.topAnchor.constraint(equalTo: topAnchor),
            sidebarToggle.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarToggle.widthAnchor.constraint(equalToConstant: Self.buttonHeight),
            sidebarToggle.heightAnchor.constraint(equalToConstant: Self.buttonHeight),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(sidebarCollapsed collapsed: Bool) {
        let label = collapsed ? "Show Sidebar" : "Hide Sidebar"
        sidebarToggle.toolTip = label
        sidebarToggle.setAccessibilityLabel(label)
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
