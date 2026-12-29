import AppKit

/// Small, cached provider marks beside a session's title.
public final class SessionAgentIcons: NSStackView {
    public static let size: CGFloat = 14
    private static let gap: CGFloat = 4
    private var agents: [SessionAgent] = []
    private static let images: [SessionAgent: NSImage] = {
        var images: [SessionAgent: NSImage] = [:]
        for agent in SessionAgent.allCases {
            if let url = Bundle.main.url(forResource: agent.rawValue, withExtension: "pdf", subdirectory: "AgentIcons"),
               let image = NSImage(contentsOf: url) {
                image.isTemplate = isTemplate(agent)
                images[agent] = image
            } else if let fallback = fallbackImage(for: agent) {
                images[agent] = fallback
            }
        }
        return images
    }()

    public static func image(for agent: SessionAgent) -> NSImage? {
        images[agent]
    }

    public static func isTemplate(_ agent: SessionAgent) -> Bool {
        agent != .claude
    }

    private static func fallbackImage(for agent: SessionAgent) -> NSImage? {
        switch agent {
        case .agy:
            let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            image?.isTemplate = true
            return image
        case .opencode:
            return drawVectorTemplate { rect in
                // OpenCode geometric nested-frame mark (24x24 space)
                let scale = min(rect.width, rect.height) / 24.0
                let transform = NSAffineTransform()
                transform.scale(by: scale)
                let outer = NSBezierPath()
                outer.appendRect(NSRect(x: 3, y: 2, width: 18, height: 20))
                outer.appendRect(NSRect(x: 7, y: 6, width: 10, height: 12))
                outer.windingRule = .evenOdd
                outer.transform(using: transform as AffineTransform)
                NSColor.black.setFill()
                outer.fill()
                let inner = NSBezierPath(rect: NSRect(x: 9, y: 6, width: 6, height: 6))
                inner.transform(using: transform as AffineTransform)
                NSColor.black.withAlphaComponent(0.55).setFill()
                inner.fill()
            }
        case .pi:
            return drawVectorTemplate { rect in
                // Crisp mathematical pi mark (24x24 space, AppKit bottom-left origin)
                let scale = min(rect.width, rect.height) / 24.0
                let transform = NSAffineTransform()
                transform.scale(by: scale)
                let path = NSBezierPath()
                // Top horizontal bar
                path.appendRoundedRect(NSRect(x: 3.5, y: 17.2, width: 17.0, height: 2.8), xRadius: 1.2, yRadius: 1.2)
                // Left leg
                path.appendRoundedRect(NSRect(x: 7.2, y: 4.0, width: 2.8, height: 14.5), xRadius: 1.2, yRadius: 1.2)
                // Right leg with slight curve at bottom
                let right = NSBezierPath()
                right.move(to: NSPoint(x: 15.2, y: 18.2))
                right.line(to: NSPoint(x: 15.2, y: 7.2))
                right.curve(to: NSPoint(x: 18.2, y: 5.4), controlPoint1: NSPoint(x: 15.2, y: 5.3), controlPoint2: NSPoint(x: 16.4, y: 5.1))
                right.lineWidth = 2.8
                right.lineCapStyle = .round
                right.lineJoinStyle = .round
                path.transform(using: transform as AffineTransform)
                right.transform(using: transform as AffineTransform)
                NSColor.black.setFill()
                NSColor.black.setStroke()
                path.fill()
                right.stroke()
            }
        case .codex, .claude:
            return nil
        }
    }

    private static func drawVectorTemplate(_ draw: @escaping (NSRect) -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { rect in
            draw(rect)
            return true
        }
        image.isTemplate = true
        return image
    }

    public init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = Self.gap
        isHidden = true
    }

    public required init?(coder: NSCoder) { nil }

    public var contentWidth: CGFloat {
        CGFloat(agents.count) * Self.size + CGFloat(max(0, agents.count - 1)) * Self.gap
    }

    public func update(_ agents: [SessionAgent]) {
        guard self.agents != agents else { return }
        self.agents = agents
        for view in arrangedSubviews { view.removeFromSuperview() }
        for agent in agents {
            let icon = NSImageView()
            icon.image = Self.images[agent]
            icon.imageScaling = .scaleProportionallyDown
            if Self.isTemplate(agent) { icon.contentTintColor = .labelColor }
            icon.toolTip = agent.title
            icon.setAccessibilityLabel("Agent : \(agent.title)")
            icon.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(icon)
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: Self.size),
                icon.heightAnchor.constraint(equalToConstant: Self.size),
            ])
        }
        isHidden = agents.isEmpty
    }
}
