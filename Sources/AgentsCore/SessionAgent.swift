import Foundation

/// Canonical agent identities, independent of their current activity state.
public enum SessionAgent: String, CaseIterable, Codable, Sendable {
    case codex, claude, agy, opencode, pi

    public static let usageProviders: [Self] = [.codex, .claude, .agy]

    public init?(application: String) {
        switch application {
        case "codex": self = .codex
        case "claude", "claude-code": self = .claude
        case "antigravity": self = .agy
        case "opencode": self = .opencode
        case "pi", "pi-coding-agent": self = .pi
        default: return nil
        }
    }

    public var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .agy: return "AGY"
        case .opencode: return "OpenCode"
        case .pi: return "Pi"
        }
    }

    public var programApplication: String {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude"
        case .agy: return "antigravity"
        case .opencode: return "opencode"
        case .pi: return "pi"
        }
    }
}

public struct SavedAgentConversation: Codable, Equatable, Sendable {
    public let agent: SessionAgent
    public let id: UUID

    public init(agent: SessionAgent, id: UUID) {
        self.agent = agent
        self.id = id
    }
}
