import Foundation

enum CodexTerminalTitle {
    /// Codex's default title combines optional activity and thread name with the project.
    /// A title containing only activity and the project does not name a conversation.
    static func conversation(in terminalTitle: String, project: String) -> String? {
        var title = terminalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.hasPrefix("● ") { title = String(title.dropFirst(2)) }
        for prefix in ["[ ! ] Action Required | ", "[ . ] Action Required | ", "Action Required | "]
            where title.hasPrefix(prefix) {
            title = String(title.dropFirst(prefix.count))
            break
        }
        if let scalar = title.unicodeScalars.first, (0x2800...0x28ff).contains(scalar.value) {
            title = String(title.dropFirst()).trimmingCharacters(in: .whitespaces)
            if title.hasPrefix("| ") { title = String(title.dropFirst(2)) }
        }
        guard let separator = title.range(of: " | ", options: .backwards) else { return nil }
        let context = title[separator.upperBound...]
        let projectName = project.count > 24 ? String(project.prefix(21)) + "..." : project
        guard context == project || context == projectName else { return nil }
        let name = title[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "codex", UUID(uuidString: name) == nil else { return nil }
        return name
    }
}
