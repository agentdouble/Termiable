import AppKit

/// The window's backdrop: a halftone sky screened in dots and crosses, a bank of
/// cloud rising from the bottom-right corner and a thinner one hanging from the
/// top right. Every view that shows the sky lays it out on one grid anchored to
/// the window's bottom-left corner, so the sidebar and the panel area meet without
/// a seam. Three shared fixed-size images, magnified pixel for pixel.
public final class SkyView: NSView {
    /// The open sky repeats as one tile of this many points.
    public static let tileSize = CGFloat(skyCells * HalftoneArt.pitch)
    private static let skyCells = 64
    public static let bankCells = (columns: 240, rows: 60)
    public static let wispCells = (columns: 160, rows: 30)

    public struct Art {
        public let night: Bool
        public let sky: CGImage
        public let bank: CGImage
        public let wisp: CGImage
    }

    private static var cache: Art?

    /// Sky copies share one tile through replicators; a pattern color would be
    /// rasterized over the whole layer.
    private let skyRows = CAReplicatorLayer()
    private let skyRow = CAReplicatorLayer()
    private let skyTile = CALayer()
    private let bank = CALayer()
    private let wisp = CALayer()
    private var resizeObserver: NSObjectProtocol?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        skyTile.frame = CGRect(x: 0, y: 0, width: Self.tileSize, height: Self.tileSize)
        skyRow.instanceTransform = CATransform3DMakeTranslation(Self.tileSize, 0, 0)
        skyRows.instanceTransform = CATransform3DMakeTranslation(0, Self.tileSize, 0)
        skyRow.addSublayer(skyTile)
        skyRows.addSublayer(skyRow)
        for print in [skyTile, bank, wisp] {
            // One image pixel per point: Retina doubles it without blurring the dots.
            print.magnificationFilter = .nearest
            print.minificationFilter = .nearest
            print.contentsGravity = .resize
        }
        for sublayer in [skyRows, bank, wisp] {
            sublayer.isHidden = true
            layer?.addSublayer(sublayer)
        }
        setAccessibilityElement(false)
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
    }

    public override var wantsUpdateLayer: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The sky follows the app's Day / Night choice even where a view forces its own appearance.
    public static var isNight: Bool {
        (NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    public static func palette(night: Bool) -> HalftoneArt.Palette { night ? .night : .day }

    /// The prints for the current appearance, about 1.3 MiB in all and shared by every sky.
    public static func art(night: Bool) -> Art? {
        if let cache, cache.night == night { return cache }
        let palette = palette(night: night)
        let (columns, rows) = bankCells
        let (wispColumns, wispRows) = wispCells
        guard let sky = HalftoneArt.skyTile(cells: skyCells, palette: palette),
              let bank = HalftoneArt.image(columns: columns, rows: rows, palette: palette, seed: 0xc10d_ba4c,
                                           field: HalftoneArt.cloudBank(columns: columns, rows: rows,
                                                                        palette: palette, seed: 0xc10d_ba4c)),
              let wisp = HalftoneArt.image(columns: wispColumns, rows: wispRows, palette: palette, seed: 0x3157_a1e,
                                           field: HalftoneArt.cloudWisp(columns: wispColumns, rows: wispRows,
                                                                        palette: palette, seed: 0x3157_a1e))
        else { return nil }
        let art = Art(night: night, sky: sky, bank: bank, wisp: wisp)
        cache = art
        return art
    }

    // MARK: - Grid

    /// Rounds `value` up to the next cell boundary measured from `origin`.
    private static func snapUp(_ value: CGFloat, from origin: CGFloat) -> CGFloat {
        let pitch = CGFloat(HalftoneArt.pitch)
        return origin + ((value - origin) / pitch).rounded(.up) * pitch
    }

    /// Where the first sky tile starts so that it covers `bounds` and lines up with the window's grid.
    public static func tileOrigin(covering bounds: CGRect, window: CGRect) -> CGPoint {
        CGPoint(x: window.minX + ((bounds.minX - window.minX) / tileSize).rounded(.down) * tileSize,
                y: window.minY + ((bounds.minY - window.minY) / tileSize).rounded(.down) * tileSize)
    }

    /// The cloud bank sits on the bottom edge, flush with the right edge or just past it.
    public static func bankFrame(in window: CGRect) -> CGRect {
        let size = CGSize(width: bankCells.columns * HalftoneArt.pitch, height: bankCells.rows * HalftoneArt.pitch)
        return CGRect(x: snapUp(window.maxX - size.width, from: window.minX), y: window.minY,
                      width: size.width, height: size.height)
    }

    /// The wisp hangs from the top-right corner.
    public static func wispFrame(in window: CGRect) -> CGRect {
        let size = CGSize(width: wispCells.columns * HalftoneArt.pitch, height: wispCells.rows * HalftoneArt.pitch)
        return CGRect(x: snapUp(window.maxX - size.width, from: window.minX),
                      y: snapUp(window.maxY - size.height, from: window.minY),
                      width: size.width, height: size.height)
    }

    // MARK: - Layers

    public override func updateLayer() {
        let night = Self.isNight
        let art = Self.art(night: night)
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        appearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = WorkspaceTheme.sidebar.cgColor
            skyTile.contents = art?.sky
            bank.contents = art?.bank
            wisp.contents = art?.wisp
            CATransaction.commit()
        }
    }

    public override func layout() {
        super.layout()
        let window = windowRect
        let tile = Self.tileSize
        let origin = Self.tileOrigin(covering: bounds, window: window)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        skyRows.frame = CGRect(x: origin.x, y: origin.y, width: bounds.maxX - origin.x, height: bounds.maxY - origin.y)
        skyRow.frame = CGRect(x: 0, y: 0, width: skyRows.frame.width, height: tile)
        skyRow.instanceCount = max(1, Int((skyRows.frame.width / tile).rounded(.up)))
        skyRows.instanceCount = max(1, Int((skyRows.frame.height / tile).rounded(.up)))
        bank.frame = Self.bankFrame(in: window)
        wisp.frame = Self.wispFrame(in: window)
        CATransaction.commit()
    }

    /// The window's content area in this view's coordinates.
    private var windowRect: CGRect {
        guard let content = window?.contentView else { return bounds }
        return convert(content.bounds, from: content)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        resizeObserver = nil
        guard let window else { return }
        // A sidebar that keeps its width still has to follow the window's corners.
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                                queue: .main) { [weak self] _ in
            self?.needsLayout = true
        }
        needsLayout = true
        needsDisplay = true
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Rail, sidebar and workspace share crisp 1px architectural hairlines while keeping
/// the top 36pt title band unbroken behind the window traffic lights.
public final class SkySplitView: NSSplitView {
    public var leadingRailWidth: CGFloat = 48
    public var topBandHeight: CGFloat = 36

    public override var dividerColor: NSColor { .clear }

    public override func drawDivider(in rect: NSRect) {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        appearance.performAsCurrentDrawingAppearance {
            // Divider immediately after the 48pt rail starts below the 36pt top bar
            // so no vertical line slices through the macOS traffic lights.
            if rect.minX <= leadingRailWidth + 4 {
                let topBandHeight = self.topBandHeight
                let topBand = isFlipped
                    ? NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: min(topBandHeight, rect.height))
                    : NSRect(x: rect.minX, y: max(rect.minY, rect.maxY - topBandHeight),
                             width: rect.width, height: min(topBandHeight, rect.height))
                let belowBand = isFlipped
                    ? NSRect(x: rect.minX, y: topBand.maxY, width: rect.width, height: max(0, rect.maxY - topBand.maxY))
                    : NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, topBand.minY - rect.minY))
                WorkspaceTheme.sidebar.setFill()
                topBand.fill()
                WorkspaceTheme.border.setFill()
                belowBand.fill()
            } else {
                WorkspaceTheme.border.setFill()
                rect.fill()
            }
        }
    }
}

/// A small halftone print of the sky (retained for artwork compatibility).
public final class HalftoneVignette: NSView {
    private static let cells = (columns: 59, rows: 34)

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        setAccessibilityElement(false)
    }

    public required init?(coder: NSCoder) { nil }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: Self.cells.columns * HalftoneArt.pitch, height: Self.cells.rows * HalftoneArt.pitch)
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let palette = SkyView.palette(night: SkyView.isNight)
        let (columns, rows) = Self.cells
        HalftoneArt.draw(context, columns: columns, rows: rows, cellSize: CGFloat(HalftoneArt.pitch), palette: palette,
                         seed: 0x5ce9e, field: HalftoneArt.scene(columns: columns, rows: rows, palette: palette,
                                                                  seed: 0x5ce9e))
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
