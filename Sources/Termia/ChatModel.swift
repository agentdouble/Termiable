import Foundation

/// A project visible to the Chat agent, carrying both its Kanban identity (which may be
/// local or remote on an SSH machine) and an optional local filesystem checkout path for
/// direct code inspection by `agy`.
struct ChatProjectContext: Equatable, Sendable {
    let id: UUID
    let name: String
    /// Path stored on Kanban tickets for the active Kanban target (local or remote).
    let path: String
    /// Existing local filesystem path on this Mac, if available, so `agy` can read files.
    let localPath: String?
    let spaceName: String?
    let isInProgressSpace: Bool

    var kanbanOption: KanbanProjectOption {
        KanbanProjectOption(id: id, name: name, path: path)
    }
}

/// Resolves the set of "En cours" projects exposed to the Chat agent and input selector.
enum ChatProjectResolver {
    static func isInProgressSpaceName(_ name: String) -> Bool {
        let normalized = name
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return normalized == "en cours"
    }

    static func resolve(
        document: WorkspaceDocument,
        target: KanbanMachineTarget,
        kanbanOptions: [KanbanProjectOption],
        fileManager: FileManager = .default
    ) -> [ChatProjectContext] {
        let localActiveProjects = document.activeProjects.filter { $0.connectionID == nil }
        let localInProgressSpaceIDs = Set(
            document.spaces
                .filter { $0.connectionID == nil && isInProgressSpaceName($0.name) }
                .map(\.id)
        )

        func existingLocalPath(_ candidate: String) -> String? {
            let expanded = KanbanTicket.standardizedPath(candidate)
            var isDir = ObjCBool(false)
            guard fileManager.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return expanded
        }

        func matchingLocalCheckout(forName name: String, remotePath: String) -> String? {
            let remoteLast = URL(fileURLWithPath: remotePath).lastPathComponent
            let candidates = localActiveProjects.filter { project in
                let projectLast = URL(fileURLWithPath: project.path).lastPathComponent
                return project.name.caseInsensitiveCompare(name) == .orderedSame
                    || projectLast.caseInsensitiveCompare(name) == .orderedSame
                    || project.name.caseInsensitiveCompare(remoteLast) == .orderedSame
                    || projectLast.caseInsensitiveCompare(remoteLast) == .orderedSame
            }
            // Prefer a local project inside "En cours" when multiple local checkouts share a name.
            let prioritized = candidates.sorted { lhs, rhs in
                let lhsInProgress = lhs.spaceID.map(localInProgressSpaceIDs.contains) ?? false
                let rhsInProgress = rhs.spaceID.map(localInProgressSpaceIDs.contains) ?? false
                if lhsInProgress != rhsInProgress { return lhsInProgress }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            for project in prioritized {
                if let valid = existingLocalPath(project.path) {
                    return valid
                }
            }
            return nil
        }

        switch target {
        case .local:
            let inProgressProjects = localActiveProjects.filter { project in
                project.spaceID.map(localInProgressSpaceIDs.contains) ?? false
            }
            let selected = inProgressProjects.isEmpty ? localActiveProjects : inProgressProjects
            let usingInProgressSpace = !inProgressProjects.isEmpty
            return selected.map { project in
                ChatProjectContext(
                    id: project.id,
                    name: project.name,
                    path: project.path,
                    localPath: existingLocalPath(project.path),
                    spaceName: document.space(withID: project.spaceID)?.name,
                    isInProgressSpace: usingInProgressSpace
                )
            }

        case .remote(let connection):
            let remoteInProgressSpaceIDs = Set(
                document.spaces
                    .filter { $0.connectionID == connection.id && isInProgressSpaceName($0.name) }
                    .map(\.id)
            )
            let remoteActive = document.activeProjects.filter { $0.connectionID == connection.id }
            let remoteInProgress = remoteActive.filter { project in
                project.spaceID.map(remoteInProgressSpaceIDs.contains) ?? false
            }
            if !remoteInProgress.isEmpty {
                return remoteInProgress.map { project in
                    ChatProjectContext(
                        id: project.id,
                        name: project.name,
                        path: project.path,
                        localPath: matchingLocalCheckout(forName: project.name, remotePath: project.path),
                        spaceName: document.space(withID: project.spaceID)?.name,
                        isInProgressSpace: true
                    )
                }
            }
            // Remote machine has no dedicated "En cours" space: expose all Kanban projects on that machine.
            return kanbanOptions.map { option in
                let matchingRemote = remoteActive.first {
                    $0.id == option.id || KanbanTicket.standardizedPath($0.path) == KanbanTicket.standardizedPath(option.path)
                }
                return ChatProjectContext(
                    id: option.id,
                    name: option.name,
                    path: option.path,
                    localPath: matchingLocalCheckout(forName: option.name, remotePath: option.path),
                    spaceName: matchingRemote.flatMap { document.space(withID: $0.spaceID)?.name },
                    isInProgressSpace: false
                )
            }
        }
    }
}

/// Summary of a Kanban ticket created from a Chat turn, rendered inline as a clickable card.
struct ChatCreatedTicketRef: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var description: String
    var status: KanbanStatus
    var projectID: UUID?
    var projectName: String?
    var projectPath: String?

