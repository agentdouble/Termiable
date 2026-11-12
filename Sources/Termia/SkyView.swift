import AppKit

/// The window's backdrop: a grainy sky over a strip of meadow, optionally with the
/// shadow of the floating panel on the grass. Composited layers only, no bitmap
/// the size of the window; it also lets the window be dragged by its background.
final class SkyView: NSView {
    static let meadowHeight: CGFloat = 40
    /// Shared film grain, 128 points square at 2× resolution.
    static let grain: CGImage? = CumulusArt.grainTile()

    /// Horizontal range, in this view's coordinates, that casts a shadow on the meadow.
    var shadowSpan: ClosedRange<CGFloat>? {
        didSet { if shadowSpan != oldValue { needsLayout = true } }
    }

    private let sky = CAGradientLayer()
    private let meadow = CAGradientLayer()
    private let groundShadow = CALayer()
    private let grain = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for gradient in [sky, meadow] {
            gradient.startPoint = CGPoint(x: 0.5, y: 1)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
        }
        groundShadow.shadowOffset = .zero
        groundShadow.shadowRadius = 9
        if let tile = Self.grain {
            let image = NSImage(cgImage: tile, size: NSSize(width: tile.width / 2, height: tile.height / 2))
            grain.backgroundColor = NSColor(patternImage: image).cgColor
        }
        for sublayer in [sky, meadow, groundShadow, grain] { layer?.addSublayer(sublayer) }
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        let night = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sky.colors = [WorkspaceTheme.skyTop.cgColor, WorkspaceTheme.skyHorizon.cgColor]
            meadow.colors = [WorkspaceTheme.meadowTop.cgColor, WorkspaceTheme.meadowBottom.cgColor]
            groundShadow.shadowColor = WorkspaceTheme.groundShadow.cgColor
            groundShadow.shadowOpacity = night ? 0.75 : 0.6
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let meadowHeight = min(Self.meadowHeight, bounds.height)
        sky.frame = CGRect(x: 0, y: meadowHeight, width: bounds.width, height: bounds.height - meadowHeight)
        meadow.frame = CGRect(x: 0, y: 0, width: bounds.width, height: meadowHeight)
        grain.frame = bounds
        if let span = shadowSpan, span.upperBound - span.lowerBound > 1 {
            groundShadow.isHidden = false
            groundShadow.frame = bounds
            groundShadow.shadowPath = CGPath(ellipseIn: CGRect(x: span.lowerBound, y: meadowHeight * 0.08,
                                                         width: span.upperBound - span.lowerBound,
                                                         height: meadowHeight * 0.32), transform: nil)
        } else {
            groundShadow.isHidden = true
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Sidebar and panel share one sky, so the divider is painted as sky and meadow while remaining draggable.
final class SkySplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }

    override func drawDivider(in rect: NSRect) {
        let meadow = min(SkyView.meadowHeight, bounds.height)
        let horizon = isFlipped ? bounds.height - meadow : meadow
        let skyRect = NSRect(x: rect.minX, y: isFlipped ? 0 : horizon, width: rect.width, height: bounds.height - meadow)
        let meadowRect = NSRect(x: rect.minX, y: isFlipped ? horizon : 0, width: rect.width, height: meadow)
        // Gradients run from the top color to the bottom one in either coordinate system.
        let downward: CGFloat = isFlipped ? 90 : -90
        NSGradient(starting: WorkspaceTheme.skyTop, ending: WorkspaceTheme.skyHorizon)?.draw(in: skyRect, angle: downward)
        NSGradient(starting: WorkspaceTheme.meadowTop, ending: WorkspaceTheme.meadowBottom)?.draw(in: meadowRect, angle: downward)
    }
}

/// A small window onto the scene for empty panels: the cloud over the meadow by day,
/// a meteor over distant mountains at night.
final class CumulusVignette: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 236, height: 136) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let night = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        CumulusArt.draw(.init(palette: night ? .night : .day, showsMeteor: night, showsMountains: night),
                        in: context, size: bounds.size, grain: SkyView.grain)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
