import AppKit

/// Provider mark and a ring of remaining allowance, with details kept in its menu.
final class AgentUsageButton: NSButton {
    let agent: SessionAgent
    private(set) var usage = AgentUsageState()
    var onRefresh: (() -> Void)?
    private let mark: NSImage?

    init(agent: SessionAgent) {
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

    required init?(coder: NSCoder) { nil }

    func update(_ state: AgentUsageState) {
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

    override var intrinsicContentSize: NSSize { NSSize(width: 54, height: 32) }

    override func draw(_ dirtyRect: NSRect) {
        let remaining = usage.snapshot?.remainingPercent()
        let color: NSColor = remaining.map { $0 <= 10 ? .systemOrange : WorkspaceTheme.text } ?? WorkspaceTheme.muted
        if isHighlighted {
            WorkspaceTheme.selected.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let iconRect = NSRect(x: 2, y: bounds.midY - 7, width: 14, height: 14)
        if let mark {
            if agent == .codex {
                let tinted = NSImage(size: iconRect.size, flipped: false) { rect in
                    mark.draw(in: rect)
                    WorkspaceTheme.text.setFill()
                    rect.fill(using: .sourceIn)
                    return true
                }
                tinted.draw(in: iconRect)
            } else { mark.draw(in: iconRect) }
        } else {
            (agent == .codex ? "✧" : "✳").draw(in: iconRect, withAttributes: [.font: WorkspaceTheme.ui(12), .foregroundColor: color])
        }
        let ring = NSRect(x: 22, y: bounds.midY - 14, width: 28, height: 28)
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
        let label = (remaining.map { "\($0)%" } ?? "–") as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: WorkspaceTheme.mono(8, weight: .medium), .foregroundColor: color]
        let size = label.size(withAttributes: attributes)
        label.draw(at: NSPoint(x: ring.midX - size.width / 2, y: ring.midY - size.height / 2), withAttributes: attributes)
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
