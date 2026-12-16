import Foundation

enum KanbanStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case rejected = "rejected"
    case ideas = "ideas"
    case todo = "todo"
    case inProgress = "in_progress"
    case review = "review"
    case merge = "merge"
    case done = "done"

    var title: String {
        switch self {
        case .rejected: return "Idées refusées"
        case .ideas: return "Idées agent"
        case .todo: return "Todo"
        case .inProgress: return "In Progress"
        case .review: return "Review"
        case .merge: return "Merge"
        case .done: return "Done"
        }
    }

    var shortTitle: String {
        switch self {
        case .rejected: return "Refusées"
        case .ideas: return "Idées"
        case .todo: return "Todo"
        case .inProgress: return "In Progress"
        case .review: return "Review"
        case .merge: return "Merge"
        case .done: return "Done"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch raw {
        case "rejected", "refused", "declined", "dismissed", "idees_refusees":
            self = .rejected
        case "ideas", "idea", "proposed", "suggestions", "idees", "idees_agent":
            self = .ideas
        case "todo", "backlog", "queued", "open":
            self = .todo
        case "in_progress", "inprogress", "running", "working", "doing", "active":
            self = .inProgress
        case "review", "in_review", "pr_opened", "pr", "awaiting_review", "verified":
            self = .review
        case "merge", "merging", "to_merge", "merge_queue":
            self = .merge
        case "done", "completed", "merged", "closed":
            self = .done
        default:
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown kanban status: \(raw)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct KanbanReply: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var author: String
    var text: String
    let createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, author, text
        case createdAt = "created_at"
    }

    init(id: UUID = UUID(), author: String = "user", text: String, createdAt: Date = Date()) {
        self.id = id
        self.author = KanbanTicket.cleanedOptional(author) ?? "user"
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        if let raw = try? decoder.singleValueContainer().decode(String.self) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Empty kanban reply")
                )
            }
            id = UUID()
            author = "user"
            text = trimmed
            createdAt = Date()
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let uuid = try? c.decode(UUID.self, forKey: .id) {
            id = uuid
        } else if let rawID = try c.decodeIfPresent(String.self, forKey: .id), let uuid = UUID(uuidString: rawID) {
            id = uuid
        } else {
            id = UUID()
        }
        author = KanbanTicket.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .author)) ?? "user"
        let trimmed = (try c.decodeIfPresent(String.self, forKey: .text) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Empty kanban reply")
            )
        }
        text = trimmed
        createdAt = KanbanDateCodec.decode(from: c, forKey: .createdAt) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(author, forKey: .author)
        try c.encode(text, forKey: .text)
        try c.encode(KanbanDateCodec.string(from: createdAt), forKey: .createdAt)
    }

    func controlDictionary() -> [String: Any] {
        [
            "id": id.uuidString,
            "author": author,
            "text": text,
            "created_at": KanbanDateCodec.string(from: createdAt),
        ]
    }
}