    init(
        id: UUID,
        title: String,
        description: String = "",
        status: KanbanStatus = .todo,
        projectID: UUID? = nil,
        projectName: String? = nil,
        projectPath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.status = status
        self.projectID = projectID
        self.projectName = projectName
        self.projectPath = projectPath
    }

    init(ticket: KanbanTicket) {
        self.id = ticket.id
        self.title = ticket.title
        self.description = ticket.description
        self.status = ticket.status
        self.projectID = ticket.projectID
        self.projectName = ticket.displayProjectName
        self.projectPath = ticket.projectPath
    }
}

struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Equatable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    var text: String
    var selectedProjectID: UUID?
    var selectedProjectName: String?
    var selectedProjectPath: String?
    var createdTickets: [ChatCreatedTicketRef]
    var error: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        selectedProjectID: UUID? = nil,
        selectedProjectName: String? = nil,
        selectedProjectPath: String? = nil,
        createdTickets: [ChatCreatedTicketRef] = [],
        error: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.selectedProjectID = selectedProjectID
        self.selectedProjectName = selectedProjectName
        self.selectedProjectPath = selectedProjectPath
        self.createdTickets = createdTickets
        self.error = error
        self.createdAt = createdAt
    }
}

struct ChatDocument: Codable, Equatable, Sendable {
    var version: Int = 1
    var conversationID: String?
    var selectedProjectID: UUID?
    var messages: [ChatMessage] = []
}

/// Parsed request emitted by `agy` inside a ```kanban-todo fenced block.
struct ChatKanbanTicketAction: Equatable, Sendable {
    let title: String
    let description: String
    let status: KanbanStatus
    let projectHint: String?
    let projectPathHint: String?
    let projectIDHint: UUID?

    func makeDraft(
        selectedProject: ChatProjectContext?,
        availableProjects: [ChatProjectContext]
    ) -> KanbanTicketDraft {
        let resolved = resolveProject(selectedProject: selectedProject, availableProjects: availableProjects)
        let combinedRequest: String
        if description.isEmpty {
            combinedRequest = title
        } else {
            combinedRequest = "\(title)\n\(description)"
        }
        return KanbanTicketDraft(
            request: combinedRequest,
            status: status,
            projectID: resolved?.id,
            projectName: resolved?.name ?? projectHint,
            projectPath: resolved?.path ?? projectPathHint,
            progress: nil,
            prURL: nil,
            branch: nil,
            jobID: nil,
            paused: false,
            needsAttention: false,
            error: nil
        )
    }

    private func resolveProject(
        selectedProject: ChatProjectContext?,
        availableProjects: [ChatProjectContext]
    ) -> ChatProjectContext? {
        if let projectIDHint,
           let match = availableProjects.first(where: { $0.id == projectIDHint }) {
            return match
        }
        if let projectPathHint, !projectPathHint.isEmpty {
            let norm = KanbanTicket.standardizedPath(projectPathHint)
            if let match = availableProjects.first(where: {
                KanbanTicket.standardizedPath($0.path) == norm
                    || $0.localPath.map(KanbanTicket.standardizedPath) == norm
            }) {
                return match
            }
        }
        if let projectHint, !projectHint.isEmpty {
            let cleaned = projectHint.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = availableProjects.first(where: {
                $0.name.caseInsensitiveCompare(cleaned) == .orderedSame
                    || URL(fileURLWithPath: $0.path).lastPathComponent.caseInsensitiveCompare(cleaned) == .orderedSame
                    || $0.localPath.map { URL(fileURLWithPath: $0).lastPathComponent.caseInsensitiveCompare(cleaned) == .orderedSame } == true
            }) {
                return exact
            }
            if let fuzzy = availableProjects.first(where: {
                $0.name.localizedCaseInsensitiveContains(cleaned) || cleaned.localizedCaseInsensitiveContains($0.name)
            }) {
                return fuzzy
            }
        }
        return selectedProject
    }
}

