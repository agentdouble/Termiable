import AppUI
import AppKit

/// Provider name above the share of its allowance already used; details live in the tooltip and menu.
public final class AgentUsageButton: NSButton {
    public let agent: SessionAgent
    public private(set) var usage = AgentUsageState()
    public var onRefresh: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var hovered = false { didSet { needsDisplay = true } }

    public init(agent: SessionAgent) {
        self.agent = agent
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(showUsage)
        setAccessibilityLabel("Quota \(agent.title)")
        update(AgentUsageState())
    }

    public required init?(coder: NSCoder) { nil }

    public func update(_ state: AgentUsageState) {
        usage = state
        let remaining = state.snapshot?.remainingPercent()
        var lines = [agent.title]
        if let snapshot = state.snapshot {
            lines += snapshot.currentWindows().map { "\($0.title) : \(100 - $0.remainingPercent) % utilisés" }
        }
        if let error = state.error { lines.append(error) }
        if remaining == nil && state.error == nil { lines.append(state.isRefreshing ? "Actualisation…" : "Quota indisponible") }
        toolTip = lines.joined(separator: "\n")
        setAccessibilityValue(remaining.map { "\(100 - $0) % utilisés" } ?? "Indisponible")
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: 42, height: 28) }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }

    public override func mouseEntered(with event: NSEvent) { hovered = true }
    public override func mouseExited(with event: NSEvent) { hovered = false }

    public override func draw(_ dirtyRect: NSRect) {
        let used = usage.snapshot?.remainingPercent().map { 100 - $0 }
        if hovered || isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let name = (agent == .agy ? "AGY" : agent.title) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(10), .paragraphStyle: paragraph,
            .foregroundColor: hovered ? WorkspaceTheme.text : WorkspaceTheme.muted,
        ]
        // NSButton draws in flipped coordinates: the name sits above the bar.
        name.draw(in: NSRect(x: 0, y: 4, width: bounds.width, height: 13), withAttributes: attributes)
        let track = NSRect(x: bounds.midX - 14, y: 20, width: 28, height: 4)
        WorkspaceTheme.text.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        guard let used, used > 0 else { return }
        (used >= 90 ? WorkspaceTheme.attention : WorkspaceTheme.text).setFill()
        let width = max(4, track.width * CGFloat(used) / 100)
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: width, height: track.height),
                     xRadius: 2, yRadius: 2).fill()
    }

    @objc private func showUsage() {
        update(usage)
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        func line(_ text: String) { let item = NSMenuItem(title: text, action: nil, keyEquivalent: ""); menu.addItem(item) }
        line("Quota \(agent.title)")
        let windows = usage.snapshot?.currentWindows() ?? []
        for window in windows {
            menu.addItem(.separator())
            line("\(window.title) : \(100 - window.remainingPercent) % utilisés")
            if let reset = window.resetsAt {
                line("Réinitialisation le \(reset.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        if windows.isEmpty { line("Quota indisponible") }
        if let error = usage.error { line(error) }
        if let snapshot = usage.snapshot {
            line("Actualisé à \(snapshot.capturedAt.formatted(date: .omitted, time: .shortened))")
        }
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: usage.isRefreshing ? "Actualisation…" : "Actualiser", action: #selector(refreshUsage), keyEquivalent: "")
        refresh.target = self
        refresh.isEnabled = !usage.isRefreshing
        menu.autoenablesItems = false
        // Information rows remain readable rather than appearing as unavailable actions.
        menu.addItem(refresh)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 5), in: self)
    }

    @objc private func refreshUsage() { onRefresh?() }
}