struct KanbanTicket: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var description: String
    var status: KanbanStatus
    var projectID: UUID?
    var projectName: String?
    var projectPath: String?
    var progress: String?
    var prURL: String?
    var prURLs: [String]
    var branch: String?
    var jobID: String?
    var paused: Bool
    var resumeRequested: Bool
    var needsAttention: Bool
    var error: String?
    var reviewFeedback: String?
    var replies: [KanbanReply]
    let createdAt: Date
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, title, description, request, text, status
        case projectID = "project_id"
        case projectName = "project_name"
        case projectPath = "project_path"
        case progress
        case prURL = "pr_url"
        case prURLs = "pr_urls"
        case branch
        case jobID = "job_id"
        case paused
        case resumeRequested = "resume_requested"
        case needsAttention = "needs_attention"
        case error
        case reviewFeedback = "review_feedback"
        case replies
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(
        id: UUID = UUID(),
        title: String,
        description: String = "",
        status: KanbanStatus = .todo,
        projectID: UUID? = nil,
        projectName: String? = nil,
        projectPath: String? = nil,
        progress: String? = nil,
        prURL: String? = nil,
        prURLs: [String] = [],
        branch: String? = nil,
        jobID: String? = nil,
        paused: Bool = false,
        resumeRequested: Bool = false,
        needsAttention: Bool = false,
        error: String? = nil,
        reviewFeedback: String? = nil,
        replies: [KanbanReply] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = Self.cleanedTitle(title)
        self.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        self.status = status
        self.projectID = projectID
        self.projectName = Self.cleanedOptional(projectName)
        self.projectPath = Self.cleanedOptional(projectPath)
        self.progress = Self.cleanedOptional(progress)
        self.prURL = Self.cleanedOptional(prURL)
        self.prURLs = Self.normalizedURLs(prURLs, primary: self.prURL)
        if self.prURL == nil { self.prURL = self.prURLs.first }
        self.branch = Self.cleanedOptional(branch)
        self.jobID = Self.cleanedOptional(jobID)
        self.paused = paused
        self.resumeRequested = resumeRequested
        self.needsAttention = needsAttention
        self.error = Self.cleanedOptional(error)
        self.reviewFeedback = Self.cleanedOptional(reviewFeedback)
        self.replies = replies.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let uuid = try? c.decode(UUID.self, forKey: .id) {
            id = uuid
        } else if let rawID = try c.decodeIfPresent(String.self, forKey: .id), let uuid = UUID(uuidString: rawID) {
            id = uuid
        } else {
            id = UUID()
        }
        let rawTitle = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        let rawDescription = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        let cleanedTitleValue = Self.cleanedTitle(rawTitle)
        let cleanedDescriptionValue = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedTitleValue.isEmpty && cleanedDescriptionValue.isEmpty {
            let fallback = try c.decodeIfPresent(String.self, forKey: .request)
                ?? (try c.decodeIfPresent(String.self, forKey: .text))
                ?? ""
            let split = Self.splitRequest(fallback)
            title = split.title
            description = split.description
        } else {
            title = cleanedTitleValue
            description = cleanedDescriptionValue
        }
        status = try c.decodeIfPresent(KanbanStatus.self, forKey: .status) ?? .todo
        if let uuid = try? c.decodeIfPresent(UUID.self, forKey: .projectID) {
            projectID = uuid
        } else if let raw = try c.decodeIfPresent(String.self, forKey: .projectID) {
            projectID = UUID(uuidString: raw)
        } else {
            projectID = nil
        }
        projectName = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .projectName))
        projectPath = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .projectPath))
        progress = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .progress))
        let decodedPrimary = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .prURL))
        let decodedList = try c.decodeIfPresent([String].self, forKey: .prURLs) ?? []
        prURLs = Self.normalizedURLs(decodedList, primary: decodedPrimary)
        prURL = decodedPrimary ?? prURLs.first
        branch = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .branch))
        jobID = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .jobID))
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        resumeRequested = try c.decodeIfPresent(Bool.self, forKey: .resumeRequested) ?? false
        needsAttention = try c.decodeIfPresent(Bool.self, forKey: .needsAttention) ?? false
        error = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .error))
        reviewFeedback = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .reviewFeedback))
        if var repliesContainer = try? c.nestedUnkeyedContainer(forKey: .replies) {
            var decodedReplies: [KanbanReply] = []
            while !repliesContainer.isAtEnd {
                if let item = try? repliesContainer.decode(KanbanReply.self), !item.text.isEmpty {
                    decodedReplies.append(item)
                } else {
                    _ = try? repliesContainer.decode(AnyCodableSkip.self)
                }
            }
            replies = decodedReplies
        } else {
            replies = []
        }
        let now = Date()
        createdAt = KanbanDateCodec.decode(from: c, forKey: .createdAt) ?? now
        updatedAt = KanbanDateCodec.decode(from: c, forKey: .updatedAt) ?? createdAt
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(description, forKey: .description)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(projectID, forKey: .projectID)
        try c.encodeIfPresent(projectName, forKey: .projectName)
        try c.encodeIfPresent(projectPath, forKey: .projectPath)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(prURL, forKey: .prURL)
        let urls = effectivePRURLs
        if !urls.isEmpty { try c.encode(urls, forKey: .prURLs) }
        try c.encodeIfPresent(branch, forKey: .branch)
        try c.encodeIfPresent(jobID, forKey: .jobID)
        if paused { try c.encode(paused, forKey: .paused) }
        if resumeRequested { try c.encode(resumeRequested, forKey: .resumeRequested) }
        if needsAttention { try c.encode(needsAttention, forKey: .needsAttention) }
        try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(reviewFeedback, forKey: .reviewFeedback)
        if !replies.isEmpty { try c.encode(replies, forKey: .replies) }
        try c.encode(KanbanDateCodec.string(from: createdAt), forKey: .createdAt)
        try c.encode(KanbanDateCodec.string(from: updatedAt), forKey: .updatedAt)
    }

    var requestText: String {
        let cleanedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return cleanedDescription }
        if cleanedDescription.isEmpty { return title }
        return "\(title)\n\(cleanedDescription)"
    }

    static func splitRequest(_ raw: String) -> (title: String, description: String) {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return ("", "") }
        guard let newline = normalized.firstIndex(of: "\n") else {
            return (cleanedTitle(normalized), "")
        }
        let head = cleanedTitle(String(normalized[..<newline]))
        let tail = normalized[normalized.index(after: newline)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if head.isEmpty {
            return splitRequest(tail)
        }
        return (head, tail)
    }

    var effectivePRURLs: [String] {
        Self.normalizedURLs(prURLs, primary: prURL)
    }

    var displayProjectName: String? {
        if let projectName, !projectName.isEmpty { return projectName }
        if let projectPath, !projectPath.isEmpty {
            return URL(fileURLWithPath: projectPath).lastPathComponent
        }
        return nil
    }

    var hasAttentionState: Bool {
        needsAttention || (error != nil && !error!.isEmpty)
    }

    var canResumeBlocked: Bool {
        hasAttentionState
            && status != .done
            && status != .rejected
            && progress != "Question en attente"
    }

    var supportsCardPause: Bool {
        paused || (status != .done && status != .rejected)
    }

    var canSendFeedback: Bool {
        jobID != nil && (status == .review || hasAttentionState)
    }

    static func mergedFeedback(_ existing: String?, appending next: String) -> String {
        let cleanedNext = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cleanedExisting = cleanedOptional(existing), cleanedExisting != cleanedNext else {
            return cleanedNext
        }
        return "\(cleanedExisting)\n\n\(cleanedNext)"
    }

    func controlDictionary() -> [String: Any] {
        func opt(_ value: String?) -> Any { value ?? NSNull() }
        return [
            "id": id.uuidString,
            "title": title,
            "description": description,
            "status": status.rawValue,
            "project_id": opt(projectID?.uuidString),
            "project_name": opt(displayProjectName),
            "project_path": opt(projectPath),
            "progress": opt(progress),
            "pr_url": opt(prURL ?? effectivePRURLs.first),
            "pr_urls": effectivePRURLs,
            "branch": opt(branch),
            "job_id": opt(jobID),
            "paused": paused,
            "resume_requested": resumeRequested,
            "needs_attention": needsAttention,
            "error": opt(error),
            "review_feedback": opt(reviewFeedback),
            "replies": replies.map { $0.controlDictionary() },
            "created_at": KanbanDateCodec.string(from: createdAt),
            "updated_at": KanbanDateCodec.string(from: updatedAt),
        ]
    }

    static func cleanedTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func cleanedOptional(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizedURLs(_ list: [String], primary: String?) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for candidate in ([primary].compactMap { $0 } + list) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    static func validWebURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    static func shortPRLabel(for raw: String) -> String {
        guard let url = validWebURL(raw) else { return "PR" }
        let parts = url.pathComponents.filter { $0 != "/" }
        if let index = parts.firstIndex(where: { $0 == "pull" || $0 == "pulls" }),
           parts.indices.contains(index + 1),
           parts[index + 1].allSatisfy(\.isNumber) {
            return "PR #\(parts[index + 1])"
        }
        if let index = parts.firstIndex(of: "merge_requests"),
           parts.indices.contains(index + 1),
           parts[index + 1].allSatisfy(\.isNumber) {
            return "MR !\(parts[index + 1])"
        }
        return "PR"
    }

    static func standardizedPath(_ path: String) -> String {
        standardizedPath(path, isRemote: false)
    }

    static func standardizedPath(_ path: String, isRemote: Bool) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if isRemote {
            return normalizedRemotePath(trimmed)
        }
        return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    static func normalizedRemotePath(_ path: String) -> String {
        var result = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.contains("//") {
            result = result.replacingOccurrences(of: "//", with: "/")
        }
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

struct KanbanPausedProject: Codable, Equatable, Sendable {
    var name: String
    var path: String?

    private enum CodingKeys: String, CodingKey {
        case name, path
    }

    private static func normalizeStoredPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Never expand `~/` against the local Mac when a path may come from a remote SSH host.
        if trimmed.hasPrefix("~") {
            return KanbanTicket.normalizedRemotePath(trimmed)
        }
        return KanbanTicket.standardizedPath(trimmed)
    }

    init(name: String, path: String? = nil) {
        self.name = KanbanTicket.cleanedOptional(name) ?? (path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "")
        self.path = KanbanTicket.cleanedOptional(path).map(Self.normalizeStoredPath)
    }

    init(from decoder: Decoder) throws {
        if let raw = try? decoder.singleValueContainer().decode(String.self) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Empty paused project")
                )
            }
            name = trimmed
            path = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedPath = KanbanTicket.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .path))
            .map(Self.normalizeStoredPath)
        let decodedName = KanbanTicket.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .name))
            ?? decodedPath.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? ""
        guard !decodedName.isEmpty || decodedPath != nil else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Empty paused project")
            )
        }
        name = decodedName
        path = decodedPath
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(path, forKey: .path)
    }

    func matches(name candidateName: String?, path candidatePath: String?) -> Bool {
        if let path, let candidatePath = KanbanTicket.cleanedOptional(candidatePath) {
            if KanbanTicket.standardizedPath(path) == KanbanTicket.standardizedPath(candidatePath) {
                return true
            }
        }
        if let candidateName = KanbanTicket.cleanedOptional(candidateName),
           !name.isEmpty,
           name.caseInsensitiveCompare(candidateName) == .orderedSame {
            return true
        }
        return false
    }

    func controlDictionary() -> [String: Any] {
        var dict: [String: Any] = ["name": name]
        if let path { dict["path"] = path }
        return dict
    }
}

