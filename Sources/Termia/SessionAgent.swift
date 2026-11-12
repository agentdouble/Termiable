/// Canonical agent identities, independent of their current activity state.
enum SessionAgent: String, CaseIterable {
    case codex, claude

    init?(application: String) {
        switch application {
        case "codex": self = .codex
        case "claude", "claude-code": self = .claude
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        }
    }
}