/// Extracts structured ```kanban-todo JSON blocks from an assistant Markdown response
/// and strips successfully parsed blocks from the user-facing Markdown.
enum ChatKanbanActionParser {
    struct ParseResult: Equatable, Sendable {
        let displayMarkdown: String
        let actions: [ChatKanbanTicketAction]
    }

    private static let supportedLanguages: Set<String> = [
        "kanban-todo",
        "kanban_todo",
        "kanban-todos",
        "kanban-ticket",
        "kanban-tickets",
        "kanban",
    ]

    static func parse(_ markdown: String) -> ParseResult {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var keptLines: [String] = []
        var actions: [ChatKanbanTicketAction] = []

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = openingKanbanFence(trimmed) {
                var bodyLines: [String] = []
                var cursor = index + 1
                var closed = false
                while cursor < lines.count {
                    let candidate = lines[cursor].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence),
                       candidate.dropFirst(fence.count).trimmingCharacters(in: .whitespaces).isEmpty {
                        closed = true
                        cursor += 1
                        break
                    }
                    bodyLines.append(lines[cursor])
                    cursor += 1
                }
                if closed {
                    let rawJSON = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    let parsed = decodeActions(from: rawJSON)
                    if !parsed.isEmpty {
                        actions.append(contentsOf: parsed)
                        index = cursor
                        continue
                    }
                }
            }
            keptLines.append(line)
            index += 1
        }

        // Collapse triple+ blank lines left behind after stripping fenced blocks.
        var compactLines: [String] = []
        var consecutiveBlanks = 0
        for line in keptLines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                consecutiveBlanks += 1
                if consecutiveBlanks <= 1 {
                    compactLines.append("")
                }
            } else {
                consecutiveBlanks = 0
                compactLines.append(line)
            }
        }
        let cleaned = compactLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return ParseResult(displayMarkdown: cleaned, actions: actions)
    }

    private static func openingKanbanFence(_ trimmed: String) -> String? {
        for marker in ["```", "~~~"] where trimmed.hasPrefix(marker) {
            let rest = trimmed.dropFirst(marker.count)
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            if supportedLanguages.contains(rest) {
                return marker
            }
        }
        return nil
    }

    private static func decodeActions(from rawJSON: String) -> [ChatKanbanTicketAction] {
        guard let data = rawJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        if let dict = object as? [String: Any] {
            if let nested = dict["tickets"] as? [[String: Any]] {
                return nested.compactMap(decodeSingleAction)
            }
            if let nested = dict["todos"] as? [[String: Any]] {
                return nested.compactMap(decodeSingleAction)
            }
            return decodeSingleAction(dict).map { [$0] } ?? []
        }
        if let array = object as? [[String: Any]] {
            return array.compactMap(decodeSingleAction)
        }
        return []
    }

    private static func decodeSingleAction(_ dict: [String: Any]) -> ChatKanbanTicketAction? {
        let rawTitle = (dict["title"] as? String) ?? ""
        let rawDescription = (dict["description"] as? String) ?? ""
        let cleanedTitle = KanbanTicket.cleanedTitle(rawTitle)
        let cleanedDescription = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)

        let title: String
        let description: String
        if !cleanedTitle.isEmpty {
            title = cleanedTitle
            description = cleanedDescription
        } else if let rawRequest = dict["request"] as? String ?? dict["text"] as? String {
            let split = KanbanTicket.splitRequest(rawRequest)
            guard !split.title.isEmpty else { return nil }
            title = split.title
            description = split.description
        } else {
            return nil
        }

        let status: KanbanStatus
        if let rawStatus = dict["status"] as? String,
           let decoded = try? JSONDecoder().decode(KanbanStatus.self, from: Data("\"\(rawStatus)\"".utf8)) {
            status = decoded
        } else {
            status = .todo
        }

        let projectHint = KanbanTicket.cleanedOptional(
            (dict["project"] as? String) ?? (dict["project_name"] as? String)
        )
        let projectPathHint = KanbanTicket.cleanedOptional(dict["project_path"] as? String)
        let projectIDHint = (dict["project_id"] as? String).flatMap(UUID.init(uuidString:))

        return ChatKanbanTicketAction(
            title: title,
            description: description,
            status: status,
            projectHint: projectHint,
            projectPathHint: projectPathHint,
            projectIDHint: projectIDHint
        )
    }
}

