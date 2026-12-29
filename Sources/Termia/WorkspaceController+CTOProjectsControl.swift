import AppKit
import ChatableModule
import Darwin
import Foundation
import MimpliControlCore
import RemoteSSH
import SpacesModule

/// Native `mimpli call cto_project_*` RPC actions giving the CTO agent full autonomy over CTO sidebar projects.
extension WorkspaceController {
    func controlCTOProjectList(args: [String: Any]) throws -> [String: Any] {
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        let formatter = ISO8601DateFormatter()
        let sections = ctoProjectSectionsPayload()
        let archived = document.ctoArchivedProjects

        var flatProjects: [[String: Any]] = []
        for section in document.ctoSections {
            for row in section.rows {
                flatProjects.append([
                    "target_id": row.target.id.uuidString,
                    "name": row.target.nameWithoutMachine,
                    "label": row.target.label,
                    "path": row.target.directory,
                    "machine": section.title,
                    "connection_id": row.target.connectionID?.uuidString as Any? ?? NSNull(),
                    "is_local": row.target.connectionID == nil,
                    "is_project": row.isProject,
                    "enabled": row.isEnabled,
                    "archived": false,
                ])
            }
        }
        for item in archived {
            let machine = item.machineName ?? MachinePresentation.localName
            let label = item.machineName.map { "\($0):\(item.name)" } ?? item.name
            flatProjects.append([
                "target_id": item.id.uuidString,
                "name": item.name,
                "label": label,
                "path": item.path,
                "machine": machine,
                "connection_id": item.connectionID?.uuidString as Any? ?? NSNull(),
                "is_local": item.connectionID == nil,
                "is_project": true,
                "enabled": false,
                "archived": true,
                "archived_at": formatter.string(from: item.archivedAt),
            ])
        }

        let connectionsPayload: [[String: Any]] = document.connections.map { conn in
            [
                "id": conn.id.uuidString,
                "name": conn.name,
                "host": conn.host,
                "projects_root": conn.projectsRoot,
            ]
        }

        return [
            "tab_id": tabID.uuidString,
            "projects_root": settings.projectsRoot,
            "enabled_projects_count": ctoEnabledProjectsCount(in: sections),
            "archived_projects_count": archived.count,
            "projects": flatProjects,
            "project_sections": sections,
            "connections": connectionsPayload,
        ]
    }

