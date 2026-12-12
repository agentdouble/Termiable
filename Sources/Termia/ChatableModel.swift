import Foundation

/// Persisted metadata for a Chatable tab inside a workspace session.
struct ChatableTabState: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var directory: String
    var agent: SessionAgent
    var title: String?
    /// Per-agent CLI conversation/session/thread IDs so each agent can resume cleanly.
    var conversationIDs: [String: String]
    /// Per-agent explicit model overrides (`nil` = agent's own configured default).
    var modelOverrides: [String: String]
    /// Per-agent explicit reasoning effort overrides (`nil` = agent's own configured default).
    var effortOverrides: [String: String]

    init(
        id: UUID = UUID(),
        directory: String,
        agent: SessionAgent = .agy,
        title: String? = nil,
        conversationIDs: [String: String] = [:],
        modelOverrides: [String: String] = [:],
        effortOverrides: [String: String] = [:]
    ) {
        self.id = id
        self.directory = directory
        self.agent = agent
        self.title = title
        self.conversationIDs = conversationIDs
        self.modelOverrides = modelOverrides
        self.effortOverrides = effortOverrides
    }

    private enum CodingKeys: String, CodingKey {
        case id, directory, agent, title, conversationIDs, modelOverrides, effortOverrides
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        directory = try container.decode(String.self, forKey: .directory)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent) ?? .agy
        title = try container.decodeIfPresent(String.self, forKey: .title)
        conversationIDs = try container.decodeIfPresent([String: String].self, forKey: .conversationIDs) ?? [:]
        modelOverrides = try container.decodeIfPresent([String: String].self, forKey: .modelOverrides) ?? [:]
        effortOverrides = try container.decodeIfPresent([String: String].self, forKey: .effortOverrides) ?? [:]
    }

    func modelOverride(for agent: SessionAgent) -> String? {
        guard let raw = modelOverrides[agent.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    mutating func setModelOverride(_ value: String?, for agent: SessionAgent) {
        if let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            modelOverrides[agent.rawValue] = cleaned
        } else {
            modelOverrides.removeValue(forKey: agent.rawValue)
        }
    }

    func effortOverride(for agent: SessionAgent) -> String? {
        guard let raw = effortOverrides[agent.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    mutating func setEffortOverride(_ value: String?, for agent: SessionAgent) {
        if let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            effortOverrides[agent.rawValue] = cleaned
        } else {
            effortOverrides.removeValue(forKey: agent.rawValue)
        }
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

/// Image attached to a user message in Chatable, persisted locally under App Support.
struct ChatableImageAttachment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var filename: String
    var localPath: String
    var mimeType: String

    init(
        id: UUID = UUID(),
        filename: String,
        localPath: String,
        mimeType: String = "image/png"
    ) {
        self.id = id
        self.filename = filename
        self.localPath = localPath
        self.mimeType = mimeType
    }

    static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "tif", "bmp",
    ]

    static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "tif", "tiff": return "image/tiff"
        case "bmp": return "image/bmp"
        default: return "image/png"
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
    var attachments: [ChatableImageAttachment]
    var error: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        role: Role,
        agent: SessionAgent? = nil,
        text: String,
        activities: [String] = [],
        attachments: [ChatableImageAttachment] = [],
        error: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.agent = agent
        self.text = text
        self.activities = activities
        self.attachments = attachments
        self.error = error
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, agent, text, activities, attachments, error, createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(Role.self, forKey: .role)
        agent = try container.decodeIfPresent(SessionAgent.self, forKey: .agent)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        activities = try container.decodeIfPresent([String].self, forKey: .activities) ?? []
        attachments = try container.decodeIfPresent([ChatableImageAttachment].self, forKey: .attachments) ?? []
        error = try container.decodeIfPresent(String.self, forKey: .error)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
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

    var attachmentsDirectoryURL: URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("Attachments", isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    func saveAttachmentData(_ data: Data, filename: String, fileExtension: String = "png") throws -> ChatableImageAttachment {
        let dir = attachmentsDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID()
        let ext = fileExtension.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let safeExt = ext.isEmpty ? "png" : ext
        let destination = dir.appendingPathComponent("\(id.uuidString.lowercased()).\(safeExt)")
        try data.write(to: destination, options: .atomic)
        let cleanName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatableImageAttachment(
            id: id,
            filename: cleanName.isEmpty ? "image.\(safeExt)" : cleanName,
            localPath: destination.path,
            mimeType: ChatableImageAttachment.mimeType(forExtension: safeExt)
        )
    }

    func copyAttachmentFile(from sourceURL: URL) throws -> ChatableImageAttachment {
        let data = try Data(contentsOf: sourceURL)
        let ext = sourceURL.pathExtension.isEmpty ? "png" : sourceURL.pathExtension.lowercased()
        return try saveAttachmentData(data, filename: sourceURL.lastPathComponent, fileExtension: ext)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: attachmentsDirectoryURL)
    }
}
