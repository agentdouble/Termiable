import Foundation
import Darwin
import MimpliControlCore

extension WorkspaceController {
    @MainActor func controlProject(_ tool: String, args: [String: Any]) async throws -> [String: Any] {
        let space = try controlSpace(args)
        var connection = try controlConnection(args)
        if let space {
            if let spaceConnectionID = space.connectionID {
                if let explicit = connection {
                    guard explicit.id == spaceConnectionID else { throw ControlFailure("This space belongs to a different SSH machine.") }
                } else {
                    guard let resolved = document.connection(withID: spaceConnectionID) else { throw ControlFailure("This space's SSH connection is missing.") }
                    connection = resolved
                }
            } else if connection != nil {
                throw ControlFailure("This space belongs to Ce Mac and cannot contain a remote project.")
            }
        }
        let creating = tool == "mimpli_project_create"
        let folderPath: String
        let localFolder: URL?
        if let connection {
            folderPath = try await controlBackground {
                try creating ? RemoteExecution.createFolder(connection, name: args["name"] as! String)
                    : RemoteExecution.folders(connection, at: args["path"] as! String).path
            }
            localFolder = nil
        } else {
            let folder = try creating ? ProjectDirectories.create(named: args["name"] as! String, under: settings.projectsRoot)
                : ProjectDirectories.existing(args["path"] as! String)
            folderPath = folder.path
            localFolder = folder
        }
        do {
            try controlCheckWritable()
            if let space { _ = try controlObject("space", id: space.id) }
            if let connection, !document.connections.contains(where: { $0 == connection }) { throw ControlFailure("The SSH connection changed. Refresh mimpli_state.") }
            let project = try registerProject(path: folderPath, in: space, connection: connection)
            return ["id": project.id.uuidString, "name": project.name, "path": project.path]
        } catch {
            if creating, let localFolder { _ = rmdir(localFolder.path) }
            if creating, connection != nil { throw ControlFailure("\(error.localizedDescription) The remote folder is retained at \(folderPath).") }
            throw error
        }
    }

    func controlRename(_ args: [String: Any]) throws -> [String: Any] {
        let item = try controlObject(args["kind"] as! String, id: controlID(args, "id")!)
        let name = try WorkspaceName.validated(args["name"] as! String)
        let undo: () -> Void
        switch item {
        case let space as WorkspaceSpace: let old = space.name; space.name = name; undo = { space.name = old }
        case let project as WorkspaceProject: let old = project.displayName; project.displayName = name; undo = { project.displayName = old }
        case let session as SessionRecord: let old = session.title; session.title = name; undo = { session.title = old }
        default: throw ControlFailure("This item cannot be renamed.")
        }
        do { try store.save(document) } catch { undo(); throw error }
        controlRefresh(selecting: sidebar.selection as AnyObject?)
        return ["id": args["id"]!, "name": name]
    }

    func controlMove(_ args: [String: Any]) throws -> [String: Any] {
        let item = try controlObject(args["kind"] as! String, id: controlID(args, "id")!)
        let destination: WorkspaceContainer
        switch args["destination_kind"] as! String {
        case "root":
            guard args["destination_id"] == nil else { throw ControlFailure("Root has no destination_id.") }
            destination = .root
        case "machine":
            guard let id = controlID(args, "destination_id") else { throw ControlFailure("Missing destination_id.") }
            destination = .machine(id)
        case "space":
            guard let id = controlID(args, "destination_id") else { throw ControlFailure("Missing destination_id.") }
            destination = .space(id)
        default:
            guard let id = controlID(args, "destination_id") else { throw ControlFailure("Missing destination_id.") }
            destination = .project(id)
        }
        let drop = WorkspaceDrop(item: WorkspaceDragItem(item)!, destination: destination, childIndex: args["index"] as? Int ?? -1)
        let undo = try WorkspaceMove.apply(drop, to: &document)
        do { try store.save(document) } catch { undo.apply(to: &document); throw error }
        if let record = item as? SessionRecord {
            runs[record.id]?.move(to: document.projects.first { $0.sessions.contains { $0 === record } })
        }
        controlRefresh(selecting: sidebar.selection as AnyObject?)
        sidebar.reveal(destination)
        return ["id": args["id"]!, "destination_kind": args["destination_kind"]!]
    }

