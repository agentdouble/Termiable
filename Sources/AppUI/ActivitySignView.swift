import AppKit

/// The one visual vocabulary for activity: a dot needs the user, a spinner works, nothing is idle.
public enum ActivitySign: Equatable, Sendable {
    case none, waiting, working, paused
}

/// Wordless activity mark shared by the sidebar, the Agents panel and the Kanban cards.
/// Owners describe the state in their own tooltip and accessibility label.
public final class ActivitySignView: NSView {
    public static let size: CGFloat = 14

    public var sign: ActivitySign {
        didSet { if oldValue != sign { apply() } }
    }
    private var spinner: NSProgressIndicator?

    public init(_ sign: ActivitySign = .none) {
        self.sign = sign
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        setAccessibilityElement(false)
        apply()
    }

    public required init?(coder: NSCoder) { nil }

    public override var intrinsicContentSize: NSSize { NSSize(width: Self.size, height: Self.size) }

    private func apply() {
        isHidden = sign == .none
        if sign == .working {
            let spinner = self.spinner ?? makeSpinner()
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner?.stopAnimation(nil)
            spinner?.isHidden = true
        }
        needsDisplay = true
    }

    private func makeSpinner() -> NSProgressIndicator {
        let view = NSProgressIndicator(frame: bounds.insetBy(dx: 1, dy: 1))
        view.style = .spinning
        view.controlSize = .small
        view.autoresizingMask = [.width, .height]
        view.setAccessibilityElement(false)
        addSubview(view)
        spinner = view
        return view
    }

    public override func draw(_ dirtyRect: NSRect) {
        switch sign {
        case .waiting:
            let diameter: CGFloat = 7
            WorkspaceTheme.attention.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
                                        width: diameter, height: diameter)).fill()
        case .paused:
            if let image = WorkspaceTheme.symbol("pause.fill", size: 9, weight: .semibold, color: WorkspaceTheme.muted) {
                image.draw(in: NSRect(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                                      width: image.size.width, height: image.size.height))
            }
        case .none, .working: break
        }
    }
}
