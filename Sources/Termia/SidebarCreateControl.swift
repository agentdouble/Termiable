import AppKit

/// Split button at the top of the sidebar: a new session in one click, everything else behind the chevron.
final class SidebarCreateControl: NSView {
    let sessionButton = SidebarCreateSegment(title: "Nouvelle session", shortTitle: "Session", help: "Nouvelle session")
    let menuButton = SidebarCreateSegment(title: "", help: "Créer autre chose")

    override init(frame: NSRect) {
        super.init(frame: frame)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        let separator = NSView()
        WorkspaceTheme.fill(separator, color: WorkspaceTheme.border)
        for child in [sessionButton, separator, menuButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.topAnchor.constraint(equalTo: topAnchor).isActive = true
            child.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            sessionButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            sessionButton.trailingAnchor.constraint(equalTo: separator.leadingAnchor),
            separator.widthAnchor.constraint(equalToConstant: 1),
            separator.trailingAnchor.constraint(equalTo: menuButton.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            menuButton.widthAnchor.constraint(equalToConstant: 24),
        ])
    }

    required init?(coder: NSCoder) { nil }
}

final class SidebarCreateSegment: NSButton {
    var accentColor: NSColor = WorkspaceTheme.accent { didSet { needsDisplay = true } }
    /// Drawn at the trailing edge while there is room for it.
    var shortcutLabel = "" { didSet { needsDisplay = true } }
    /// Replaces the title rather than cutting it when the sidebar is narrow.
    private let shortTitle: String?
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, shortTitle: String? = nil, help: String) {
        self.shortTitle = shortTitle
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = help
        setAccessibilityLabel(help)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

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
        super.mouseDown(with: event)
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    private static let titleAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return [.font: WorkspaceTheme.ui(12.5, weight: .medium), .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph]
    }()

    func displayedTitle(in width: CGFloat) -> String {
        guard let shortTitle, (title as NSString).size(withAttributes: Self.titleAttributes).width > width else { return title }
        return shortTitle
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        if hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            bounds.fill()
        }
        func draw(_ image: NSImage, x: CGFloat) {
            image.draw(in: NSRect(x: x.rounded(), y: ((bounds.height - image.size.height) / 2).rounded(),
                                  width: image.size.width, height: image.size.height))
        }
        guard !title.isEmpty else {
            let color = hover || isHighlighted ? WorkspaceTheme.text : WorkspaceTheme.muted
            if let chevron = WorkspaceTheme.symbol("chevron.down", size: 10, color: color) {
                draw(chevron, x: (bounds.width - chevron.size.width) / 2)
            }
            return
        }
        var x: CGFloat = 10
        if let plus = WorkspaceTheme.symbol("plus", size: 12, weight: .semibold, color: accentColor) {
            draw(plus, x: x)
            x += plus.size.width + 6
        }
        let attributes = Self.titleAttributes
        let label = displayedTitle(in: bounds.width - x - 4) as NSString
        let size = label.size(withAttributes: attributes)
        label.draw(in: NSRect(x: x, y: ((bounds.height - size.height) / 2).rounded(),
                              width: max(0, bounds.width - x - 4), height: size.height), withAttributes: attributes)
        let shortcut = shortcutLabel as NSString
        let muted: [NSAttributedString.Key: Any] = [.font: WorkspaceTheme.ui(12), .foregroundColor: WorkspaceTheme.muted]
        let shortcutSize = shortcut.size(withAttributes: muted)
        let shortcutX = bounds.width - shortcutSize.width - 10
        if shortcutX > x + size.width + 8 {
            shortcut.draw(at: NSPoint(x: shortcutX, y: ((bounds.height - shortcutSize.height) / 2).rounded()),
                          withAttributes: muted)
        }
    }
}
