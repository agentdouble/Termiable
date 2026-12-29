import Foundation
import SQLite3

/// Model and effort an agent really ran with, as opposed to what it was asked for.
public struct AgentModelUse: Equatable, Sendable {
    public let model: String
    public let effort: String?

    public init(model: String, effort: String? = nil) {
        self.model = model
        self.effort = effort
    }
}

/// Reads the last model used in a conversation from the session each CLI keeps on disk.
/// `nil` whenever the session does not say: nothing is guessed.
public struct AgentSessionModelStore {
    private let claudeHome: URL
    private let codexHome: URL
    private let agyHome: URL
    private let openCodeDataHome: URL
    private let piHome: URL

    /// `home` replaces the user's folder in tests, along with the locations taken from the environment.
    public init(home: URL? = nil) {
        func folder(_ variable: String, _ path: String) -> URL {
            if home == nil, let configured = ProcessInfo.processInfo.environment[variable], configured.hasPrefix("/") {
                return URL(fileURLWithPath: configured, isDirectory: true)
            }
            return (home ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(path, isDirectory: true)
        }
        claudeHome = folder("CLAUDE_CONFIG_DIR", ".claude")
        codexHome = folder("CODEX_HOME", ".codex")
        agyHome = folder("AGY_DATA_DIR", ".gemini/antigravity-cli")
        if home == nil, let xdgData = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], xdgData.hasPrefix("/") {
            openCodeDataHome = URL(fileURLWithPath: xdgData, isDirectory: true).appendingPathComponent("opencode", isDirectory: true)
        } else {
            openCodeDataHome = (home ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(".local/share/opencode", isDirectory: true)
        }
        piHome = folder("PI_CODING_AGENT_DIR", ".pi/agent")
    }

    public func lastUse(agent: SessionAgent, conversationID: String) -> AgentModelUse? {
        switch agent {
        case .claude:
            guard let id = UUID(uuidString: conversationID)?.uuidString.lowercased() else { return nil }
            return claude(id)
        case .codex:
            guard let id = UUID(uuidString: conversationID)?.uuidString.lowercased() else { return nil }
            return codex(id)
        case .agy:
            guard let id = UUID(uuidString: conversationID)?.uuidString.lowercased() else { return nil }
            return agy(id)
        case .opencode:
            let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
            return opencode(trimmed)
        case .pi:
            let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }) else { return nil }
            return pi(trimmed)
        }
    }

    // MARK: Claude

    private func claude(_ id: String) -> AgentModelUse? {
        let projects = claudeHome.appendingPathComponent("projects", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        guard let file = folders.lazy.map({ $0.appendingPathComponent("\(id).jsonl") })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }),
            let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        // The last answer is almost always near the end of a session that can weigh hundreds of megabytes.
        for length in [UInt64(1 << 20), 1 << 25] {
            guard (try? handle.seek(toOffset: size > length ? size - length : 0)) != nil,
                  let data = try? handle.readToEnd() else { return nil }
            if let use = Self.claudeUse(in: data) { return use }
            if size <= length { break }
        }
        return nil
    }

    static func claudeUse(in session: Data) -> AgentModelUse? {
        for line in session.split(separator: UInt8(ascii: "\n")).reversed() {
            guard line.range(of: Data(#""assistant""#.utf8)) != nil,
                  let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  json["type"] as? String == "assistant", json["isSidechain"] as? Bool != true,
                  let model = (json["message"] as? [String: Any])?["model"] as? String,
                  // Written by the CLI itself, for its error messages.
                  !model.isEmpty, model != "<synthetic>" else { continue }
            return AgentModelUse(model: model, effort: json["effort"] as? String)
        }
        return nil
    }

    // MARK: Codex

    private func codex(_ id: String) -> AgentModelUse? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: codexHome.path)) ?? []
        let databases = files.compactMap { file -> (file: String, version: Int)? in
            guard file.hasPrefix("state_"), file.hasSuffix(".sqlite"), let version = Int(file.dropFirst(6).dropLast(7)) else { return nil }
            return (file, version)
        }.sorted { $0.version > $1.version }
        for database in databases {
            let rows = Self.rows(
                in: codexHome.appendingPathComponent(database.file),
                query: "SELECT model, reasoning_effort FROM threads WHERE id = '\(id)'"
            )
            guard let row = rows.first, let model = row[0].map({ String(decoding: $0, as: UTF8.self) }), !model.isEmpty else { continue }
            return AgentModelUse(model: model, effort: row[1].map { String(decoding: $0, as: UTF8.self) })
        }
        return nil
    }

    // MARK: AGY

    private func agy(_ id: String) -> AgentModelUse? {
        let database = agyHome.appendingPathComponent("conversations/\(id).db")
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }
        // Only the generations carrying the whole request name the model precisely.
        let rows = Self.rows(in: database, query: "SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 200") { row in
            row[0].flatMap(Self.agyModel) != nil
        }
        return rows.last?[0].flatMap(Self.agyModel).map { AgentModelUse(model: $0) }
    }

    /// The model identifier is field 28 of the request, right before field 30: `E2 01 <length> <identifier> F2 01`.
    static func agyModel(in generation: Data) -> String? {
        let bytes = [UInt8](generation)
        guard bytes.count > 5 else { return nil }
        let isIdentifier: (UInt8) -> Bool = { byte in
            (97...122).contains(byte) || (48...57).contains(byte) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".")
        }
        var found: String?
        for start in 0..<(bytes.count - 4) where bytes[start] == 0xE2 && bytes[start + 1] == 0x01 {
            let length = Int(bytes[start + 2])
            let end = start + 3 + length
            guard (4..<128).contains(length), end + 1 < bytes.count, bytes[end] == 0xF2, bytes[end + 1] == 0x01,
                  bytes[(start + 3)..<end].allSatisfy(isIdentifier) else { continue }
            found = String(decoding: bytes[(start + 3)..<end], as: UTF8.self)
        }
        return found
    }

    // MARK: OpenCode

    private func opencode(_ id: String) -> AgentModelUse? {
        let database = openCodeDataHome.appendingPathComponent("opencode.db")
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }
        let rows = Self.rows(
            in: database,
            query: "SELECT data FROM message WHERE session_id = '\(id)' ORDER BY time_created DESC LIMIT 50"
        ) { row in
            row[0].flatMap(Self.openCodeUse) != nil
        }
        return rows.last?[0].flatMap(Self.openCodeUse)
    }

    static func openCodeUse(in data: Data) -> AgentModelUse? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["role"] as? String) == "assistant",
              let modelID = (json["modelID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !modelID.isEmpty else { return nil }
        let providerID = (json["providerID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullModel = (providerID?.isEmpty == false && !modelID.contains("/")) ? "\(providerID!)/\(modelID)" : modelID
        let variant = (json["variant"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentModelUse(model: fullModel, effort: variant?.isEmpty == false ? variant : nil)
    }

    // MARK: Pi

    private func pi(_ id: String) -> AgentModelUse? {
        let sessions = piHome.appendingPathComponent("sessions", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? []
        let suffix = "_\(id).jsonl"
        let exact = "\(id).jsonl"
        var target: URL?
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            if let match = files.first(where: { $0.lastPathComponent.hasSuffix(suffix) || $0.lastPathComponent == exact }) {
                target = match
                break
            }
        }
        guard let file = target, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        for length in [UInt64(1 << 20), 1 << 25] {
            guard (try? handle.seek(toOffset: size > length ? size - length : 0)) != nil,
                  let data = try? handle.readToEnd() else { return nil }
            if let use = Self.piUse(in: data) { return use }
            if size <= length { break }
        }
        return nil
    }

    static func piUse(in session: Data) -> AgentModelUse? {
        var foundModel: String?
        var foundEffort: String?
        for line in session.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = json["type"] as? String else { continue }
            if foundEffort == nil, type == "thinking_level_change",
               let level = (json["thinkingLevel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !level.isEmpty {
                foundEffort = level
            }
            if foundModel == nil {
                if type == "message",
                   let message = json["message"] as? [String: Any],
                   (message["role"] as? String) == "assistant",
                   let model = (message["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !model.isEmpty {
                    let provider = (message["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    foundModel = (provider?.isEmpty == false && !model.contains("/")) ? "\(provider!)/\(model)" : model
                } else if type == "model_change",
                          let model = (json["modelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !model.isEmpty {
                    let provider = (json["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    foundModel = (provider?.isEmpty == false && !model.contains("/")) ? "\(provider!)/\(model)" : model
                }
            }
            if foundModel != nil && foundEffort != nil { break }
        }
        guard let foundModel else { return nil }
        return AgentModelUse(model: foundModel, effort: foundEffort)
    }

    // MARK: SQLite

    /// Rows read until `stop` accepts one, which is then the last returned.
    private static func rows(in url: URL, query: String, until stop: ([Data?]) -> Bool = { _ in false }) -> [[Data?]] {
        // Once its last writer has quit, a WAL database can only be read as immutable.
        for suffix in ["?mode=ro", "?immutable=1"] {
            var database: OpaquePointer?
            defer { sqlite3_close(database) }
            guard sqlite3_open_v2(url.absoluteString + suffix, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { continue }
            sqlite3_busy_timeout(database, 150)
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { continue }
            defer { sqlite3_finalize(statement) }
            var rows: [[Data?]] = []
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                let row = (0..<sqlite3_column_count(statement)).map { column -> Data? in
                    sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column))) }
                }
                rows.append(row)
                if stop(row) { return rows }
                step = sqlite3_step(statement)
            }
            if step == SQLITE_DONE { return rows }
        }
        return []
    }
}
