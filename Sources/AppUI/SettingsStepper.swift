import AppKit

/// A bounded number between a minus and a plus button. Every press reports the new value.
public final class SettingsStepper: NSView {
    public let range: ClosedRange<Int>
    public var onChange: ((Int) -> Void)?
    public private(set) var value: Int
    public var isEnabled = true { didSet { refresh() } }
    private let zeroLabel: String?
    private let valueLabel = WorkspaceTheme.label("", size: 13)
    public let decrement = WorkspaceButton("−")
    public let increment = WorkspaceButton("+")

    /// `zeroLabel` names the zero of a limit, such as « Sans limite ».
    public init(_ title: String, range: ClosedRange<Int>, zeroLabel: String? = nil) {
        self.range = range
        self.zeroLabel = zeroLabel
        value = range.lowerBound
        super.init(frame: .zero)
        valueLabel.alignment = .center
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        valueLabel.setAccessibilityLabel(title)
        decrement.setAccessibilityLabel("Diminuer : \(title)")
        increment.setAccessibilityLabel("Augmenter : \(title)")
        for button in [decrement, increment] {
            button.target = self
            button.action = #selector(step(_:))
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        }
        let stack = NSStackView(views: [decrement, valueLabel, increment])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            valueLabel.widthAnchor.constraint(equalToConstant: zeroLabel == nil ? 34 : 78),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
    }

    public required init?(coder: NSCoder) { nil }

    public func setValue(_ value: Int) {
        self.value = min(range.upperBound, max(range.lowerBound, value))
        refresh()
    }

    private func refresh() {
        let label = value == 0 ? zeroLabel ?? "0" : String(value)
        valueLabel.stringValue = label
        valueLabel.textColor = isEnabled ? WorkspaceTheme.text : WorkspaceTheme.muted
        decrement.isEnabled = isEnabled && value > range.lowerBound
        increment.isEnabled = isEnabled && value < range.upperBound
    }

    @objc private func step(_ sender: NSButton) {
        let previous = value
        setValue(value + (sender === increment ? 1 : -1))
        if value != previous { onChange?(value) }
    }
}
