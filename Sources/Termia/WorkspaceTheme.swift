import AppKit

/// Mistral-inspired architectural palette: warm alabaster paper by day, deep carbon
/// obsidian by night, crisp 1px grid hairlines, and solar flame-orange accents.
enum WorkspaceTheme {
    /// Title band behind the native buttons, matching the sidebar surface.
    static let skyTop = color(0x16161a, day: 0xf5f4ef)
    /// Sidebar, tab strip, settings cards and raised surfaces.
    static let sidebar = color(0x16161a, day: 0xf5f4ef)
    /// Terminal and main workspace canvas.
    static let canvas = color(0x101013, day: 0xfbfbf8)
    /// Crisp 1px architectural hairlines.
    static let border = color(0x27272b, day: 0xe4e3de)
    static let panelEdge = color(0x27272b, day: 0xe4e3de)
    static let text = color(0xfafaf4, day: 0x18181b)
    static let muted = color(0x9e9ea8, day: 0x6d6d78)
    /// Signature Mistral solar orange.
    static let accent = color(0xff8204, day: 0xfa500f)
    /// Selection bars, active tab markers, focus rings and the cursor.
    static let spark = color(0xfa500f, day: 0xfa500f)
    static let selected = color(0xfafaf4, 0.075, day: 0x18181b, 0.055)
    /// Agent questions and errors.
    static let attention = color(0xff5229, day: 0xe10500)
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
            for window in windows.keyEnumerator().allObjects.compactMap({ $0 as? NSWindow }) {
                window.backgroundColor = windows.object(forKey: window) ?? canvas
                if let content = window.contentView { redraw(content) }
            }
        }
    }

    private static func redraw(_ view: NSView) {
        view.needsDisplay = true
        for child in view.subviews { redraw(child) }
    }

    /// Monospaced display face for the few titles of empty panels, set like the print around them.
    static func display(_ size: CGFloat, weight: NSFont.Weight = .medium) -> NSFont {
        mono(size, weight: weight)
    }

    /// Crisp tracked monospaced capitals for group headings: sidebar spaces and settings sections.
    static func heading(_ value: String) -> NSTextField {
        let field = NSTextField(labelWithString: value.uppercased())
        field.attributedStringValue = NSAttributedString(string: value.uppercased(), attributes: [
            .font: mono(10, weight: .semibold), .foregroundColor: muted, .kern: 1.2,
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

    static func color(_ night: UInt32, day: UInt32) -> NSColor {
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
    private var compact: Bool
    var symbolName: String? {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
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
            if symbolName != nil {
                compact = title.isEmpty
            }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        if compact { return NSSize(width: 26, height: 24) }
        let width = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.ui(12)]).width
        if let symbolName {
            let imageWidth = WorkspaceTheme.symbol(symbolName, size: symbolSize, color: WorkspaceTheme.text)?.size.width ?? 14
            let gap: CGFloat = title.isEmpty ? 0 : 6
            return NSSize(width: ceil(imageWidth + gap + width) + 22, height: 28)
        }
        return NSSize(width: ceil(width) + 20, height: 28)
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

    /// A menu or sheet opened by the action swallows `mouseExited`: once it closes, follow the
    /// pointer again instead of staying lit.
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius: CGFloat = !compact && !outlined ? 4 : 6
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let isPrimaryCTA = !compact && outlined && emphasized
        let isActiveSegment = !compact && !outlined && emphasized

        let textForeground: NSColor
        let symbolForeground: NSColor

        if isPrimaryCTA && isEnabled {
            let fill = (hover || isHighlighted) ? WorkspaceTheme.spark : WorkspaceTheme.text
            fill.setFill()
            path.fill()
            let ink = (hover || isHighlighted) ? NSColor.white : WorkspaceTheme.canvas
            textForeground = ink
            symbolForeground = ink
        } else if isActiveSegment && isEnabled {
            WorkspaceTheme.canvas.setFill()
            path.fill()
            WorkspaceTheme.border.setStroke()
            path.stroke()
            textForeground = WorkspaceTheme.text
            symbolForeground = WorkspaceTheme.accent
        } else {
            if isEnabled && (emphasized || hover || isHighlighted) {
                WorkspaceTheme.selected.setFill()
                path.fill()
            } else if !compact && outlined {
                WorkspaceTheme.canvas.setFill()
                path.fill()
            }
            if !compact && outlined {
                (isEnabled && (hover || isHighlighted) ? WorkspaceTheme.accent : WorkspaceTheme.border).setStroke()
                path.stroke()
            }
            if compact {
                let color = isEnabled && emphasized ? WorkspaceTheme.accent
                    : (isEnabled && (hover || isHighlighted) ? WorkspaceTheme.text : WorkspaceTheme.muted)
                textForeground = color
                symbolForeground = color
            } else if outlined {
                let color = isEnabled ? ((hover || isHighlighted) ? WorkspaceTheme.accent : WorkspaceTheme.text) : WorkspaceTheme.muted
                textForeground = color
                symbolForeground = color
            } else {
                let color = isEnabled && (hover || isHighlighted) ? WorkspaceTheme.text : WorkspaceTheme.muted
                textForeground = color
                symbolForeground = color
            }
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(12),
            .foregroundColor: textForeground,
        ]
        let label = title as NSString
        let size = label.size(withAttributes: attributes)
        let horizontalInset: CGFloat = 10
        let image = symbolName.flatMap { WorkspaceTheme.symbol($0, size: symbolSize, color: symbolForeground) }
        let gap: CGFloat = (image != nil && !title.isEmpty) ? 6 : 0
        let imageWidth = image?.size.width ?? 0
        let contentWidth = imageWidth + gap + size.width
        let availableWidth = max(0, bounds.width - horizontalInset * 2)
        let start = contentWidth <= availableWidth
            ? ((bounds.width - contentWidth) / 2).rounded()
            : horizontalInset
        var x = start
        if let image {
            image.draw(in: NSRect(x: start, y: ((bounds.height - image.size.height) / 2).rounded(),
                                  width: image.size.width, height: image.size.height))
            x = start + image.size.width + gap
        }
        guard !title.isEmpty else { return }
        let textWidth = max(0, bounds.width - horizontalInset - x)
        if size.width <= textWidth {
            label.draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attributes)
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            var truncatedAttributes = attributes
            truncatedAttributes[.paragraphStyle] = paragraph
            label.draw(in: NSRect(x: x, y: (bounds.height - size.height) / 2, width: textWidth, height: size.height),
                       withAttributes: truncatedAttributes)
        }
    }
}

