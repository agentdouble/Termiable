import AgentsCore
import AppKit
import AppUI
import RemoteSSH

/// How a worker reads on screen, shared by the active bar, the closed list, the inspector and the chat cards.
extension CTOWorkerRecord {
    var statusTitle: String {
        switch status {
        case .running: return "En cours"
        case .done: return "Terminé"
        case .error: return "Erreur"
        case .cancelled: return "Arrêté"
        }
    }

    var statusColor: NSColor {
        switch status {
        case .running: return WorkspaceTheme.accent
        case .done: return .systemGreen
        case .error: return WorkspaceTheme.attention
        case .cancelled: return WorkspaceTheme.muted
        }
    }

    var sign: ActivitySign {
        switch status {
        case .running: return .working
        case .error: return .waiting
        case .cancelled: return .paused
        case .done: return .none
        }
    }

    /// Project folder, unless the worker's name already says it.
    var projectName: String? {
        let path = relativePath == "." ? directory : relativePath
        let project = RemotePath.lastComponent(of: path)
        return project.isEmpty || name.localizedCaseInsensitiveContains(project) ? nil : project
    }

    /// The one line under the name: what it is doing, or why it needs the user.
    var headline: String {
        let detail: String
        switch status {
        case .running: detail = liveActivity?.nilIfBlank ?? "En cours…"
        case .error: detail = lastError?.nilIfBlank?.firstLine ?? statusTitle
        case .cancelled: detail = lastError?.nilIfBlank?.firstLine ?? statusTitle
        case .done: detail = lastSummary.nilIfBlank?.firstLine ?? statusTitle
        }
        return [projectName, detail].compactMap { $0 }.joined(separator: " · ")
    }

    /// Agent, model, machine, folder, branch and usage.
    var metaParts: [String] {
        [agent.title, modelDisplay, connectionName?.nilIfBlank, relativePath, worktreeBranch,
         usage?.compactDisplay(agent: agent, modelHint: usedModel ?? model)].compactMap { $0 }
    }

    /// Start date of the active (or latest) turn, falling back to worker creation time.
    var activeTurnStartedAt: Date {
        turns.last?.startedAt ?? createdAt
    }

    /// Elapsed duration of the active turn: live while running, frozen once finished.
    func elapsedDuration(at now: Date = Date()) -> TimeInterval {
        let start = activeTurnStartedAt
        let end: Date = status == .running
            ? now
            : (turns.last?.finishedAt ?? closedAt ?? updatedAt)
        return max(0, end.timeIntervalSince(start))
    }

    /// Compact, human-readable elapsed duration (`0s`, `42s`, `3m 45s`, `1h 04m`).
    func elapsedDisplay(at now: Date = Date()) -> String {
        Self.formatElapsedDuration(elapsedDuration(at: now))
    }

    static func formatElapsedDuration(_ interval: TimeInterval) -> String {
        guard interval.isFinite, interval > 0 else { return "0s" }
        let totalSeconds = Int(interval)
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        if totalSeconds < 3600 {
            let minutes = totalSeconds / 60
            let seconds = totalSeconds % 60
            return String(format: "%dm %02ds", minutes, seconds)
        }
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        return String(format: "%dh %02dm", hours, minutes)
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// First line of content: Markdown headings say little, and marks are dropped.
    var firstLine: String {
        let lines = split(whereSeparator: \.isNewline).map(String.init).filter { $0.nilIfBlank != nil }
        let line = lines.first { !$0.hasPrefix("#") } ?? lines.first ?? self
        return String(line.drop { "#*->• ".contains($0) }).replacingOccurrences(of: "**", with: "")
    }
}

/// A rounded surface that acts as one button, except where it carries buttons of its own.
class CTOWorkerSurface: NSView {
    var onPress: (() -> Void)?
    private(set) var isHovered = false { didSet { hoverChanged() } }
    private var tracking: NSTrackingArea?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    func hoverChanged() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }
}
