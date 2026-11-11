import Foundation
import SQLite3

/// Reads only the row for a thread identifier announced by Codex in the terminal title.
struct CodexConversationStore {
    private let home: URL

    init(home: URL? = nil) {
        let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        self.home = home ?? configuredHome ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    }

    func title(for thread: UUID) -> String? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: home.path) else { return nil }
        let databases = files.compactMap { file -> (file: String, version: Int)? in
            guard file.hasPrefix("state_"), file.hasSuffix(".sqlite"),
                  let version = Int(file.dropFirst(6).dropLast(7)) else { return nil }
            return (file, version)
        }.sorted { $0.version > $1.version }
        for database in databases {
            if let title = readTitle(in: home.appendingPathComponent(database.file), thread: thread) { return title }
        }
        return nil
    }

    private func readTitle(in url: URL, thread: UUID) -> String? {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        let query = """
        SELECT substr(COALESCE(NULLIF(title, ''), first_user_message), 1, 240)
        FROM threads WHERE id = ?
        """
        return thread.uuidString.lowercased().withCString { identifier in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, identifier, -1, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            let raw = String(cString: text)
            let cleaned = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .filter { !$0.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) }
            guard !cleaned.isEmpty else { return nil }
            return cleaned.count > 64 ? String(cleaned.prefix(61)) + "..." : cleaned
        }
    }
}