/// Builds concise, structured prompts for the single `agy` Chat agent.
enum ChatPromptBuilder {
    static func buildPrompt(
        userMessage: String,
        isFirstTurn: Bool,
        machineLabel: String,
        projects: [ChatProjectContext],
        selectedProject: ChatProjectContext?,
        openTickets: [KanbanTicket]
    ) -> String {
        var sections: [String] = []

        if isFirstTurn {
            sections.append("""
            Tu es l’assistant unique de Termiable (agent `agy`) dédié à la coordination des projets « En cours » de Jeremy et à la création de tâches dans le Kanban.

            Règles de fonctionnement :
            - Réponds de façon concise, claire et directe, en français (sauf si l’utilisateur écrit dans une autre langue).
            - Tu as accès en lecture aux dossiers locaux des projets « En cours » ci-dessous : tu peux lire des fichiers, explorer le code ou consulter la mémoire projet si cela t’aide à rédiger un ticket précis ou répondre à une question.
            - Ne modifie pas le code source des projets et n’édite pas `kanban.json` directement depuis le shell : ton rôle ici est de discuter, clarifier et créer des tickets Kanban.
            - Pour créer un ou plusieurs tickets dans le Kanban (colonne `todo` par défaut), ajoute à la fin de ta réponse un bloc JSON clôturé avec le langage exact `kanban-todo` :
            ```kanban-todo
            [
              {
                "project": "NomDuProjet",
                "title": "Titre concis et actionnable",
                "description": "Contexte, comportement attendu et critères d’acceptation en Markdown",
                "status": "todo"
              }
            ]
            ```
            - Termiable intercepte automatiquement chaque bloc `kanban-todo`, crée immédiatement les cartes dans le Kanban actif (local ou distant) et les affiche sous forme de cartes dans le chat.
            - Si l’utilisateur a sélectionné un projet dans la barre d’input, cible ce projet par défaut sans lui demander de le répéter.
            - Si aucun projet n’est sélectionné (`Auto`) et que le projet cible est ambigu, pose une question courte plutôt que de deviner au hasard.
            - Si l’utilisateur pose juste une question ou réfléchit sans demander de créer de tâche, réponds normalement sans émettre de bloc `kanban-todo`.
            """)
        }

        // Always include a fresh compact context block so project selection & open tickets stay up to date.
        var contextLines: [String] = []
        contextLines.append("[Contexte Termiable — Kanban : \(machineLabel)]")
        if let selectedProject {
            var line = "Projet sélectionné dans la barre d’input : \(selectedProject.name) (kanban_path: \(selectedProject.path)"
            if let localPath = selectedProject.localPath, localPath != selectedProject.path {
                line += ", local_path: \(localPath)"
            }
            line += ")"
            contextLines.append(line)
        } else {
            contextLines.append("Projet sélectionné dans la barre d’input : Auto (déduire parmi les projets « En cours »)")
        }

        if !projects.isEmpty {
            let scopeLabel = projects.allSatisfy(\.isInProgressSpace) ? "Projets « En cours »" : "Projets actifs"
            contextLines.append("\(scopeLabel) :")
            for project in projects {
                var entry = "- \(project.name) | path: \(project.path)"
                if let localPath = project.localPath, localPath != project.path {
                    entry += " | local: \(localPath)"
                }
                contextLines.append(entry)
            }
        } else {
            contextLines.append("Projets « En cours » : aucun projet configuré pour le moment.")
        }

        let activeTickets = openTickets.filter { $0.status != .done && $0.status != .rejected }
        if !activeTickets.isEmpty {
            let scopedTickets: [KanbanTicket]
            if let selectedProject {
                let normSelected = KanbanTicket.standardizedPath(selectedProject.path)
                let matching = activeTickets.filter { ticket in
                    ticket.projectID == selectedProject.id
                        || ticket.projectPath.map(KanbanTicket.standardizedPath) == normSelected
                        || ticket.displayProjectName?.caseInsensitiveCompare(selectedProject.name) == .orderedSame
                }
                scopedTickets = matching.isEmpty ? activeTickets : matching
            } else {
                scopedTickets = activeTickets
            }
            let preview = scopedTickets.prefix(15)
            contextLines.append("Tickets Kanban ouverts (\(scopedTickets.count)) :")
            for ticket in preview {
                let proj = ticket.displayProjectName ?? "Sans projet"
                contextLines.append("- [\(ticket.status.rawValue)] (\(proj)) \(ticket.title)")
            }
            if scopedTickets.count > preview.count {
                contextLines.append("- … et \(scopedTickets.count - preview.count) autre(s)")
            }
        }

        sections.append(contextLines.joined(separator: "\n"))
        sections.append("Message de l’utilisateur :\n\(userMessage)")
        return sections.joined(separator: "\n\n")
    }
}