    @MainActor func controlSession(_ args: [String: Any]) async throws -> [String: Any] {
        let project = try controlID(args, "project_id").map { try controlObject("project", id: $0) as! WorkspaceProject }
        guard project?.archivedAt == nil else { throw ControlFailure("Restore this project before creating a session.") }
        let space = try controlSpace(args)
        guard project == nil || space == nil else { throw ControlFailure("Choose project_id or space_id, not both.") }
        let targetConnectionID = project?.connectionID ?? space?.connectionID
        let connection = targetConnectionID.flatMap { id in document.connections.first { $0.id == id } }
        guard targetConnectionID == nil || connection != nil else {
            throw ControlFailure(project != nil ? "This project's SSH connection is missing." : "This space's SSH connection is missing.")
        }
        let name = try (args["name"] as? String).map(WorkspaceName.validated)
        let isolated = args["isolated"] as? Bool == true
        guard !isolated || project != nil else { throw ControlFailure("An isolated session needs a project_id.") }
        let id = UUID()
        var workspace: IsolatedWorkspace?
        var sourceHasChanges = false
        if isolated, let project {
            let root = store.url.deletingLastPathComponent().appendingPathComponent("Worktrees", isDirectory: true)
            let creation = try await controlBackground {
                if let connection { return try RemoteExecution.createWorktree(connection, projectPath: project.path, projectID: project.id, sessionID: id) }
                return try GitWorktree.create(projectPath: project.path, projectID: project.id, sessionID: id, under: root)
            }
            workspace = creation.workspace
            sourceHasChanges = creation.sourceHasChanges
        }
        do {
            try controlCheckWritable()
            if let project {
                _ = try controlObject("project", id: project.id)
                guard project.archivedAt == nil else { throw ControlFailure("Restore this project before creating a session.") }
            }
            if let space { _ = try controlObject("space", id: space.id) }
            if let connection, !document.connections.contains(where: { $0 == connection }) { throw ControlFailure("The SSH connection changed. Refresh mimpli_state.") }
            let record = SessionRecord(id: id, title: name ?? defaultTitle(in: project, isolated: isolated), workspace: workspace)
            record.spaceID = space?.id; record.connectionID = targetConnectionID
            if let project, project.connectionID != nil {
                record.directory = project.path; record.remoteProjectPath = project.path
            } else if let connection {
                record.directory = connection.projectsRoot; record.remoteProjectPath = connection.projectsRoot
            }
            if let project { project.sessions.append(record) } else { document.sessions.append(record) }
            let previous = document.selectedSessionID; document.selectedSessionID = record.id
            do { try store.save(document) } catch {
                if let project { project.sessions.removeAll { $0 === record } } else { document.sessions.removeAll { $0 === record } }
                document.selectedSessionID = previous; throw error
            }
            controlRefresh(selecting: record, expanding: project)
            var result: [String: Any] = ["id": record.id.uuidString, "name": record.title, "directory": record.workingDirectory(in: project),
                    "pane_id": runs[record.id]?.focusedPane?.id.uuidString as Any? ?? NSNull(),
                    "running": runs[record.id]?.focusedPane?.terminal.isRunning == true]
            if let workspace {
                result["worktree"] = ["path": workspace.path, "branch": workspace.branch, "base_commit": workspace.baseCommit,
                                      "source_has_changes": sourceHasChanges, "uncommitted_changes_copied": false] as [String: Any]
            }
            return result
        } catch {
            if let workspace { throw ControlFailure("\(error.localizedDescription) The isolated copy is retained at \(workspace.path).") }
            throw error
        }
    }
}
