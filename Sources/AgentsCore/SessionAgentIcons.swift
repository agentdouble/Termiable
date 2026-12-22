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
            } else if agent == .agy {
                images[agent] = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            }
        }
        return images
    }()

    public static func image(for agent: SessionAgent) -> NSImage? {
        images[agent]
    }

    public static func isTemplate(_ agent: SessionAgent) -> Bool {
        agent == .codex || agent == .agy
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
            if agent == .codex || agent == .agy { icon.contentTintColor = .labelColor }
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
