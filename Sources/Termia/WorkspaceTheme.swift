import AppKit

/// Soleil: the window is warm brown paper under a fine grain, as on the print of a
/// cream sun with a quiet face. By day the terminal is a sheet of the sun's cream
/// laid on the brown; by night it is the brown itself, on a darker desk. The sidebar
/// sits on the paper, so it always uses the light-on-dark (night) variant of these colors.
enum WorkspaceTheme {
    /// The paper around the panel, and the title band behind the native buttons.
    static let ground = color(0x33250f, day: SunArt.brown)
    /// Raised surfaces inside the panel: the tab strip, fields, agent cards.
    static let sidebar = color(0x5a4323, day: 0xe1d5c1)
    /// Terminal and panel body: the print's brown by night, the sun's cream by day.
    static let canvas = color(SunArt.brown, day: 0xece3d3)
    static let border = color(0x6b5231, day: 0xcdbca1)
    static let panelEdge = color(0xf1e4cc, 0.1, day: 0xfff8ea, 0.6)
    static let text = color(0xeadfcb, day: 0x3a2a13)
    static let muted = color(0xb9a689, day: 0x7a6549)
    /// The sun printed on the panel: cream on brown, brown on cream.
    static let sun = color(SunArt.cream, day: SunArt.brown)
    /// Honeyed cream on the brown, burnt sienna on the cream.
    static let accent = color(0xf0d29a, day: 0x8f4a1c)
    /// Selection marks, focus rings and the cursor.
    static let spark = color(0xf3c674, day: 0xa9582a)
    static let selected = color(0xf1e4cc, 0.12, day: SunArt.brown, 0.1)
    /// Agent questions and errors.
    static let attention = color(0xf29a6b, day: 0xb4421c)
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
    /// With `fullHeight`, content extends under the bar and draws it instead.
    static func style(_ window: NSWindow, titleBar color: NSColor, fullHeight: Bool = false) {
        windows.setObject(color, forKey: window)
        window.titlebarAppearsTransparent = true
        if fullHeight {
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
        }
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

    /// Rounded display face for the few titles of empty panels, soft like the sun's face.
    static func display(_ size: CGFloat, weight: NSFont.Weight = .medium) -> NSFont {
        let font = ui(size, weight: weight)
        guard let rounded = font.fontDescriptor.withDesign(.rounded) else { return font }
        return NSFont(descriptor: rounded, size: size) ?? font
    }

    /// Small tracked capitals for group headings: sidebar spaces and settings sections.
    static func heading(_ value: String) -> NSTextField {
        let field = NSTextField(labelWithString: value.uppercased())
        field.attributedStringValue = NSAttributedString(string: value.uppercased(), attributes: [
            .font: ui(10.5, weight: .semibold), .foregroundColor: muted, .kern: 1.1,
        ])
        return field
    }

    static func label(_ value: String, size: CGFloat = 12, color: NSColor = text,
                      weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: value)
        field.font = ui(size, weight: weight)
        field.textColor = color
        return field
    }

    private static func color(_ night: UInt32, day: UInt32) -> NSColor {
        color(night, 1, day: day, 1)
    }

    private static func color(_ night: UInt32, _ nightAlpha: CGFloat, day: UInt32, _ dayAlpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb(night, alpha: nightAlpha) : rgb(day, alpha: dayAlpha)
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
    /// Titled buttons draw an outline unless they sit inside a segmented pill.
    var outlined = true { didSet { needsDisplay = true } }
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
        if !compact && outlined {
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
