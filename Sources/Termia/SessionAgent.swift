/// Canonical agent identities, independent of their current activity state.
enum SessionAgent: String, CaseIterable, Codable {
    case codex, claude, agy

    static let usageProviders: [Self] = [.codex, .claude, .agy]

    init?(application: String) {
        switch application {
        case "codex": self = .codex
        case "claude", "claude-code": self = .claude
        case "antigravity": self = .agy
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .agy: return "AGY"
        }
    }

    var programApplication: String {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude"
        case .agy: return "antigravity"
        }
    }
}
