import Foundation
enum ClaudeCodeIntegration {
    static func conversation(in terminalTitle: String) -> String? {
        guard terminalTitle.hasPrefix("✳ ") else { return nil }
        let name = terminalTitle.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "Claude Code", name != "Claude" else { return nil }
        return name
    }
}
