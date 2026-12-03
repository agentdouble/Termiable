import AppKit

/// The window's backdrop: a halftone sky screened in dots and crosses, a bank of
/// cloud rising from the bottom-right corner and a thinner one hanging from the
/// top right. Every view that shows the sky lays it out on one grid anchored to
/// the window's bottom-left corner, so the sidebar and the panel area meet without
/// a seam. Three shared fixed-size images, magnified pixel for pixel.
final class SkyView: NSView {
    /// The open sky repeats as one tile of this many points.
    static let tileSize = CGFloat(skyCells * HalftoneArt.pitch)
    private static let skyCells = 64
    static let bankCells = (columns: 240, rows: 60)
    static let wispCells = (columns: 160, rows: 30)

    struct Art {
        let night: Bool
        let sky: CGImage
        let bank: CGImage
        let wisp: CGImage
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

    override init(frame: NSRect) {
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

    static func palette(night: Bool) -> HalftoneArt.Palette { night ? .night : .day }

    /// The prints for the current appearance, about 1.3 MiB in all and shared by every sky.
    static func art(night: Bool) -> Art? {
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
    static func tileOrigin(covering bounds: CGRect, window: CGRect) -> CGPoint {
        CGPoint(x: window.minX + ((bounds.minX - window.minX) / tileSize).rounded(.down) * tileSize,
                y: window.minY + ((bounds.minY - window.minY) / tileSize).rounded(.down) * tileSize)
    }

    /// The cloud bank sits on the bottom edge, flush with the right edge or just past it.
    static func bankFrame(in window: CGRect) -> CGRect {
        let size = CGSize(width: bankCells.columns * HalftoneArt.pitch, height: bankCells.rows * HalftoneArt.pitch)
        return CGRect(x: snapUp(window.maxX - size.width, from: window.minX), y: window.minY,
                      width: size.width, height: size.height)
    }

    /// The wisp hangs from the top-right corner.
    static func wispFrame(in window: CGRect) -> CGRect {
        let size = CGSize(width: wispCells.columns * HalftoneArt.pitch, height: wispCells.rows * HalftoneArt.pitch)
        return CGRect(x: snapUp(window.maxX - size.width, from: window.minX),
                      y: snapUp(window.maxY - size.height, from: window.minY),
                      width: size.width, height: size.height)
    }

    // MARK: - Layers

    override func updateLayer() {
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

    override func layout() {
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

    override func viewDidMoveToWindow() {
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Sidebar and workspace share an architectural 1px hairline divider while remaining draggable.
final class SkySplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }

    override func drawDivider(in rect: NSRect) {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        appearance.performAsCurrentDrawingAppearance {
            WorkspaceTheme.border.setFill()
            rect.fill()
        }
    }
}

/// Crisp Mistral-inspired geometric vignette for empty panels: subtle architectural grid
/// with stepped solar-spectrum blocks.
final class HalftoneVignette: NSView {
    private static let cells = (columns: 59, rows: 34)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.cells.columns * HalftoneArt.pitch, height: Self.cells.rows * HalftoneArt.pitch)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        appearance.performAsCurrentDrawingAppearance {
            context.setFillColor(WorkspaceTheme.sidebar.cgColor)
            context.fill(bounds)

            // Architectural grid lines
            let gridColor = WorkspaceTheme.border.withAlphaComponent(0.75).cgColor
            context.setStrokeColor(gridColor)
            context.setLineWidth(1)
            let cols = 6
            let rows = 4
            for i in 1..<cols {
                let x = (bounds.width * CGFloat(i) / CGFloat(cols)).rounded() + 0.5
                context.move(to: CGPoint(x: x, y: 0))
                context.addLine(to: CGPoint(x: x, y: bounds.height))
            }
            for j in 1..<rows {
                let y = (bounds.height * CGFloat(j) / CGFloat(rows)).rounded() + 0.5
                context.move(to: CGPoint(x: 0, y: y))
                context.addLine(to: CGPoint(x: bounds.width, y: y))
            }
            context.strokePath()

            // Crisp corner registration dots at key grid intersections
            context.setFillColor(WorkspaceTheme.text.withAlphaComponent(0.45).cgColor)
            for i in [1, cols - 1] {
                for j in [1, rows - 1] {
                    let x = (bounds.width * CGFloat(i) / CGFloat(cols)).rounded()
                    let y = (bounds.height * CGFloat(j) / CGFloat(rows)).rounded()
                    context.fill(CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                }
            }

            // Stepped Mistral solar flame spectrum blocks along the base
            let spectrum = WorkspaceTheme.mistralSpectrum.map { HalftoneArt.color($0) }
            let unit: CGFloat = 18
            let leftBlocks: [(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, color: Int)] = [
                (0, 0, unit * 1.4, unit * 1.4, 1),
                (0, unit * 1.4, unit * 1.4, unit * 1.2, 0),
                (unit * 1.4, 0, unit * 1.3, unit * 1.4, 2),
                (unit * 2.7, 0, unit * 0.75, unit * 0.75, 0),
            ]
            for block in leftBlocks {
                context.setFillColor(spectrum[block.color])
                context.fill(CGRect(x: block.x, y: block.y, width: block.w, height: block.h))
            }

            // Right-side stepped blocks + signature rotated solar diamond
            let rightX = bounds.width
            let rightBlocks: [(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, color: Int)] = [
                (rightX - unit * 1.4, 0, unit * 1.4, unit * 1.4, 1),
                (rightX - unit * 1.4, unit * 1.4, unit * 1.4, unit * 1.2, 0),
                (rightX - unit * 3.1, 0, unit * 1.3, unit * 1.3, 3),
            ]
            for block in rightBlocks {
                context.setFillColor(spectrum[block.color])
                context.fill(CGRect(x: block.x, y: block.y, width: block.w, height: block.h))
            }

            // Rotated Mistral flame diamond
            context.saveGState()
            context.translateBy(x: rightX - unit * 1.4, y: unit * 2.9)
            context.rotate(by: .pi / 4)
            context.setFillColor(spectrum[2])
            let d = unit * 0.85
            context.fill(CGRect(x: -d / 2, y: -d / 2, width: d, height: d))
            context.restoreGState()

            // Centered pixel-stepped M mark in the 5-band spectrum
            let px: CGFloat = 6
            let markW = 7 * px
            let markH = 5 * px
            let originX = ((bounds.width - markW) / 2).rounded()
            let originY = ((bounds.height - markH) / 2 + 8).rounded()
            let rowsMask: [[Int]] = [
                [1, 0, 0, 0, 0, 0, 1], // bottom row (crimson)
                [1, 0, 0, 1, 0, 0, 1], // vermilion
                [1, 0, 1, 1, 1, 0, 1], // flame orange
                [1, 1, 1, 0, 1, 1, 1], // amber
                [1, 1, 0, 0, 0, 1, 1], // top row (gold)
            ]
            for (r, row) in rowsMask.enumerated() {
                context.setFillColor(spectrum[spectrum.count - 1 - r])
                for (c, lit) in row.enumerated() where lit == 1 {
                    context.fill(CGRect(x: originX + CGFloat(c) * px, y: originY + CGFloat(r) * px, width: px, height: px))
                }
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
