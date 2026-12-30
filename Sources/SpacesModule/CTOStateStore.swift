import ChatableModule
import Foundation

/// Complete atomic snapshot of the unique per-machine CTO instance.
public struct CTOPersistedState: Codable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// CTO conversation metadata (id, agent, title, CLI conversationIDs, overrides, enabled projects,
    /// screen access, worker settings) and extra non-project folders shown in the CTO sidebar.
    public var workspace: CTOWorkspace
    /// Snapshot of the CTO transcript (messages, threadID, usage, activeRemoteRun, CTO workers).
    /// Persisted atomically alongside `workspace` so CTO state, messages, and workers never drift apart.
    public var transcript: ChatableTranscriptDocument?
    public var updatedAt: Date

    public init(
        version: Int = CTOPersistedState.currentVersion,
        workspace: CTOWorkspace,
        transcript: ChatableTranscriptDocument? = nil,
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.workspace = workspace
        self.transcript = transcript
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case version, workspace, transcript, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        workspace = try container.decode(CTOWorkspace.self, forKey: .workspace)
        transcript = try container.decodeIfPresent(ChatableTranscriptDocument.self, forKey: .transcript)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

/// Atomic persistence store for the single CTO per machine/channel under `<appSupport>/<bundleID>/cto.json`.
public struct CTOStateStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public init(workspaceStore: WorkspaceStore) {
        self.url = Self.defaultURL(for: workspaceStore)
    }

    public static func defaultURL(for workspaceStore: WorkspaceStore) -> URL {
        workspaceStore.url
            .deletingLastPathComponent()
            .appendingPathComponent("cto.json")
    }

    public var exists: Bool {
        StateFileWriter.shared.flush(url)
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Loads the persisted CTO state, or returns `nil` if `cto.json` does not exist yet.
    public func load() throws -> CTOPersistedState? {
        StateFileWriter.shared.flush(url)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode(CTOPersistedState.self, from: data) {
            return decoded
        }
        return try JSONDecoder().decode(CTOPersistedState.self, from: data)
    }

    /// Writes the full CTO state atomically so a crash or kill never leaves a partial JSON file.
    public func save(_ state: CTOPersistedState) throws {
        try StateFileWriter.shared.perform(replacing: url) { try write(state) }
    }

    /// Same as `save`, without making the main thread wait for the encoding or the disk.
    public func saveLater(_ state: CTOPersistedState) {
        StateFileWriter.shared.schedule(url) { try write(state) }
    }

    private func write(_ state: CTOPersistedState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)
        try data.write(to: url, options: .atomic)
    }

    public func remove() {
        StateFileWriter.shared.perform(replacing: url) { try? FileManager.default.removeItem(at: url) }
    }
}
