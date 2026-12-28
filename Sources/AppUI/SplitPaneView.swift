import AppKit

/// Root view of a split pane whose content never sizes the pane.
///
/// Constraints pinned to both edges of a pane let a long label or a wide form push the divider, even the window.
/// Content laid out on `contentGuide` only receives the pane's width: it truncates or clips, and nothing goes back up.
public final class SplitPaneView: NSView {
    public let contentGuide = NSLayoutGuide()
    private let contentWidth: NSLayoutConstraint

    public override init(frame: NSRect) {
        contentWidth = contentGuide.widthAnchor.constraint(equalToConstant: frame.width)
        super.init(frame: frame)
        addLayoutGuide(contentGuide)
        // Above any content preference, below required so that an incompressible minimum overflows without a conflict.
        contentWidth.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            contentGuide.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentGuide.topAnchor.constraint(equalTo: topAnchor),
            contentGuide.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentWidth,
        ])
    }

    public required init?(coder: NSCoder) { nil }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if contentWidth.constant != newSize.width { contentWidth.constant = newSize.width }
    }
}
