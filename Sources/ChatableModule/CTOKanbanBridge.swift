import Foundation

public enum CTOKanbanError: LocalizedError, Equatable {
    case emptyField(String)
    case nothingToUpdate
    case remoteProject(String)
    case unavailable
    case unknownTicket(UUID)
    case ticketOutOfScope(String)
    /// The reply is saved, what had to follow is not.
    case repliedOnly(String)

    public var errorDescription: String? {
        switch self {
        case .emptyField(let name): return "Le champ `\(name)` du ticket ne peut pas être vide."
        case .nothingToUpdate: return "Indique au moins `reply`, `column`, `level` ou `priority`."
        case .remoteProject(let name): return "Factory Studio ne travaille que sur les projets de ce Mac : « \(name) » est distant. Confie cette tâche à un worker."
        case .unavailable: return "Le pont Factory Studio n’est pas disponible pour ce CTO."
        case .unknownTicket(let id): return "Ticket introuvable dans Factory Studio : \(id.uuidString)"
        case .ticketOutOfScope(let title): return "Le ticket « \(title) » appartient à un projet qui n’est pas activé pour CTO."
        case .repliedOnly(let reason): return "La réponse est enregistrée dans le ticket, mais la suite a échoué. Ne la renvoie pas. \(reason)"
        }
    }
}

/// What CTO writes in a ticket. Same contract as a worker prompt.
public struct CTOKanbanDraft: Equatable, Sendable {
    public var title: String
    public var objective: String
    public var constraints: String
    public var acceptance: String
    public var proof: String?
    public var level: CTOTaskComplexity
    public var priority: CTOKanbanPriority
    public var column: CTOKanbanColumn

    public init(
        title: String, objective: String, constraints: String, acceptance: String, proof: String? = nil,
        level: CTOTaskComplexity, priority: CTOKanbanPriority = .medium, column: CTOKanbanColumn = .todo
    ) {
        self.title = title
        self.objective = objective
        self.constraints = constraints
        self.acceptance = acceptance
        self.proof = proof
        self.level = level
        self.priority = priority
        self.column = column
    }

    func description() throws -> String {
        for (name, value) in [("title", title), ("objective", objective), ("constraints", constraints), ("acceptance", acceptance)]
        where value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw CTOKanbanError.emptyField(name) }
        return [("Objectif", objective), ("Contraintes", constraints), ("Critères d’acceptation", acceptance), ("Preuve attendue", proof ?? "")]
            .map { ($0.0, $0.1.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.1.isEmpty }
            .map { "## \($0.0)\n\($0.1)" }
            .joined(separator: "\n\n")
    }
}

public struct CTOKanbanFilter: Equatable, Sendable {
    public var targetID: UUID?
    public var column: CTOKanbanColumn?
    public var level: CTOTaskComplexity?
    public var attentionOnly: Bool
    public var query: String?
    public var limit: Int

    public init(targetID: UUID? = nil, column: CTOKanbanColumn? = nil, level: CTOTaskComplexity? = nil,
                attentionOnly: Bool = false, query: String? = nil, limit: Int = 30) {
        self.targetID = targetID
        self.column = column
        self.level = level
        self.attentionOnly = attentionOnly
        self.query = query
        self.limit = limit
    }
}

/// The `cto_kanban_*` tools: tickets of the enabled projects, on the board of Factory Studio.
/// Mirrored by `Platform/Termiable.Core/Cto/CtoKanbanBridge.cs`.
public struct CTOKanbanBridge: Sendable {
    let client: CTOFactoryStudioClient
    /// Projects enabled for CTO. Tickets of the other ones are neither shown nor changed.
    let targets: [CTOScopeTarget]

    public init(client: CTOFactoryStudioClient, targets: [CTOScopeTarget]) {
        self.client = client
        self.targets = targets
    }

    // MARK: Tools

    /// Never throws for a closed application: this is the tool that says so.
    public func status() async throws -> [String: Any] {
        let address: URL
        do { address = try await client.connect() } catch let error as CTOFactoryStudioError {
            return ["reachable": false, "error": error.localizedDescription]
        }
        let board = try await client.board()
        let listeners = try await client.listeners()
        let tickets = board.tickets.filter(covers)
        var stations: [String: Any] = [:]
        for level in CTOTaskComplexity.allCases {
            stations[level.kanbanName] = listeners.first { $0.takes(.todo, level: level) }?.agentName ?? NSNull()
        }
        return [
            "reachable": true,
            "api_url": address.absoluteString,
            "paused": board.isPaused,
            "stations": stations,
            "columns": Dictionary(uniqueKeysWithValues: CTOKanbanColumn.allCases.map { column in
                (column.rawValue, tickets.filter { $0.column == column }.count)
            }),
            "needs_attention_count": tickets.filter { $0.attention != nil }.count,
        ]
    }

    public func create(_ draft: CTOKanbanDraft, in target: CTOScopeTarget) async throws -> (ticket: CTOKanbanTicket, notice: String?) {
        guard !target.isRemote else { throw CTOKanbanError.remoteProject(target.label) }
        let ticket = try await client.create([
            "title": draft.title, "description": draft.description(), "status": draft.column.rawValue,
            "priority": draft.priority.rawValue, "level": draft.level.kanbanName,
            "projectPath": target.location.path, "projectName": target.label,
        ])
        return (ticket, await waitingNotice(for: ticket))
    }

