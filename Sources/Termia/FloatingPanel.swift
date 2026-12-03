import AppKit

/// The main workspace panel fills the detail pane edge-to-edge, separated from the
/// sky sidebar (or collapsed title band) by a crisp hairline along the inner seam.
final class FloatingPanel: NSView {
    /// Hosts terminals, settings, agents or the empty state.
    let body = NSView()
    private let leadingEdge = CALayer()
    private let topEdge = CALayer()
    private var showsLeadingEdge = true
    private var showsTopEdge = false

    override init(frame: NSRect) {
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

        for edge in [leadingEdge, topEdge] {
            edge.zPosition = 100
            layer?.addSublayer(edge)
        }
        topEdge.isHidden = true
        updateEdgeColors()
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    func setSidebarCollapsed(_ collapsed: Bool) {
        showsLeadingEdge = !collapsed
        showsTopEdge = collapsed
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leadingEdge.isHidden = !showsLeadingEdge
        topEdge.isHidden = !showsTopEdge
        CATransaction.commit()
    }

    /// Pins content to the panel's edges.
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

    override func updateLayer() {
        updateEdgeColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leadingEdge.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
        topEdge.frame = CGRect(x: 0, y: max(0, bounds.height - 1), width: bounds.width, height: 1)
        CATransaction.commit()
    }

    private func updateEdgeColors() {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        appearance.performAsCurrentDrawingAppearance {
            let color = WorkspaceTheme.border.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            leadingEdge.backgroundColor = color
            topEdge.backgroundColor = color
            CATransaction.commit()
        }
    }
}
