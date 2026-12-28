import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import Foundation
#if canImport(BrowserModel)
import BrowserModel
#endif

public final class SessionRecord: Codable {
    public let id: UUID
    public var title: String
    public var conversationTitle: String?
    public var agentApplications: [String]?
    public let workspace: IsolatedWorkspace?
    public var spaceID: UUID?
    public var directory: String?
    public var connectionID: UUID?
    public var remoteTabs: [RemoteTerminalTab]?
    public var selectedRemoteTabID: UUID?
    public var remoteProjectPath: String?
    public var localTerminalState: LocalTerminalState?
    public var chromeTabs: [ChromiumTab]?
    public var selectedChromeTabID: UUID?
    public var chatableTabs: [ChatableTabState]?
    public var selectedChatableTabID: UUID?
    public var fileExplorer: FileExplorerState?
    public var fileExplorerSelected: Bool?
    public var gitDiff: GitDiffState?
    public var gitDiffSelected: Bool?
    public var dockLayout: SessionDockLayout?

    public var displayTitle: String { conversationTitle ?? title }
    public var agentKinds: [SessionAgent] {
        SessionAgent.allCases.filter { agentApplications?.contains($0.rawValue) == true }
    }
    public var agentLabel: String? {
        let agents = agentKinds
        return agents.isEmpty ? nil : agents.map(\.title).joined(separator: " · ")
    }

    public init(id: UUID = UUID(), title: String, workspace: IsolatedWorkspace? = nil) {
        self.id = id
        self.title = title
        self.workspace = workspace
    }

    @discardableResult
    public func clearAgentMetadata() -> Bool {
        guard conversationTitle != nil || agentApplications != nil else { return false }
        conversationTitle = nil
        agentApplications = nil
        return true
    }

    public func workingDirectory(in project: WorkspaceProject?) -> String {
        workspace?.path ?? directory ?? project?.path ?? NSHomeDirectory()
    }
}

public final class WorkspaceProject: Codable {
    public let id: UUID
    public let path: String
    public var connectionID: UUID?
    public var sessions: [SessionRecord]
    public var spaceID: UUID?
    public var displayName: String?
    public var archivedAt: Date?

    public var name: String { displayName ?? URL(fileURLWithPath: path).lastPathComponent }

    public init(path: String, spaceID: UUID? = nil, connectionID: UUID? = nil) {
        id = UUID()
        self.path = path
        self.spaceID = spaceID
        self.connectionID = connectionID
        sessions = []
    }
}

public final class WorkspaceSpace: Codable {
    public let id: UUID
    public var name: String
    public var connectionID: UUID?

    public init(name: String, connectionID: UUID? = nil) throws {
        id = UUID()
        self.name = try WorkspaceName.validated(name)
        self.connectionID = connectionID
    }
}

/// Stable reference-type node representing a configured SSH machine in the sidebar outline.
public final class WorkspaceMachine {
    public let id: UUID
    public var connection: SSHConnection

    public init(_ connection: SSHConnection) {
        self.id = connection.id
        self.connection = connection
    }

    public var name: String { connection.name }
}

public struct WorkspaceDocument: Codable {
    public var selectedSessionID: UUID?
    public var projects: [WorkspaceProject] = []
    public var activeProjects: [WorkspaceProject] { projects.filter { $0.archivedAt == nil } }
    public var activeSessions: [SessionRecord] { sessions + activeProjects.flatMap(\.sessions) }
    public var spaces: [WorkspaceSpace] = []
    public var sessions: [SessionRecord] = []
    public var connections: [SSHConnection] = []
    public var archivedWorktrees: [ArchivedWorktree] = []
    /// `nil` until the CTO view is opened for the first time.
    public var cto: CTOWorkspace?

    private enum CodingKeys: String, CodingKey { case projects, spaces, sessions, connections, selectedSessionID, archivedWorktrees, cto }

    public init() {}

    public init(from decoder: Decoder) throws {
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
            cto = try document.decodeIfPresent(CTOWorkspace.self, forKey: .cto)
        }
    }

    public func space(withID id: UUID?) -> WorkspaceSpace? {
        guard let id else { return nil }
        return spaces.first { $0.id == id }
    }

    public func connection(withID id: UUID?) -> SSHConnection? {
        guard let id else { return nil }
        return connections.first { $0.id == id }
    }
}

public struct WorkspaceStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let identifier = Bundle.main.bundleIdentifier ?? "com.agentdouble.termia"
        url = support.appendingPathComponent(identifier, isDirectory: true).appendingPathComponent("workspace.json")
    }

    public func load() throws -> WorkspaceDocument {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return WorkspaceDocument() }
        return try JSONDecoder().decode(WorkspaceDocument.self, from: data)
    }

    public func save(_ document: WorkspaceDocument) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(document).write(to: url, options: .atomic)
    }
}
