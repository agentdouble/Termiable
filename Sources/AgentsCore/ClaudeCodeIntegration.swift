import Foundation

public enum ClaudeCodeIntegration {
    public static func conversation(in terminalTitle: String, reportedStatus: Bool) -> String? {
        let title: Substring
        if terminalTitle.hasPrefix("✳ ") || terminalTitle.hasPrefix("◐ ") {
            title = terminalTitle.dropFirst(2)
        } else if reportedStatus {
            // Claude can drop the title glyph with either native status or the bundled hooks.
            title = terminalTitle[...]
        } else {
            return nil
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "Claude Code", name != "Claude" else { return nil }
        return name
    }
}
