import Foundation

/// CLI discovery and projections stay local; the app and MCP retain the same API.
public enum ControlCLI {
    public static let usage = """
    Usage: mimpli [--dev|--prod|--config PATH] COMMAND
      state                              Compact overview
      state spaces                       Space IDs and names
      state projects [SPACE_UUID]         Project IDs and folders
      state sessions [PROJECT_UUID]       Session IDs and status
      state panes SESSION_UUID            One session's open panes
      state kanban [PROJECT_UUID]         Kanban tickets and file path
      state --full                        Complete saved/live state
      tools [ACTION|--full]               Names, or one action's schema
      call ACTION ['{"argument":"value"}'] Execute an action
      skills                             Bundled skill installation status
      mcp                                Optional stdio MCP server
    """

    public static func evaluate(_ arguments: [String], call: (String, [String: Any]) throws -> [String: Any]) throws -> [String: Any] {
        switch arguments.first {
        case "tools":
            guard arguments.count <= 2 else { throw ControlFailure(usage) }
            if arguments.count == 1 { return ["tools": ControlTools.definitions.compactMap { ($0["name"] as? String)?.replacingOccurrences(of: "mimpli_", with: "") }] }
            if arguments[1] == "--full" { return ["tools": ControlTools.definitions] }
            let name = toolName(arguments[1])
            guard let tool = ControlTools.definitions.first(where: { $0["name"] as? String == name }) else { throw ControlFailure("Unknown action. Use mimpli tools to list actions.") }
            return tool
        case "call":
            guard (2...3).contains(arguments.count) else { throw ControlFailure(usage) }
            let args = arguments.count == 3 ? try ControlJSON.object(Data(arguments[2].utf8)) : [:]
            let name = toolName(arguments[1])
            try ControlTools.validate(name, arguments: args)
            return try call(name, args)
        case "state":
            guard arguments.count <= 3 else { throw ControlFailure(usage) }
            let mode = arguments.count >= 2 ? arguments[1] : "summary"
            guard ["summary", "spaces", "projects", "sessions", "panes", "kanban", "--full"].contains(mode),
                  mode != "panes" || arguments.count == 3,
                  arguments.count != 3 || ["projects", "sessions", "panes", "kanban"].contains(mode) else { throw ControlFailure(usage) }
            if arguments.count == 3, UUID(uuidString: arguments[2]) == nil { throw ControlFailure("Use an exact UUID returned by mimpli state.") }
            if mode == "kanban" {
                let args: [String: Any] = arguments.count == 3 ? ["project_id": arguments[2]] : [:]
                return try call("mimpli_kanban_list", args)
            }
            return try projectState(call("mimpli_state", [:]), mode: mode, id: arguments.count == 3 ? arguments[2] : nil)
        default: throw ControlFailure(usage)
        }
    }

    private static func toolName(_ name: String) -> String { name.hasPrefix("mimpli_") ? name : "mimpli_" + name }
    private static func fields(_ object: [String: Any], _ keys: [String]) -> [String: Any] {
        object.filter { keys.contains($0.key) }
    }
    private static func equalID(_ object: [String: Any], _ id: String) -> Bool {
        (object["id"] as? String)?.caseInsensitiveCompare(id) == .orderedSame
    }
    private static func projectState(_ state: [String: Any], mode: String, id: String?) throws -> [String: Any] {
        if mode == "--full" { return state }
        let spaces = state["spaces"] as? [[String: Any]] ?? []
        let projects = state["projects"] as? [[String: Any]] ?? []
        let loose = state["sessions"] as? [[String: Any]] ?? []
        let sessions = loose + projects.flatMap { project in
            (project["sessions"] as? [[String: Any]] ?? []).map { session -> [String: Any] in
                var result = session; result["project_id"] = project["id"]; return result
            }
        }
        func projectSummary(_ project: [String: Any]) -> [String: Any] {
            var result = fields(project, ["id", "name", "path", "space_id", "connection_id", "archived"])
            result["session_count"] = (project["sessions"] as? [Any])?.count ?? 0
            return result
        }
        switch mode {
        case "spaces": return ["spaces": spaces.map { fields($0, ["id", "name", "connection_id", "expanded"]) }]
        case "projects":
            if let id, !spaces.contains(where: { equalID($0, id) }) { throw ControlFailure("Unknown space UUID. Refresh state spaces.") }
            return ["projects": projects.filter { project in
                id == nil || (project["space_id"] as? String)?.caseInsensitiveCompare(id!) == .orderedSame
            }.map(projectSummary)]
        case "sessions":
            if let id, !projects.contains(where: { equalID($0, id) }) { throw ControlFailure("Unknown project UUID. Refresh state projects.") }
            return ["sessions": sessions.filter { session in
                id == nil || (session["project_id"] as? String)?.caseInsensitiveCompare(id!) == .orderedSame
            }.map { fields($0, ["id", "name", "title", "project_id", "space_id", "connection_id", "directory", "open"]) }]
        case "panes":
            guard let id, let session = sessions.first(where: { equalID($0, id) }) else { throw ControlFailure("Unknown session UUID. Refresh state sessions.") }
            var result = fields(session, ["id", "name", "open", "selected_tab_id", "chrome_tabs", "file_explorer", "dock_groups"])
            result["panes"] = (session["tabs"] as? [[String: Any]] ?? []).flatMap { tab in
                (tab["panes"] as? [[String: Any]] ?? []).map { pane -> [String: Any] in
                    var result = pane; result["tab_id"] = tab["id"]; return result
                }
            }
            return result
        default:
            var result = fields(state, ["app", "channel", "revision", "view", "selection", "projects_root", "connections", "kanban_file", "kanban_count"])
            result["spaces"] = spaces.map { fields($0, ["id", "name", "connection_id"]) }
            result["projects"] = projects.map(projectSummary)
            result["session_count"] = sessions.count
            result["root_session_count"] = loose.count
            return result
        }
    }
}
