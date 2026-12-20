import AppUI
import AppKit

/// Provider mark inside its allowance ring; hovering reveals the remaining percentage.
public final class AgentUsageButton: NSButton {
    public let agent: SessionAgent
    public private(set) var usage = AgentUsageState()
    public var onRefresh: (() -> Void)?
    private let mark: NSImage?
    private var tracking: NSTrackingArea?
    private var hovered = false { didSet { needsDisplay = true } }

    public init(agent: SessionAgent) {
        self.agent = agent
        mark = Bundle.main.url(forResource: agent.rawValue, withExtension: "pdf", subdirectory: "AgentIcons")
            .flatMap(NSImage.init(contentsOf:))
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(showUsage)
        setAccessibilityLabel("\(agent.title) usage remaining")
        update(AgentUsageState())
    }

    public required init?(coder: NSCoder) { nil }

    public func update(_ state: AgentUsageState) {
        usage = state
        let remaining = state.snapshot?.remainingPercent()
        var lines = [agent.title]
        if let snapshot = state.snapshot {
            lines += snapshot.currentWindows().map { "\($0.title): \($0.remainingPercent)% remaining" }
        }
        if let error = state.error { lines.append(error) }
        if remaining == nil && state.error == nil { lines.append(state.isRefreshing ? "Refreshing…" : "Usage unavailable") }
        toolTip = lines.joined(separator: "\n")
        setAccessibilityValue(remaining.map { "\($0)% remaining" } ?? "Unavailable")
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 32) }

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
        let remaining = usage.snapshot?.remainingPercent()
        let color: NSColor = remaining.map { $0 <= 10 ? .systemOrange : WorkspaceTheme.text } ?? WorkspaceTheme.muted
        if isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let ring = NSRect(x: bounds.midX - 14, y: bounds.midY - 14, width: 28, height: 28)
        let track = NSBezierPath(ovalIn: ring)
        track.lineWidth = 2
        WorkspaceTheme.text.withAlphaComponent(0.2).setStroke()
        track.stroke()
        if let remaining, remaining > 0 {
            let arc = NSBezierPath()
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            arc.appendArc(withCenter: NSPoint(x: ring.midX, y: ring.midY), radius: 14,
                          startAngle: 90, endAngle: 90 - CGFloat(remaining) * 3.6, clockwise: true)
            color.setStroke()
            arc.stroke()
        }
        if hovered {
            let label = (remaining.map { "\($0)%" } ?? "–") as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: WorkspaceTheme.mono(8, weight: .medium), .foregroundColor: color,
            ]
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: ring.midX - size.width / 2, y: ring.midY - size.height / 2), withAttributes: attributes)
            return
        }
        let iconRect = NSRect(x: ring.midX - 8, y: ring.midY - 8, width: 16, height: 16)
        if let mark {
            if agent == .codex || agent == .agy {
                let tinted = NSImage(size: iconRect.size, flipped: false) { rect in
                    mark.draw(in: rect)
                    WorkspaceTheme.text.setFill()
                    rect.fill(using: .sourceIn)
                    return true
                }
                tinted.draw(in: iconRect)
            } else { mark.draw(in: iconRect) }
        } else {
            let glyph: NSString
            switch agent {
            case .codex: glyph = "✧"
            case .claude: glyph = "✳"
            case .agy: glyph = "✦"
            }
            let attributes: [NSAttributedString.Key: Any] = [.font: WorkspaceTheme.ui(12), .foregroundColor: color]
            let size = glyph.size(withAttributes: attributes)
            glyph.draw(at: NSPoint(x: ring.midX - size.width / 2, y: ring.midY - size.height / 2), withAttributes: attributes)
        }
    }

    @objc private func showUsage() {
        update(usage)
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        func line(_ text: String) { let item = NSMenuItem(title: text, action: nil, keyEquivalent: ""); menu.addItem(item) }
        line("\(agent.title) · Remaining")
        let windows = usage.snapshot?.currentWindows() ?? []
        for window in windows {
            menu.addItem(.separator())
            line("\(window.title)     \(window.remainingPercent)%")
            if let reset = window.resetsAt {
                line("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        if windows.isEmpty { line("Usage unavailable") }
        if let error = usage.error { line(error) }
        if let snapshot = usage.snapshot {
            line("Updated \(snapshot.capturedAt.formatted(date: .omitted, time: .shortened))")
        }
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: usage.isRefreshing ? "Refreshing…" : "Refresh", action: #selector(refreshUsage), keyEquivalent: "")
        refresh.target = self
        refresh.isEnabled = !usage.isRefreshing
        menu.autoenablesItems = false
        // Information rows remain readable rather than appearing as unavailable actions.
        menu.addItem(refresh)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 5), in: self)
    }

    @objc private func refreshUsage() { onRefresh?() }
}
