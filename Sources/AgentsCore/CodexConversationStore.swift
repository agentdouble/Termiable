import Foundation
import SQLite3

/// Reads only the row for a thread identifier announced by Codex in the terminal title.
public struct CodexConversationStore {
    private let home: URL

    public init(home: URL? = nil) {
        let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        self.home = home ?? configuredHome ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    }

    private var databases: [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        return files.compactMap { file -> (file: String, version: Int)? in
            guard file.hasPrefix("state_"), file.hasSuffix(".sqlite"),
                  let version = Int(file.dropFirst(6).dropLast(7)) else { return nil }
            return (file, version)
        }.sorted { $0.version > $1.version }.map { home.appendingPathComponent($0.file) }
    }

    public func title(for thread: UUID) -> String? {
        for database in databases {
            if let title = readTitle(in: database, thread: thread) { return title }
        }
        return nil
    }

    /// Codex 0.169 truncates the session-id title item. Resolve only a unique UUID prefix.
    public func thread(matching prefix: String) -> UUID? {
        guard CodexTerminalTitle.isThreadPrefix(prefix) else { return nil }
        var matches = Set<UUID>()
        for url in databases {
            let rows = readValues(in: url, query: "SELECT id FROM threads WHERE id >= ?1 AND id < ?1 || 'g' LIMIT 2",
                                  parameter: prefix)
            matches.formUnion(rows.compactMap { UUID(uuidString: $0) })
            if matches.count > 1 { return nil }
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func readTitle(in url: URL, thread: UUID) -> String? {
        let query = """
        SELECT substr(COALESCE(NULLIF(title, ''), first_user_message), 1, 240)
        FROM threads WHERE id = ?
        """
        guard let raw = readValues(in: url, query: query, parameter: thread.uuidString.lowercased()).first else { return nil }
        let cleaned = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .filter { !$0.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) }
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > 64 ? String(cleaned.prefix(61)) + "..." : cleaned
    }

    private func readValues(in url: URL, query: String, parameter: String) -> [String] {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(database, 150)
        return parameter.withCString { identifier in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, identifier, -1, nil) == SQLITE_OK else { return [] }
            var values: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) {
                values.append(String(cString: text))
            }
            return values
        }
    }
}
