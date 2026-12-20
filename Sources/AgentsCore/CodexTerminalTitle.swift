import Foundation

public enum CodexTerminalTitle {
    public enum Conversation: Equatable {
        case name(String)
        case thread(UUID)
        case threadPrefix(String)
    }

    public static func projectNames(for path: String) -> Set<String> {
        let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var directory = folder
        var names: Set<String> = [folder.lastPathComponent]
        while directory.path != "/" {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) {
                names.insert(directory.lastPathComponent)
                break
            }
            directory.deleteLastPathComponent()
        }
        return names.union(names.filter { $0.count > 24 }.map { String($0.prefix(21)) + "..." })
    }

    public static func conversation(in terminalTitle: String, projectNames: Set<String>) -> Conversation? {
        var title = terminalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        // The bundled command selects a fixed title layout for this invocation.
        if title.hasPrefix("codex | ") {
            let thread = String(title.dropFirst("codex | ".count))
            if let id = UUID(uuidString: thread) { return .thread(id) }
            if thread.hasSuffix("...") {
                let prefix = String(thread.dropLast(3)).lowercased()
                if isThreadPrefix(prefix) { return .threadPrefix(prefix) }
            }
            return thread.isEmpty || projectNames.contains(thread) ? nil : .name(thread)
        }

        // The default layout includes the repository name, even when started in a subdirectory.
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
        guard projectNames.contains(String(context)) else { return nil }
        let name = title[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "codex", UUID(uuidString: name) == nil else { return nil }
        return .name(name)
    }

    public static func isThreadPrefix(_ prefix: String) -> Bool {
        let template = "00000000-0000-0000-0000-000000000000"
        guard (24..<36).contains(prefix.count) else { return false }
        return zip(prefix, template).allSatisfy { character, expected in
            expected == "-" ? character == "-" : "0123456789abcdef".contains(character)
        }
    }
}
