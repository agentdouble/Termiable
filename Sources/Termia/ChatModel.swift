import Foundation

/// A workspace space explicitly opened to the Chat on the active machine.
struct ChatSpaceContext: Equatable, Sendable {
    let id: UUID
    let name: String
    let projectCount: Int
}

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
    let spaceID: UUID?
    let spaceName: String?
    let isOpenSpace: Bool

    var kanbanOption: KanbanProjectOption {
        KanbanProjectOption(id: id, name: name, path: path)
    }
}

/// Resolves the spaces opened to Chat (`space.isChatEnabled`) and their projects for a target machine.
enum ChatProjectResolver {
    struct ResolvedScope: Equatable, Sendable {
        let spaces: [ChatSpaceContext]
        let projects: [ChatProjectContext]
        let usesOpenSpaces: Bool
    }

    static func isInProgressSpaceName(_ name: String) -> Bool {
        let normalized = name
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return normalized == "en cours"
    }

    static func resolveScope(
        document: WorkspaceDocument,
        target: KanbanMachineTarget,
        kanbanOptions: [KanbanProjectOption],
        fileManager: FileManager = .default
    ) -> ResolvedScope {
        let localActiveProjects = document.activeProjects.filter { $0.connectionID == nil }
        let localOpenSpaceIDs = Set(
            document.spaces
                .filter { $0.connectionID == nil && $0.isChatEnabled }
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
            let prioritized = candidates.sorted { lhs, rhs in
                let lhsOpen = lhs.spaceID.map(localOpenSpaceIDs.contains) ?? false
                let rhsOpen = rhs.spaceID.map(localOpenSpaceIDs.contains) ?? false
                if lhsOpen != rhsOpen { return lhsOpen }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            for project in prioritized {
                if let valid = existingLocalPath(project.path) {
                    return valid
                }
            }
            return nil
        }

        let machineConnectionID = target.connectionID
        let machineSpaces = document.spaces.filter { $0.connectionID == machineConnectionID }
        let openSpaces = machineSpaces.filter(\.isChatEnabled)
        let openSpaceIDs = Set(openSpaces.map(\.id))
        let hasExplicitChatConfig = machineSpaces.contains { $0.chatEnabled != nil }

        switch target {
        case .local:
            if !openSpaces.isEmpty {
                let projects = localActiveProjects
                    .filter { project in project.spaceID.map(openSpaceIDs.contains) ?? false }
                    .map { project in
                        ChatProjectContext(
                            id: project.id,
                            name: project.name,
                            path: project.path,
                            localPath: existingLocalPath(project.path),
                            spaceID: project.spaceID,
                            spaceName: document.space(withID: project.spaceID)?.name,
                            isOpenSpace: true
                        )
                    }
                let spaceContexts = openSpaces.map { space in
                    ChatSpaceContext(
                        id: space.id,
                        name: space.name,
                        projectCount: projects.filter { $0.spaceID == space.id }.count
                    )
                }
                return ResolvedScope(spaces: spaceContexts, projects: projects, usesOpenSpaces: true)
            }
            if hasExplicitChatConfig {
                return ResolvedScope(spaces: [], projects: [], usesOpenSpaces: true)
            }
            // Fallback when no space has been opened or configured yet (e.g. fresh workspace).
            let projects = localActiveProjects.map { project in
                ChatProjectContext(
                    id: project.id,
                    name: project.name,
                    path: project.path,
                    localPath: existingLocalPath(project.path),
                    spaceID: project.spaceID,
                    spaceName: document.space(withID: project.spaceID)?.name,
                    isOpenSpace: false
                )
            }
            return ResolvedScope(spaces: [], projects: projects, usesOpenSpaces: false)

        case .remote(let connection):
            let remoteActive = document.activeProjects.filter { $0.connectionID == connection.id }
            if !openSpaces.isEmpty {
                let projects = remoteActive
                    .filter { project in project.spaceID.map(openSpaceIDs.contains) ?? false }
                    .map { project in
                        ChatProjectContext(
                            id: project.id,
                            name: project.name,
                            path: project.path,
                            localPath: matchingLocalCheckout(forName: project.name, remotePath: project.path),
                            spaceID: project.spaceID,
                            spaceName: document.space(withID: project.spaceID)?.name,
                            isOpenSpace: true
                        )
                    }
                let spaceContexts = openSpaces.map { space in
                    ChatSpaceContext(
                        id: space.id,
                        name: space.name,
                        projectCount: projects.filter { $0.spaceID == space.id }.count
                    )
                }
                return ResolvedScope(spaces: spaceContexts, projects: projects, usesOpenSpaces: true)
            }
            if hasExplicitChatConfig {
                return ResolvedScope(spaces: [], projects: [], usesOpenSpaces: true)
            }
            // Remote machine has no open/configured spaces: expose all Kanban projects on that machine.
            let projects = kanbanOptions.map { option in
                let matchingRemote = remoteActive.first {
                    $0.id == option.id || KanbanTicket.standardizedPath($0.path) == KanbanTicket.standardizedPath(option.path)
                }
                return ChatProjectContext(
                    id: option.id,
                    name: option.name,
                    path: option.path,
                    localPath: matchingLocalCheckout(forName: option.name, remotePath: option.path),
                    spaceID: matchingRemote?.spaceID,
                    spaceName: matchingRemote.flatMap { document.space(withID: $0.spaceID)?.name },
                    isOpenSpace: false
                )
            }
            return ResolvedScope(spaces: [], projects: projects, usesOpenSpaces: false)
        }
    }

    static func resolve(
        document: WorkspaceDocument,
        target: KanbanMachineTarget,
        kanbanOptions: [KanbanProjectOption],
        fileManager: FileManager = .default
    ) -> [ChatProjectContext] {
        resolveScope(
            document: document,
            target: target,
            kanbanOptions: kanbanOptions,
            fileManager: fileManager
        ).projects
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
    var targetConnectionID: UUID?
    var targetMachineName: String?
    var targetIsLocal: Bool?

    init(
        id: UUID,
        title: String,
        description: String = "",
        status: KanbanStatus = .todo,
        projectID: UUID? = nil,
        projectName: String? = nil,
        projectPath: String? = nil,
        targetConnectionID: UUID? = nil,
        targetMachineName: String? = nil,
        targetIsLocal: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.status = status
        self.projectID = projectID
        self.projectName = projectName
        self.projectPath = projectPath
        self.targetConnectionID = targetConnectionID
        self.targetMachineName = targetMachineName
        self.targetIsLocal = targetIsLocal
    }

    init(ticket: KanbanTicket, target: KanbanMachineTarget = .local) {
        self.id = ticket.id
        self.title = ticket.title
        self.description = ticket.description
        self.status = ticket.status
        self.projectID = ticket.projectID
        self.projectName = ticket.displayProjectName
        self.projectPath = ticket.projectPath
        self.targetConnectionID = target.connectionID
        self.targetMachineName = target.isRemote ? target.displayName : nil
        self.targetIsLocal = !target.isRemote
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
    var targetMachineName: String?
    var selectedSpaceName: String?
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
        targetMachineName: String? = nil,
        selectedSpaceName: String? = nil,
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
        self.targetMachineName = targetMachineName
        self.selectedSpaceName = selectedSpaceName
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
    var selectedSpaceID: UUID?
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
        spaces: [ChatSpaceContext] = [],
        projects: [ChatProjectContext],
        selectedSpace: ChatSpaceContext? = nil,
        selectedProject: ChatProjectContext?,
        openTickets: [KanbanTicket]
    ) -> String {
        var sections: [String] = []

        if isFirstTurn {
            sections.append("""
            Tu es l’assistant unique de Termiable (agent `agy`) dédié à la coordination des projets ouverts au chat de Jeremy et à la création de tâches dans le Kanban.

            Règles de fonctionnement :
            - Réponds de façon concise, claire et directe, en français (sauf si l’utilisateur écrit dans une autre langue).
            - Tu as accès en lecture aux dossiers locaux des projets listés ci-dessous : tu peux lire des fichiers, explorer le code ou consulter la mémoire projet si cela t’aide à rédiger un ticket précis ou répondre à une question.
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
            - Si un espace ou le mode `Auto` est sélectionné et que le projet cible est ambigu, pose une question courte plutôt que de deviner au hasard.
            - Si l’utilisateur pose juste une question ou réfléchit sans demander de créer de tâche, réponds normalement sans émettre de bloc `kanban-todo`.
            """)
        }

        // Always include a fresh compact context block so machine, space/project selection & open tickets stay up to date.
        var contextLines: [String] = []
        contextLines.append("[Contexte Termiable — Machine & Kanban : \(machineLabel)]")
        if let selectedProject {
            var line = "Projet sélectionné dans la barre d’input : \(selectedProject.name) (kanban_path: \(selectedProject.path)"
            if let localPath = selectedProject.localPath, localPath != selectedProject.path {
                line += ", local_path: \(localPath)"
            }
            line += ")"
            contextLines.append(line)
        } else if let selectedSpace {
            contextLines.append("Espace sélectionné dans la barre d’input : \(selectedSpace.name)")
        } else {
            let spaceNames = spaces.map(\.name).joined(separator: ", ")
            if !spaceNames.isEmpty {
                contextLines.append("Cible sélectionnée : Auto (espaces ouverts au chat : \(spaceNames))")
            } else {
                contextLines.append("Cible sélectionnée : Auto (déduire parmi les projets actifs sur \(machineLabel))")
            }
        }

        let scopedProjects: [ChatProjectContext]
        if let selectedSpace {
            let inSpace = projects.filter { $0.spaceID == selectedSpace.id }
            scopedProjects = inSpace.isEmpty ? projects : inSpace
        } else {
            scopedProjects = projects
        }

        if !scopedProjects.isEmpty {
            let scopeLabel: String
            if let selectedSpace {
                scopeLabel = "Projets de l’espace « \(selectedSpace.name) »"
            } else if !spaces.isEmpty {
                scopeLabel = "Projets ouverts au chat"
            } else {
                scopeLabel = "Projets actifs sur \(machineLabel)"
            }
            contextLines.append("\(scopeLabel) :")
            for project in scopedProjects {
                var entry = "- \(project.name)"
                if let spaceName = project.spaceName, !spaceName.isEmpty {
                    entry += " [\(spaceName)]"
                }
                entry += " | path: \(project.path)"
                if let localPath = project.localPath, localPath != project.path {
                    entry += " | local: \(localPath)"
                }
                contextLines.append(entry)
            }
        } else {
            contextLines.append("Projets ouverts au chat : aucun projet configuré pour cette machine.")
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

// MARK: - Inline `/` (Spaces & Projects) and `@` (Machines) Pickers

/// Option displayed in the `/` inline picker above the Chat input bar.
struct ChatSlashProjectOption: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case auto
        case space(ChatSpaceContext)
        case project(ChatProjectContext)
    }

    let kind: Kind
    let title: String
    let subtitle: String?

    var projectID: UUID? {
        if case .project(let project) = kind { return project.id }
        return nil
    }

    var spaceID: UUID? {
        if case .space(let space) = kind { return space.id }
        return nil
    }

    var project: ChatProjectContext? {
        if case .project(let project) = kind { return project }
        return nil
    }

    var space: ChatSpaceContext? {
        if case .space(let space) = kind { return space }
        return nil
    }
}

/// Option displayed in the `@` inline machine picker above the Chat input bar.
struct ChatAtMachineOption: Equatable, Sendable {
    /// `nil` means "Ce Mac" (local machine); non-nil targets that SSH connection.
    let connection: SSHConnection?
    let title: String
    let subtitle: String?

    var connectionID: UUID? { connection?.id }
    var target: KanbanMachineTarget {
        connection.map(KanbanMachineTarget.remote) ?? .local
    }
}

/// Pure detection, filtering, and prefix extraction for `/` (open spaces & projects) in the Chat input bar.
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
        if query.contains("/") { return nil }

        return ActiveToken(range: NSRange(location: tokenStart, length: length), query: query)
    }

    static func options(
        for query: String,
        spaces: [ChatSpaceContext] = [],
        projects: [ChatProjectContext],
        usesOpenSpaces: Bool = false
    ) -> [ChatSlashProjectOption] {
        let normQuery = normalize(query)
        let autoTitle: String
        if spaces.count == 1 {
            autoTitle = "Auto · \(spaces[0].name)"
        } else if spaces.count > 1 {
            autoTitle = "Auto · \(spaces.count) espaces"
        } else {
            autoTitle = "Auto"
        }
        let autoOption = ChatSlashProjectOption(kind: .auto, title: autoTitle, subtitle: nil)

        func makeSpaceOption(_ space: ChatSpaceContext) -> ChatSlashProjectOption {
            let countLabel = space.projectCount == 1 ? "1 projet" : "\(space.projectCount) projets"
            return ChatSlashProjectOption(kind: .space(space), title: space.name, subtitle: countLabel)
        }

        func makeProjectOption(_ project: ChatProjectContext) -> ChatSlashProjectOption {
            ChatSlashProjectOption(kind: .project(project), title: project.name, subtitle: project.spaceName)
        }

        if normQuery.isEmpty {
            // Show open spaces first (so `/` directly surfaces every space opened to Chat),
            // followed by the projects in those spaces, and finally Auto.
            let spaceOpts = spaces.map(makeSpaceOption)
            let projectOpts = projects.map(makeProjectOption)
            return spaceOpts + projectOpts + [autoOption]
        }

        var prefixMatches: [ChatSlashProjectOption] = []
        var substringMatches: [ChatSlashProjectOption] = []

        for space in spaces {
            let nameNorm = normalize(space.name)
            let compactNorm = nameNorm.replacingOccurrences(of: " ", with: "")
            let opt = makeSpaceOption(space)
            if nameNorm.hasPrefix(normQuery) || compactNorm.hasPrefix(normQuery) {
                prefixMatches.append(opt)
            } else if nameNorm.contains(normQuery) || compactNorm.contains(normQuery) {
                substringMatches.append(opt)
            }
        }

        for project in projects {
            let nameNorm = normalize(project.name)
            let baseNorm = normalize(URL(fileURLWithPath: project.path).lastPathComponent)
            let spaceNorm = project.spaceName.map(normalize) ?? ""
            let opt = makeProjectOption(project)
            if nameNorm.hasPrefix(normQuery) || baseNorm.hasPrefix(normQuery) {
                prefixMatches.append(opt)
            } else if nameNorm.contains(normQuery) || baseNorm.contains(normQuery) || (!spaceNorm.isEmpty && spaceNorm.contains(normQuery)) {
                substringMatches.append(opt)
            }
        }

        let autoNorm = normalize(autoTitle)
        if "auto".hasPrefix(normQuery) || autoNorm.hasPrefix(normQuery) {
            prefixMatches.append(autoOption)
        } else if autoNorm.contains(normQuery) || (usesOpenSpaces && "espace".hasPrefix(normQuery)) {
            substringMatches.append(autoOption)
        }

        return prefixMatches + substringMatches
    }

    struct ExtractedPrefix: Equatable, Sendable {
        let space: ChatSpaceContext?
        let project: ChatProjectContext?
        let matched: Bool
        let remainingText: String
    }

    /// If the user typed `/<projectName> <message>`, `/<spaceName> <message>`, or `/auto <message>`
    /// and hit Return directly, extracts the target and returns the remaining message text.
    static func extractLeadingProjectPrefix(
        from text: String,
        spaces: [ChatSpaceContext] = [],
        projects: [ChatProjectContext]
    ) -> ExtractedPrefix {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else {
            return ExtractedPrefix(space: nil, project: nil, matched: false, remainingText: trimmed)
        }

        let withoutSlash = trimmed.dropFirst()
        guard let splitIndex = withoutSlash.firstIndex(where: { $0.isWhitespace }) else {
            return ExtractedPrefix(space: nil, project: nil, matched: false, remainingText: trimmed)
        }
        let token = String(withoutSlash[..<splitIndex])
        guard !token.isEmpty, !token.contains("/") else {
            return ExtractedPrefix(space: nil, project: nil, matched: false, remainingText: trimmed)
        }
        let remainder = withoutSlash[splitIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else {
            return ExtractedPrefix(space: nil, project: nil, matched: false, remainingText: trimmed)
        }

        let normToken = normalize(token)
        if normToken == "auto" {
            return ExtractedPrefix(space: nil, project: nil, matched: true, remainingText: remainder)
        }

        if let projectMatch = projects.first(where: {
            normalize($0.name) == normToken
                || normalize(URL(fileURLWithPath: $0.path).lastPathComponent) == normToken
        }) {
            return ExtractedPrefix(space: nil, project: projectMatch, matched: true, remainingText: remainder)
        }

        if let spaceMatch = spaces.first(where: {
            let normSpace = normalize($0.name)
            return normSpace == normToken || normSpace.replacingOccurrences(of: " ", with: "") == normToken
        }) {
            return ExtractedPrefix(space: spaceMatch, project: nil, matched: true, remainingText: remainder)
        }

        return ExtractedPrefix(space: nil, project: nil, matched: false, remainingText: trimmed)
    }

    private static func normalize(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Pure detection, filtering, and inline tag extraction for `@machine` (e.g. `@radis`, `@mac`).
enum ChatAtMachineMatcher {
    struct ActiveToken: Equatable, Sendable {
        /// UTF-16 range covering `@` and the typed query up to the cursor.
        let range: NSRange
        let query: String
    }

    /// Detects an active `@query` token right before `cursorUTF16` when `@` starts at index 0
    /// or immediately follows whitespace (ignoring email addresses like `user@domain.com`).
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
        guard length >= 1, ns.character(at: tokenStart) == 0x40 /* '@' */ else {
            return nil
        }

        let query = ns.substring(with: NSRange(location: tokenStart + 1, length: length - 1))
        if query.contains("@") || query.contains("/") { return nil }

        return ActiveToken(range: NSRange(location: tokenStart, length: length), query: query)
    }

    static func options(for query: String, connections: [SSHConnection]) -> [ChatAtMachineOption] {
        let normQuery = normalize(query)
        let localOption = ChatAtMachineOption(connection: nil, title: "Ce Mac", subtitle: "local")
        let remoteOptions = connections.map { conn in
            ChatAtMachineOption(connection: conn, title: conn.name, subtitle: conn.destination)
        }

        if normQuery.isEmpty {
            return [localOption] + remoteOptions
        }

        var prefixMatches: [ChatAtMachineOption] = []
        var substringMatches: [ChatAtMachineOption] = []

        let localAliases = ["ce mac", "cemac", "mac", "local"]
        if localAliases.contains(where: { $0.hasPrefix(normQuery) }) {
            prefixMatches.append(localOption)
        } else if localAliases.contains(where: { $0.contains(normQuery) }) {
            substringMatches.append(localOption)
        }

        for opt in remoteOptions {
            let nameNorm = normalize(opt.title)
            let hostNorm = normalize(opt.connection?.host ?? "")
            if nameNorm.hasPrefix(normQuery) || hostNorm.hasPrefix(normQuery) {
                prefixMatches.append(opt)
            } else if nameNorm.contains(normQuery) || hostNorm.contains(normQuery) {
                substringMatches.append(opt)
            }
        }

        return prefixMatches + substringMatches
    }

    struct ExtractedMachineTag: Equatable, Sendable {
        let target: KanbanMachineTarget?
        let matched: Bool
        let remainingText: String
    }

    /// Extracts a standalone `@machine` tag (e.g. `@radis`, `@codein`, `@local`, `@mac`) from the message
    /// so typing `@radis ajoute un ticket` or `ajoute un ticket @radis` routes to `radis` cleanly.
    static func extractMachineTag(
        from text: String,
        connections: [SSHConnection]
    ) -> ExtractedMachineTag {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("@") else {
            return ExtractedMachineTag(target: nil, matched: false, remainingText: trimmed)
        }

        let ns = trimmed as NSString
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|\s)(@([^\s/@]+))(?=$|\s)"#) else {
            return ExtractedMachineTag(target: nil, matched: false, remainingText: trimmed)
        }
        let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            let tagRange = match.range(at: 1)
            let nameRange = match.range(at: 2)
            guard tagRange.location != NSNotFound, nameRange.location != NSNotFound else { continue }
            let rawName = ns.substring(with: nameRange)
            let norm = normalize(rawName)

            let resolvedTarget: KanbanMachineTarget?
            if norm == "local" || norm == "mac" || norm == "cemac" {
                resolvedTarget = .local
            } else if let conn = connections.first(where: {
                normalize($0.name) == norm || normalize($0.host) == norm
            }) {
                resolvedTarget = .remote(conn)
            } else {
                resolvedTarget = nil
            }

            if let resolvedTarget {
                var removeRange = tagRange
                // Collapse an adjacent space so removing a mid-sentence tag doesn't leave double spaces.
                if removeRange.location > 0,
                   let before = UnicodeScalar(ns.character(at: removeRange.location - 1)),
                   CharacterSet.whitespaces.contains(before),
                   NSMaxRange(removeRange) < ns.length,
                   let after = UnicodeScalar(ns.character(at: NSMaxRange(removeRange))),
                   CharacterSet.whitespaces.contains(after) {
                    removeRange.length += 1
                }
                let remaining = ns.replacingCharacters(in: removeRange, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return ExtractedMachineTag(target: resolvedTarget, matched: true, remainingText: remaining)
            }
        }

        return ExtractedMachineTag(target: nil, matched: false, remainingText: trimmed)
    }

    private static func normalize(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
