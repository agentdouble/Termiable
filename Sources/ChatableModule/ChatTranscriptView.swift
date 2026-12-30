import AppKit
import AppUI

/// The scrolling conversation. It either follows the end or stays on the message being read: only the
/// reader's own scrolling switches between the two, and every layout pass restores the chosen place
/// before anything is drawn.
final class ChatTranscriptView: NSScrollView {
    struct Row {
        let id: UUID
        let view: NSView
        let spacingAfter: CGFloat
        var resizesItself = false
    }

    static let maxColumnWidth: CGFloat = 820
    static let sideMargin: CGFloat = 24
    /// Always reserved under the last message, so that the live status comes and goes without moving the text.
    private static let footerHeight: CGFloat = 52
    /// Scrolling down this close to the end means going back to following it.
    private static let endMargin: CGFloat = 24

    private struct Geometry: Equatable {
        var contentHeight: CGFloat
        var viewport: NSSize
    }

    /// A message and its distance from the top of the chat, which survives a bar opening above the conversation.
    private struct Anchor {
        let id: UUID
        let offset: CGFloat
    }

    var followsEnd = true
    var onPositionChanged: (() -> Void)?
    let status = ChatLiveStatusView()

    private let content = ChatFlippedDocumentView()
    private let stack = ChatTranscriptStackView()
    private var rows: [Row] = []
    private var anchor: Anchor?
    private var settledGeometry: Geometry?
    private var lastOrigin: CGFloat = 0
    private var isMoving = false

    var hasOverflow: Bool { content.frame.height > contentView.bounds.height + Self.endMargin }

    /// Rows can be dropped at the beginning without leaving the end of the conversation short.
    var fillsSeveralScreens: Bool {
        contentView.bounds.height > 0 && content.frame.height > contentView.bounds.height * 3
    }