struct KanbanPauseState: Codable, Equatable, Sendable {
    var all: Bool
    var projects: [KanbanPausedProject]
    var updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case all, projects
        case updatedAt = "updated_at"
    }

    init(all: Bool = false, projects: [KanbanPausedProject] = [], updatedAt: Date? = nil) {
        self.all = all
        self.projects = Self.normalized(projects)
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        all = try c.decodeIfPresent(Bool.self, forKey: .all) ?? false
        if var list = try? c.nestedUnkeyedContainer(forKey: .projects) {
            var items: [KanbanPausedProject] = []
            while !list.isAtEnd {
                if let item = try? list.decode(KanbanPausedProject.self) {
                    items.append(item)
                } else {
                    _ = try? list.decode(AnyCodableSkip.self)
                }
            }
            projects = Self.normalized(items)
        } else {
            projects = []
        }
        updatedAt = KanbanDateCodec.decode(from: c, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(all, forKey: .all)
        try c.encode(Self.normalized(projects), forKey: .projects)
        if let updatedAt {
            try c.encode(KanbanDateCodec.string(from: updatedAt), forKey: .updatedAt)
        }
    }

    var isEmpty: Bool {
        !all && projects.isEmpty
    }

    func isProjectPaused(name: String?, path: String?) -> Bool {
        projects.contains { $0.matches(name: name, path: path) }
    }

    func isEffectivelyPaused(name: String?, path: String?) -> Bool {
        all || isProjectPaused(name: name, path: path)
    }

    mutating func setProjectPaused(_ paused: Bool, name: String, path: String?) {
        let entry = KanbanPausedProject(name: name, path: path)
        projects.removeAll { $0.matches(name: entry.name, path: entry.path) }
        if paused {
            projects.append(entry)
        }
        projects = Self.normalized(projects)
        updatedAt = Date()
    }

    mutating func setAllPaused(_ paused: Bool, clearProjects: Bool = false) {
        all = paused
        if clearProjects {
            projects = []
        }
        updatedAt = Date()
    }

    func controlDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "all": all,
            "projects": projects.map { $0.controlDictionary() },
        ]
        if let updatedAt {
            dict["updated_at"] = KanbanDateCodec.string(from: updatedAt)
        }
        return dict
    }

    private static func normalized(_ items: [KanbanPausedProject]) -> [KanbanPausedProject] {
        var result: [KanbanPausedProject] = []
        for item in items {
            guard !item.name.isEmpty || item.path != nil else { continue }
            if !result.contains(where: { $0.matches(name: item.name, path: item.path) }) {
                result.append(item)
            }
        }
        return result.sorted {
            let lhs = $0.name.lowercased()
            let rhs = $1.name.lowercased()
            if lhs != rhs { return lhs < rhs }
            return ($0.path ?? "").lowercased() < ($1.path ?? "").lowercased()
        }
    }
}

