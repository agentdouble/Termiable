import AppKit

/// Nocturne: an ultramarine night lit by a lone street lamp. Day turns it into
/// ultramarine ink on cream paper.
enum WorkspaceTheme {
    /// Sidebar and title bar: the night sky, or sand by day.
    static let sidebar = color(0x17237a, day: 0xece1c4)
    /// Terminal and panel background.
    static let canvas = color(0x0c1238, day: 0xf8f2e2)
    static let border = color(0x2a3790, day: 0xd5c7a3)
    static let text = color(0xf1e7cc, day: 0x161f5c)
    static let muted = color(0x9ea6d8, day: 0x5a5e85)
    /// Lamplight by night, ultramarine ink by day.
    static let accent = color(0xf5d98e, day: 0x2438b0)
    static let selected = color(0x2f3a88, day: 0xdfd2ae)
    /// Agent questions and errors: a warmer flame than the accent.
    static let attention = color(0xffb35c, day: 0xb4570f)
    /// Translucent canvas for content floating over the night scene.
    static let card = color(0x0c1238, day: 0xf8f2e2, alpha: 0.9)
    private static let fills = NSMapTable<NSView, NSColor>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let borders = NSMapTable<NSView, NSColor>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let windows = NSMapTable<NSWindow, NSColor>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    static func mono(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    /// Interface text uses the system font; terminal content and paths stay monospaced.
    static func ui(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight)
    }

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .medium,
                       color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: size, weight: weight)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color])))
    }

    static func fill(_ view: NSView, color: NSColor) {
        view.wantsLayer = true
        fills.setObject(color, forKey: view)
        (NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!).performAsCurrentDrawingAppearance {
            view.layer?.backgroundColor = color.cgColor
        }
    }

    static func setBorder(_ view: NSView, color: NSColor) {
        view.wantsLayer = true
        borders.setObject(color, forKey: view)
        (NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!).performAsCurrentDrawingAppearance {
            view.layer?.borderColor = color.cgColor
        }
    }

    /// Blends the title bar into the interface: the bar shows `color`, the native buttons stay.
    static func style(_ window: NSWindow, titleBar color: NSColor) {
        windows.setObject(color, forKey: window)
        window.titlebarAppearsTransparent = true
        (NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!).performAsCurrentDrawingAppearance {
            window.backgroundColor = color
        }
    }

    static func refresh() {
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            for view in fills.keyEnumerator().allObjects.compactMap({ $0 as? NSView }) {
                view.layer?.backgroundColor = fills.object(forKey: view)?.cgColor
            }
            for view in borders.keyEnumerator().allObjects.compactMap({ $0 as? NSView }) {
                view.layer?.borderColor = borders.object(forKey: view)?.cgColor
            }
            for window in NSApp.windows {
                window.backgroundColor = windows.object(forKey: window) ?? canvas
                if let content = window.contentView { redraw(content) }
            }
        }
    }

    private static func redraw(_ view: NSView) {
        view.needsDisplay = true
        for child in view.subviews { redraw(child) }
    }

    /// Serif display face (New York) for the few titles set over the night scene.
    static func display(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }

    static func label(_ value: String, size: CGFloat = 12, color: NSColor = text,
                      weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: value)
        field.font = ui(size, weight: weight)
        field.textColor = color
        return field
    }

    private static func color(_ night: UInt32, day: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day, alpha: alpha)
        }
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

final class WorkspaceButton: NSButton {
    private let compact: Bool
    private let symbolName: String?
    private let symbolSize: CGFloat
    var emphasized: Bool { didSet { needsDisplay = true } }
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(_ title: String = "", compact: Bool = false, emphasized: Bool = false) {
        self.compact = compact
        self.emphasized = emphasized
        symbolName = nil
        symbolSize = 13
        super.init(frame: .zero)
        self.title = title
        font = WorkspaceTheme.ui(compact ? 15 : 12, weight: .medium)
        isBordered = false
        setButtonType(.momentaryPushIn)
    }

    /// Icon button with an optional short title; `help` becomes the tooltip and accessibility label.
    init(symbol: String, help: String, title: String = "", emphasized: Bool = false, symbolSize: CGFloat = 13) {
        compact = title.isEmpty
        self.emphasized = emphasized
        symbolName = symbol
        self.symbolSize = symbolSize
        super.init(frame: .zero)
        self.title = title
        font = WorkspaceTheme.ui(12, weight: .medium)
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = help
        setAccessibilityLabel(help)
    }

    required init?(coder: NSCoder) { nil }

    override var title: String {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        if compact { return NSSize(width: 26, height: 24) }
        let width = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.ui(12)]).width
        return NSSize(width: ceil(width) + (symbolName == nil ? 20 : 38), height: 28)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if isEnabled && (emphasized || hover || isHighlighted) {
            (hover || isHighlighted ? WorkspaceTheme.selected.blended(withFraction: 0.15, of: WorkspaceTheme.accent)
                                    ?? WorkspaceTheme.selected : WorkspaceTheme.selected).setFill()
            path.fill()
        }
        if !compact {
            WorkspaceTheme.border.setStroke()
            path.stroke()
        }
        let foreground = isEnabled && (emphasized || hover) ? WorkspaceTheme.accent : WorkspaceTheme.muted
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(12),
            .foregroundColor: foreground,
        ]
        let label = title as NSString
        let size = label.size(withAttributes: attributes)
        var x = (bounds.width - size.width) / 2
        if let symbolName, let image = WorkspaceTheme.symbol(symbolName, size: symbolSize, color: foreground) {
            let gap: CGFloat = title.isEmpty ? 0 : 6
            let start = ((bounds.width - image.size.width - gap - size.width) / 2).rounded()
            image.draw(in: NSRect(x: start, y: ((bounds.height - image.size.height) / 2).rounded(),
                                  width: image.size.width, height: image.size.height))
            x = start + image.size.width + gap
        }
        guard !title.isEmpty else { return }
        label.draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }
}
