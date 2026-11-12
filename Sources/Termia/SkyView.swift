import AppKit

/// The window's backdrop: an azure film-photo sky with a sun haze in the top-right
/// corner, a cloud bank rising from the bottom right, and grain. Every view that
/// shows the sky lays it out over the whole window, so the sidebar and the panel
/// area meet without a seam. Composited gradients plus two shared fixed-size images.
final class SkyView: NSView {
    /// Shared film grain, 128 points square at 2× resolution.
    static let grain: CGImage? = CumulusArt.grainTile()
    /// The cloud bank is painted once per appearance at this size, then scaled.
    static let cloudSize = CGSize(width: 900, height: 130)
    private static var cloudCache: (night: Bool, image: CGImage)?

    private let sky = CAGradientLayer()
    private let haze = CAGradientLayer()
    private let clouds = CALayer()
    /// Grain is one 128-point tile repeated by replicators: copies share its texture,
    /// whereas a pattern color would be rasterized over the whole layer.
    private let grainRows = CAReplicatorLayer()
    private let grainRow = CAReplicatorLayer()
    private let grainTile = CALayer()
    static let grainTileSize: CGFloat = 128
    private var resizeObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        sky.startPoint = .zero
        sky.endPoint = CGPoint(x: 1, y: 1)
        sky.locations = [0, 0.55, 1]
        haze.type = .radial
        clouds.contentsGravity = .resize
        grainTile.contents = Self.grain
        grainTile.frame = CGRect(x: 0, y: 0, width: Self.grainTileSize, height: Self.grainTileSize)
        grainRow.instanceTransform = CATransform3DMakeTranslation(Self.grainTileSize, 0, 0)
        grainRows.instanceTransform = CATransform3DMakeTranslation(0, Self.grainTileSize, 0)
        grainRow.addSublayer(grainTile)
        grainRows.addSublayer(grainRow)
        for sublayer in [sky, haze, clouds, grainRows] { layer?.addSublayer(sublayer) }
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
    }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The sky follows the app's Day / Night choice even where a view forces its own appearance.
    static var isNight: Bool {
        (NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func palette(night: Bool) -> CumulusArt.Palette { night ? .night : .day }

    /// The cloud bank for the current appearance; about 2 MiB, shared by every sky.
    static func cloudImage(night: Bool) -> CGImage? {
        if let cache = cloudCache, cache.night == night { return cache.image }
        let scale: CGFloat = 2
        guard let context = CGContext(data: nil, width: Int(cloudSize.width * scale), height: Int(cloudSize.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        CumulusArt.drawCloudBank(context, size: cloudSize, palette: palette(night: night))
        guard let image = context.makeImage() else { return nil }
        cloudCache = (night, image)
        return image
    }

    /// Where the cloud bank sits within a window of the given size: anchored bottom right.
    static func cloudFrame(in window: CGRect) -> CGRect {
        let width = min(cloudSize.width, window.width * 0.75)
        let height = cloudSize.height * width / cloudSize.width
        return CGRect(x: window.maxX - width, y: window.minY, width: width, height: height)
    }

    override func updateLayer() {
        let night = Self.isNight
        let palette = Self.palette(night: night)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sky.colors = [palette.skyDeep, palette.skyMid, palette.skyPale].map { CumulusArt.color($0) }
        haze.colors = [CumulusArt.color(palette.haze, alpha: palette.hazeAlpha), CumulusArt.color(palette.haze, alpha: 0)]
        clouds.contents = Self.cloudImage(night: night)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let window = windowRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sky.frame = window
        haze.frame = window
        let reach = max(window.width, window.height) * 0.55
        haze.startPoint = CGPoint(x: 1, y: 1)
        haze.endPoint = CGPoint(x: 1 - reach / max(window.width, 1), y: 1 - reach / max(window.height, 1))
        clouds.frame = Self.cloudFrame(in: window)
        let tile = Self.grainTileSize
        grainRows.frame = bounds
        grainRow.frame = CGRect(x: 0, y: 0, width: bounds.width, height: tile)
        grainRow.instanceCount = max(1, Int((bounds.width / tile).rounded(.up)))
        grainRows.instanceCount = max(1, Int((bounds.height / tile).rounded(.up)))
        CATransaction.commit()
    }

    /// The window's content area in this view's coordinates.
    private var windowRect: CGRect {
        guard let content = window?.contentView else { return bounds }
        return convert(content.bounds, from: content)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        resizeObserver = nil
        guard let window else { return }
        // A sidebar that keeps its width still has to follow the window's sky.
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                                queue: .main) { [weak self] _ in
            self?.needsLayout = true
        }
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Sidebar and panel share one sky, so the divider is painted as sky while remaining draggable.
final class SkySplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }

    override func drawDivider(in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let night = SkyView.isNight
        let palette = SkyView.palette(night: night)
        context.saveGState()
        context.clip(to: rect)
        if isFlipped {
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        CumulusArt.drawSky(context, window: bounds, palette: palette)
        if let clouds = SkyView.cloudImage(night: night) {
            context.draw(clouds, in: SkyView.cloudFrame(in: bounds))
        }
        context.restoreGState()
    }
}

/// A small photo of the sky for empty panels.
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
        CumulusArt.drawScene(context, size: bounds.size, palette: SkyView.palette(night: SkyView.isNight),
                             grain: SkyView.grain)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
