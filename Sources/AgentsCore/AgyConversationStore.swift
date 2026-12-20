import Foundation
import SQLite3

/// Reads only the summary row for the active AGY conversation ID from `conversation_summaries.db`.
public struct AgyConversationStore {
    public struct Title: Equatable {
        public let text: String
        public let isFinal: Bool

        public init(text: String, isFinal: Bool) {
            self.text = text
            self.isFinal = isFinal
        }
    }

    private let home: URL?

    public init(home: URL? = nil) {
        self.home = home
    }

    public var resolvedHome: URL {
        if let home { return home }
        if let configured = ProcessInfo.processInfo.environment["AGY_DATA_DIR"], configured.hasPrefix("/") {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
    }

    public func title(for conversationID: UUID) -> Title? {
        let databaseURL = resolvedHome.appendingPathComponent("conversation_summaries.db")
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(database, 150)
        let query = "SELECT substr(title, 1, 240), substr(preview, 1, 240) FROM conversation_summaries WHERE conversation_id = ?"
        return conversationID.uuidString.lowercased().withCString { identifier in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, identifier, -1, nil) == SQLITE_OK else { return nil }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            let rawTitle = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let rawPreview = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            if let cleaned = clean(rawTitle) { return Title(text: cleaned, isFinal: true) }
            if let cleaned = clean(rawPreview) { return Title(text: cleaned, isFinal: false) }
            return nil
        }
    }

    public func hasConversation(_ conversationID: UUID) -> Bool {
        let file = resolvedHome
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("\(conversationID.uuidString.lowercased()).db")
        return FileManager.default.fileExists(atPath: file.path)
    }

    private func clean(_ raw: String) -> String? {
        let cleaned = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .filter { !$0.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) }
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > 64 ? String(cleaned.prefix(61)) + "..." : cleaned
    }
}
