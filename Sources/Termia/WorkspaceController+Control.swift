import AppKit
import MimpliControlCore

extension WorkspaceController {
    @MainActor func performControl(_ tool: String, arguments args: [String: Any]) async throws -> [String: Any] {
        try ControlTools.validate(tool, arguments: args)
        if tool == "mimpli_state" { return controlSnapshot() }
        if tool == "mimpli_terminal_read" {
            let (_, pane) = try controlPane(controlID(args, "pane_id")!)
            return ["pane_id": pane.id.uuidString, "running": pane.terminal.isRunning,
                    "text": pane.terminal.readText(lines: args["lines"] as? Int ?? 100)]
        }
        if tool == "mimpli_cto_state" {
            return try controlCTOState(args: args)
        }
        if tool == "mimpli_cto_tts" {
            guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
            return try await controlCTOTTS(args: args)
        }
        if tool == "mimpli_cto_project_list" {
            return try controlCTOProjectList(args: args)
        }
        if tool == "mimpli_cto_project_search" {
            return try await controlCTOProjectSearch(args: args)
        }
        if tool == "mimpli_cto_send" || tool == "mimpli_cto_stop"
            || tool == "mimpli_cto_project_toggle" || tool == "mimpli_cto_project_set_enabled" {
            guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
            switch tool {
            case "mimpli_cto_send": return try controlCTOSend(args: args)
            case "mimpli_cto_stop": return try controlCTOStop(args: args)
            default: return try controlCTOProjectToggle(args: args)
            }
        }
        if tool == "mimpli_cto_project_create" || tool == "mimpli_cto_project_add"
            || tool == "mimpli_cto_project_archive" || tool == "mimpli_cto_project_remove" {
            try controlCheckWritable()
            switch tool {
            case "mimpli_cto_project_create": return try await controlCTOProjectCreate(args: args)
            case "mimpli_cto_project_add": return try await controlCTOProjectAdd(args: args)
            case "mimpli_cto_project_archive": return try controlCTOProjectArchive(args: args)
            default: return try await controlCTOProjectRemove(args: args)
            }
        }
        if tool == "mimpli_cto_worker_list" || tool == "mimpli_cto_worker_read"
            || tool == "mimpli_cto_worker_spawn" || tool == "mimpli_cto_worker_send"
            || tool == "mimpli_cto_worker_stop" || tool == "mimpli_cto_worker_remove" {
            guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
            return try controlCTOWorker(tool, args: args)
        }
        if tool == "mimpli_cto_memory_read" || tool == "mimpli_cto_memory_update" {
            guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
            return try await controlCTOMemory(tool, args: args)
        }
        if tool.hasPrefix("mimpli_cto_kanban_") {
            guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
            return try await controlCTOKanban(tool, args: args)
        }
        if tool == "mimpli_cto_peekaboo" {
            guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
            return try await controlCTOPeekaboo(args: args)
        }
        try controlCheckWritable()
        switch tool {
        case "mimpli_space_create":
            let connection = try controlConnection(args)
            let space = try WorkspaceSpace(name: args["name"] as! String, connectionID: connection?.id)
            var updated = document; updated.spaces.append(space)
            try store.save(updated); document = updated
            controlRefresh(selecting: space)
            return ["id": space.id.uuidString, "name": space.name,
                    "connection_id": connection?.id.uuidString as Any? ?? NSNull()]
        case "mimpli_project_create", "mimpli_project_attach":
            return try await controlProject(tool, args: args)
        case "mimpli_session_create": return try await controlSession(args)
        case "mimpli_rename": return try controlRename(args)
        case "mimpli_move": return try controlMove(args)
        case "mimpli_tab_move": return try controlMoveTab(args)
        case "mimpli_select":
            let id = controlID(args, "id")!
            if args["kind"] as? String == "tab" {
                guard selectGitDiff(id) || selectFileExplorer(id) || selectChatableTab(id) || selectChromeTab(id) else { throw ControlFailure("Unknown session tab ID. Refresh mimpli_state.") }
            } else if args["kind"] as? String == "pane" {
                let (run, _) = try controlPane(id)
                guard run.project?.archivedAt == nil else { throw ControlFailure("Restore this project before selecting its terminals.") }
                openAgentPane(sessionID: run.record.id, paneID: id)
            } else {
                let item = try controlObject(args["kind"] as! String, id: id)
                let project = document.projects.first { $0.sessions.contains { $0 === item } }
                guard (item as? WorkspaceProject)?.archivedAt == nil, project?.archivedAt == nil else {
                    throw ControlFailure("Restore this project before selecting it or its sessions.")
                }
                let previous = document.selectedSessionID
                document.selectedSessionID = (item as? SessionRecord)?.id
                do { try store.save(document) } catch { document.selectedSessionID = previous; throw error }
                controlRefresh(selecting: item, expanding: project)
            }
            return controlSnapshot()
        case "mimpli_disclosure":
            let kind = args["kind"] as! String
            let id = controlID(args, "id")!
            if kind == "machine" {
                let machine = try controlObject("machine", id: id) as! WorkspaceMachine
                let expanded = args["expanded"] as! Bool
                if expanded {
                    selectMachine(machine.id)
                } else if activeConnectionID == machine.id {
                    selectMachine(nil)
                }
                return ["id": args["id"]!, "expanded": activeConnectionID == machine.id]
            }
            let item = try controlObject(kind, id: id)
            if args["expanded"] as! Bool { sidebar.outline.expandItem(item) }
            else { sidebar.outline.collapseItem(item) }
            return ["id": args["id"]!, "expanded": sidebar.outline.isItemExpanded(item)]
        case "mimpli_view":
            switch args["view"] as! String {
            case "cto": openCTO()
            case "settings": showSettings()
            default: controlRefresh(selecting: sidebar.selection as AnyObject?)
            }
            return ["view": args["view"]!]
        case "mimpli_terminal_send":
            let (_, pane) = try controlPane(controlID(args, "pane_id")!)
            let text = (args["text"] as! String) + ((args["submit"] as? Bool == true) ? "\r" : "")
            guard pane.state == .running, pane.terminal.sendInput(text) else { throw ControlFailure("This terminal is not running. Select its session to open it.") }
            return ["pane_id": pane.id.uuidString, "sent_bytes": text.utf8.count]
        case "mimpli_terminal_split", "mimpli_terminal_tab_create": return try controlAddTerminal(tool, args: args)
        case "mimpli_chatable_open": return try controlOpenChatable(args)
        case "mimpli_remove": return try await controlRemove(args)
        default: throw ControlFailure("Unsupported Mimpli tool.")
        }
    }