    public func list(_ filter: CTOKanbanFilter) async throws -> [String: Any] {
        let project = try filter.targetID.map { id -> CTOScopeTarget in
            guard let target = targets.first(where: { $0.id == id }) else { throw CTOWorkerError.targetNotFound(id) }
            return target
        }
        let board = try await client.board()
        let enabled = board.tickets.filter(covers)
        let query = filter.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matches = enabled.filter { ticket in
            (project == nil || ticket.projectPath.map { project!.contains($0) } == true)
                && (filter.column == nil || ticket.column == filter.column)
                && (filter.level == nil || ticket.level == filter.level)
                && (!filter.attentionOnly || ticket.attention != nil)
                && (query.isEmpty || "\(ticket.title)\n\(ticket.description)".localizedCaseInsensitiveContains(query))
        }
        // Blocked tickets first, closed ones last, otherwise in the order of the board.
        func rank(_ ticket: CTOKanbanTicket) -> Int { ticket.attention != nil ? 0 : ticket.column.isClosed ? 2 : 1 }
        let ordered = (0...2).flatMap { level in matches.filter { rank($0) == level } }
        return [
            "tickets": ordered.prefix(filter.limit).map { $0.toControlDictionary() },
            "total": matches.count,
            "paused": board.isPaused,
            "hidden_from_disabled_projects": board.tickets.count - enabled.count,
        ]
    }

    public func read(_ id: UUID, maxChars: Int = 4000) async throws -> [String: Any] {
        let ticket = try await ticket(id)
        var result = ticket.toControlDictionary()
        result["description"] = ticket.description
        result["replies"] = ticket.replies.suffix(10).map { reply in
            var entry = ["author": reply.author, "text": reply.text]
            entry["created_at"] = reply.createdAt
            return entry
        }
        let executions = if let run = ticket.activeRunID { try await client.executions(runID: run) } else { [CTOKanbanExecution]() }
        result["executions"] = executions.map { execution in
            var entry: [String: Any] = ["agent": execution.agentName, "status": execution.status]
            entry["started_at"] = execution.startedAt
            entry["finished_at"] = execution.finishedAt
            entry["exit_code"] = execution.exitCode
            entry["worktree"] = execution.worktreePath
            // The end of a log holds its conclusion.
            if let logs = execution.logs, !logs.isEmpty { entry["log_tail"] = String(logs.suffix(maxChars / executions.count)) }
            return entry
        }
        let proofs = proofs(of: ticket, executions: executions)
        if !proofs.links.isEmpty { result["links"] = proofs.links.map { $0.toControlDictionary() } }
        if !proofs.screenshots.isEmpty { result["screenshots"] = proofs.screenshots.map { $0.toControlDictionary() } }
        return result
    }

    /// Every change to the board may start an agent at once: the reply goes first so that it reads it.
    public func update(
        _ id: UUID, reply: String? = nil, column: CTOKanbanColumn? = nil,
        level: CTOTaskComplexity? = nil, priority: CTOKanbanPriority? = nil
    ) async throws -> (ticket: CTOKanbanTicket, notice: String?) {
        let reply = reply?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard reply != nil || column != nil || level != nil || priority != nil else { throw CTOKanbanError.nothingToUpdate }
        var ticket = try await ticket(id)
        if let reply {
            // Factory Studio only hands the replies of `user` over to its agents, and only they unblock a ticket.
            ticket = try await client.update(id, ["replyText": reply, "replyAuthor": "user"])
        }
        do {
            var fields: [String: Any] = [:]
            if let level { fields["level"] = level.kanbanName }
            if let priority { fields["priority"] = priority.rawValue }
            if !fields.isEmpty { ticket = try await client.update(id, fields) }
            if let column, column != ticket.column { ticket = try await client.move(id, to: column) }
        } catch where reply != nil {
            throw CTOKanbanError.repliedOnly(error.localizedDescription)
        }
        return (ticket, await waitingNotice(for: ticket))
    }

    // MARK: Helpers

    private func covers(_ ticket: CTOKanbanTicket) -> Bool {
        guard let path = ticket.projectPath else { return false }
        return targets.contains { !$0.isRemote && $0.contains(path) }
    }

    private func ticket(_ id: UUID) async throws -> CTOKanbanTicket {
        guard let ticket = try await client.board().tickets.first(where: { $0.id == id }) else { throw CTOKanbanError.unknownTicket(id) }
        guard covers(ticket) else { throw CTOKanbanError.ticketOutOfScope(ticket.title) }
        return ticket
    }

    /// Why nothing will start on a ticket waiting in "À faire", if so.
    private func waitingNotice(for ticket: CTOKanbanTicket) async -> String? {
        guard ticket.column == .todo, let board = try? await client.board(), let listeners = try? await client.listeners() else { return nil }
        if board.isPaused { return "Le Kanban de Factory Studio est en pause : le ticket attendra sa reprise." }
        if ticket.paused { return "Ce ticket est en pause dans Factory Studio." }
        guard !listeners.contains(where: { $0.takes(.todo, level: ticket.level) }) else { return nil }
        let level = ticket.level.map { "de niveau \($0.title)" } ?? "sans niveau"
        return "Aucun agent du canvas de Factory Studio ne prend les tickets \(level) : celui-ci attendra. Le preset « Usine CTO » ajoute une station par niveau."
    }

    private func proofs(of ticket: CTOKanbanTicket, executions: [CTOKanbanExecution]) -> CTOWorkerExtractedArtifacts {
        let text = (ticket.pullRequests + ticket.replies.map(\.text)).joined(separator: "\n\n")
        return CTOWorkerArtifactsExtractor.extract(
            from: text, workingDirectory: executions.last.flatMap { $0.worktreePath ?? $0.workingDirectory } ?? ticket.projectPath
        )
    }
}
