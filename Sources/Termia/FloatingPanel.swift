import AppKit

/// The main panel lies on the brown paper like a sheet: barely rounded, lifted by a
/// soft umber shadow, showing nothing but its content under the print's grain.
final class FloatingPanel: NSView {
    static let cornerRadius: CGFloat = 8

    /// Hosts terminals, settings, agents or the empty state.
    let body = NSView()
    /// Lies over the content, terminal included, and never takes clicks.
    let grain = GrainOverlay()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.shadowColor = SunArt.color(0x1a1105)
        layer?.shadowOpacity = 0.45
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        body.wantsLayer = true
        body.layer?.cornerRadius = Self.cornerRadius
        body.layer?.masksToBounds = true
        body.layer?.borderWidth = 1
        WorkspaceTheme.setBorder(body, color: WorkspaceTheme.panelEdge)
        WorkspaceTheme.fill(body, color: WorkspaceTheme.canvas)
        if #available(macOS 14, *) { body.clipsToBounds = true }
        grain.layer?.cornerRadius = Self.cornerRadius
        for view in [body, grain] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Pins content to the panel's edges; the rounded corners clip it.
    func embed(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            content.topAnchor.constraint(equalTo: body.topAnchor),
            content.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.cornerRadius,
                                   cornerHeight: Self.cornerRadius, transform: nil)
    }
}
