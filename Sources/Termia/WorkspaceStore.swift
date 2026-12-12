import Foundation
#if canImport(BrowserModel)
import BrowserModel
#endif

final class SessionRecord: Codable {
    let id: UUID
    var title: String
    var conversationTitle: String?
    var agentApplications: [String]?
    let workspace: IsolatedWorkspace?
    var spaceID: UUID?
    var directory: String?
    var connectionID: UUID?
    var remoteTabs: [RemoteTerminalTab]?
    var selectedRemoteTabID: UUID?
    var remoteProjectPath: String?
    var localTerminalState: LocalTerminalState?
    var chromeTabs: [ChromiumTab]?
    var selectedChromeTabID: UUID?
    var chatableTabs: [ChatableTabState]?
    var selectedChatableTabID: UUID?
    var fileExplorer: FileExplorerState?
    var fileExplorerSelected: Bool?
    var gitDiff: GitDiffState?
    var gitDiffSelected: Bool?
    var dockLayout: SessionDockLayout?

    var displayTitle: String { conversationTitle ?? title }
    var agentKinds: [SessionAgent] {
        SessionAgent.allCases.filter { agentApplications?.contains($0.rawValue) == true }
    }
    var agentLabel: String? {
        let agents = agentKinds
        return agents.isEmpty ? nil : agents.map(\.title).joined(separator: " · ")
    }

    init(id: UUID = UUID(), title: String, workspace: IsolatedWorkspace? = nil) {
        self.id = id
        self.title = title
        self.workspace = workspace
    }

    @discardableResult
    func clearAgentMetadata() -> Bool {
        guard conversationTitle != nil || agentApplications != nil else { return false }
        conversationTitle = nil
        agentApplications = nil
        return true
    }

    func workingDirectory(in project: WorkspaceProject?) -> String {
        workspace?.path ?? directory ?? project?.path ?? NSHomeDirectory()
    }
}

final class WorkspaceProject: Codable {
    let id: UUID
    let path: String
    var connectionID: UUID?
    var sessions: [SessionRecord]
    var spaceID: UUID?
    var displayName: String?
    var archivedAt: Date?

    var name: String { displayName ?? URL(fileURLWithPath: path).lastPathComponent }

    init(path: String, spaceID: UUID? = nil, connectionID: UUID? = nil) {
        id = UUID()
        self.path = path
        self.spaceID = spaceID
        self.connectionID = connectionID
        sessions = []
    }
}

final class WorkspaceSpace: Codable {
    let id: UUID
    var name: String
    var connectionID: UUID?
    /// Explicit toggle controlled from the space's `...` menu ("Ouvrir au chat").
    /// When `nil`, defaults to `true` for spaces named "En cours" and `false` otherwise.
    var chatEnabled: Bool?

    var isChatEnabled: Bool {
        chatEnabled ?? ChatProjectResolver.isInProgressSpaceName(name)
    }

    init(name: String, connectionID: UUID? = nil, chatEnabled: Bool? = nil) throws {
        id = UUID()
        self.name = try WorkspaceName.validated(name)
        self.connectionID = connectionID
        self.chatEnabled = chatEnabled
    }
}

/// Stable reference-type node representing a configured SSH machine in the sidebar outline.
final class WorkspaceMachine {
    let id: UUID
    var connection: SSHConnection

    init(_ connection: SSHConnection) {
        self.id = connection.id
        self.connection = connection
    }

    var name: String { connection.name }
}

struct WorkspaceDocument: Codable {
    var selectedSessionID: UUID?
    var projects: [WorkspaceProject] = []
    var activeProjects: [WorkspaceProject] { projects.filter { $0.archivedAt == nil } }
    var activeSessions: [SessionRecord] { sessions + activeProjects.flatMap(\.sessions) }
    var spaces: [WorkspaceSpace] = []
    var sessions: [SessionRecord] = []
    var connections: [SSHConnection] = []
    var archivedWorktrees: [ArchivedWorktree] = []

    private enum CodingKeys: String, CodingKey { case projects, spaces, sessions, connections, selectedSessionID, archivedWorktrees }

    init() {}

    init(from decoder: Decoder) throws {
        if (try? decoder.unkeyedContainer()) != nil {
            projects = try decoder.singleValueContainer().decode([WorkspaceProject].self)
        } else {
            let document = try decoder.container(keyedBy: CodingKeys.self)
            projects = try document.decode([WorkspaceProject].self, forKey: .projects)
            spaces = try document.decode([WorkspaceSpace].self, forKey: .spaces)
            sessions = try document.decodeIfPresent([SessionRecord].self, forKey: .sessions) ?? []
            connections = try document.decodeIfPresent([SSHConnection].self, forKey: .connections) ?? []
            selectedSessionID = try document.decodeIfPresent(UUID.self, forKey: .selectedSessionID)
            archivedWorktrees = try document.decodeIfPresent([ArchivedWorktree].self, forKey: .archivedWorktrees) ?? []
        }
    }

    func space(withID id: UUID?) -> WorkspaceSpace? {
        guard let id else { return nil }
        return spaces.first { $0.id == id }
    }

    func connection(withID id: UUID?) -> SSHConnection? {
        guard let id else { return nil }
        return connections.first { $0.id == id }
    }
}

struct WorkspaceStore {
    let url: URL

    init(url: URL) { self.url = url }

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
