import Foundation

/// Persists the single Chat conversation history and `agy` conversation ID per workspace channel.
struct ChatStore {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    static func defaultURL(for workspaceStore: WorkspaceStore) -> URL {
        workspaceStore.url
            .deletingLastPathComponent()
            .appendingPathComponent("chat.json")
    }

    func load() throws -> ChatDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ChatDocument()
        }
        if data.isEmpty { return ChatDocument() }
        return try JSONDecoder().decode(ChatDocument.self, from: data)
    }

    func save(_ document: ChatDocument) throws {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(document)
        data.append(0x0a)
        try data.write(to: url, options: .atomic)
    }
}
