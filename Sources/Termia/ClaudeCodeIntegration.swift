import Foundation

enum ClaudeCodeIntegration {
    static func conversation(in terminalTitle: String, nativeStatus: Bool) -> String? {
        let title: Substring
        if terminalTitle.hasPrefix("✳ ") || terminalTitle.hasPrefix("◐ ") {
            title = terminalTitle.dropFirst(2)
        } else if nativeStatus {
            // Claude drops the title glyph after the terminal accepts native status.
            title = terminalTitle[...]
        } else {
            return nil
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "Claude Code", name != "Claude" else { return nil }
        return name
    }
}
