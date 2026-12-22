import AppKit
import AppUI

/// The terminal themes as small screens, six across or three when the page is narrow.
final class TerminalThemeGrid: NSView {
    private static let gap: CGFloat = 10
    private static let tileHeight: CGFloat = 80
    var onSelect: ((TerminalTheme) -> Void)?
    let tiles = TerminalTheme.allCases.map(TerminalThemeTile.init)
    private var columns = 6
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for tile in tiles {
            tile.target = self
            tile.action = #selector(choose(_:))
            addSubview(tile)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Thème du terminal")
    }

    required init?(coder: NSCoder) { nil }

    func update(selected: TerminalTheme, colors: (TerminalTheme) -> TerminalThemeColors) {
        for tile in tiles {
            tile.colors = colors(tile.theme)
            tile.isSelected = tile.theme == selected
        }
    }

    override var intrinsicContentSize: NSSize {
        let rows = CGFloat((tiles.count + columns - 1) / columns)
        return NSSize(width: NSView.noIntrinsicMetric, height: rows * Self.tileHeight + (rows - 1) * Self.gap)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let fitting = newSize.width >= 480 ? 6 : 3
        if fitting != columns {
            columns = fitting
            invalidateIntrinsicContentSize()
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = (bounds.width - CGFloat(columns - 1) * Self.gap) / CGFloat(columns)
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: CGFloat(index % columns) * (width + Self.gap),
                                y: CGFloat(index / columns) * (Self.tileHeight + Self.gap),
                                width: max(0, width), height: Self.tileHeight)
        }
    }

    @objc private func choose(_ sender: TerminalThemeTile) { onSelect?(sender.theme) }
}

final class TerminalThemeTile: NSButton {
    let theme: TerminalTheme
    var colors = TerminalTheme.termia.colors { didSet { needsDisplay = true } }
    var isSelected = false {
        didSet {
            setAccessibilityValue(isSelected ? 1 : 0)
            needsDisplay = true
        }
    }
    override var isFlipped: Bool { true }

    init(theme: TerminalTheme) {
        self.theme = theme
        super.init(frame: .zero)
        title = theme.title
        isBordered = false
        setButtonType(.momentaryPushIn)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(theme.title)
    }

    required init?(coder: NSCoder) { nil }

    private var screen: NSRect { NSRect(x: 3, y: 3, width: max(0, bounds.width - 6), height: 50) }

    override var focusRingMaskBounds: NSRect { screen }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: screen, xRadius: 6, yRadius: 6).fill() }

    override func draw(_ dirtyRect: NSRect) {
        func color(_ rgb: UInt32) -> NSColor { NSColor(cgColor: TerminalPalette.rgb(rgb)) ?? .black }
        color(colors.background).setFill()
        NSBezierPath(roundedRect: screen, xRadius: 6, yRadius: 6).fill()
        ("›_" as NSString).draw(at: NSPoint(x: screen.minX + 9, y: screen.minY + 8), withAttributes: [
            .font: WorkspaceTheme.mono(13), .foregroundColor: color(colors.text),
        ])
        let outline = NSBezierPath(roundedRect: isSelected ? screen.insetBy(dx: -2, dy: -2) : screen.insetBy(dx: 0.5, dy: 0.5),
                                   xRadius: isSelected ? 8 : 6, yRadius: isSelected ? 8 : 6)
        outline.lineWidth = isSelected ? 2 : 1
        (isSelected ? WorkspaceTheme.accent : WorkspaceTheme.border).setStroke()
        outline.stroke()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(in: NSRect(x: 0, y: 60, width: bounds.width, height: 17), withAttributes: [
            .font: WorkspaceTheme.ui(12, weight: isSelected ? .semibold : .regular),
            .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph,
        ])
    }
}
