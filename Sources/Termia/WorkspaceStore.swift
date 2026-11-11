import Foundation

final class SessionRecord: Codable {
    let id: UUID
    let title: String
    var conversationTitle: String?

    var displayTitle: String { conversationTitle ?? title }

    init(title: String) {
        id = UUID()
        self.title = title
    }
}

final class WorkspaceProject: Codable {
    let id: UUID
    let path: String
    var sessions: [SessionRecord]

    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    init(path: String) {
        id = UUID()
        self.path = path
        sessions = []
    }
}

struct WorkspaceStore {
    let url: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let identifier = Bundle.main.bundleIdentifier ?? "com.agentdouble.termia"
        url = support.appendingPathComponent(identifier, isDirectory: true).appendingPathComponent("workspace.json")
    }

    func load() throws -> [WorkspaceProject] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try JSONDecoder().decode([WorkspaceProject].self, from: data)
    }

    func save(_ projects: [WorkspaceProject]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(projects).write(to: url, options: .atomic)
    }
}