/// Option displayed in the `/` inline project picker above the Chat input bar.
struct ChatSlashProjectOption: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case auto
        case project(ChatProjectContext)
    }

    let kind: Kind
    let title: String

    var projectID: UUID? {
        switch kind {
        case .auto: return nil
        case .project(let project): return project.id
        }
    }

    var project: ChatProjectContext? {
        switch kind {
        case .auto: return nil
        case .project(let project): return project
        }
    }
}

/// Pure detection, filtering, and prefix extraction for `/` project commands in the Chat input bar.
enum ChatSlashProjectMatcher {
    struct ActiveToken: Equatable, Sendable {
        /// UTF-16 range covering `/` and the typed query up to the cursor.
        let range: NSRange
        let query: String
    }

    /// Detects an active `/query` token right before `cursorUTF16` when `/` starts at index 0
    /// or immediately follows whitespace (ignoring paths like `Sources/Termia` or URLs `https://`).
    static func activeToken(in text: String, cursorUTF16: Int) -> ActiveToken? {
        let ns = text as NSString
        let clampedCursor = max(0, min(cursorUTF16, ns.length))
        guard clampedCursor > 0 else { return nil }

        var tokenStart = clampedCursor
        while tokenStart > 0 {
            let unit = ns.character(at: tokenStart - 1)
            if let scalar = UnicodeScalar(unit), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                break
            }
            tokenStart -= 1
        }

        let length = clampedCursor - tokenStart
        guard length >= 1, ns.character(at: tokenStart) == 0x2F /* '/' */ else {
            return nil
        }

        let query = ns.substring(with: NSRange(location: tokenStart + 1, length: length - 1))
        // Ignore double slashes or nested path segments like `//` or `/foo/bar`.
        if query.contains("/") { return nil }

        return ActiveToken(range: NSRange(location: tokenStart, length: length), query: query)
    }

    static func options(
        for query: String,
        projects: [ChatProjectContext],
        allInProgress: Bool
    ) -> [ChatSlashProjectOption] {
        let normQuery = normalize(query)
        let autoTitle = (allInProgress && !projects.isEmpty) ? "Auto · En cours" : "Auto"
        let autoOption = ChatSlashProjectOption(kind: .auto, title: autoTitle)

        if normQuery.isEmpty {
            return projects.map { ChatSlashProjectOption(kind: .project($0), title: $0.name) } + [autoOption]
        }

        var prefixMatches: [ChatSlashProjectOption] = []
        var substringMatches: [ChatSlashProjectOption] = []

        for project in projects {
            let nameNorm = normalize(project.name)
            let baseNorm = normalize(URL(fileURLWithPath: project.path).lastPathComponent)
            let option = ChatSlashProjectOption(kind: .project(project), title: project.name)
            if nameNorm.hasPrefix(normQuery) || baseNorm.hasPrefix(normQuery) {
                prefixMatches.append(option)
            } else if nameNorm.contains(normQuery) || baseNorm.contains(normQuery) {
                substringMatches.append(option)
            }
        }

        if "auto".hasPrefix(normQuery) || "en cours".hasPrefix(normQuery) {
            prefixMatches.append(autoOption)
        } else if "auto en cours".contains(normQuery) {
            substringMatches.append(autoOption)
        }

        return prefixMatches + substringMatches
    }

    /// If the user typed `/<projectName> <message>` (or `/auto <message>`) and hit Return directly,
    /// extracts the target project and returns the remaining message text.
    static func extractLeadingProjectPrefix(
        from text: String,
        projects: [ChatProjectContext]
    ) -> (project: ChatProjectContext?, matched: Bool, remainingText: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return (nil, false, trimmed) }

        let withoutSlash = trimmed.dropFirst()
        guard let splitIndex = withoutSlash.firstIndex(where: { $0.isWhitespace }) else {
            return (nil, false, trimmed)
        }
        let token = String(withoutSlash[..<splitIndex])
        guard !token.isEmpty, !token.contains("/") else {
            return (nil, false, trimmed)
        }
        let remainder = withoutSlash[splitIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else {
            return (nil, false, trimmed)
        }

        let normToken = normalize(token)
        if normToken == "auto" {
            return (nil, true, remainder)
        }

        if let match = projects.first(where: {
            normalize($0.name) == normToken
                || normalize(URL(fileURLWithPath: $0.path).lastPathComponent) == normToken
        }) {
            return (match, true, remainder)
        }

        return (nil, false, trimmed)
    }

    private static func normalize(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

