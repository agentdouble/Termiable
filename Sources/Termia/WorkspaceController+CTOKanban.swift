import ChatableModule
import Foundation
import MimpliControlCore

/// `mimpli call cto_kanban_*`: the tickets CTO delegates to Factory Studio.
extension WorkspaceController {
    func controlCTOKanban(_ tool: String, args: [String: Any]) async throws -> [String: Any] {
        let (tabID, chatView) = try resolveRemoteCTOTab(args: args)
        let bridge = try chatView.ctoKanbanBridge()
        func text(_ key: String) -> String { (args[key] as? String) ?? "" }
        let column = CTOKanbanColumn(rawValue: text("column"))
        let level = CTOTaskComplexity(kanbanName: text("level"))
        let priority = CTOKanbanPriority(rawValue: text("priority"))
        var result: [String: Any]
        switch tool {
        case "mimpli_cto_kanban_status":
            result = try await bridge.status()
            result["kanban_mode"] = chatView.isKanbanModeEnabled
        case "mimpli_cto_kanban_create":
            let target = try chatView.ctoStrategyTarget(id: controlID(args, "target_id"))
            let draft = CTOKanbanDraft(
                title: text("title"), objective: text("objective"), constraints: text("constraints"), acceptance: text("acceptance"),
                proof: args["proof"] as? String, level: level ?? .standard, priority: priority ?? .medium, column: column ?? .todo
            )
            result = changed(try await bridge.create(draft, in: target), in: chatView)
        case "mimpli_cto_kanban_list":
            result = try await bridge.list(CTOKanbanFilter(
                targetID: controlID(args, "target_id"), column: column, level: level,
                attentionOnly: args["attention"] as? Bool ?? false, query: args["query"] as? String, limit: args["limit"] as? Int ?? 30
            ))
        case "mimpli_cto_kanban_read":
            result = try await bridge.read(controlID(args, "ticket_id")!, maxChars: args["max_chars"] as? Int ?? 4000)
        default:
            result = changed(try await bridge.update(
                controlID(args, "ticket_id")!, reply: args["reply"] as? String, column: column, level: level, priority: priority
            ), in: chatView)
        }
        result["tab_id"] = tabID.uuidString
        return result
    }

    private func changed(_ outcome: (ticket: CTOKanbanTicket, notice: String?), in chatView: ChatableView) -> [String: Any] {
        chatView.trackKanbanTicket(outcome.ticket)
        var result = outcome.ticket.toControlDictionary()
        result["notice"] = outcome.notice
        return result
    }
}
