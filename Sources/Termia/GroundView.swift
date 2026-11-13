import AppKit

/// Grain tiles for each surface, computed once per mode and shared by every view (256 KiB each).
enum Grain {
    enum Surface { case ground, panel }

    private static var cache: [String: CGImage] = [:]

    static func base(_ surface: Surface, night: Bool) -> UInt32 {
        switch surface {
        case .ground: return night ? 0x33250f : SunArt.brown
        case .panel: return night ? SunArt.brown : 0xece3d3
        }
    }

    /// The paper around the panel shows the print's full grain; the panel keeps a quieter
    /// one, so text stays crisp while the terminal still looks printed.
    static func tile(_ surface: Surface, night: Bool) -> CGImage? {
        let base = base(surface, night: night)
        let key = "\(surface)-\(base)"
        if let image = cache[key] { return image }
        let image = surface == .ground
            ? SunArt.grainTile(over: base, amount: 0.027)
            : SunArt.grainTile(over: base, amount: 0.012, mottle: 0.9, maxAlpha: 0.07)
        cache[key] = image
        return image
    }

    /// Follows the app's Day / Night choice even where a view forces its own appearance.
    static var isNight: Bool {
        (NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

/// One grain tile repeated over a frame by replicators: a pattern color would be
/// rasterized over the whole layer.
final class GrainPrint {
    static let tileSize = CGFloat(SunArt.grainSize)
    let layer = CAReplicatorLayer()
    private let row = CAReplicatorLayer()
    private let tile = CALayer()

    init() {
        let size = Self.tileSize
        tile.frame = CGRect(x: 0, y: 0, width: size, height: size)
        // One image pixel per point, softened on Retina like film grain.
        tile.magnificationFilter = .linear
        tile.contentsGravity = .resize
        row.instanceTransform = CATransform3DMakeTranslation(size, 0, 0)
        layer.instanceTransform = CATransform3DMakeTranslation(0, size, 0)
        layer.masksToBounds = true
        row.addSublayer(tile)
        layer.addSublayer(row)
    }

    var image: CGImage? {
        get { tile.contents.map { $0 as! CGImage } }
        set {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tile.contents = newValue
            CATransaction.commit()
        }
    }

    var tileLayer: CALayer { tile }

    func layout(_ frame: CGRect) {
        let size = Self.tileSize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = frame
        row.frame = CGRect(x: 0, y: 0, width: frame.width, height: size)
        row.instanceCount = max(1, Int((frame.width / size).rounded(.up)))
        layer.instanceCount = max(1, Int((frame.height / size).rounded(.up)))
        CATransaction.commit()
    }
}

/// The window's backdrop: warm brown paper under the print's grain.
final class GroundView: NSView {
    let grain = GrainPrint()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        layer?.addSublayer(grain.layer)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        let night = Grain.isNight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = SunArt.color(Grain.base(.ground, night: night))
        CATransaction.commit()
        grain.image = Grain.tile(.ground, night: night)
    }

    override func layout() {
        super.layout()
        grain.layout(bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Sidebar and panel share one paper, so the divider is painted with it while remaining draggable.
final class GroundSplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }

    override func drawDivider(in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let night = Grain.isNight
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(SunArt.color(Grain.base(.ground, night: night)))
        context.fill(rect)
        if let tile = Grain.tile(.ground, night: night) {
            let size = GrainPrint.tileSize
            context.draw(tile, in: CGRect(x: bounds.minX, y: bounds.minY, width: size, height: size), byTiling: true)
        }
        context.restoreGState()
    }
}

/// The panel's grain, laid over its content like the texture of the paper it is printed on.
/// It never takes clicks and costs nothing when the content redraws.
final class GrainOverlay: NSView {
    private let grain = GrainPrint()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        layer?.addSublayer(grain.layer)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        grain.image = Grain.tile(.panel, night: Grain.isNight)
    }

    override func layout() {
        super.layout()
        grain.layout(bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The sun of the print for empty panels: cream on the brown by night, brown on the cream by day.
final class SunView: NSView {
    static let diameter: CGFloat = 128

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.diameter, height: Self.diameter) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let radius = min(bounds.width, bounds.height) / 2
        SunArt.drawSun(context, center: CGPoint(x: bounds.midX, y: bounds.midY), radius: radius,
                       sun: WorkspaceTheme.sun.cgColor, face: WorkspaceTheme.canvas.cgColor)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A small sun turning slowly while an agent works. Core Animation turns it: no timer, no redraw.
final class SunSpinner: NSView {
    private let shape = CAShapeLayer()
    private static let turn = "turn"

    var color: NSColor = WorkspaceTheme.spark { didSet { needsDisplay = true } }
    private(set) var isAnimating = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(shape)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { shape.fillColor = color.cgColor }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        // Fewer, deeper rays than the print so they still read at this size.
        shape.path = SunArt.sunPath(center: CGPoint(x: bounds.midX, y: bounds.midY),
                                    radius: min(bounds.width, bounds.height) / 2, rays: 10, valley: 0.52)
        CATransaction.commit()
    }

    func startAnimation() {
        isAnimating = true
        guard shape.animation(forKey: Self.turn) == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * CGFloat.pi
        turn.duration = 6
        turn.repeatCount = .infinity
        shape.add(turn, forKey: Self.turn)
    }

    func stopAnimation() {
        isAnimating = false
        shape.removeAnimation(forKey: Self.turn)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
