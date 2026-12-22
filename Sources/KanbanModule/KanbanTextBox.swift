import AppUI
import AppKit

/// Framed multiline field shared by the composer, the reply box and the task editor.
public final class KanbanTextBox: NSView {
    public let textView = KanbanRequestTextView()

    init(placeholder: String, identifier: String, fontSize: CGFloat = 13) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        layer?.cornerRadius = 7
        setFocused(false)

        textView.placeholder = placeholder
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = WorkspaceTheme.ui(fontSize)
        textView.textColor = WorkspaceTheme.text
        textView.insertionPointColor = WorkspaceTheme.spark
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 5, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(placeholder)
        textView.setAccessibilityIdentifier(identifier)
        textView.onFocusChanged = { [weak self] in self?.setFocused($0) }

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    public required init?(coder: NSCoder) { nil }

    public override func layout() {
        super.layout()
        // The whole frame accepts clicks, even below the last line.
        textView.minSize = NSSize(width: 0, height: max(0, bounds.height - 4))
    }

    private func setFocused(_ focused: Bool) {
        layer?.borderWidth = focused ? 1.5 : 1
        WorkspaceTheme.setBorder(self, color: focused ? WorkspaceTheme.spark : WorkspaceTheme.border)
    }
}

public final class KanbanRequestTextView: NSTextView {
    public var placeholder: String = "" {
        didSet {
            setAccessibilityPlaceholderValue(placeholder)
            needsDisplay = true
        }
    }
    public var onFocusChanged: ((Bool) -> Void)?
    public var onReturnSubmit: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onChange: (() -> Void)?

    public override var string: String {
        didSet {
            needsDisplay = true
            onChange?()
        }
    }

    public override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChanged?(true) }
        return accepted
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    public override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onChange?()
    }

    public override func insertNewline(_ sender: Any?) {
        let modifiers = NSApp?.currentEvent?.modifierFlags.intersection([.shift, .option, .control, .command]) ?? []
        if let onReturnSubmit, modifiers.isEmpty {
            onReturnSubmit()
            return
        }
        super.insertNewline(sender)
    }

    public override func cancelOperation(_ sender: Any?) {
        guard let onCancel else { return super.cancelOperation(sender) }
        onCancel()
    }

    public override func insertTab(_ sender: Any?) {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            super.insertTab(sender)
            return
        }
        window?.selectNextKeyView(self)
    }

    public override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(13),
            .foregroundColor: WorkspaceTheme.muted,
        ]
        let origin = NSPoint(
            x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 5),
            y: textContainerOrigin.y
        )
        (placeholder as NSString).draw(at: origin, withAttributes: attributes)
    }
}