/// Custom-drawn drop-in replacement for `NSPopUpButton` matching the workspace's crisp
/// architectural palette and 6px radius (eliminating the default aqua blue bezel/chevron).
final class WorkspacePopUpButton: NSPopUpButton {
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override init(frame buttonFrame: NSRect, pullsDown flag: Bool) {
        super.init(frame: buttonFrame, pullsDown: flag)
        configure()
    }

    convenience init() {
        self.init(frame: .zero, pullsDown: false)
    }

    required init?(coder: NSCoder) { nil }

    private func configure() {
        isBordered = false
        font = WorkspaceTheme.ui(12, weight: .medium)
        focusRingType = .none
    }

    private var preferredHeight: CGFloat {
        controlSize == .small ? 26 : 28
    }

    override var intrinsicContentSize: NSSize {
        let activeFont = font ?? WorkspaceTheme.ui(controlSize == .small ? 11.5 : 12, weight: .medium)
        let titleText = selectedItem?.title ?? title
        let titleWidth = (titleText as NSString).size(withAttributes: [.font: activeFont]).width
        let hasImage = selectedItem?.image != nil
        let imageWidth: CGFloat = hasImage ? 15 + 6 : 0
        let chevronSpace: CGFloat = 20
        return NSSize(width: ceil(imageWidth + titleWidth + chevronSpace) + 18, height: preferredHeight)
    }

    override func addItem(withTitle title: String) {
        super.addItem(withTitle: title)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func addItems(withTitles itemTitles: [String]) {
        super.addItems(withTitles: itemTitles)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func removeAllItems() {
        super.removeAllItems()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func select(_ item: NSMenuItem?) {
        super.select(item)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func selectItem(at index: Int) {
        super.selectItem(at: index)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func selectItem(withTitle title: String) {
        super.selectItem(withTitle: title)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func selectItem(withTag tag: Int) -> Bool {
        let ok = super.selectItem(withTag: tag)
        invalidateIntrinsicContentSize()
        needsDisplay = true
        return ok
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

    override func mouseDown(with event: NSEvent) {
        menu?.appearance = NSApp.effectiveAppearance
        super.mouseDown(with: event)
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        let active = isEnabled && (hover || isHighlighted)
        (active ? WorkspaceTheme.selected : WorkspaceTheme.canvas).setFill()
        path.fill()
        (active ? WorkspaceTheme.accent : WorkspaceTheme.border).setStroke()
        path.stroke()

        let textColor = isEnabled ? WorkspaceTheme.text : WorkspaceTheme.muted
        let iconColor = isEnabled ? (active ? WorkspaceTheme.accent : WorkspaceTheme.muted) : WorkspaceTheme.muted
        let horizontalInset: CGFloat = 9
        let chevronWidth: CGFloat = 10
        let trailingSpace = horizontalInset + chevronWidth + 6

        var x = horizontalInset
        if let itemImage = selectedItem?.image {
            let iconSize: CGFloat = controlSize == .small ? 12 : 13
            let rect = NSRect(x: x, y: ((bounds.height - iconSize) / 2).rounded(), width: iconSize, height: iconSize)
            let tinted = NSImage(size: rect.size, flipped: false) { drawRect in
                itemImage.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
                iconColor.setFill()
                drawRect.fill(using: .sourceIn)
                return true
            }
            tinted.draw(in: rect)
            x += iconSize + 6
        }

        let activeFont = font ?? WorkspaceTheme.ui(controlSize == .small ? 11.5 : 12, weight: .medium)
        let label = (selectedItem?.title ?? title) as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: activeFont,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]
        let textHeight = label.size(withAttributes: [.font: activeFont]).height
        let textWidth = max(0, bounds.width - trailingSpace - x)
        if textWidth > 2 {
            label.draw(
                in: NSRect(x: x, y: ((bounds.height - textHeight) / 2).rounded(), width: textWidth, height: textHeight),
                withAttributes: attrs
            )
        }

        if let chevron = WorkspaceTheme.symbol("chevron.up.chevron.down", size: controlSize == .small ? 9 : 10,
                                               weight: .medium, color: iconColor) {
            chevron.draw(in: NSRect(
                x: bounds.width - horizontalInset - chevron.size.width,
                y: ((bounds.height - chevron.size.height) / 2).rounded(),
                width: chevron.size.width,
                height: chevron.size.height
            ))
        }
    }
}
