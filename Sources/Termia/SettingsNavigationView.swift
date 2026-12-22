import AppKit

/// Takes the place of the project tree while the settings are open.
final class SettingsNavigationView: NSView, NSSearchFieldDelegate {
    var onBack: (() -> Void)?
    var onSelect: ((SettingsPane) -> Void)?
    var onSearch: ((String) -> Void)?
    var onSubmitSearch: (() -> Void)?
    let backButton = SettingsNavigationButton(title: "Retour aux projets", symbol: "chevron.left")
    let searchField = NSSearchField()
    private(set) var paneButtons: [SettingsPane: SettingsNavigationButton] = [:]
    /// Nil while search results are on screen.
    var selectedPane: SettingsPane? { didSet { syncSelection() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        backButton.target = self
        backButton.action = #selector(goBack)
        searchField.placeholderString = "Rechercher un réglage"
        searchField.setAccessibilityLabel("Rechercher un réglage")
        searchField.font = WorkspaceTheme.ui(12.5)
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(search)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.setAccessibilityLabel("Réglages")
        var previous: NSView?
        for (index, pane) in SettingsPane.allCases.enumerated() {
            let button = SettingsNavigationButton(title: pane.title, symbol: pane.symbol)
            button.tag = index
            button.target = self
            button.action = #selector(choose(_:))
            paneButtons[pane] = button
            list.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            if pane.startsGroup, let previous { list.setCustomSpacing(16, after: previous) }
            previous = button
        }
        for child in [backButton, searchField, list] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            backButton.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            backButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            searchField.topAnchor.constraint(equalTo: backButton.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarLayout.gutter),
            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarLayout.gutter),
            list.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            list.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            list.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func clearSearch() { searchField.stringValue = "" }

    private func syncSelection() {
        for (pane, button) in paneButtons { button.isSelected = pane == selectedPane }
    }

    @objc private func goBack() { onBack?() }
    @objc private func choose(_ sender: NSButton) { onSelect?(SettingsPane.allCases[sender.tag]) }
    @objc private func search() { onSearch?(searchField.stringValue) }

    func controlTextDidChange(_ notification: Notification) { search() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)), !searchField.stringValue.isEmpty else { return false }
        onSubmitSearch?()
        return true
    }
}

final class SettingsNavigationButton: NSButton {
    var isSelected = false {
        didSet {
            setAccessibilityValue(isSelected ? 1 : 0)
            needsDisplay = true
        }
    }
    private let symbol: String
    private var hover = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String) {
        self.symbol = symbol
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        setAccessibilityLabel(title)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 32) }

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

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected || hover || isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let color = isSelected ? WorkspaceTheme.accent : WorkspaceTheme.muted
        if let image = WorkspaceTheme.symbol(symbol, size: 13, color: color) {
            // Symbols differ in width: center each one in the same slot.
            image.draw(in: NSRect(x: (17 - image.size.width / 2).rounded(),
                                  y: ((bounds.height - image.size.height) / 2).rounded(),
                                  width: image.size.width, height: image.size.height))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(13, weight: isSelected ? .semibold : .regular),
            .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph,
        ]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(in: NSRect(x: 34, y: ((bounds.height - size.height) / 2).rounded(),
                                            width: max(0, bounds.width - 42), height: size.height),
                                 withAttributes: attributes)
    }
}
