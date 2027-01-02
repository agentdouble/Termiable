import Foundation

/// Columns of the Factory Studio board, by their name on the wire.
public enum CTOKanbanColumn: String, CaseIterable, Codable, Sendable {
    case ideas, todo
    case inProgress = "in_progress"
    case review, merge, done, rejected

    public var title: String {
        switch self {
        case .ideas: return "Idées"
        case .todo: return "À faire"
        case .inProgress: return "En cours"
        case .review: return "Relecture"
        case .merge: return "Fusion"
        case .done: return "Terminé"
        case .rejected: return "Idées refusées"
        }
    }

    var isClosed: Bool { self == .done || self == .rejected }
}

public enum CTOKanbanPriority: String, CaseIterable, Codable, Sendable {
    case low, medium, high, urgent
}

public extension CTOTaskComplexity {
    /// Name of the level in Factory Studio, which routes a ticket to the station of the same level.
    var kanbanName: String { self == .complex ? "complexe" : rawValue }

    init?(kanbanName: String) {
        guard let level = Self.allCases.first(where: { $0.kanbanName == kanbanName.lowercased() }) else { return nil }
        self = level
    }
}

/// A ticket as Factory Studio returns it. Mirrored by `Platform/Termiable.Core/Cto/CtoKanbanTicket.cs`.
public struct CTOKanbanTicket: Decodable, Equatable, Sendable {
    public struct Reply: Decodable, Equatable, Sendable {
        public let author: String
        public let text: String
        public let createdAt: String?

        private enum CodingKeys: String, CodingKey {
            case author, text
            case createdAt = "created_at"
        }
    }

    public let id: UUID
    public let title: String
    public let description: String
    public let column: CTOKanbanColumn
    public let priority: CTOKanbanPriority
    public let tags: [String]
    public let projectName: String?
    public let projectPath: String?
    public let progress: String?
    public let pullRequests: [String]
    public let branch: String?
    public let activeRunID: String?
    public let paused: Bool
    public let needsAttention: Bool
    public let error: String?
    public let replies: [Reply]
    public let createdAt: String?
    public let updatedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, description, status, priority, tags, progress, branch, paused, error, replies
        case projectName = "project_name"
        case projectPath = "project_path"
        case pullRequests = "pr_urls"
        case activeRunID = "active_run_id"
        case needsAttention = "needs_attention"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    /// Factory Studio leaves out the fields holding their default value.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        column = try container.decode(CTOKanbanColumn.self, forKey: .status)
        priority = try container.decodeIfPresent(CTOKanbanPriority.self, forKey: .priority) ?? .medium
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        projectName = try container.decodeIfPresent(String.self, forKey: .projectName)
        projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath)
        progress = try container.decodeIfPresent(String.self, forKey: .progress)
        pullRequests = try container.decodeIfPresent([String].self, forKey: .pullRequests) ?? []
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        activeRunID = try container.decodeIfPresent(String.self, forKey: .activeRunID)
        paused = try container.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        needsAttention = try container.decodeIfPresent(Bool.self, forKey: .needsAttention) ?? false
        error = try container.decodeIfPresent(String.self, forKey: .error)
        replies = try container.decodeIfPresent([Reply].self, forKey: .replies) ?? []
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    /// Stored by Factory Studio as a `niveau:<level>` tag.
    public var level: CTOTaskComplexity? {
        tags.compactMap { tag -> CTOTaskComplexity? in
            let tag = tag.lowercased()
            return tag.hasPrefix("niveau:") ? CTOTaskComplexity(kanbanName: String(tag.dropFirst(7))) : nil
        }.first
    }

    /// What blocks the ticket: its error, an empty text when it is only flagged, `nil` when nothing does.
    public var attention: String? {
        guard !column.isClosed, needsAttention || error?.isEmpty == false else { return nil }
        return error ?? ""
    }

    public func toControlDictionary() -> [String: Any] {
        var result: [String: Any] = [
            "ticket_id": id.uuidString, "title": title, "column": column.rawValue, "priority": priority.rawValue,
            "needs_attention": attention != nil,
        ]
        if let level { result["level"] = level.kanbanName }
        if let projectName { result["project"] = projectName }
        if let progress { result["progress"] = progress }
        if let error { result["error"] = error }
        if let branch { result["branch"] = branch }
        if !pullRequests.isEmpty { result["pull_requests"] = pullRequests }
        if paused { result["paused"] = true }
        if let activeRunID { result["run_id"] = activeRunID }
        if let updatedAt { result["updated_at"] = updatedAt }
        return result
    }
}

/// An agent of the canvas that starts by itself on a Kanban event.
struct CTOKanbanListener: Decodable, Equatable, Sendable {
    struct Trigger: Decodable, Equatable, Sendable {
        let kanbanEvent: String?
        let kanbanColumn: String?
        let kanbanLevel: String?
    }

    let agentName: String
    let enabled: Bool
    let triggers: [Trigger]

    func takes(_ column: CTOKanbanColumn, level: CTOTaskComplexity?) -> Bool {
        enabled && triggers.contains {
            $0.kanbanEvent == "column_entered" && $0.kanbanColumn == column.rawValue
                && ($0.kanbanLevel == nil || $0.kanbanLevel == level?.kanbanName)
        }
    }
}

/// One process started by Factory Studio for a ticket.
struct CTOKanbanExecution: Decodable, Equatable, Sendable {
    let runId: String
    let agentName: String
    let status: String
    let startedAt: String?
    let finishedAt: String?
    let exitCode: Int?
    let worktreePath: String?
    let workingDirectory: String?
    let logs: String?
}

struct CTOKanbanBoard: Equatable, Sendable {
    var tickets: [CTOKanbanTicket]
    /// Automatic launches suspended for the whole board.
    var isPaused: Bool
}