    func controlCheckWritable() throws {
        guard !isShuttingDown else { throw ControlFailure("Mimpli is closing.") }
        guard canSave else { throw ControlFailure("This workspace is read-only.") }
        guard view.window?.attachedSheet == nil else { throw ControlFailure("Complete or cancel the open Mimpli dialog first.") }
    }
    func controlID(_ args: [String: Any], _ key: String) -> UUID? { (args[key] as? String).flatMap(UUID.init(uuidString:)) }
    func controlObject(_ kind: String, id: UUID) throws -> AnyObject {
        let object: AnyObject?
        switch kind {
        case "machine": object = sidebar.machineNode(for: id)
        case "space": object = document.space(withID: id)
        case "project": object = document.projects.first { $0.id == id }
        case "session": object = (document.sessions + document.projects.flatMap(\.sessions)).first { $0.id == id }
        default: object = nil
        }
        guard let object else { throw ControlFailure("Unknown \(kind) ID. Refresh mimpli_state.") }
        return object
    }
    func controlSpace(_ args: [String: Any]) throws -> WorkspaceSpace? {
        guard let id = controlID(args, "space_id") else { return nil }
        return try controlObject("space", id: id) as? WorkspaceSpace
    }
    func controlConnection(_ args: [String: Any]) throws -> SSHConnection? {
        guard let id = controlID(args, "connection_id") else { return nil }
        guard let connection = document.connections.first(where: { $0.id == id }) else { throw ControlFailure("Unknown SSH connection ID.") }
        return connection
    }
    func controlPane(_ id: UUID) throws -> (WorkspaceSession, WorkspacePane) {
        for run in runs.values { if let pane = run.panes[id] { return (run, pane) } }
        throw ControlFailure("Unknown open pane ID. Select a saved session first, then refresh mimpli_state.")
    }
    func controlBackground<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: operation)) }
        }
    }
    func controlRemoteBackground<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            remoteQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }
    func controlSaveLayout(_ run: WorkspaceSession) throws {
        if run.connection == nil { _ = run.saveLocalState() } else { _ = run.saveRemoteLayout() }
        try store.save(document)
        if run.connection != nil { publishRemoteSession(run) }
    }
}