    /// Less than a screen is left above what is being read, or there is not even enough to scroll.
    var isNearBeginning: Bool {
        let viewport = contentView.bounds
        guard bounds.width > 1, viewport.height > 0, content.frame.height > 0 else { return false }
        return !hasOverflow || (!followsEnd && viewport.minY < viewport.height)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        // A scroller taking room would change the width, hence the height, of the text it scrolls.
        scrollerStyle = .overlay
        translatesAutoresizingMaskIntoConstraints = false

        content.translatesAutoresizingMaskIntoConstraints = false
        documentView = content
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.onLayout = { [weak self] in self?.applyPosition() }
        content.addSubview(stack)
        content.addSubview(status)

        // Below windowSizeStayPut (500) so split panes never fight, above the stack's own hugging (250).
        let preferredWidth = stack.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -Self.sideMargin * 2)
        preferredWidth.priority = .init(450)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.widthAnchor.constraint(equalTo: contentView.widthAnchor),
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Self.sideMargin),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.sideMargin),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxColumnWidth),
            preferredWidth,
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.footerHeight),
            status.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor),
            status.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 14),
        ])

        contentView.postsBoundsChangedNotifications = true
        contentView.postsFrameChangedNotifications = true
        content.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        center.addObserver(self, selector: #selector(geometryChanged), name: NSView.frameDidChangeNotification, object: contentView)
        center.addObserver(self, selector: #selector(geometryChanged), name: NSView.frameDidChangeNotification, object: content)
    }

    required init?(coder: NSCoder) { nil }

    /// Rows already on screen are kept: only the missing ones are added and the stale ones removed.
    func setRows(_ next: [Row]) {
        let kept = Set(next.map { ObjectIdentifier($0.view) })
        if !followsEnd { captureAnchor(among: Set(next.map(\.id))) }
        for row in rows where !kept.contains(ObjectIdentifier(row.view)) {
            stack.removeArrangedSubview(row.view)
            row.view.removeFromSuperview()
        }
        rows = next
        for (index, row) in next.enumerated() {
            if row.view.superview !== stack {
                stack.insertArrangedSubview(row.view, at: index)
                row.view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            stack.setCustomSpacing(row.spacingAfter, after: row.view)
        }
        settle()
    }

    func scrollToEnd() {
        followsEnd = true
        settle()
    }

    /// Shows a message and stays on it.
    func reveal(_ row: NSView) {
        settle()
        followsEnd = false
        move { row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -24)) }
        captureAnchor()
        onPositionChanged?()
    }

    /// Text measures its height once it knows its width, so a new row needs more than one pass.
    private func settle() {
        guard bounds.width > 1 else { return }
        for pass in 0..<4 {
            let before = content.frame.height
            layoutSubtreeIfNeeded()
            if pass > 0, content.frame.height == before { break }
        }
        applyPosition()
    }

    // MARK: - Position

    private var geometry: Geometry { Geometry(contentHeight: content.frame.height, viewport: contentView.bounds.size) }

    private var topInParent: CGFloat {
        guard let superview else { return 0 }
        return superview.isFlipped ? frame.minY : superview.bounds.maxY - frame.maxY
    }

    @objc private func geometryChanged() { applyPosition() }

    @objc private func boundsChanged() {
        // The clip view also moves by itself when the content or the viewport is resized: not a choice of the reader.
        let origin = contentView.bounds.minY
        guard !isMoving, geometry == settledGeometry, origin != lastOrigin else { return }
        let distance = content.frame.height - contentView.bounds.maxY
        // The slightest scroll up lets go of the end, otherwise the next word would undo it.
        followsEnd = !hasOverflow || distance < (origin < lastOrigin ? 0.5 : Self.endMargin)
        lastOrigin = origin
        if !followsEnd { captureAnchor() }
        onPositionChanged?()
    }

    private func applyPosition() {
        guard !isMoving, contentView.bounds.height > 0 else { return }
        let end = max(0, content.frame.height - contentView.bounds.height)
        var target: CGFloat?
        if followsEnd {
            target = end
        } else if let anchor, let row = rows.first(where: { $0.id == anchor.id })?.view {
            target = row.convert(row.bounds, to: content).minY + topInParent - anchor.offset
        }
        if let target, abs(target - contentView.bounds.minY) > 0.5 {
            move { contentView.scroll(to: NSPoint(x: 0, y: min(max(0, target), end))) }
        }
        lastOrigin = contentView.bounds.minY
        settledGeometry = geometry
        onPositionChanged?()
    }

    private func move(_ change: () -> Void) {
        isMoving = true
        change()
        reflectScrolledClipView(contentView)
        isMoving = false
        lastOrigin = contentView.bounds.minY
    }

    /// Prefers a message whose beginning is visible, then the one being read. A worker grows when it
    /// finishes, so staying on it would push down the text below: it only serves as a last resort.
    private func captureAnchor(among ids: Set<UUID>? = nil) {
        let visible = contentView.bounds
        let candidates = rows.compactMap { row -> (row: Row, frame: NSRect)? in
            guard !row.view.isHidden, ids?.contains(row.id) != false else { return nil }
            let frame = row.view.convert(row.view.bounds, to: content)
            return frame.maxY > visible.minY && frame.minY < visible.maxY ? (row, frame) : nil
        }
        let steady = candidates.filter { !$0.row.resizesItself }
        guard let chosen = steady.first(where: { $0.frame.minY >= visible.minY }) ?? steady.first ?? candidates.first else { return }
        anchor = Anchor(id: chosen.row.id, offset: chosen.frame.minY - visible.minY + topInParent)
    }
}

private final class ChatTranscriptStackView: NSStackView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// One line under the conversation while the agent works: what it is doing and the last line it got back.
final class ChatLiveStatusView: NSView {
    private let sign = ActivitySignView()
    let activityLabel = WorkspaceTheme.label("", size: 12.5, color: WorkspaceTheme.muted)
    let outputLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        setAccessibilityIdentifier("chatable.liveStatus")
        outputLabel.font = WorkspaceTheme.mono(11)
        outputLabel.alphaValue = 0.75
        for (label, priority) in [(activityLabel, NSLayoutConstraint.Priority.defaultLow), (outputLabel, .init(200))] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(priority, for: .horizontal)
        }
        let row = NSStackView(views: [sign, activityLabel, outputLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(isRunning: Bool, hasText: Bool, activity: String?, output: String?) {
        isHidden = !isRunning
        sign.sign = isRunning ? .working : .none
        guard isRunning else { return }
        activityLabel.stringValue = activity?.nilIfBlank?.singleLine ?? (hasText ? "" : "Réflexion…")
        activityLabel.isHidden = activityLabel.stringValue.isEmpty
        let lastLine = output?.components(separatedBy: .newlines).last { $0.nilIfBlank != nil }
        outputLabel.stringValue = lastLine?.nilIfBlank ?? ""
        outputLabel.isHidden = outputLabel.stringValue.isEmpty
    }
}

extension String {
    var singleLine: String {
        components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
