import Foundation

final class SessionRecord: Codable {
    let id: UUID
    let title: String
    var conversationTitle: String?
    let workspace: IsolatedWorkspace?

    var displayTitle: String { conversationTitle ?? title }

    init(id: UUID = UUID(), title: String, workspace: IsolatedWorkspace? = nil) {
        self.id = id
        self.title = title
        self.workspace = workspace
    }

    func workingDirectory(in project: WorkspaceProject?) -> String { workspace?.path ?? project?.path ?? NSHomeDirectory() }
}

final class WorkspaceProject: Codable {
    let id: UUID
    let path: String
    var sessions: [SessionRecord]
    var spaceID: UUID?

    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    init(path: String, spaceID: UUID? = nil) {
        id = UUID()
        self.path = path
        self.spaceID = spaceID
        sessions = []
    }
}

final class WorkspaceSpace: Codable {
    let id: UUID
    let name: String

    init(name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw InvalidName()
        }
        id = UUID()
        self.name = name
    }

    private struct InvalidName: LocalizedError {
        var errorDescription: String? { "Enter a space name without control characters." }
    }
}

struct WorkspaceDocument: Codable {
    var projects: [WorkspaceProject] = []
    var spaces: [WorkspaceSpace] = []
    var sessions: [SessionRecord] = []

    private enum CodingKeys: String, CodingKey { case projects, spaces, sessions }

    init() {}

    init(from decoder: Decoder) throws {
        if (try? decoder.unkeyedContainer()) != nil {
            projects = try decoder.singleValueContainer().decode([WorkspaceProject].self)
        } else {
            let document = try decoder.container(keyedBy: CodingKeys.self)
            projects = try document.decode([WorkspaceProject].self, forKey: .projects)
            spaces = try document.decode([WorkspaceSpace].self, forKey: .spaces)
            sessions = try document.decodeIfPresent([SessionRecord].self, forKey: .sessions) ?? []
        }
    }

    func space(withID id: UUID?) -> WorkspaceSpace? {
        guard let id else { return nil }
        return spaces.first { $0.id == id }
    }
}

struct WorkspaceStore {
    let url: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let identifier = Bundle.main.bundleIdentifier ?? "com.agentdouble.termia"
        url = support.appendingPathComponent(identifier, isDirectory: true).appendingPathComponent("workspace.json")
    }

    func load() throws -> WorkspaceDocument {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return WorkspaceDocument() }
        return try JSONDecoder().decode(WorkspaceDocument.self, from: data)
    }

    func save(_ document: WorkspaceDocument) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(document).write(to: url, options: .atomic)
    }
}
