import AppKit

/// The main workspace panel fills the detail pane edge-to-edge, separated from the
/// sidebar by a crisp 1px hairline along the leading seam when the sidebar is open.
public final class FloatingPanel: NSView {
    /// Hosts terminals, settings, agents or the empty state.
    public let body = NSView()
    private let leadingEdge = CALayer()

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        body.wantsLayer = true
        body.layer?.masksToBounds = true
        WorkspaceTheme.fill(body, color: WorkspaceTheme.canvas)
        if #available(macOS 14, *) { body.clipsToBounds = true }
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.topAnchor.constraint(equalTo: topAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        leadingEdge.zPosition = 100
        layer?.addSublayer(leadingEdge)
        updateEdgeColors()
    }

    public required init?(coder: NSCoder) { nil }

    public override var wantsUpdateLayer: Bool { true }

    public func setSidebarCollapsed(_ collapsed: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leadingEdge.isHidden = collapsed
        CATransaction.commit()
    }

    /// Pins content to the panel's edges.
    public func embed(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            content.topAnchor.constraint(equalTo: body.topAnchor),
            content.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
    }

    public override func updateLayer() {
        updateEdgeColors()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leadingEdge.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
        CATransaction.commit()
    }

    private func updateEdgeColors() {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        appearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            leadingEdge.backgroundColor = WorkspaceTheme.border.cgColor
            CATransaction.commit()
        }
    }
}
