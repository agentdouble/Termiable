import AppKit

/// The main panel floats in the sky: rounded, lifted by a soft blue shadow and
/// topped by its own title bar, which also moves the window.
final class FloatingPanel: NSView {
    static let barHeight: CGFloat = 34
    static let cornerRadius: CGFloat = 12

    /// Hosts terminals, settings, agents or the empty state.
    let body = NSView()
    private let chrome = NSView()
    private let bar = PanelBar()
    private let titleLabel = WorkspaceTheme.label("", size: 12.5, weight: .semibold)

    var title: String {
        get { titleLabel.stringValue }
        set {
            titleLabel.stringValue = newValue
            titleLabel.toolTip = newValue
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.shadowColor = CGColor(srgbRed: 0.03, green: 0.12, blue: 0.35, alpha: 1)
        layer?.shadowOpacity = 0.35
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -8)

        chrome.wantsLayer = true
        chrome.layer?.cornerRadius = Self.cornerRadius
        chrome.layer?.masksToBounds = true
        chrome.layer?.borderWidth = 1
        WorkspaceTheme.setBorder(chrome, color: WorkspaceTheme.panelEdge)
        WorkspaceTheme.fill(bar, color: WorkspaceTheme.bar)
        WorkspaceTheme.fill(body, color: WorkspaceTheme.canvas)
        if #available(macOS 14, *) { body.clipsToBounds = true }
        let separator = NSView()
        WorkspaceTheme.fill(separator, color: WorkspaceTheme.panelEdge)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.alignment = .center
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityRole(.staticText)

        for child in [chrome, bar, body, separator, titleLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(chrome)
        chrome.addSubview(bar)
        chrome.addSubview(body)
        chrome.addSubview(separator)
        bar.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: trailingAnchor),
            chrome.topAnchor.constraint(equalTo: topAnchor),
            chrome.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            bar.topAnchor.constraint(equalTo: chrome.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            separator.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            separator.topAnchor.constraint(equalTo: bar.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            body.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            body.topAnchor.constraint(equalTo: separator.bottomAnchor),
            body.bottomAnchor.constraint(equalTo: chrome.bottomAnchor),
            titleLabel.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: bar.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// Pins content to the body, below the bar; nothing drawn by it can cover the title.
    func embed(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            content.topAnchor.constraint(equalTo: body.topAnchor),
            content.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.cornerRadius,
                                   cornerHeight: Self.cornerRadius, transform: nil)
    }
}

/// Drags the window like a native title bar; a double click zooms it.
private final class PanelBar: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    /// The title label never takes the click away from the bar.
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.performZoom(nil) }
        else { window?.performDrag(with: event) }
    }
}
