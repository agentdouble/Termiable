import Foundation
import MimpliControlCore

extension WorkspaceController {
    // MARK: - Control API (CLI / MCP)

    func controlKanbanList(_ args: [String: Any]) throws -> [String: Any] {
        reloadKanbanFromDisk(allowRetry: false)
        let projectID = controlID(args, "project_id")
        let filterPath = (args["project_path"] as? String).flatMap { KanbanTicket.cleanedOptional($0) }.map(KanbanTicket.standardizedPath)
        let filterStatus = (args["status"] as? String).flatMap(KanbanStatus.init(rawValue:))

        let matchedProjectPath = projectID.flatMap { id in
            document.projects.first(where: { $0.id == id }).map { KanbanTicket.standardizedPath($0.path) }
        }

        let tickets = kanbanDocument.tickets.filter { ticket in
            if let filterStatus, ticket.status != filterStatus { return false }
            if let projectID {
                let matchesID = ticket.projectID == projectID
                let matchesPath = matchedProjectPath != nil && ticket.projectPath.map(KanbanTicket.standardizedPath) == matchedProjectPath
                if !matchesID && !matchesPath { return false }
            }
            if let filterPath {
                if ticket.projectPath.map(KanbanTicket.standardizedPath) != filterPath { return false }
            }
            return true
        }
        return [
            "kanban_file": kanbanStore.url.path,
            "pause": kanbanDocument.effectivePause.controlDictionary(),
            "tickets": tickets.map { $0.controlDictionary() },
        ]
    }

    func controlKanbanCreate(_ args: [String: Any]) throws -> [String: Any] {
        let title = KanbanTicket.cleanedTitle(args["title"] as! String)
        guard !title.isEmpty else { throw ControlFailure("Ticket title cannot be empty.") }
        let status = (args["status"] as? String).flatMap(KanbanStatus.init(rawValue:)) ?? .todo
        let project = try resolveKanbanProject(args)
        let prURL = KanbanTicket.cleanedOptional(args["pr_url"] as? String)
        let prURLs = args["pr_urls"] as? [String] ?? []
        let now = Date()
        let initialReplies: [KanbanReply]
        if let rawReply = KanbanTicket.cleanedOptional(args["reply"] as? String) {
            initialReplies = [KanbanReply(author: "user", text: rawReply, createdAt: now)]
        } else {
            initialReplies = []
        }
        let ticket = KanbanTicket(
            title: title,
            description: args["description"] as? String ?? "",
            status: status,
            projectID: project.id,
            projectName: project.name,
            projectPath: project.path,
            progress: args["progress"] as? String,
            prURL: prURL,
            prURLs: prURLs,
            branch: args["branch"] as? String,
            jobID: args["job_id"] as? String,
            paused: args["paused"] as? Bool ?? false,
            needsAttention: args["needs_attention"] as? Bool ?? false,
            error: args["error"] as? String,
            reviewFeedback: args["review_feedback"] as? String,
            replies: initialReplies,
            createdAt: now,
            updatedAt: now
        )
        try applyKanbanMutation { doc in
            doc.tickets.append(ticket)
        }
        return [
            "id": ticket.id.uuidString,
            "kanban_file": kanbanStore.url.path,
            "ticket": ticket.controlDictionary(),
        ]
    }