    @MainActor func controlCTOProjectSearch(args: [String: Any]) async throws -> [String: Any] {
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let source = (args["source"] as? String) ?? "all"
        let limit = max(1, min(100, (args["limit"] as? Int) ?? 25))
        let explicitParent = (args["parent_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let searchLocal = (source == "local" || source == "all")
        let searchGitHub = (source == "github" || source == "all")

        let roots: [String]
        if searchLocal {
            if let explicitParent, !explicitParent.isEmpty {
                let folder = try ProjectDirectories.existing(explicitParent)
                roots = [folder.resolvingSymlinksInPath().standardizedFileURL.path]
            } else if let customProvider = ctoProjectSearchRootsProvider {
                roots = customProvider()
            } else {
                roots = CTOProjectDiscovery.defaultLocalSearchRoots(
                    projectsRoot: settings.projectsRoot,
                    lastParent: settings.lastProjectParentDirectory
                )
            }
        } else {
            roots = []
        }

        // Snapshot known local projects on MainActor to annotate search hits.
        struct KnownLocalProject: Sendable {
            let targetID: String
            let enabled: Bool
            let archived: Bool
        }
        var knownByPath: [String: KnownLocalProject] = [:]
        for project in document.projects where project.connectionID == nil {
            let canonical = URL(fileURLWithPath: project.path).resolvingSymlinksInPath().standardizedFileURL.path
            let target = document.ctoTarget(for: project)
            knownByPath[canonical] = KnownLocalProject(
                targetID: project.id.uuidString,
                enabled: document.cto?.isEnabled(target) == true,
                archived: project.archivedAt != nil
            )
        }
        for row in document.ctoSections.flatMap(\.rows) where row.target.connectionID == nil {
            let canonical = URL(fileURLWithPath: row.target.directory).resolvingSymlinksInPath().standardizedFileURL.path
            if knownByPath[canonical] == nil {
                knownByPath[canonical] = KnownLocalProject(
                    targetID: row.target.id.uuidString,
                    enabled: row.isEnabled,
                    archived: false
                )
            }
        }
        let knownSnapshot = knownByPath
        let ghRunner = ctoGitHubSearchRunner

        let outcome = try await controlBackground { () -> (
            local: [CTOLocalProjectCandidate],
            github: [CTOGitHubRepoCandidate],
            githubAvailable: Bool?,
            githubError: String?
        ) in
            let localHits = searchLocal
                ? CTOProjectDiscovery.searchLocal(query: query, roots: roots, limit: limit)
                : []
            guard searchGitHub else {
                return (localHits, [], nil, nil)
            }
            do {
                let repos: [CTOGitHubRepoCandidate]
                if let ghRunner {
                    repos = try ghRunner(query, limit)
                } else {
                    repos = try CTOProjectDiscovery.searchGitHub(query: query, limit: limit)
                }
                return (localHits, repos, true, nil)
            } catch {
                return (localHits, [], false, error.localizedDescription)
            }
        }

        let formatter = ISO8601DateFormatter()
        let localPayload: [[String: Any]] = outcome.local.map { item in
            var entry: [String: Any] = [
                "source": "local",
                "name": item.name,
                "path": item.path,
                "modified_at": formatter.string(from: item.modifiedAt),
                "is_git_repo": item.isGitRepo,
            ]
            if let known = knownSnapshot[item.path] {
                entry["already_added"] = true
                entry["target_id"] = known.targetID
                entry["enabled"] = known.enabled
                entry["archived"] = known.archived
            } else {
                entry["already_added"] = false
                entry["enabled"] = false
                entry["archived"] = false
            }
            return entry
        }

        let githubPayload: [[String: Any]] = outcome.github.map { repo in
            var entry: [String: Any] = [
                "source": "github",
                "name": repo.name,
                "full_name": repo.fullName,
                "url": repo.url,
                "private": repo.isPrivate,
            ]
            if let desc = repo.description { entry["description"] = desc }
            if let updated = repo.updatedAt { entry["updated_at"] = updated }
            return entry
        }

        var response: [String: Any] = [
            "tab_id": tabID.uuidString,
            "query": query,
            "source": source,
            "local": localPayload,
            "github": githubPayload,
            "results": localPayload + githubPayload,
        ]
        if searchLocal {
            response["searched_roots"] = roots
        }
        if let available = outcome.githubAvailable {
            response["github_available"] = available
        }
        if let error = outcome.githubError {
            response["github_error"] = error
        }
        return response
    }

    @MainActor func controlCTOProjectCreate(args: [String: Any]) async throws -> [String: Any] {
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        _ = ctoChatView()
        let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ControlFailure("Précise un nom de projet non vide.")
        }
        let connection = try controlConnection(args)
        let enableInCTO = (args["enabled"] as? Bool) ?? true
        let rawParent = (args["parent_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parentPath = (rawParent?.isEmpty == false) ? rawParent! : settings.projectsRoot

        let folderPath: String
        let localFolder: URL?
        if let connection {
            let creator = ctoRemoteFolderCreator
            folderPath = try await controlBackground {
                try creator(connection, name)
            }
            localFolder = nil
        } else {
            let folder = try ProjectDirectories.create(named: name, under: parentPath)
            folderPath = folder.path
            localFolder = folder
        }

        do {
            try controlCheckWritable()
            if let connection, !document.connections.contains(where: { $0 == connection }) {
                throw ControlFailure("La connexion SSH a changé. Actualise l’état.")
            }
            let project = try registerProject(
                path: folderPath,
                in: nil,
                connection: connection,
                enableInCTO: enableInCTO,
                keepCurrentTab: true
            )
            return ctoProjectResponse(
                tabID: tabID,
                project: project,
                extra: ["created": true]
            )
        } catch {
            if let localFolder { _ = rmdir(localFolder.path) }
            if connection != nil {
                throw ControlFailure("\(error.localizedDescription) Le dossier distant est conservé à \(folderPath).")
            }
            throw error
        }
    }

    @MainActor func controlCTOProjectAdd(args: [String: Any]) async throws -> [String: Any] {
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        _ = ctoChatView()
        let rawPath = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathValue = (rawPath?.isEmpty == false) ? rawPath : nil
        let rawGitHub = (args["github"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let githubValue = (rawGitHub?.isEmpty == false) ? rawGitHub : nil
        let connection = try controlConnection(args)
        let explicitEnabled = args["enabled"] as? Bool
        let enableInCTO = explicitEnabled ?? true

        if pathValue == nil && githubValue == nil {
            throw ControlFailure("Précise soit `path` (dossier local ou SSH existant), soit `github` (owner/repo ou URL GitHub).")
        }
        if pathValue != nil && githubValue != nil {
            throw ControlFailure("Précise soit `path`, soit `github`, pas les deux en même temps.")
        }

        let folderPath: String
        var cloned = false
        var clonedSpec: CTOGitHubRepoSpec?

        if let githubValue {
            guard connection == nil else {
                throw ControlFailure("Le clonage GitHub via `cto_project_add` crée une copie locale (ne passe pas `connection_id`).")
            }
            let spec = try CTOProjectDiscovery.parseGitHubSpec(githubValue)
            let rawParent = (args["parent_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parentPath = (rawParent?.isEmpty == false) ? rawParent! : settings.projectsRoot
            let parentURL = try ProjectDirectories.root(parentPath)
            try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
            let destination = parentURL.appendingPathComponent(spec.repo, isDirectory: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                throw ControlFailure("Le dossier « \(destination.path) » existe déjà. Passe `path` à `cto_project_add` pour l’ajouter sans cloner.")
            }
            let cloneRunner = ctoGitHubCloneRunner
            try await controlBackground {
                if let cloneRunner {
                    try cloneRunner(spec, destination)
                } else {
                    try CTOProjectDiscovery.cloneGitHub(spec, into: destination)
                }
            }
            try controlCheckWritable()
            let verified = try ProjectDirectories.existing(destination.path)
            folderPath = verified.resolvingSymlinksInPath().standardizedFileURL.path
            cloned = true
            clonedSpec = spec
        } else {
            let requestedPath = pathValue!
            if let connection {
                let resolver = ctoRemoteFolderResolver
                folderPath = try await controlBackground {
                    try resolver(connection, requestedPath)
                }
                try controlCheckWritable()
                guard document.connections.contains(where: { $0 == connection }) else {
                    throw ControlFailure("La connexion SSH a changé. Actualise l’état.")
                }
            } else {
                let folder = try ProjectDirectories.existing(requestedPath)
                folderPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
            }
        }

        let alreadyExisted = document.projects.contains { $0.path == folderPath && $0.connectionID == connection?.id }
        let project = try registerProject(
            path: folderPath,
            in: nil,
            connection: connection,
            moveExisting: false,
            enableInCTO: enableInCTO,
            keepCurrentTab: true
        )

        // If caller explicitly asked for enabled: false on an already-enabled project, uncheck it.
        if explicitEnabled == false {
            let target = document.ctoTarget(for: project)
            if document.cto?.isEnabled(target) == true {
                toggleCTOFolder(target)
            }
        }

        var extra: [String: Any] = [
            "cloned": cloned,
            "already_existed": alreadyExisted,
        ]
        if let clonedSpec {
            extra["github"] = clonedSpec.fullName
        }
        return ctoProjectResponse(tabID: tabID, project: project, extra: extra)
    }

    func controlCTOProjectArchive(args: [String: Any]) throws -> [String: Any] {
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        _ = ctoChatView()
        guard let targetID = controlID(args, "target_id"),
              let archived = args["archived"] as? Bool else {
            throw ControlFailure("Arguments `target_id` et `archived` requis.")
        }
        guard let project = document.projects.first(where: { $0.id == targetID }) else {
            if document.ctoSections.flatMap(\.rows).contains(where: { !$0.isProject && $0.target.id == targetID }) {
                throw ControlFailure("Ce dossier CTO n’est pas un projet Termiable et ne peut pas être archivé. Utilise `cto_project_remove` pour le retirer de la liste.")
            }
            throw ControlFailure("Projet introuvable : \(targetID.uuidString).")
        }
        if archived && preparingWorktrees.contains(project.id) {
            throw ControlFailure("Attendez que le terminal isolé soit ouvert.")
        }

        let wasArchived = (project.archivedAt != nil)
        if wasArchived != archived {
            let previousArchive = project.archivedAt
            let previousSession = document.selectedSessionID
            let previousCTO = document.cto
            let target = document.ctoTarget(for: project)

            project.archivedAt = archived ? Date() : nil
            if archived {
                document.cto?.removeProject(project, connectionName: target.connectionName)
                if project.sessions.contains(where: { $0.id == previousSession }) {
                    document.selectedSessionID = nil
                }
            }
            do {
                try store.save(document)
            } catch {
                project.archivedAt = previousArchive
                document.selectedSessionID = previousSession
                document.cto = previousCTO
                throw error
            }

            if archived {
                if let ctoID = document.cto?.conversation.id, let liveCTO = chatableViews[ctoID] {
                    liveCTO.removeCTOTargets { $0.id == project.id || $0.isSameFolder(as: target) }
                }
                saveCTOState()
                let selected = sidebar.selection as AnyObject?
                let selectionIsArchived = selected === project || project.sessions.contains { $0 === selected }
                let fallback = document.space(withID: project.spaceID) as AnyObject?
                    ?? document.activeProjects.first(where: { effectiveConnectionID($0.connectionID) == effectiveConnectionID(project.connectionID) })
                    ?? project.connectionID.flatMap { sidebar.machineNode(for: $0) }
                if selectionIsArchived { composer = nil }
                updateSidebar(selecting: selectionIsArchived ? fallback : selected)
                if !isShowingCTO { render(focus: false) }
            } else {
                updateSidebar(selecting: sidebar.selection as AnyObject?)
                if !isShowingCTO { render(focus: false) }
            }
        }

        return ctoProjectResponse(tabID: tabID, project: project)
    }

    @MainActor func controlCTOProjectRemove(args: [String: Any]) async throws -> [String: Any] {
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        _ = ctoChatView()
        guard let targetID = controlID(args, "target_id") else {
            throw ControlFailure("Argument `target_id` requis.")
        }

        // Case 1: Extra CTO-only folder (not a Termiable WorkspaceProject).
        if document.projects.first(where: { $0.id == targetID }) == nil {
            if let extraRow = document.ctoSections.flatMap(\.rows).first(where: { !$0.isProject && $0.target.id == targetID }) {
                let target = extraRow.target
                forgetCTOFolder(target)
                return [
                    "tab_id": tabID.uuidString,
                    "target_id": target.id.uuidString,
                    "name": target.nameWithoutMachine,
                    "label": target.label,
                    "path": target.directory,
                    "machine": target.connectionName ?? MachinePresentation.localName,
                    "connection_id": target.connectionID?.uuidString as Any? ?? NSNull(),
                    "is_local": target.connectionID == nil,
                    "is_project": false,
                    "removed": true,
                    "files_retained": true,
                    "enabled_projects_count": ctoEnabledProjectsCount(),
                ]
            }
            throw ControlFailure("Projet CTO introuvable : \(targetID.uuidString).")
        }

        guard let project = document.projects.first(where: { $0.id == targetID }) else {
            throw ControlFailure("Projet CTO introuvable : \(targetID.uuidString).")
        }

        let records = project.sessions
        for record in records {
            let connectionID = record.connectionID ?? (record.directory == nil ? project.connectionID : nil)
            if let connectionID {
                guard let connection = document.connections.first(where: { $0.id == connectionID }) else {
                    throw ControlFailure("La connexion SSH de la session distante est introuvable.")
                }
                let panes = runs[record.id].map { Array($0.panes.keys) }
                    ?? record.remoteTabs?.flatMap { $0.layout.paneIDs }
                    ?? [record.id]
                try await controlRemoteBackground {
                    try RemoteExecution.terminate(connection, panes: panes)
                    try RemoteSessionCatalog.remove(connection, id: record.id)
                }
            }
        }

        try controlCheckWritable()
        guard let currentProject = document.projects.first(where: { $0.id == targetID }) else {
            throw ControlFailure("Projet CTO introuvable : \(targetID.uuidString).")
        }
        guard currentProject.sessions.map(\.id) == records.map(\.id) else {
            throw ControlFailure("Les sessions du projet ont changé. Actualise la liste avant de le retirer.")
        }

        let removedTarget = document.ctoTarget(for: currentProject)
        let machine = removedTarget.connectionName ?? MachinePresentation.localName
        let previous = document
        let projectSessions = document.projects.map { ($0, $0.sessions, $0.spaceID) }
        let looseSpaces = document.sessions.map { ($0, $0.spaceID) }

        retainWorktreeArchives(records, project: currentProject, in: &document)
        document.projects.removeAll { $0 === currentProject }
        document.cto?.removeProject(currentProject, connectionName: removedTarget.connectionName)
        if records.contains(where: { $0.id == document.selectedSessionID }) {
            document.selectedSessionID = nil
        }

        do {
            try store.save(document)
        } catch {
            document = previous
            for (proj, sessions, space) in projectSessions {
                proj.sessions = sessions
                proj.spaceID = space
            }
            for (session, space) in looseSpaces {
                session.spaceID = space
            }
            throw error
        }

        if let ctoID = document.cto?.conversation.id, let liveCTO = chatableViews[ctoID] {
            liveCTO.removeCTOTargets { $0.id == currentProject.id || $0.isSameFolder(as: removedTarget) }
        }
        saveCTOState()

        let selected = sidebar.selection as AnyObject?
        let removesSelection = (selected as? WorkspaceProject) === currentProject
            || records.contains { $0 === selected }
        for record in records {
            discardSession(record)
        }
        let fallbackSelection: AnyObject? = removesSelection
            ? (document.space(withID: currentProject.spaceID) as AnyObject?
                ?? document.activeProjects.first(where: { effectiveConnectionID($0.connectionID) == effectiveConnectionID(currentProject.connectionID) })
                ?? currentProject.connectionID.flatMap { sidebar.machineNode(for: $0) })
            : selected
        updateSidebar(selecting: fallbackSelection)
        if !isShowingCTO {
            render(focus: false)
        }

        let archives: [WorktreeArchiveInfo]
        if records.isEmpty {
            archives = []
        } else {
            archives = await withCheckedContinuation { continuation in
                refreshWorktreeArchives(for: records) { continuation.resume(returning: $0) }
            }
        }

        return [
            "tab_id": tabID.uuidString,
            "target_id": currentProject.id.uuidString,
            "name": currentProject.name,
            "label": removedTarget.label,
            "path": currentProject.path,
            "machine": machine,
            "connection_id": currentProject.connectionID?.uuidString as Any? ?? NSNull(),
            "is_local": currentProject.connectionID == nil,
            "is_project": true,
            "removed": true,
            "files_retained": true,
            "enabled_projects_count": ctoEnabledProjectsCount(),
            "archive_issues": archives.compactMap(\.issue),
        ]
    }

    private func ctoProjectResponse(
        tabID: UUID,
        project: WorkspaceProject,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        let target = document.ctoTarget(for: project)
        let machine = target.connectionName ?? MachinePresentation.localName
        var payload: [String: Any] = [
            "tab_id": tabID.uuidString,
            "target_id": project.id.uuidString,
            "name": project.name,
            "label": target.label,
            "path": project.path,
            "machine": machine,
            "connection_id": project.connectionID?.uuidString as Any? ?? NSNull(),
            "is_local": project.connectionID == nil,
            "is_project": true,
            "enabled": document.cto?.isEnabled(target) == true,
            "archived": project.archivedAt != nil,
            "enabled_projects_count": ctoEnabledProjectsCount(),
        ]
        for (key, value) in extra {
            payload[key] = value
        }
        return payload
    }
}
