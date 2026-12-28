import AppKit

/// Mutually exclusive choices in one rounded pill: settings tabs, Day / Night, terminal theme.
public final class SegmentedPill: NSView {
    public private(set) var buttons: [WorkspaceButton] = []
    private let titles: [String]
    /// Only the selected segment keeps its title; the others show their symbol, with the title as tooltip.
    private var isCompact = false
    private let fullWidth: CGFloat
    public var onChange: ((Int) -> Void)?
    public var selectedIndex: Int {
        didSet { syncSelectionState() }
    }

    public init(_ items: [(title: String, symbol: String?)], selected: Int = 0, label: String) {
        selectedIndex = selected
        titles = items.map(\.title)
        let spacing: CGFloat = 2, inset: CGFloat = 3
        buttons = items.enumerated().map { index, item in
            let button = item.symbol.map { WorkspaceButton(symbol: $0, help: item.title, title: item.title) }
                ?? WorkspaceButton(item.title)
            button.outlined = false
            button.tag = index
            return button
        }
        fullWidth = buttons.map(\.intrinsicContentSize.width).reduce(0, +)
            + CGFloat(max(0, items.count - 1)) * spacing + 2 * inset
        super.init(frame: .zero)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        let stack = NSStackView()
        stack.spacing = spacing
        for (button, item) in zip(buttons, items) {
            button.target = self
            button.action = #selector(choose(_:))
            button.setAccessibilityRole(.radioButton)
            button.setAccessibilityLabel(item.title)
            stack.addArrangedSubview(button)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
        ])
        setAccessibilityElement(false)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        syncSelectionState()
    }

    public required init?(coder: NSCoder) { nil }

    private func syncSelectionState() {
        for (index, button) in buttons.enumerated() {
            let isSelected = index == selectedIndex
            button.emphasized = isSelected
            button.setAccessibilityValue(isSelected ? 1 : 0)
            let title = isCompact && !isSelected && button.symbolName != nil ? "" : titles[index]
            if button.title != title { button.title = title }
        }
    }

    public func fit(in width: CGFloat) {
        guard isCompact != (fullWidth > width) else { return }
        isCompact.toggle()
        syncSelectionState()
    }

    public override func keyDown(with event: NSEvent) {
        guard !buttons.isEmpty else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 123, 126: // Left / Up arrow
            let next = (selectedIndex - 1 + buttons.count) % buttons.count
            selectAndFocus(next)
        case 124, 125: // Right / Down arrow
            let next = (selectedIndex + 1) % buttons.count
            selectAndFocus(next)
        default:
            super.keyDown(with: event)
        }
    }

    private func selectAndFocus(_ index: Int) {
        guard buttons.indices.contains(index) else { return }
        if index != selectedIndex {
            selectedIndex = index
            onChange?(index)
        }
        window?.makeFirstResponder(buttons[index])
    }

    @objc private func choose(_ sender: NSButton) {
        guard sender.tag != selectedIndex else { return }
        selectedIndex = sender.tag
        onChange?(sender.tag)
    }
}

/// Settings come as titled sections of rounded cards with evenly spaced rows.
public enum SettingsLayout {
    public static let rowHeight: CGFloat = 48
    public static let inset: CGFloat = 14
    public static let maximumWidth: CGFloat = 640

    /// The name of the page, above its first section.
    public static func title(_ value: String) -> NSTextField {
        let label = WorkspaceTheme.label(value, size: 22, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// A card holding `rows`, separated by hairlines, under an optional heading.
    public static func section(_ title: String? = nil, rows: [NSView], footer: NSView? = nil) -> NSStackView {
        let card = NSStackView()
        card.orientation = .vertical
        card.spacing = 0
        card.alignment = .leading
        WorkspaceTheme.fill(card, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(card, color: WorkspaceTheme.border)
        card.layer?.borderWidth = 1
        card.layer?.cornerRadius = 8
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSView()
                WorkspaceTheme.fill(line, color: WorkspaceTheme.border)
                card.addArrangedSubview(line)
                NSLayoutConstraint.activate([
                    line.heightAnchor.constraint(equalToConstant: 1),
                    line.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: inset),
                    line.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                ])
            }
            card.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true
        }
        let section = NSStackView(views: [card])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 8
        section.detachesHiddenViews = true
        if let title {
            section.insertArrangedSubview(WorkspaceTheme.label(title, size: 13, weight: .semibold), at: 0)
        }
        if let footer { section.addArrangedSubview(footer) }
        card.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        return section
    }

    /// A row with its title on the left and `control` on the right.
    public static func row(_ title: String, _ control: NSView) -> NSView {
        let row = NSView()
        let label = WorkspaceTheme.label(title, size: 13)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [label, control] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: rowHeight),
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: inset),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -12),
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -inset + 4),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    /// A row whose content spans the card, inset like the others.
    public static func wide(_ content: NSView, height: CGFloat? = nil, verticalInset: CGFloat = 10) -> NSView {
        let row = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -inset),
            content.topAnchor.constraint(equalTo: row.topAnchor, constant: verticalInset),
            content.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -verticalInset),
        ])
        if let height { content.heightAnchor.constraint(equalToConstant: height).isActive = true }
        return row
    }

    /// A one-line text field framed like the other controls.
    public static func field(_ field: NSTextField, label: String) -> NSView {
        field.font = WorkspaceTheme.mono(12.5)
        field.textColor = WorkspaceTheme.text
        field.drawsBackground = false
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setAccessibilityLabel(label)
        let frame = NSView()
        WorkspaceTheme.fill(frame, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(frame, color: WorkspaceTheme.border)
        frame.layer?.borderWidth = 1
        frame.layer?.cornerRadius = 6
        field.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(field)
        NSLayoutConstraint.activate([
            frame.heightAnchor.constraint(equalToConstant: 28),
            field.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: 9),
            field.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -9),
            field.centerYAnchor.constraint(equalTo: frame.centerYAnchor),
        ])
        return frame
    }
}