/// Preserves arbitrary extra top-level JSON values (such as SoftwareFactory's `auto_merge`)
/// across local Kanban load/save cycles without losing external state.
enum KanbanJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([KanbanJSONValue])
    case object([String: KanbanJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([KanbanJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: KanbanJSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let arr): try container.encode(arr)
        case .object(let obj): try container.encode(obj)
        }
    }
}

private struct KanbanDynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

struct KanbanBoardDocument: Codable, Equatable, Sendable {
    var version: Int
    var tickets: [KanbanTicket]
    var pause: KanbanPauseState?
    var projectColors: [String: KanbanProjectColor]
    var extraTopLevel: [String: KanbanJSONValue]

    private enum CodingKeys: String, CodingKey {
        case version, tickets, pause
        case projectColors = "project_colors"
    }

    private static let knownTopLevelKeys: Set<String> = ["version", "tickets", "pause", "project_colors"]

    init(
        version: Int = 1,
        tickets: [KanbanTicket] = [],
        pause: KanbanPauseState? = nil,
        projectColors: [String: KanbanProjectColor] = [:],
        extraTopLevel: [String: KanbanJSONValue] = [:]
    ) {
        self.version = version
        self.tickets = tickets
        self.pause = pause
        self.projectColors = Self.normalizedProjectColors(projectColors)
        self.extraTopLevel = extraTopLevel
    }

