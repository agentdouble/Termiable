import Foundation

/// Persisted metadata for a Chatable tab inside a workspace session.
struct ChatableTabState: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var directory: String
    var agent: SessionAgent
    var title: String?
    /// Per-agent CLI conversation/session/thread IDs so each agent can resume cleanly.
    var conversationIDs: [String: String]

    init(
        id: UUID = UUID(),
        directory: String,
        agent: SessionAgent = .agy,
        title: String? = nil,
        conversationIDs: [String: String] = [:]
    ) {
        self.id = id
        self.directory = directory
        self.agent = agent
        self.title = title
        self.conversationIDs = conversationIDs
    }

    var folderName: String {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Chatable" }
        let name = URL(fileURLWithPath: trimmed).lastPathComponent
        return name.isEmpty || name == "/" ? trimmed : name
    }

    var tabTitle: String {
        if let custom = title?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return "\(agent.title) · \(folderName)"
    }

    func conversationID(for agent: SessionAgent) -> String? {
        guard let raw = conversationIDs[agent.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    mutating func setConversationID(_ id: String?, for agent: SessionAgent) {
        if let cleaned = id?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            conversationIDs[agent.rawValue] = cleaned
        } else {
            conversationIDs.removeValue(forKey: agent.rawValue)
        }
    }
}

/// One user or assistant message inside a Chatable tab transcript.
struct ChatableMessage: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Equatable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    var agent: SessionAgent?
    var text: String
    var activities: [String]
    var error: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        role: Role,
        agent: SessionAgent? = nil,
        text: String,
        activities: [String] = [],
        error: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.agent = agent
        self.text = text
        self.activities = activities
        self.error = error
        self.createdAt = createdAt
    }
}

struct ChatableTranscriptDocument: Codable, Equatable, Sendable {
    var version: Int = 1
    var messages: [ChatableMessage] = []
}

/// JSON payload emitted by `cta` via OSC 7503 (for SSH and fallback local terminals).
struct ChatableCommandPayload: Codable, Equatable, Sendable {
    let cwd: String?
    let directory: String?
    let agent: String?
    let prompt: String?
    let split: Bool?

    var resolvedDirectory: String? {
        for candidate in [cwd, directory] {
            if let cleaned = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }

    var resolvedAgent: SessionAgent? {
        guard let raw = agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        return SessionAgent(rawValue: raw) ?? SessionAgent(application: raw)
    }

    var resolvedPrompt: String? {
        guard let cleaned = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty else {
            return nil
        }
        return cleaned
    }

    static func decode(from rawJSON: String) -> ChatableCommandPayload? {
        guard let data = rawJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ChatableCommandPayload.self, from: data)
    }
}

/// Atomic per-tab transcript persistence under `<appSupport>/<bundleID>/Chatable/<tab-id>.json`.
struct ChatableTranscriptStore {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    static func directoryURL(for workspaceStore: WorkspaceStore) -> URL {
        workspaceStore.url
            .deletingLastPathComponent()
            .appendingPathComponent("Chatable", isDirectory: true)
    }

    static func url(for tabID: UUID, workspaceStore: WorkspaceStore) -> URL {
        directoryURL(for: workspaceStore)
            .appendingPathComponent("\(tabID.uuidString.lowercased()).json")
    }

    func load() -> ChatableTranscriptDocument {
        guard let data = try? Data(contentsOf: url) else {
            return ChatableTranscriptDocument()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(ChatableTranscriptDocument.self, from: data) {
            return decoded
        }
        if let fallback = try? JSONDecoder().decode(ChatableTranscriptDocument.self, from: data) {
            return fallback
        }
        return ChatableTranscriptDocument()
    }

    func save(_ document: ChatableTranscriptDocument) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try data.write(to: url, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
