import AppKit

/// The window's own controls, side by side right after the traffic lights: the sidebar
/// toggle, then New. The header floats above the split view, so it keeps one place whether
/// the sidebar is shown or collapsed, windowed or in full screen.
final class WorkspaceHeader: NSView {
    /// The title band left free above the sidebar list and the panel, also in full screen
    /// where the system title bar and its safe area disappear.
    static let bandHeight: CGFloat = 28
    static let buttonHeight: CGFloat = 26
    /// From the last traffic light to the sidebar toggle.
    private static let lightsGap: CGFloat = 12
    private static let buttonGap: CGFloat = 6

    let sidebarToggle = WorkspaceButton(symbol: "sidebar.left", help: "Hide Sidebar")
    /// Same glyph-only look as the toggle: the pair reads as one group of window controls.
    let new = WorkspaceButton(symbol: "square.and.pencil", help: "New")

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Light text on the sky, like the sidebar, by Day and by Night.
        appearance = NSAppearance(named: .darkAqua)
        for button in [sidebarToggle, new] {
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
        }
        NSLayoutConstraint.activate([
            sidebarToggle.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarToggle.topAnchor.constraint(equalTo: topAnchor),
            sidebarToggle.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarToggle.widthAnchor.constraint(equalToConstant: Self.buttonHeight),
            sidebarToggle.heightAnchor.constraint(equalToConstant: Self.buttonHeight),
            new.leadingAnchor.constraint(equalTo: sidebarToggle.trailingAnchor, constant: Self.buttonGap),
            new.centerYAnchor.constraint(equalTo: sidebarToggle.centerYAnchor),
            new.widthAnchor.constraint(equalToConstant: Self.buttonHeight),
            new.heightAnchor.constraint(equalToConstant: Self.buttonHeight),
            new.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(sidebarCollapsed collapsed: Bool) {
        let label = collapsed ? "Show Sidebar" : "Hide Sidebar"
        sidebarToggle.toolTip = label
        sidebarToggle.setAccessibilityLabel(label)
    }

    /// Right after the visible traffic lights, on their axis. In full screen they live in an
    /// auto-hidden title bar whose coordinates fall outside the content: the header then sits
    /// in the band, its toggle glyph on the sidebar gutter like Settings below.
    static func placement(in container: NSView) -> (leading: CGFloat, centerFromTop: CGFloat) {
        let fallback = (leading: SidebarLayout.gutter - SidebarLayout.symbolInset, centerFromTop: bandHeight / 2)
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