    func controlKanbanUpdate(_ args: [String: Any]) throws -> [String: Any] {
        let id = controlID(args, "id")!
        let projectUpdate: (id: UUID?, name: String?, path: String?)? =
            (args["project_id"] != nil || args["project_path"] != nil) ? try resolveKanbanProject(args) : nil
        var updatedTicket: KanbanTicket?

        try applyKanbanMutation { doc in
            guard let index = doc.tickets.firstIndex(where: { $0.id == id }) else {
                throw ControlFailure("Unknown kanban ticket ID. Refresh mimpli_kanban_list.")
            }
            var ticket = doc.tickets[index]
            if let rawTitle = args["title"] as? String {
                let title = KanbanTicket.cleanedTitle(rawTitle)
                guard !title.isEmpty else { throw ControlFailure("Ticket title cannot be empty.") }
                ticket.title = title
            }
            if let description = args["description"] as? String {
                ticket.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let rawStatus = args["status"] as? String, let status = KanbanStatus(rawValue: rawStatus) {
                ticket.status = status
            }
            if let projectUpdate {
                ticket.projectID = projectUpdate.id
                ticket.projectName = projectUpdate.name
                ticket.projectPath = projectUpdate.path
            }
            if let progress = args["progress"] as? String {
                ticket.progress = KanbanTicket.cleanedOptional(progress)
            }
            let hasPRURL = args["pr_url"] != nil
            let hasPRURLs = args["pr_urls"] != nil
            if hasPRURL || hasPRURLs {
                let nextPrimary = hasPRURL ? KanbanTicket.cleanedOptional(args["pr_url"] as? String) : ticket.prURL
                let baseList: [String]
                if hasPRURLs {
                    baseList = args["pr_urls"] as? [String] ?? []
                } else {
                    baseList = ticket.prURLs.filter { $0 != ticket.prURL }
                }
                let normalized = KanbanTicket.normalizedURLs(baseList, primary: nextPrimary)
                ticket.prURL = nextPrimary ?? normalized.first
                ticket.prURLs = normalized
            }
            if let branch = args["branch"] as? String {
                ticket.branch = KanbanTicket.cleanedOptional(branch)
            }
            if let jobID = args["job_id"] as? String {
                ticket.jobID = KanbanTicket.cleanedOptional(jobID)
            }
            if let paused = args["paused"] as? Bool {
                ticket.paused = paused
                if paused && args["progress"] == nil {
                    ticket.progress = ticket.status == .merge ? "En pause · Fusion" : "En pause"
                } else if !paused && args["progress"] == nil,
                          ticket.progress == "En pause"
                              || ticket.progress == "En pause · Fusion"
                              || ticket.progress == "En pause · Échec" {
                    ticket.progress = nil
                }
            }
            if let resumeRequested = args["resume_requested"] as? Bool {
                ticket.resumeRequested = resumeRequested
                if resumeRequested {
                    ticket.paused = false
                    if args["needs_attention"] == nil {
                        ticket.needsAttention = false
                    }
                    if args["error"] == nil {
                        ticket.error = nil
                    }
                    if args["progress"] == nil {
                        ticket.progress = ticket.status == .merge ? "Reprise fusion…" : "Reprise…"
                    }
                }
            }
            if let needsAttention = args["needs_attention"] as? Bool {
                ticket.needsAttention = needsAttention
            }
            if let errorText = args["error"] as? String {
                ticket.error = KanbanTicket.cleanedOptional(errorText)
            }
            if let reviewFeedback = args["review_feedback"] as? String {
                ticket.reviewFeedback = KanbanTicket.cleanedOptional(reviewFeedback)
            }
            if let rawReply = args["reply"] as? String, let replyText = KanbanTicket.cleanedOptional(rawReply) {
                ticket.replies.append(KanbanReply(author: "user", text: replyText))
                if args["review_feedback"] == nil && ticket.jobID != nil && ticket.status != .done {
                    ticket.reviewFeedback = KanbanTicket.mergedFeedback(ticket.reviewFeedback, appending: replyText)
                }
            }
            ticket.updatedAt = Date()
            doc.tickets[index] = ticket
            updatedTicket = ticket
        }

        guard let ticket = updatedTicket else {
            throw ControlFailure("Unknown kanban ticket ID. Refresh mimpli_kanban_list.")
        }
        return [
            "id": ticket.id.uuidString,
            "kanban_file": kanbanStore.url.path,
            "ticket": ticket.controlDictionary(),
        ]
    }

    func controlKanbanDelete(_ args: [String: Any]) throws -> [String: Any] {
        let id = controlID(args, "id")!
        try applyKanbanMutation { doc in
            guard let index = doc.tickets.firstIndex(where: { $0.id == id }) else {
                throw ControlFailure("Unknown kanban ticket ID. Refresh mimpli_kanban_list.")
            }
            doc.tickets.remove(at: index)
        }
        return [
            "id": id.uuidString,
            "deleted": true,
            "kanban_file": kanbanStore.url.path,
        ]
    }

    private func resolveKanbanProject(_ args: [String: Any]) throws -> (id: UUID?, name: String?, path: String?) {
        if let projectID = controlID(args, "project_id") {
            guard let project = document.projects.first(where: { $0.id == projectID }) else {
                throw ControlFailure("Unknown project_id. Refresh mimpli_state.")
            }
            return (project.id, project.name, project.path)
        }
        if let rawPath = args["project_path"] as? String {
            guard let cleaned = KanbanTicket.cleanedOptional(rawPath) else {
                return (nil, nil, nil)
            }
            let standardized = KanbanTicket.standardizedPath(cleaned)
            if let existing = document.projects.first(where: { KanbanTicket.standardizedPath($0.path) == standardized }) {
                return (existing.id, existing.name, existing.path)
            }
            let name = URL(fileURLWithPath: standardized).lastPathComponent
            return (nil, name.isEmpty ? nil : name, standardized)
        }
        return (nil, nil, nil)
    }
}