    var effectivePause: KanbanPauseState {
        pause ?? KanbanPauseState()
    }

    init(from decoder: Decoder) throws {
        if let array = try? decoder.singleValueContainer().decode([KanbanTicket].self) {
            version = 1
            tickets = array
            pause = nil
            projectColors = [:]
            extraTopLevel = [:]
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        tickets = try container.decodeIfPresent([KanbanTicket].self, forKey: .tickets) ?? []
        pause = try container.decodeIfPresent(KanbanPauseState.self, forKey: .pause)
        if let rawColors = try? container.decodeIfPresent([String: String].self, forKey: .projectColors) {
            var decoded: [String: KanbanProjectColor] = [:]
            for (rawKey, rawValue) in rawColors {
                let normalizedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let key = KanbanProjectPaletteResolver.normalizeStorageKey(rawKey),
                   let color = KanbanProjectColor(rawValue: normalizedValue) {
                    decoded[key] = color
                }
            }
            projectColors = decoded
        } else {
            projectColors = [:]
        }
        var extras: [String: KanbanJSONValue] = [:]
        if let dynamic = try? decoder.container(keyedBy: KanbanDynamicCodingKey.self) {
            for key in dynamic.allKeys where !Self.knownTopLevelKeys.contains(key.stringValue) {
                if let value = try? dynamic.decode(KanbanJSONValue.self, forKey: key) {
                    extras[key.stringValue] = value
                }
            }
        }
        extraTopLevel = extras
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(tickets, forKey: .tickets)
        try container.encodeIfPresent(pause, forKey: .pause)
        let cleanedColors = Self.normalizedProjectColors(projectColors)
        if !cleanedColors.isEmpty {
            try container.encode(cleanedColors, forKey: .projectColors)
        }
        if !extraTopLevel.isEmpty {
            var dynamic = encoder.container(keyedBy: KanbanDynamicCodingKey.self)
            for (key, value) in extraTopLevel where !Self.knownTopLevelKeys.contains(key) {
                if let codingKey = KanbanDynamicCodingKey(stringValue: key) {
                    try dynamic.encode(value, forKey: codingKey)
                }
            }
        }
    }

    private static func normalizedProjectColors(_ map: [String: KanbanProjectColor]) -> [String: KanbanProjectColor] {
        var result: [String: KanbanProjectColor] = [:]
        for (rawKey, color) in map {
            if let key = KanbanProjectPaletteResolver.normalizeStorageKey(rawKey) {
                result[key] = color
            }
        }
        return result
    }
}

enum KanbanDateCodec {
    private static let lock = NSLock()
    private static let fractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let standardFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func string(from date: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return standardFormatter.string(from: date)
    }

    static func date(from string: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return fractionalFormatter.date(from: string) ?? standardFormatter.date(from: string)
    }

    static func decode<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) -> Date? {
        if let raw = try? container.decodeIfPresent(String.self, forKey: key), let parsed = date(from: raw) {
            return parsed
        }
        if let timestamp = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Date(timeIntervalSince1970: timestamp)
        }
        return nil
    }
}

private struct AnyCodableSkip: Decodable {
    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() { return }
            if (try? container.decode(Bool.self)) != nil { return }
            if (try? container.decode(Double.self)) != nil { return }
            if (try? container.decode(String.self)) != nil { return }
            if (try? container.decode([AnyCodableSkip].self)) != nil { return }
            if (try? container.decode([String: AnyCodableSkip].self)) != nil { return }
        }
    }
}
